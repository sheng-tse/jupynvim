#!/usr/bin/env bash
# Build the pinned language-server environments of the real-server matrix.
#
#   bash tests/lib/lsp/provision.sh DIR
#
# DIR holds everything: nothing is installed globally and the home directory
# is never written (every child runs with HOME, the XDG dirs and every cache
# and library variable pointed inside DIR). Layout:
#
#   DIR/py            the five Python servers (pyright, basedpyright,
#                     python-lsp-server with pyflakes, pycodestyle and
#                     python-lsp-black 2.0.0, which makes black its formatter,
#                     ruff, ty)
#   DIR/pykernel      the notebook's interpreter: ipykernel and numpy, which
#                     the servers' own interpreter does not have
#   DIR/pyright-cache pyright's node package, fetched once
#   DIR/julia         depot, ls (LanguageServer.jl), kernelproj (the kernel's
#                     project, which develops the JnvKernelOnly fixture) and
#                     symstore (a seeded SymbolServer store)
#   DIR/r             lib (languageserver, styler) and kernel-lib (the jnvkernelonly
#                     fixture, which only the kernel's library holds), and
#                     R (the path of the R the packages were built for), and
#                     lib-0.3.18 (languageserver 0.3.18, the release that
#                     answers a client shown the notebook under two names with
#                     both names; its dependencies come from lib and R's own
#                     libraries)
#   DIR/plugins       the editor plugins that format a notebook's code on save or make the folder of a
#                     file on save, each at a pinned commit (formatter.nvim, neoformat, ale, lazy.nvim,
#                     vim-mkdir, conform.nvim); the formatters they run are DIR/py/bin/black and DIR/r/lib's styler
#   DIR/versions.txt  every tool and package version
#   DIR/ready         the sha256 of this script and the fixtures; a rerun with
#                     the same stamp does nothing
#
# JNV_PROV_ONLY="py julia r plugins" limits a run to some parts (no stamp is written).
# Every external command runs under a 30 minute alarm.

set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: provision.sh DIR" >&2; exit 2; }
mkdir -p "$1"
DIR=$(cd "$1" && pwd -P)
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/../../.." && pwd -P)
FIX=$REPO/tests/fixtures/lsp

# Pins. The Python servers are the versions the matrix was first run with; the Julia and R
# versions are the ones that install on Julia 1.12 and R 4.5.
PIN_PYRIGHT=1.1.414
PIN_BASEDPYRIGHT=1.40.2
PIN_PYLSP=1.15.0
PIN_PYFLAKES=3.2.0
PIN_PYCODESTYLE=2.15.0
PIN_PYLSP_BLACK=2.0.0
PIN_RUFF=0.17.5
PIN_TY=0.0.104
PIN_NUMPY=2.5.5
PIN_IPYKERNEL=7.4.0
# LanguageServer.jl 6.0.1, the newest release, which installs on Julia 1.12.1.
# It builds on JuliaWorkspaces (13.5.0), which finds a notebook's project by the
# project root above the notebook and indexes that project's packages in
# background processes. The 4.x line (SymbolServer) cannot index anything on
# Julia 1.12: its package loader fails with a world-age error (UndefVarError for
# LinearAlgebra in SymbolServer.LoadingBay).
PIN_JL_LS=6.0.1
PIN_JL_WORKSPACES=13.5.0
# The R languageserver of the matrix, and the Posit Package Manager snapshot (a date) the R
# packages come from on both systems (it keeps CRAN's macOS builds of each day too): the last
# one whose languageserver is 0.3.20, which imports lintr and styler (0.3.21 suggests them).
PIN_R_LS=0.3.20
PPM_DATE=2026-10-29
# languageserver 0.3.18 from the CRAN archive (a source package: it is compiled), checked
# against this sha256 before it is installed
PIN_R_LS_OLD=0.3.18
PIN_R_LS_OLD_URL=https://cran.r-project.org/src/contrib/Archive/languageserver/languageserver_0.3.18.tar.gz
PIN_R_LS_OLD_SHA256=747fdeaa4474e9424189544ce84622d146ab0cc09eaf6667000d3c8d88f079d9
# The editor plugins of DIR/plugins: name, repository, commit
PLUGIN_PINS="
formatter.nvim https://github.com/mhartington/formatter.nvim b9d7f853da1197b83b8edb4cc4952f7ad3a42e41
neoformat https://github.com/sbdchd/neoformat 9d95e5ca3ab263363758d5b1d7a174a30556ab2d
ale https://github.com/dense-analysis/ale 422c0e8ef42e2315a5b58dc281fccc59b816c37a
lazy.nvim https://github.com/folke/lazy.nvim 85c7ff3711b730b4030d03144f6db6375044ae82
vim-mkdir https://github.com/pbrisbin/vim-mkdir 039f735268ed0d616e3f3dc5a1db12c929d6c7ab
conform.nvim https://github.com/stevearc/conform.nvim 016802de402556da54c36bd7359b441266b01cdd
"

stamp() {
  (cd "$REPO" && { echo "repo $REPO"; shasum -a 256 tests/lib/lsp/provision.sh; \
     find tests/fixtures/lsp -type f | LC_ALL=C sort | while read -r f; do shasum -a 256 "$f"; done; } \
   | shasum -a 256 | cut -d' ' -f1)
}
WANT=$(stamp)
if [ -z "${JNV_PROV_ONLY:-}" ] && [ -f "$DIR/ready" ] && [ "$(cat "$DIR/ready")" = "$WANT" ]; then
  echo "provision: $DIR is ready (stamp $WANT), nothing to do"
  exit 0
fi

# Nothing below writes outside DIR.
mkdir -p "$DIR/home" "$DIR/cache" "$DIR/data" "$DIR/config" "$DIR/state" "$DIR/logs" "$DIR/tmp"
export HOME="$DIR/home" TMPDIR="$DIR/tmp"
export XDG_CACHE_HOME="$DIR/cache" XDG_DATA_HOME="$DIR/data" XDG_CONFIG_HOME="$DIR/config" XDG_STATE_HOME="$DIR/state"
export UV_CACHE_DIR="$DIR/uv-cache" UV_PYTHON_INSTALL_DIR="$DIR/uv-python" UV_NO_CONFIG=1
export PYRIGHT_PYTHON_CACHE_DIR="$DIR/pyright-cache" PYTHONDONTWRITEBYTECODE=1
export JULIA_DEPOT_PATH="$DIR/julia/depot" JULIA_PKG_PRECOMPILE_AUTO=0
export R_LIBS_USER="$DIR/r/lib" R_LIBS="" R_ENVIRON_USER=/dev/null R_PROFILE_USER=/dev/null
unset VIRTUAL_ENV CONDA_PREFIX JULIA_PROJECT JULIA_LOAD_PATH PYTHONPATH PYTHONHOME R_HOME R_LIBS_SITE

# macOS strips DYLD_* from the environment of a protected binary such as perl,
# so a library path for the commands below travels as JNV_DYLD and perl puts it
# back just before the exec.
run() { perl -e 'alarm 1800; $ENV{DYLD_LIBRARY_PATH} = $ENV{JNV_DYLD} if length $ENV{JNV_DYLD}; exec @ARGV' -- "$@"; }
want() { [ -z "${JNV_PROV_ONLY:-}" ] || case " $JNV_PROV_ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
log() { echo "provision: $*"; }

# ---- Python -----------------------------------------------------------------
prov_py() {
  log "python servers"
  if [ ! -x "$DIR/py/bin/python" ]; then run uv venv --python 3.13 "$DIR/py"; fi
  run uv pip install --python "$DIR/py/bin/python" \
    "pyright==$PIN_PYRIGHT" "basedpyright==$PIN_BASEDPYRIGHT" "python-lsp-server==$PIN_PYLSP" \
    "pyflakes==$PIN_PYFLAKES" "pycodestyle==$PIN_PYCODESTYLE" "python-lsp-black==$PIN_PYLSP_BLACK" \
    "ruff==$PIN_RUFF" "ty==$PIN_TY"
  mkdir -p "$PYRIGHT_PYTHON_CACHE_DIR"
  run "$DIR/py/bin/pyright" --version > "$DIR/logs/pyright-version.txt"
  log "the notebook's interpreter (ipykernel, numpy)"
  if [ ! -x "$DIR/pykernel/bin/python" ]; then run uv venv --python 3.13 "$DIR/pykernel"; fi
  run uv pip install --python "$DIR/pykernel/bin/python" "ipykernel==$PIN_IPYKERNEL" "numpy==$PIN_NUMPY"
}

# ---- Julia ------------------------------------------------------------------
prov_julia() {
  log "julia language server"
  mkdir -p "$DIR/julia/ls" "$DIR/julia/kernelproj" "$DIR/julia/symstore"
  # Homebrew's julia 1.12 can lack openssl@3 in its library search path, so
  # that even `using Pkg` fails ("could not load library @rpath/libcrypto.3.dylib").
  # The dir that holds it goes in DIR/julia/dyld.txt, which servers.lua exports.
  rm -f "$DIR/julia/dyld.txt"
  JNV_DYLD=""
  if [ "$(uname -s)" = Darwin ] && ! run julia --startup-file=no -e 'using OpenSSL_jll' >/dev/null 2>&1; then
    for d in /opt/homebrew/opt/openssl@3/lib /usr/local/opt/openssl@3/lib; do
      if [ -f "$d/libcrypto.3.dylib" ]; then JNV_DYLD="$d"; break; fi
    done
    export JNV_DYLD
    [ -n "$JNV_DYLD" ] || { echo "provision: julia cannot load libcrypto and openssl@3 is not installed" >&2; exit 1; }
    run julia --startup-file=no -e 'using OpenSSL_jll' >/dev/null
    echo "$JNV_DYLD" > "$DIR/julia/dyld.txt"
    log "julia needs DYLD_LIBRARY_PATH=$JNV_DYLD (recorded in julia/dyld.txt)"
  fi
  run julia --startup-file=no --history-file=no --project="$DIR/julia/ls" -e '
    using Pkg
    Pkg.add([
      PackageSpec(name = "LanguageServer", version = ARGS[1]),
      PackageSpec(name = "JuliaWorkspaces", version = ARGS[2]),
    ])
    Pkg.precompile()
  ' "$PIN_JL_LS" "$PIN_JL_WORKSPACES"
  log "julia kernel project"
  run julia --startup-file=no --history-file=no --project="$DIR/julia/kernelproj" -e '
    using Pkg
    Pkg.develop(path = ARGS[1])
    Pkg.add("LinearAlgebra")
    Pkg.precompile()
  ' "$FIX/julia/JnvKernelOnly"
  log "seeding the julia symbol store (one server run on cells_jl inside the kernel project)"
  run python3 -I "$HERE/probe_modes.py" --seed-julia "$DIR"
}

# ---- R ----------------------------------------------------------------------
prov_r() {
  log "r language server"
  mkdir -p "$DIR/r/lib" "$DIR/r/kernel-lib"
  local repo type
  if [ "$(uname -s)" = Darwin ]; then
    repo="https://packagemanager.posit.co/cran/$PPM_DATE"; type=binary
  else
    local codename
    codename=$(. /etc/os-release 2>/dev/null && echo "${VERSION_CODENAME:-jammy}")
    # R on Linux has no binary type (install.packages stops at once with it): the Posit
    # Package Manager answers a source request in R's own user agent with its build for
    # this release
    repo="https://packagemanager.posit.co/cran/__linux__/$codename/$PPM_DATE"; type=source
  fi
  # a rerun after a failed run keeps what is installed, when it is the pinned release
  if [ ! -d "$DIR/r/lib/languageserver" ] \
    || [ "$(grep '^Version:' "$DIR/r/lib/languageserver/DESCRIPTION" | cut -d' ' -f2)" != "$PIN_R_LS" ]; then
    run Rscript --no-save --no-restore -e '
      args <- commandArgs(TRUE)
      options(repos = c(CRAN = args[1]), pkgType = args[2], Ncpus = 2L)
      install.packages("languageserver", lib = args[3])
      stopifnot(requireNamespace("languageserver", lib.loc = args[3], quietly = TRUE),
                as.character(packageVersion("languageserver", lib.loc = args[3])) == args[4])
    ' "$repo" "$type" "$DIR/r/lib" "$PIN_R_LS"
  fi
  # styler, the R formatter of tests/spec/lsp/save_plugins_spec.lua's R case, from the same snapshot, into lib whatever R's
  # own library holds (install.packages leaves out of lib what R's own library has, languageserver's imports too)
  if [ ! -d "$DIR/r/lib/styler" ]; then
    run Rscript --no-save --no-restore -e '
      args <- commandArgs(TRUE)
      options(repos = c(CRAN = args[1]), pkgType = args[2], Ncpus = 2L)
      install.packages("styler", lib = args[3])
      stopifnot(requireNamespace("styler", lib.loc = args[3], quietly = TRUE))
    ' "$repo" "$type" "$DIR/r/lib"
  fi
  # the R the packages were built for: the R server and the R kernels of the tests run this one, whatever R a later PATH
  # puts first (a conda env's R cannot load them)
  command -v R > "$DIR/r/R"
  log "r kernel library (jnvkernelonly)"
  run R CMD INSTALL -l "$DIR/r/kernel-lib" "$FIX/r/jnvkernelonly"
  # languageserver 0.3.18 in a library of its own: a run of the older server puts this library
  # first. The tarball is fetched once into DIR/cache and checked; a rerun after a failed run
  # keeps what is installed.
  if [ ! -d "$DIR/r/lib-0.3.18/languageserver" ]; then
    log "r language server $PIN_R_LS_OLD (CRAN archive)"
    mkdir -p "$DIR/r/lib-0.3.18" "$DIR/cache/cran"
    local tarball="$DIR/cache/cran/languageserver_$PIN_R_LS_OLD.tar.gz" sum
    if [ ! -f "$tarball" ]; then
      run curl -fsSL -o "$tarball.part" "$PIN_R_LS_OLD_URL"
      mv "$tarball.part" "$tarball"
    fi
    sum=$(shasum -a 256 "$tarball" | cut -d' ' -f1)
    [ "$sum" = "$PIN_R_LS_OLD_SHA256" ] || {
      echo "provision: $tarball has sha256 $sum, wanted $PIN_R_LS_OLD_SHA256" >&2
      rm -f "$tarball"
      exit 1
    }
    # (its dependencies come from the libraries the 0.3.20 server uses: lib, then R's own)
    R_LIBS="$DIR/r/lib" run R CMD INSTALL --no-docs -l "$DIR/r/lib-0.3.18" "$tarball"
  fi
  [ "$(grep '^Version:' "$DIR/r/lib-0.3.18/languageserver/DESCRIPTION" | cut -d' ' -f2)" = "$PIN_R_LS_OLD" ] || {
    echo "provision: $DIR/r/lib-0.3.18 does not hold languageserver $PIN_R_LS_OLD" >&2
    exit 1
  }
}

# ---- editor plugins ----------------------------------------------------------
# Each plugin at its pinned commit: a shallow fetch of that commit alone, checked against the pin
# (a rerun after a failed run keeps the plugins that are in place). `ready` is written last.
prov_plugins() {
  log "editor plugins"
  mkdir -p "$DIR/plugins"
  export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1
  local name url sha d
  while read -r name url sha; do
    [ -n "$name" ] || continue
    d="$DIR/plugins/$name"
    if [ -d "$d/.git" ] && [ "$(git -C "$d" rev-parse HEAD 2>/dev/null || true)" = "$sha" ]; then continue; fi
    log "$name at $sha"
    mkdir -p "$d"
    run git -C "$d" init -q
    run git -C "$d" fetch -q --depth 1 "$url" "$sha"
    run git -C "$d" checkout -q FETCH_HEAD
    [ "$(git -C "$d" rev-parse HEAD)" = "$sha" ] || {
      echo "provision: $d is not at $sha" >&2
      exit 1
    }
  done <<< "$PLUGIN_PINS"
  echo "$PLUGIN_PINS" > "$DIR/plugins/ready"
}

want py && prov_py
want julia && prov_julia
want r && prov_r
want plugins && prov_plugins

# ---- versions ---------------------------------------------------------------
{
  echo "host $(uname -sm)"
  echo "uv $(uv --version | cut -d' ' -f2)"
  [ -x "$DIR/py/bin/python" ] && "$DIR/py/bin/python" -c 'import sys; print("python", sys.version.split()[0])'
  [ -x "$DIR/py/bin/python" ] && uv pip freeze --python "$DIR/py/bin/python" | sed 's/==/ /; s/^/py /'
  [ -x "$DIR/pykernel/bin/python" ] && uv pip freeze --python "$DIR/pykernel/bin/python" | grep -E '^(numpy|ipykernel)==' | sed 's/==/ /; s/^/pykernel /'
  [ -f "$DIR/logs/pyright-version.txt" ] && sed 's/^/pyright-cli /' "$DIR/logs/pyright-version.txt"
  command -v julia >/dev/null && echo "julia $(julia --version | cut -d' ' -f3)"
  if [ -f "$DIR/julia/ls/Manifest.toml" ]; then
    python3 -I -c '
import re, sys
t = open(sys.argv[1]).read()
for m in re.finditer(r"\[\[deps\.(\w+)\]\]\n(?:.*\n)*?version = \"([^\"]+)\"", t):
    if m.group(1) in ("LanguageServer", "JuliaWorkspaces", "Salsa", "CSTParser", "JuliaSyntax", "JSONRPC"):
        print("julia-pkg", m.group(1), m.group(2))
' "$DIR/julia/ls/Manifest.toml"
  fi
  command -v R >/dev/null && echo "R $(R --version | head -1 | cut -d' ' -f3)"
  [ -d "$DIR/r/lib/languageserver" ] && Rscript --no-save -e 'cat(sprintf("r-pkg languageserver %s\n", as.character(packageVersion("languageserver", lib.loc = commandArgs(TRUE)[1]))))' "$DIR/r/lib" 2>/dev/null || true
  [ -d "$DIR/r/lib-0.3.18/languageserver" ] && echo "r-pkg languageserver-0.3.18 $(grep '^Version:' "$DIR/r/lib-0.3.18/languageserver/DESCRIPTION" | cut -d' ' -f2)"
  [ -d "$DIR/r/lib/styler" ] && echo "r-pkg styler $(grep '^Version:' "$DIR/r/lib/styler/DESCRIPTION" | cut -d' ' -f2)"
  while read -r name url sha; do
    if [ -n "$name" ] && [ -d "$DIR/plugins/$name/.git" ]; then echo "plugin $name $(git -C "$DIR/plugins/$name" rev-parse HEAD)"; fi
  done <<< "$PLUGIN_PINS"
  [ -d "$DIR/r/kernel-lib/jnvkernelonly" ] && echo "r-pkg jnvkernelonly $(grep '^Version:' "$DIR/r/kernel-lib/jnvkernelonly/DESCRIPTION" | cut -d' ' -f2)"
  true
} > "$DIR/versions.txt.new"
mv "$DIR/versions.txt.new" "$DIR/versions.txt"

if [ -z "${JNV_PROV_ONLY:-}" ]; then
  echo "$WANT" > "$DIR/ready"
  log "ready (stamp $WANT)"
fi
