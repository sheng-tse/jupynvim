#!/usr/bin/env bash
# The machine factor for a CI job that runs no tests/run_all.sh (.github/workflows/web-engine.yml). The timed budgets
# of such a job (core/web/tests/timing.rs, through tests/lib/suite/machine_factor.rs) read JNV_MACHINE_FACTOR, which
# only the suite measures, or a Neovim on PATH: a job with neither held every budget as written (1.00) on a runner
# that runs 1.2 (ubuntu) to 4.3 (macOS) times slower than the M3 Max they were set on. This fetches the Neovim that
# tests/ci/provision.sh pins (its version and SHA-256 read from that file, so the pin stays in one place) into DIR,
# measures the factor with tests/lib/suite/machine_factor.lua as the suite does, and prints the two lines a step
# appends to $GITHUB_ENV (and what the factor is made of on stderr):
#
#   JNV_MACHINE_FACTOR=<factor>
#   JNV_MACHINE_INFO=<what it is made of>
#
#   bash tests/ci/measure_factor.sh DIR >> "$GITHUB_ENV"
set -euo pipefail
ROOT="$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)"
DIR="${1:?usage: measure_factor.sh DIR}"
P="$ROOT/tests/ci/provision.sh"
plat="$(uname -s)-$(uname -m)"
ver="$(sed -n 's/^NVIM_VERSION=\(v[0-9.]*\)$/\1/p' "$P")"
# the platform's case in provision.sh, from its label to the ;; that ends it: its NV= and NV_SHA= lines
block="$(awk -v p="  $plat)" 'index($0, p) == 1 { on = 1; next } on { print } on && /;;/ { exit }' "$P")"
nv="$(printf '%s\n' "$block" | sed -n 's/^ *NV=\([a-z0-9_-]*\)$/\1/p')"
sha="$(printf '%s\n' "$block" | sed -n 's/^ *NV_SHA=\([0-9a-f]\{64\}\)$/\1/p')"
if [ -z "$ver" ] || [ -z "$nv" ] || [ -z "$sha" ]; then
  echo "measure_factor: no Neovim pin for $plat in $P (version '$ver', archive '$nv', sha '$sha')" >&2
  exit 1
fi
mkdir -p "$DIR"
curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 10 --max-time 120 --retry 3 --retry-all-errors \
  -o "$DIR/$nv.tar.gz" "https://github.com/neovim/neovim/releases/download/$ver/$nv.tar.gz"
if command -v sha256sum > /dev/null 2>&1; then got="$(sha256sum "$DIR/$nv.tar.gz")"; else got="$(shasum -a 256 "$DIR/$nv.tar.gz")"; fi
got="${got%% *}"
[ "$got" = "$sha" ] || { echo "measure_factor: $nv.tar.gz $ver is not the pinned file (sha256 $got)" >&2; exit 1; }
tar -xzf "$DIR/$nv.tar.gz" -C "$DIR"
out="$(perl -e 'alarm 120; exec @ARGV' "$DIR/$nv/bin/nvim" --clean --headless -l "$ROOT/tests/lib/suite/machine_factor.lua" \
  --measure)"
line="$(printf '%s\n' "$out" | sed -n 1p)"
info="$(printf '%s\n' "$out" | sed -n 2p)"
case "$line" in
  [0-9]*) ;;
  *) echo "measure_factor: Neovim $ver gave no reading: $out" >&2; exit 1 ;;
esac
echo "machine factor: $info (Neovim $ver)" >&2
echo "JNV_MACHINE_FACTOR=${line%% *}"
echo "JNV_MACHINE_INFO=$info"
