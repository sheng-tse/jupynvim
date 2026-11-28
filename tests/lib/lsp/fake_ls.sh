#!/usr/bin/env bash
# A language server stand-in that a spec runs under the name of the real one.
#
#   ln -s .../fake_ls.sh BIN/julia ; ln -s .../fake_ls.sh BIN/julia-lsp ; ln -s .../fake_ls.sh BIN/R
#
# The plugin starts a Julia or R language server by the command the user's
# config names (`julia --startup-file=no -e <script>`, `julia-lsp <env>`,
# `R --no-echo -e "languageserver::run()"`) and adds the kernel's environment
# to it: a project as the last argument, JULIA_LOAD_PATH or R_LIBS in the
# environment, workspace folders. This runs tests/lib/lsp/fake_server.py, the
# stdio server every LSP spec uses, as a process of its own, and gives it the
# command line it was started with after `--`, so the server's log (its first
# line) holds the argv and the environment a real server would have been given.
#
# The knobs come in the environment (a config's cmd_env):
#   JNV_FAKE_LOG   the server's log file (required)
#   JNV_FAKE_NAME  serverInfo.name, default "fake"
#   JNV_FAKE_CAPS  the capabilities JSON, default full text sync
#   JNV_FAKE_INIT_DELAY  milliseconds the server waits before it answers initialize
#
# The R of a server is also asked what the kernel's R is asked (lua/jupynvim/
# lsp/env.lua, EV.server_r runs `R --no-echo -e <script>` with the config's
# cmd_env in the server's root), and one binary does both in real life: a run
# whose script holds the probe's marker is answered by fake_r.sh (the library
# folders, home and version of FAKE_R_LIBRARY, FAKE_R_HOME and FAKE_R_VER in
# that environment), a run that holds none is the server.
#
# It is run through a symlink, so it finds fake_server.py beside its target.
set -u
self=$0
if [ -L "$self" ]; then
  target=$(readlink "$self")
  case $target in
    /*) self=$target ;;
    *) self=$(dirname "$self")/$target ;;
  esac
fi
here=$(cd "$(dirname "$self")" && pwd -P)
for a in "$@"; do
  case $a in
    *@@jnv-libpaths@@*) JNV_FAKE_R_BIN="$0" exec bash "$here/fake_r.sh" "$@" ;;
  esac
done
: "${JNV_FAKE_LOG:?JNV_FAKE_LOG names the server log}"
caps=${JNV_FAKE_CAPS:-}
if [ -z "$caps" ]; then
  caps='{"textDocumentSync":{"openClose":true,"change":1}}'
fi
delay=()
if [ -n "${JNV_FAKE_INIT_DELAY:-}" ]; then
  delay=(--init-delay "$JNV_FAKE_INIT_DELAY")
fi
exec python3 -I "$here/fake_server.py" --log "$JNV_FAKE_LOG" --name "${JNV_FAKE_NAME:-fake}" --caps "$caps" ${delay[@]+"${delay[@]}"} -- "$@"
