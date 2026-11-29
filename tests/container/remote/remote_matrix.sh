#!/usr/bin/env bash
# The remote matrix: the plugin on a real screen (the protocol recorder of tests/lib/vkitty between the editor and a
# terminal that answers as Ghostty does) in every way a user reaches a server, against a real sshd, real tmux and real
# mosh in a container, and against the hosts a user has (aws, psc).
#
#   bash tests/container/remote/remote_matrix.sh [case names...]     the whole matrix, or the named cases
#   bash tests/container/remote/remote_matrix.sh --list              the cases and the showcase rows each decides
#
# A release check, not a section of tests/run_all.sh (it needs a docker daemon, a Linux library and backend cross-built
# on this machine, and the network once for the image and the Neovim tarball): the suite keeps what needs no container
# true, the case list, the exit without docker and every check below (tests/spec/remote/remote_matrix_spec.py). Run it
# before a release and after a change to the image pipeline, the medium question, tmux handling or the remote backend.
#
# Cases, in the order they run (each prints one line `RM-xx ok|FAIL|SKIP reason` for every showcase row it decides):
#   screens      RM-01 RM-04 RM-06 RM-07 RM-08: the screens of the suite that need no container, each run as a script of
#                its own: tests/screen/remote/remote_matrix_screen.sh (local: RM-01, tmux and tmux_lag: RM-04, scroll_fold_split and
#                changed_block: RM-07), medium_screen.sh (order, file, direct, silence: RM-06) and reattach_screen.sh (a
#                new UI and a font size change: RM-08)
#   ssh_nvim     RM-03: the relay on this machine runs `ssh -tt` to Neovim in the container (key login, no tmux, no
#                shared memory and no file read by the terminal): the three questions s, t, d, the answers to s and t
#                errors, medium d, o=z payloads, one upload per id, the placeholders resolve, ten <C-e> send 0 image bytes
#   remote_mode  RM-02 and the remote part of LB-02: Neovim on this machine, its backend in the container through a
#                profile whose transport_cmd is tests/lib/remote/ssh_tee.py around ssh: medium s; the screen against the
#                same notebook's screen run locally (at the same path, with a kernel on both sides: structural
#                similarity at least 0.97 for the whole screen and 0.93 for each row of cells); the RPC both ways holds
#                no ESC _ G, no kitty_ call that writes, places or clears an image (the editor does tell the backend
#                `kitty_attach {remote = true}`, not to write to a terminal it cannot reach: that call carries no
#                image), no decoded pixels, and each picture's encoded bytes cross once
#   mosh         RM-05: real mosh in the container (mosh-server there, mosh-client in the same container, the relay on
#                this machine around `docker exec -it`): the editor decides graphics false within 1500 +- 300 ms of its
#                first question, the screen shows half blocks and no placeholder cell, no graphics escape comes through
#   hosts        RM-11: for each alias of JNV_RM_HOSTS (aws psc bridges2.psc.edu), only after `ssh -o BatchMode=yes
#                -o ConnectTimeout=10 <alias> true` succeeds: ssh_nvim against that host, with the editor, plugin,
#                library and backend for the host's `uname -m` sent by tar | ssh into a mktemp -d there, and that
#                directory removed at the end; nothing else on the host is touched, and no Slurm command is run. A host
#                that does not connect without a prompt prints `RM-11 SKIP <alias>: <the ssh line>`
#   rows         RM-12: the rows of the pictures' cells in capture-pane equal the rows the editor's lines give them: the
#                local and tmux cases of remote_matrix_screen.sh, and the container cases above (placeholder rows in
#                ssh_nvim and remote_mode, half-block rows under mosh)
#   and last     RM-13 ok, only when every line RM-01 to RM-12 is ok or a SKIP with its reason (RM-09 and RM-10 belong to
#                other parts of the plugin and print their SKIP); RM-13 FAIL otherwise; RM-13 SKIP for a run of some cases
#
# Exit 0 when no line is FAIL, 1 when one is, 2 when docker is not usable (one line, and nothing else runs). The image
# (tests/fixtures/remote_matrix/Dockerfile: Debian bookworm, sshd, tmux, mosh, python3 with a kernel, one key-only user) is built once and used
# again; the library, the backend and the working tree come from tests/container/remote/remote_lib.sh (rl_lib, rl_core,
# rl_tree, rl_image); Neovim for Linux is the release tests/ci/provision.sh pins (its URL and sha256), fetched once into
# ${JNV_RM_CACHE:-$JNV_RUN_ROOT/cache}. Every editor, on this machine and on a remote, has its HOME, XDG_CONFIG_HOME,
# XDG_DATA_HOME, XDG_STATE_HOME, XDG_CACHE_HOME and JUPYNVIM_LOG_DIR in a folder of the run (a temp dir), never the
# user's. Only the container this run starts is touched: named jnv-rm-<pid>, removed by that name when the script ends,
# and its sshd runs under a timeout.
#
# Knobs: JNV_RL_LIB and JNV_RL_CORE (a library and a backend that are built), JNV_RM_CACHE (where Neovim for Linux is
# kept), JNV_RM_HOSTS (the aliases the hosts case tries; `container` is this run's own container reached the way a host
# is, a check of the case itself), JNV_RM_LOGS=DIR (keeps the output of each screen script and the recordings of the
# cases there), JNV_RL_BUILD_LOG_DIR (the build logs), SCREEN_WAIT (seconds a wait for the screen lasts, 90).
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$ROOT" || exit 2

# name|rows|what
RM_CASES=(
  "screens|RM-01 RM-04 RM-06 RM-07 RM-08|the screens that need no container: local, tmux, scroll and fold and split, a changed block, the questions, reattach"
  "ssh_nvim|RM-03|Neovim in the container over ssh -tt: s and t refused, medium d, o=z, one upload per id, ten C-e send 0 image bytes"
  "remote_mode|RM-02 LB-02|Neovim here, backend in the container over ssh: medium s, the screen as local, no image bytes or graphics escape in the RPC"
  "mosh|RM-05|real mosh: graphics false within 1500 ms, half blocks, no placeholder cell, no graphics escape"
  "hosts|RM-11|ssh_nvim against aws, psc and bridges2.psc.edu when each connects without a prompt, else a recorded skip"
  "rows|RM-12|the rows of the pictures in capture-pane against the rows the editor's lines give them, in every setup"
)
if [ "${1:-}" = "--list" ]; then
  for c in ${RM_CASES[@]+"${RM_CASES[@]}"}; do
    IFS='|' read -r n r w <<< "$c"
    printf '%s\t%s\t%s\n' "$n" "$r" "$w"
  done
  exit 0
fi

if ! command -v docker > /dev/null 2>&1 || ! docker info > /dev/null 2>&1; then
  echo "remote-matrix: SKIPPED, docker is not running (it needs a docker daemon)"
  exit 2
fi

# shellcheck source=../../lib/suite/test_env.sh
source "$ROOT/tests/lib/suite/test_env.sh" || exit 2
# shellcheck source=remote_lib.sh
source "$ROOT/tests/container/remote/remote_lib.sh" || exit 2
# shellcheck source=../../lib/screen/screen_lib.sh
source "$ROOT/tests/lib/screen/screen_lib.sh"
# shellcheck source=../../lib/screen/vk_screen.sh
source "$ROOT/tests/lib/screen/vk_screen.sh"

IMG="$ROOT/tests/fixtures/images"
RM_PICS="plot.png wide.png anim_frame1.png alpha.png"
RM_N=4
CHECK="$ROOT/tests/lib/remote/matrix_check.py"
RM_PUT="$WORK/verdicts"
: > "$RM_PUT"
RM_LOGS="${JNV_RM_LOGS:-}"
[ -z "$RM_LOGS" ] || mkdir -p "$RM_LOGS"

# ---------------------------------------------------------------- verdicts ---

# rm_say ID STATUS TEXT: one verdict line, kept for RM-13
rm_say() {
  printf '%s %s %s\n' "$1" "$2" "$3"
  printf '%s %s\n' "$1" "$2" >> "$RM_PUT"
}

# rm_begin / rm_end ID TEXT [PREFIX]: the case's own checks report through fail_later (a FAIL line on stderr and one in
# $WORK/fails); the verdict is FAIL with the first failure since rm_begin, else ok with TEXT; PREFIX ("aws: ") goes in front
rm_begin() {
  RM_FAILS0="$(grep -c '' "$WORK/fails" 2> /dev/null || true)"
  RM_FAILS0="${RM_FAILS0:-0}"
}
rm_end() {
  local id="$1" now first
  now="$(grep -c '' "$WORK/fails" 2> /dev/null || true)"
  now="${now:-0}"
  if [ "$now" -gt "$RM_FAILS0" ]; then
    first="$(sed -n "$((RM_FAILS0 + 1))p" "$WORK/fails")"
    rm_say "$id" FAIL "${3:-}$first"
    return 1
  fi
  rm_say "$id" ok "${3:-}$2"
}

# rm_log NAME FILE: keeps a log of the case when JNV_RM_LOGS says where
rm_log() { [ -z "$RM_LOGS" ] || cp "$2" "$RM_LOGS/$1" 2> /dev/null || true; }
rm_keep_rec() { [ -z "$RM_LOGS" ] || cp -R "$WORK/rec_$1" "$RM_LOGS/" 2> /dev/null || true; }

# the harness python's checks
rm_cc() { "$VKPY" -I -B "$CHECK" "$@"; }
# rm_remote NAME ARGS...: checks.py remote on the recording of NAME
rm_remote() {
  local name="$1"
  shift
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" "$@" > "$WORK/remote_$name.out" 2>&1 \
    || { cat "$WORK/remote_$name.out" >&2; return 1; }
}
# rm_uploads NAME MARK ARGS...: checks.py uploads
rm_uploads() {
  local name="$1" mark="$2"
  shift 2
  "$VKPY" -I -B "$VK/checks.py" uploads "$WORK/rec_$name" "$mark" "$@" > "$WORK/uploads_$name.out" 2>&1 \
    || { cat "$WORK/uploads_$name.out" >&2; return 1; }
}
# rm_txids NAME: the image ids transmitted in the recording of NAME, in order of their first transmission, then the number of
# transmissions (`4,5,6,7 4`)
rm_txids() {
  "$VKPY" -I -B - "$ROOT" "$WORK/rec_$1" <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/tests/lib")
from vkitty import checks
from vkitty.recording import Recording
rec = Recording.load(sys.argv[2])
raw = rec._data.get("tui", b"")
ids, n = [], 0
for i in checks._scan(raw):
    if i.kind == "gfx" and i.role == "tx" and i.action in ("t", "T") and i.image is not None:
        n += 1
        if i.image not in ids:
            ids.append(i.image)
print(",".join(str(i) for i in ids), n)
PY
}
_rm_uploaded() {
  local got
  got="$(rm_txids "$1" 2> /dev/null)" || return 1
  [ "${got##* }" -ge "$2" ] 2> /dev/null
}
rm_wait_uploaded() { _jnv_poll "$3" _rm_uploaded "$1" "$2"; }
rm_sorted() { printf '%s' "$1" | tr ',' '\n' | sort -n | paste -sd, -; }

# ---------------------------------------------------------------- notebook ---

# rm_nb: the notebook of every case, $WORK/nb_matrix.ipynb (the one tests/screen/remote/remote_matrix_screen.sh uses: six
# cells, four pictures of tests/fixtures/images, each picture stored in its cell's output)
rm_nb() {
  "$VKPY" -I -B - "$WORK/nb_matrix.ipynb" "$IMG" $RM_PICS <<'PYNB' || { fail_later "matrix: cannot write the notebook"; return 1; }
import base64
import json
import sys

path, img, pics = sys.argv[1], sys.argv[2], sys.argv[3:]


def code(i, src, outputs, count):
    return {"cell_type": "code", "id": "c%d" % i, "metadata": {}, "source": src, "execution_count": count,
            "outputs": outputs}


def show(name):
    with open("%s/%s" % (img, name), "rb") as fh:
        b64 = base64.b64encode(fh.read()).decode("ascii")
    return [{"output_type": "display_data", "metadata": {},
             "data": {"image/png": b64, "text/plain": "<IPython.core.display.Image object>"}}]


def source(name):
    return 'from IPython.display import Image, display; display(Image(filename="img/%s"))' % name


cells = [{"cell_type": "markdown", "id": "m0", "metadata": {}, "source": "# remote matrix"},
         code(1, source(pics[0]), show(pics[0]), 11),
         code(2, source(pics[1]), show(pics[1]), 12),
         code(3, 'print("between")', [{"output_type": "stream", "name": "stdout", "text": "between\n"}], 13),
         code(4, source(pics[2]), show(pics[2]), 14),
         code(5, source(pics[3]), show(pics[3]), 15)]
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PYNB
}

# ------------------------------------------------------------------ remote ---
# A remote is a host reached by ssh: the container of this run, or a host of the user. The same functions serve both:
#   RM_SSH       the ssh command with its options and the host (an array); the key and the known-hosts file of the
#                container are the run's own, a host of the user is reached with BatchMode and no control socket
#   RM_RD        the folder on the remote that holds everything (nvim/, tree/, nb_matrix.ipynb, home/, xdg/, out/)
#   RM_ED_WHERE  remote | local: where the editor under test writes its files (JNV_RM_OUT of matrix_init.lua)
#   RM_ED_OUT    that folder

# rx COMMAND: a command line run on the remote (stdin passes through)
rx() { ${RM_SSH[@]+"${RM_SSH[@]}"} "$1"; }

# rm_nvim_pin ARCH: `<url> <sha256>` of Neovim for Linux, the release tests/ci/provision.sh pins
rm_nvim_pin() {
  local arch="$1" key v nv sha p="$ROOT/tests/ci/provision.sh"
  case "$arch" in
    aarch64) key="Linux-aarch64" ;;
    x86_64) key="Linux-x86_64" ;;
    *) return 1 ;;
  esac
  v="$(sed -n 's/^NVIM_VERSION=//p' "$p" | head -n 1)"
  nv="$(sed -n "/^  $key)/,/;;/p" "$p" | sed -n 's/^ *NV=//p' | head -n 1)"
  sha="$(sed -n "/^  $key)/,/;;/p" "$p" | sed -n 's/^ *NV_SHA=\([0-9a-f]*\).*/\1/p' | head -n 1)"
  [ -n "$v" ] && [ -n "$nv" ] && [ -n "$sha" ] || return 1
  printf 'https://github.com/neovim/neovim/releases/download/%s/%s.tar.gz %s %s\n' "$v" "$nv" "$sha" "$v"
}

# rm_nvim ARCH: the folder that holds Neovim for Linux of that architecture (bin/nvim, share/, lib/), fetched once
rm_nvim() {
  local arch="$1" pin url sha v cache dir tgz
  pin="$(rm_nvim_pin "$arch")" || { echo "remote_matrix: no pinned Neovim for $arch in tests/ci/provision.sh" >&2; return 1; }
  read -r url sha v <<< "$pin"
  cache="${JNV_RM_CACHE:-$JNV_RUN_ROOT/cache}"
  dir="$cache/nvim-$v-$arch-$sha"
  if [ -x "$dir/bin/nvim" ]; then printf '%s\n' "$dir"; return 0; fi
  mkdir -p "$cache" || return 1
  tgz="$cache/nvim-$v-$arch.tar.gz.part"
  echo "remote_matrix: fetching Neovim $v for $arch ($url)" >&2
  curl -fsSL --retry 5 --retry-all-errors --max-time 600 -o "$tgz" "$url" || { echo "remote_matrix: the download failed" >&2; return 1; }
  [ "$(_rl_sha256 < "$tgz")" = "$sha" ] || { echo "remote_matrix: $url is not the pinned file" >&2; return 1; }
  mkdir -p "$dir.part" && tar -xzf "$tgz" --strip-components=1 -C "$dir.part" || return 1
  mv "$dir.part" "$dir" || return 1
  printf '%s\n' "$dir"
}

# rm_push SRC_DIR DEST_DIR [ENTRY...]: SRC_DIR's entries (all of it by default) into DEST_DIR on the remote, by tar over ssh
rm_push() {
  local src="$1" dest="$2"
  shift 2
  [ "$#" -gt 0 ] || set -- .
  (cd "$src" && COPYFILE_DISABLE=1 tar --no-xattrs -cf - "$@") | rx "mkdir -p '$dest' && tar -xf - -C '$dest'"
}

# rm_ed_cmd: the command line (for the remote's sh) that starts Neovim in the remote's folder: its own HOME, XDG dirs and log
# folder, a 24-bit terminal and no terminal identity but what Neovim finds out by asking
rm_ed_cmd() {
  local d="$RM_RD"
  printf '%s' "cd $d && exec env TERM=xterm-256color COLORTERM=truecolor LANG=C.UTF-8 LC_ALL=C.UTF-8 HOME=$d/home XDG_CONFIG_HOME=$d/xdg/config XDG_DATA_HOME=$d/xdg/data XDG_STATE_HOME=$d/xdg/state XDG_CACHE_HOME=$d/xdg/cache JUPYNVIM_LOG_DIR=$d/log JNV_RM_TREE=$d/tree JNV_RM_OUT=$d/out $d/nvim/bin/nvim -u $d/tree/tests/lib/remote/matrix_init.lua $d/nb_matrix.ipynb"
}

# ---------------------------------------------------- the editor's own files ---

# rm_ed_get FILE: the editor's file (in its JNV_RM_OUT) copied to $WORK/ed_FILE; fails when it is not there or empty
rm_ed_get() {
  rm -f "$WORK/ed_$1"
  if [ "$RM_ED_WHERE" = remote ]; then
    rx "cat '$RM_ED_OUT/$1'" > "$WORK/ed_$1" 2> /dev/null || return 1
  else
    cp "$RM_ED_OUT/$1" "$WORK/ed_$1" 2> /dev/null || return 1
  fi
  [ -s "$WORK/ed_$1" ]
}
rm_ed_rm() {
  if [ "$RM_ED_WHERE" = remote ]; then rx "rm -f '$RM_ED_OUT/$1'" > /dev/null 2>&1; else rm -f "$RM_ED_OUT/$1"; fi
}
_rm_ed_has() { rm_ed_get "$1" 2> /dev/null; }
# rm_ed_lua EXPR: a Lua line typed into the editor
rm_ed_lua() { tmux send-keys -t "$S" ":lua $1" Enter; }
# rm_sync: the editor took a command (the barrier nv_sync is for an editor on this machine)
RM_SYNC_N=0
rm_sync() {
  RM_SYNC_N=$((RM_SYNC_N + 1))
  rm_ed_rm sync
  rm_ed_lua "__sync($RM_SYNC_N)"
  local end=$((SECONDS + 30))
  while [ "$SECONDS" -lt "$end" ]; do
    if rm_ed_get sync 2> /dev/null && [ "$(cat "$WORK/ed_sync")" = "$RM_SYNC_N" ]; then return 0; fi
    sleep 0.2
  done
  fail_later "matrix: the editor did not take a command within 30 s"
  return 1
}
# rm_state NAME: the editor's decision and its pictures, in $WORK/ed_state_NAME.json
rm_state() {
  rm_ed_rm "state_$1.json"
  rm_ed_lua "__state('$1')"
  _jnv_poll "$SCREEN_WAIT" _rm_ed_has "state_$1.json" || { fail_later "matrix $1: the state of the editor was not written"; return 1; }
}
rm_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/ed_state_$1.json" "$2" 2> /dev/null
}
rm_ids() { rm_get "$1" '",".join(str(i) for i in d["ids"])'; }
# rm_why NAME: what the editor decided and why, one line on stderr (for a failure)
rm_why() {
  rm_state "$1_why" > /dev/null 2>&1 \
    && echo "editor: graphics $(rm_get "$1_why" 'd.get("graphics")'), medium $(rm_get "$1_why" 'd.get("medium")'), identity $(rm_get "$1_why" 'd.get("identity")') ($(rm_get "$1_why" 'd.get("identity_why")')), why: $(rm_get "$1_why" 'd.get("why")'), term $(rm_get "$1_why" 'd.get("term")')" >&2
}

# rm_rows LABEL NAME TARGET [text]: the editor's account of the rows its lines give its pictures against capture-pane of
# the pane TARGET; the result is kept in $WORK/rowres_LABEL for the rows case
rm_rows() {
  local label="$1" name="$2" target="$3" kind="${4:-}" what="placeholders"
  [ "$kind" = text ] && what="half blocks"
  rm_ed_rm "rows_$name.json"
  rm_ed_lua "__rows('$name', '${kind:-ph}')"
  if ! _jnv_poll "$SCREEN_WAIT" _rm_ed_has "rows_$name.json"; then
    fail_later "matrix rows $label: the editor did not write its rows"
    echo "FAIL $label $name" >> "$WORK/rowres_$label"
    return 1
  fi
  tmux capture-pane -t "$target" -p > "$WORK/rows_cap_$name.txt"
  if rm_cc rows "$WORK/rows_cap_$name.txt" "$WORK/ed_rows_$name.json" $kind > "$WORK/rows_$name.out" 2>&1; then
    echo "ok rows $label $name: $(head -n 1 "$WORK/rows_$name.out")"
    echo "ok $label $name" >> "$WORK/rowres_$label"
  else
    cat "$WORK/rows_$name.out" >&2
    tmux capture-pane -t "$target" -p >&2
    fail_later "matrix rows $label $name: the rows of the $what on the screen are not the rows the lines of the cells give"
    echo "FAIL $label $name" >> "$WORK/rowres_$label"
    return 1
  fi
}

# ------------------------------------------------------------ the artifacts ---

# rm_art ARCH: the plugin's runtime for Linux of that architecture: a tree with the library and the backend built for it,
# and Neovim for Linux (RM_ART_TREE, RM_ART_NVIM); built once a run
rm_art() {
  local arch="$1" lib core nvim tree
  RM_ART_TREE="$WORK/art_$arch/tree"
  if [ -f "$WORK/art_$arch/ready" ]; then RM_ART_NVIM="$(cat "$WORK/art_$arch/ready")"; return 0; fi
  export JNV_RL_BUILD_LOG_DIR="${JNV_RL_BUILD_LOG_DIR:-$WORK}"
  lib="$(rl_lib "$arch")" || { fail_later "matrix: no library for $arch"; return 1; }
  core="$(rl_core "$arch")" || { fail_later "matrix: no backend for $arch"; return 1; }
  nvim="$(rm_nvim "$arch")" || { fail_later "matrix: no Neovim for $arch"; return 1; }
  tree="$RM_ART_TREE"
  rl_tree "$tree" || { fail_later "matrix: the tree was not copied"; return 1; }
  mkdir -p "$tree/core/target/release"
  cp "$lib" "$tree/core/target/release/libjupynvim.so" && cp "$core" "$tree/core/target/release/jupynvim-core" \
    && chmod 755 "$tree/core/target/release/jupynvim-core" || { fail_later "matrix: no library or backend in the tree"; return 1; }
  RM_ART_NVIM="$nvim"
  printf '%s\n' "$nvim" > "$WORK/art_$arch/ready"
}

# rm_stage DIR: Neovim, the plugin's runtime, library and backend, the helper init and the notebook into DIR on the remote
rm_stage() {
  local d="$1"
  rx "mkdir -p '$d/home' '$d/xdg/config' '$d/xdg/data' '$d/xdg/state' '$d/xdg/cache' '$d/log' '$d/out'" \
    || { fail_later "matrix: the folders on the remote were not made"; return 1; }
  rm_push "$RM_ART_NVIM" "$d/nvim" || { fail_later "matrix: Neovim was not sent"; return 1; }
  rm_push "$RM_ART_TREE" "$d/tree" lua keys core/Cargo.toml core/target/release/libjupynvim.so core/target/release/jupynvim-core \
    tests/lib/remote/matrix_init.lua || { fail_later "matrix: the plugin was not sent"; return 1; }
  rm_push "$WORK" "$d" nb_matrix.ipynb || { fail_later "matrix: the notebook was not sent"; return 1; }
}

# rm_nvim_runs DIR: the Neovim sent to DIR runs on the remote; its first line, or nothing
rm_nvim_runs() { rx "'$1/nvim/bin/nvim' --version 2>&1 | head -n 1"; }

# ------------------------------------------------------------ the container ---

RM_UP=0
RM_SSH=()
RM_RD=""
RM_ED_WHERE=remote
RM_ED_OUT=""
RM_CONTAINER_SSH=()

# rm_up: the container of this run, up, with Neovim, the plugin's runtime, library and backend and the notebook on it
rm_up() {
  [ "$RM_UP" = 1 ] && return 0
  [ "$RM_UP" = failed ] && return 1
  RM_UP=failed
  local image arch name port i up=0
  export JNV_RL_BUILD_LOG_DIR="${JNV_RL_BUILD_LOG_DIR:-$WORK}"
  image="$(rl_image rm "$ROOT/tests/fixtures/remote_matrix")" || { fail_later "matrix: the image did not build"; return 1; }
  arch="$(rl_arch "$image")" || { fail_later "matrix: no architecture for $image"; return 1; }
  RM_ARCH="$arch"
  rm_art "$arch" || return 1
  rm_nb || return 1
  ssh-keygen -q -t ed25519 -N '' -f "$WORK/rm_key" || { fail_later "matrix: ssh-keygen"; return 1; }
  name="jnv-rm-$$"
  RM_CONTAINER="$name"
  jnv_on_exit "docker rm -f $name > /dev/null 2>&1 || true"
  docker run -d --rm --name "$name" -p 127.0.0.1::22 "$image" > /dev/null || { fail_later "matrix: the container did not start"; return 1; }
  port="$(docker port "$name" 22/tcp | sed -n '1s/.*://p')"
  [ -n "$port" ] || { fail_later "matrix: the container has no port"; return 1; }
  docker cp "$WORK/rm_key.pub" "$name:/home/jnv/.ssh/authorized_keys" > /dev/null \
    && docker exec -u root "$name" sh -c 'chown jnv:jnv /home/jnv/.ssh/authorized_keys && chmod 600 /home/jnv/.ssh/authorized_keys' \
    || { fail_later "matrix: the key was not put in the container"; return 1; }
  RM_CONTAINER_SSH=(ssh -F /dev/null -p "$port" -i "$WORK/rm_key" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR
    -o "UserKnownHostsFile=$WORK/rm_known" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10
    -o ServerAliveInterval=5 -o ServerAliveCountMax=3 jnv@127.0.0.1)
  RM_SSH=(${RM_CONTAINER_SSH[@]+"${RM_CONTAINER_SSH[@]}"})
  for i in $(seq 1 60); do
    if ${RM_SSH[@]+"${RM_SSH[@]}"} true > /dev/null 2>&1; then up=1; break; fi
    sleep 0.5
  done
  [ "$up" = 1 ] || { fail_later "matrix: sshd did not answer within 30 s"; return 1; }
  # the config the host alias `container` of the hosts case uses (that case run against this container: a check of itself)
  cat > "$WORK/rm_ssh_config" <<CFG
Host container
  HostName 127.0.0.1
  Port $port
  User jnv
  IdentityFile $WORK/rm_key
  IdentitiesOnly yes
  UserKnownHostsFile $WORK/rm_known
  StrictHostKeyChecking accept-new
CFG
  RM_RD="/home/jnv/rm"
  rm_stage "$RM_RD" || return 1
  RM_UP=1
}

# ------------------------------------------------- Neovim on the remote: ssh ---

# rm_ssh_open NAME: the relay runs ssh -tt to Neovim on the remote (the ssh command in RM_SSH, the remote's folder in RM_RD);
# the notebook is up on the terminal when this returns
rm_ssh_open() {
  local name="$1" script="$WORK/launch_$1.sh" ssh_words
  ssh_words="$(printf '%q ' "${RM_SSH[0]}" -tt "${RM_SSH[@]:1}")"
  printf '%s\n' "cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --hop none --no-shm --no-file -- $ssh_words '$(rm_ed_cmd)'" > "$script"
  rm_ed_rm events.log
  rm -f "$WORK/ctl_$name" "$WORK/ctl_$name.ack"
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "sh $script" Enter
  rm_wait_open "$name"
}

# rm_wait_open NAME: the notebook shows, its placeholders are up and all the pictures are uploaded to the terminal
rm_wait_open() {
  local name="$1"
  vk_wait_text "remote matrix" "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix $name: the notebook did not show within ${SCREEN_WAIT} s"
    return 1
  }
  vk_wait_placeholders "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    rm_why "$name"
    fail_later "matrix $name: no placeholder appeared within ${SCREEN_WAIT} s"
    return 1
  }
  rm_sync || return 1
  rm_wait_uploaded "$name" "$RM_N" "$SCREEN_WAIT" || {
    rm_why "$name"
    fail_later "matrix $name: fewer than $RM_N pictures were uploaded within ${SCREEN_WAIT} s ($(rm_txids "$name" 2>&1 | tail -n 1))"
    return 1
  }
  if [ "${2:-}" = kernel ]; then rm_wait_kernel "$name" || return 1; fi
}

# rm_wait_kernel NAME: wait for the notebook's kernel before the screen is taken (rm_wait_open NAME kernel: the two screens that
# are compared hold the same row for it, a notice of the kernel's start that comes at its own time is no part of what is
# compared)
_rm_kernel_up() { rm_state "$1_k" > /dev/null 2>&1 && [ "$(rm_get "$1_k" 'd["kernel"]')" = "True" ]; }
rm_wait_kernel() {
  _jnv_poll "$SCREEN_WAIT" _rm_kernel_up "$1" || { fail_later "matrix $1: the notebook's kernel did not start within ${SCREEN_WAIT} s"; return 1; }
  rm_sync
}

# rm_quit NAME: the editor ends (its ssh or mosh client with it) and the recording is done
rm_quit() {
  local name="$1"
  k Escape
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 || fail_later "matrix $name: the recording did not finish within 30 s of :qa!"
  stop_session
}

# rm_ssh_nvim LABEL ID [PREFIX]: the ssh_nvim case against the remote RM_SSH / RM_RD (the container, or a host); the verdict
# line is for the showcase row ID
rm_ssh_nvim() {
  local label="$1" id="$2" prefix="${3:-}" name ids tx i
  name="ssh_$label"
  rm_begin
  RM_ED_WHERE=remote
  RM_ED_OUT="$RM_RD/out"
  rm_ssh_open "$name" || { rm_quit "$name"; rm_end "$id" "" "$prefix"; return 1; }
  vk_snap "$name" open > /dev/null || { rm_quit "$name"; rm_end "$id" "" "$prefix"; return 1; }
  rm_state "$name" || { rm_quit "$name"; rm_end "$id" "" "$prefix"; return 1; }
  if [ "$(rm_get "$name" 'd["graphics"]')" = "True" ] && [ "$(rm_get "$name" 'd["medium"]')" = "direct" ]; then
    echo "ok $label: the editor decided graphics, medium direct ($(rm_get "$name" 'd["version"]'), identity $(rm_get "$name" 'd["identity"]'))"
  else
    fail_later "matrix $label: the editor decided graphics $(rm_get "$name" 'd["graphics"]'), medium $(rm_get "$name" 'd["medium"]') (graphics True, medium direct expected; why: $(rm_get "$name" 'd["why"]'))"
  fi
  ids="$(rm_ids "$name")"
  tx="$(rm_txids "$name")"
  if [ "$(rm_sorted "${tx% *}")" = "$ids" ] && [ "${tx##* }" = "$RM_N" ]; then
    echo "ok $label: $RM_N transmissions, one for each picture the editor holds (ids $ids)"
  else
    fail_later "matrix $label: ${tx##* } transmissions of ids '${tx% *}'; the editor holds '$ids' ($RM_N pictures, once each, expected)"
  fi
  # (the questions are one write of the editor, but ssh cuts the stream where it likes: they are asked for in order, not in one read)
  rm_cc queries "$WORK/rec_$name" s,t,d > "$WORK/queries_$name.out" 2>&1 \
    && echo "ok $label: $(grep -m1 '^queries:' "$WORK/queries_$name.out" | sed 's/^queries: //')" \
    || { cat "$WORK/queries_$name.out" >&2; fail_later "matrix $label: the first graphics commands are not the questions s, t, d in that order"; }
  rm_remote "$name" --medium d --resolve open --uploaded-ids "${tx% *}" --no-gfx-between-chunks \
    && echo "ok $label: medium d, one upload per id, the placeholders resolve ($(grep -m1 '^remote: resolve' "$WORK/remote_$name.out"))" \
    || fail_later "matrix $label: the medium, the uploads or the placeholders are not as expected (checks.py remote --medium d --resolve open --uploaded-ids ${tx% *})"
  rm_cc answers "$WORK/rec_$name" > "$WORK/answers_$name.out" 2>&1 \
    && echo "ok $label: $(grep '^answers:' "$WORK/answers_$name.out" | sed 's/^answers: //' | paste -sd';' -)" \
    || { cat "$WORK/answers_$name.out" >&2; fail_later "matrix $label: the answers to the questions are not an error for s, an error for t and OK for d"; }
  rm_uploads "$name" open --medium d --key-present o --once --count "$RM_N" \
    && echo "ok $label: every upload is direct and zlib compressed (o=z), once per image ($(grep -m1 '^uploads:' "$WORK/uploads_$name.out"))" \
    || fail_later "matrix $label: the uploads are not direct, compressed, once per image (checks.py uploads open --medium d --key-present o --once --count $RM_N)"
  # a control: the checker tells direct from shared memory
  rm_uploads "$name" open --medium s > /dev/null 2>&1 \
    && fail_later "matrix $label: --medium s passed direct uploads (the check cannot tell)" \
    || echo "ok negative control $label: --medium s fails on direct uploads"
  rm_rows "$label" "${name}_a" "=$S:"
  # ten C-e: the screen moves and no image byte is written
  for i in 1 2 3 4 5 6 7 8 9 10; do k C-e; done
  rm_sync || { rm_quit "$name"; rm_end "$id" "" "$prefix"; return 1; }
  vk_snap "$name" scrolled > /dev/null || { rm_quit "$name"; rm_end "$id" "" "$prefix"; return 1; }
  cmp -s "$WORK/cap_${name}_open.ansi" "$WORK/cap_${name}_scrolled.ansi" \
    && fail_later "matrix $label: the screen is the same after ten C-e (nothing scrolled)"
  rm_remote "$name" --since open --until scrolled --image-bytes-max 0 --resolve scrolled \
    && echo "ok $label: ten C-e sent no image byte ($(grep -m1 '^remote: image bytes' "$WORK/remote_$name.out")) and the placeholders resolve" \
    || fail_later "matrix $label: image bytes were sent over ten C-e, or the placeholders do not resolve (checks.py remote --since open --until scrolled --image-bytes-max 0 --resolve scrolled)"
  rm_rows "$label" "${name}_b" "=$S:"
  rm_quit "$name"
  rm_keep_rec "$name"
  rm_end "$id" "over ssh -tt: three questions, s and t refused, medium d, o=z, one upload per id, ten C-e sent 0 image bytes" "$prefix"
}

case_ssh_nvim() {
  rm_up || { rm_say RM-03 FAIL "the container is not up"; return; }
  RM_SSH=(${RM_CONTAINER_SSH[@]+"${RM_CONTAINER_SSH[@]}"})
  RM_RD="/home/jnv/rm"
  rm_ssh_nvim container RM-03
}

# ------------------------------------------------------------ remote_mode ---

# rm_editor_here NAME NB ENV: Neovim on this machine under the relay (the terminal answers as Ghostty does, no tmux, no hop),
# with the init of matrix_init.lua and ENV in its environment
rm_editor_here() {
  local name="$1" nb="$2" envs="$3"
  VK_INIT="$ROOT/tests/lib/remote/matrix_init.lua"
  VK_ENV="JNV_RM_TREE=$ROOT $envs"
  VK_ENV_OPTS="-u TMUX -u TMUX_PANE"
  VK_RELAY_ARGS="--hop none"
  vk_launch "$name" "$nb" 0
  VK_INIT=""; VK_ENV=""; VK_ENV_OPTS=""; VK_RELAY_ARGS=""
}

case_remote_mode() {
  rm_up || { rm_say RM-02 FAIL "the container is not up"; rm_say LB-02 FAIL "the container is not up"; return; }
  local ref=rmref name=rmmode ids tx png pngs=""
  RM_ED_WHERE=local
  RM_SYNC_N=0
  rm_begin
  # the reference: the same notebook, run with the local backend, the same terminal
  RM_ED_OUT="$WORK/out_$ref"
  mkdir -p "$RM_ED_OUT"
  rm_editor_here "$ref" "$WORK/nb_matrix.ipynb" "JNV_RM_OUT=$RM_ED_OUT JNV_RM_CORE=$BIN"
  if rm_wait_open "$ref" kernel; then
    vk_snap "$ref" open > /dev/null
    rm_state "$ref" > /dev/null
    [ "$(rm_get "$ref" 'd["medium"]')" = "shm" ] || fail_later "matrix remote_mode: the local reference did not choose shared memory ($(rm_get "$ref" 'd["medium"]'))"
    rm_quit "$ref"
    rm_keep_rec "$ref"
  else
    rm_quit "$ref"
    rm_end RM-02 ""
    rm_say LB-02 SKIP "the remote run did not start (the local reference failed)"
    return
  fi
  RM_SYNC_N=0
  # the remote mode: the editor here, its backend in the container, ssh_tee.py around ssh as the transport. The notebook is
  # at the same path in the container as here, so that the status line of the two screens says the same
  docker exec -u root "$RM_CONTAINER" sh -c "mkdir -p '$WORK' && chown jnv:jnv '$WORK'" \
    && rm_push "$WORK" "$WORK" nb_matrix.ipynb || { fail_later "matrix remote_mode: the notebook was not put at $WORK in the container"; rm_end RM-02 ""; rm_say LB-02 SKIP "no notebook on the remote"; return; }
  RM_ED_OUT="$WORK/out_$name"
  mkdir -p "$RM_ED_OUT"
  rm -f "$WORK/rpc_in" "$WORK/rpc_out" "$WORK/rpc_status"
  "$VKPY" -I -B - "$WORK/profile.json" "$ROOT/tests/lib/remote/ssh_tee.py" "$WORK/rpc_in" "$WORK/rpc_out" "$WORK/rpc_status" "$RM_RD" ${RM_CONTAINER_SSH[@]+"${RM_CONTAINER_SSH[@]}"} <<'PY'
import json
import sys

path, tee, tin, tout, status, rd = sys.argv[1:7]
ssh = sys.argv[7:]
# the backend on the remote, with its own HOME, XDG dirs and log folder as the editors there have
backend = ["env", "HOME=%s/home" % rd, "XDG_CONFIG_HOME=%s/xdg/config" % rd, "XDG_DATA_HOME=%s/xdg/data" % rd,
           "XDG_STATE_HOME=%s/xdg/state" % rd, "XDG_CACHE_HOME=%s/xdg/cache" % rd, "JUPYNVIM_LOG_DIR=%s/log" % rd,
           "%s/tree/core/target/release/jupynvim-core" % rd]
# -T: no terminal (the RPC is msgpack on the pipes); the host is the last word of the ssh command
cmd = ["python3", "-I", tee, "--in", tin, "--out", tout, "--status", status, "--"] + ssh[:-1] + ["-T", ssh[-1]] + backend
with open(path, "w") as fh:
    json.dump({"host": ssh[-1], "transport_cmd": cmd}, fh)
PY
  rm_editor_here "$name" "jupynvim://rm$WORK/nb_matrix.ipynb" "JNV_RM_OUT=$RM_ED_OUT JNV_RM_PROFILE=$WORK/profile.json"
  if ! rm_wait_open "$name" kernel; then
    rm_why "$name"
    rm_quit "$name"
    rm_end RM-02 ""
    rm_say LB-02 SKIP "the remote run did not start"
    return
  fi
  vk_snap "$name" open > /dev/null
  rm_state "$name" > /dev/null
  if [ "$(rm_get "$name" 'd["graphics"]')" = "True" ] && [ "$(rm_get "$name" 'd["medium"]')" = "shm" ]; then
    echo "ok remote_mode: the editor decided graphics, medium shared memory (backend over ssh_tee.py)"
  else
    fail_later "matrix remote_mode: the editor decided graphics $(rm_get "$name" 'd["graphics"]'), medium $(rm_get "$name" 'd["medium"]') (graphics True, medium shm expected)"
  fi
  tx="$(rm_txids "$name")"
  ids="$(rm_ids "$name")"
  if [ "$(rm_sorted "${tx% *}")" = "$ids" ] && [ "${tx##* }" = "$RM_N" ]; then
    echo "ok remote_mode: $RM_N transmissions, one for each picture the editor holds (ids $ids)"
  else
    fail_later "matrix remote_mode: ${tx##* } transmissions of ids '${tx% *}'; the editor holds '$ids' ($RM_N pictures, once each, expected)"
  fi
  rm_remote "$name" --queries s,t,d --medium s --resolve open --uploaded-ids "${tx% *}" --no-gfx-between-chunks \
    && echo "ok remote_mode: the questions, shared memory, one upload per id, the placeholders resolve ($(grep -m1 '^remote: resolve' "$WORK/remote_$name.out"))" \
    || fail_later "matrix remote_mode: the questions, the medium, the uploads or the placeholders are not as expected"
  rm_rows remote_mode "${name}_a" "=$S:"
  rm_quit "$name"
  rm_keep_rec "$name"
  # the screen against the local screen of the same notebook
  rm_cc composite "$WORK/rec_$ref" open "$WORK/rec_$name" open > "$WORK/composite.out" 2>&1 \
    && echo "ok remote_mode: $(grep -m1 '^composite:' "$WORK/composite.out")" \
    || { cat "$WORK/composite.out" >&2; fail_later "matrix remote_mode: the screen is not the screen of the local run (structural similarity)"; }
  rm_log composite.out "$WORK/composite.out"
  rm_end RM-02 "the editor here and its backend in the container: medium s, the screen as the local run's"
  # the RPC both ways: what ssh_tee.py recorded (LB-02)
  rm_begin
  for png in $RM_PICS; do pngs="$pngs $IMG/$png"; done
  # shellcheck disable=SC2086
  rm_cc rpc "$WORK/rpc_in" "$WORK/rpc_out" $pngs > "$WORK/rpc.out" 2>&1 \
    && echo "ok remote_mode: $(grep '^rpc:' "$WORK/rpc.out" | head -n 3 | sed 's/^rpc: //' | paste -sd';' -)" \
    || { cat "$WORK/rpc.out" >&2; fail_later "matrix remote_mode: the RPC holds image bytes or graphics escapes it must not (matrix_check.py rpc)"; }
  rm_log rpc.out "$WORK/rpc.out"
  rm_end LB-02 "the RPC both ways holds no ESC _ G, no kitty_ call that writes, places or clears an image (the editor tells the backend kitty_attach remote), no decoded pixels, and each output's encoded bytes cross once"
}

# ------------------------------------------------------------------- mosh ---

# rm_settled NAME: wait until the screen of the pane stops changing (mosh redraws on its own clock)
rm_settled() {
  local a b i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    a="$(tmux capture-pane -t "=$S:" -p)"
    sleep 0.6
    b="$(tmux capture-pane -t "=$S:" -p)"
    [ "$a" = "$b" ] && return 0
  done
  fail_later "matrix $1: the screen did not settle within 8 s"
  return 1
}
_rm_has_half_block() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xe2\x96\x80')"; }

case_mosh() {
  rm_up || { rm_say RM-05 FAIL "the container is not up"; return; }
  rm_begin
  local name=mosh out line port key script="$WORK/launch_mosh.sh" cap
  RM_SSH=(${RM_CONTAINER_SSH[@]+"${RM_CONTAINER_SSH[@]}"})
  RM_RD="/home/jnv/rm"
  RM_ED_WHERE=remote
  RM_ED_OUT="$RM_RD/out"
  rm_ed_rm events.log
  # the server, started over ssh as mosh does it: it prints its port and key and stays
  out="$(rx "env LANG=C.UTF-8 LC_ALL=C.UTF-8 mosh-server new -i 127.0.0.1 -p 60001 -c 256 -- sh -c '$(rm_ed_cmd)' < /dev/null" 2> "$WORK/mosh_server.err")"
  line="$(printf '%s\n' "$out" | grep '^MOSH CONNECT ' | head -n 1)"
  if [ -z "$line" ]; then
    cat "$WORK/mosh_server.err" >&2
    fail_later "matrix mosh: mosh-server printed no MOSH CONNECT line ($(printf '%s' "$out" | head -n 2 | tr '\n' ' '))"
    rm_end RM-05 ""
    return
  fi
  read -r _ _ port key <<< "$line"
  # the client in the same container (`docker exec -it`), the relay on this machine around it
  printf '%s\n' "cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --hop none -- docker exec -it -u jnv -e MOSH_KEY=$key -e MOSH_PREDICTION_DISPLAY=never -e TERM=xterm-256color -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8 $RM_CONTAINER mosh-client 127.0.0.1 $port" > "$script"
  rm -f "$WORK/ctl_$name" "$WORK/ctl_$name.ack"
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "sh $script" Enter
  vk_wait_text "remote matrix" "$SCREEN_WAIT" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix mosh: the notebook did not show within ${SCREEN_WAIT} s (mosh-client in the container)"
    rm_quit "$name"
    rm_end RM-05 ""
    return
  }
  _jnv_poll "$SCREEN_WAIT" _rm_has_half_block || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "matrix mosh: no half block appeared within ${SCREEN_WAIT} s (text mode did not draw the pictures)"
    rm_quit "$name"
    rm_end RM-05 ""
    return
  }
  rm_settled mosh
  rm_sync || { rm_quit "$name"; rm_end RM-05 ""; return; }
  cap="$WORK/mosh_screen.txt"
  tmux capture-pane -t "=$S:" -p > "$cap"
  if grep -q "$(printf '\xf4\x8e\xbb\xae')" "$cap"; then
    fail_later "matrix mosh: the screen holds a placeholder cell under mosh"
  else
    echo "ok mosh: the screen shows $(grep -c "$(printf '\xe2\x96\x80')" "$cap") rows of half blocks and no placeholder cell"
  fi
  rm_state "$name" || { rm_quit "$name"; rm_end RM-05 ""; return; }
  if [ "$(rm_get "$name" 'd["graphics"]')" = "False" ]; then
    echo "ok mosh: the editor's state says graphics false ($(rm_get "$name" 'd["why"]'))"
  else
    fail_later "matrix mosh: the editor's state says graphics $(rm_get "$name" 'd["graphics"]') (false expected; why: $(rm_get "$name" 'd["why"]'))"
  fi
  rm_ed_get events.log > /dev/null 2>&1
  rm_cc events "$WORK/ed_events.log" false 1200 1800 > "$WORK/events_mosh.out" 2>&1 \
    && echo "ok mosh: $(grep -m1 '^events: graphics' "$WORK/events_mosh.out" | sed 's/^events: //')" \
    || { cat "$WORK/events_mosh.out" >&2; fail_later "matrix mosh: the decision for text mode did not come 1500 +- 300 ms after the first question"; }
  rm_rows mosh "${name}_a" "=$S:" text
  rm_quit "$name"
  rm_keep_rec "$name"
  # nothing of the editor's graphics came through mosh: the terminal got no graphics command at all
  rm_remote "$name" --queries none > /dev/null 2>&1 \
    && echo "ok mosh: no graphics command reached the terminal" \
    || { cat "$WORK/remote_$name.out" >&2; fail_later "matrix mosh: a graphics command reached the terminal under mosh"; }
  rm_end RM-05 "real mosh: graphics false 1500 ms after the first question, half blocks, no placeholder cell, no graphics escape"
}

# ------------------------------------------------------------------ hosts ---

# rm_host_probe ALIAS: ssh -o BatchMode=yes -o ConnectTimeout=10 <alias> true; the first line ssh said when it fails, in
# RM_HOST_LINE
rm_host_probe() {
  local alias="$1" rc
  local cfg=()
  [ "$alias" = container ] && cfg=(-F "$WORK/rm_ssh_config")
  RM_HOST_SSH=(ssh ${cfg[@]+"${cfg[@]}"} -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none "$alias")
  perl -e 'alarm 40; exec @ARGV' ${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"} true > /dev/null 2> "$WORK/host_probe.err" < /dev/null
  rc=$?
  [ "$rc" = 0 ] && return 0
  RM_HOST_LINE="$(grep -v '^[[:space:]]*$' "$WORK/host_probe.err" | head -n 1)"
  RM_HOST_LINE="${RM_HOST_LINE:-ssh exited $rc and said nothing}"
  return 1
}

# the folder on the host that this run made, removed by its exact name
RM_HOST_DIR=""
rm_host_clean() {
  [ -n "$RM_HOST_DIR" ] || return 0
  if ! [[ "$RM_HOST_DIR" =~ ^/[A-Za-z0-9_./-]+/jnv-rm\.[A-Za-z0-9]{6}$ ]]; then
    echo "remote_matrix: not removing '$RM_HOST_DIR' (not a folder this run made)" >&2
    RM_HOST_DIR=""
    return 0
  fi
  ${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"} "rm -rf -- '$RM_HOST_DIR'" > /dev/null 2>&1 < /dev/null || true
  RM_HOST_DIR=""
}

# rm_host_clean_check DIR: remove the folder and see that it is gone (the one thing this run leaves on a host, removed)
rm_host_clean_check() {
  local d="$1"
  rm_host_clean
  if ${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"} "test ! -e '$d'" < /dev/null > /dev/null 2>&1; then
    echo "ok hosts: the folder $d is removed from the host"
  else
    rm_say RM-11 FAIL "$d is still on the host after the run (the one folder this run made there)"
  fi
}

# rm_host ALIAS: one host
rm_host() {
  local alias="$1" arch arm d ver
  if [ "$alias" = container ]; then rm_up || { rm_say RM-11 FAIL "container: the container is not up"; return; }; fi
  if ! rm_host_probe "$alias"; then
    rm_say RM-11 SKIP "$alias: $RM_HOST_LINE"
    return
  fi
  arch="$(${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"} uname -m < /dev/null 2> /dev/null)"
  case "$arch" in
    arm64) arch=aarch64 ;;
    amd64) arch=x86_64 ;;
  esac
  case "$arch" in
    aarch64 | x86_64) ;;
    *) rm_say RM-11 SKIP "$alias: uname -m says '$arch' (aarch64 and x86_64 are built for)"; return ;;
  esac
  [ -f "$WORK/rm_nb_made" ] || { rm_nb || { rm_say RM-11 FAIL "$alias: no notebook"; return; }; : > "$WORK/rm_nb_made"; }
  rm_begin
  if ! rm_art "$arch"; then rm_end RM-11 "" "$alias: "; return; fi
  # (the host's own temp folder: mktemp -d -t puts the folder where the host's mktemp keeps its temporary folders)
  d="$(${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"} 'mktemp -d -t jnv-rm.XXXXXX' < /dev/null 2> /dev/null)"
  if ! [[ "$d" =~ ^/[A-Za-z0-9_./-]+/jnv-rm\.[A-Za-z0-9]{6}$ ]]; then
    rm_say RM-11 FAIL "$alias: mktemp -d said '$d'"
    return
  fi
  RM_HOST_DIR="$d"
  RM_SSH=(${RM_HOST_SSH[@]+"${RM_HOST_SSH[@]}"})
  RM_RD="$d"
  jnv_on_exit rm_host_clean
  if rm_stage "$d"; then
    ver="$(rm_nvim_runs "$d")"
    case "$ver" in
      NVIM*) rm_ssh_nvim "host_$alias" RM-11 "$alias: " ;;
      *) rm_say RM-11 SKIP "$alias: the pinned Neovim does not run there ($ver)" ;;
    esac
  else
    rm_end RM-11 "" "$alias: "
  fi
  rm_host_clean_check "$d"
}

case_hosts() {
  local alias
  for alias in ${JNV_RM_HOSTS:-aws psc bridges2.psc.edu}; do
    rm_host "$alias"
  done
}

# ------------------------------------------------------------------- rows ---

# rm_script LOG ARGS...: a screen script of the suite run as a process of its own (its output in $WORK/screen_LOG.log, kept
# under JNV_RM_LOGS); its status
rm_script() {
  local name="$1" rc
  shift
  perl -e 'alarm 7200; exec @ARGV' "$@" > "$WORK/screen_$name.log" 2>&1 < /dev/null
  rc=$?
  rm_log "screen_$name.log" "$WORK/screen_$name.log"
  return $rc
}

# rm_screen_verdict ID NAME TEXT CMD...: run the script; the row's verdict is ok with TEXT, or FAIL with its first FAIL line
rm_screen_verdict() {
  local id="$1" name="$2" text="$3" first
  shift 3
  if rm_script "$name" "$@"; then
    rm_say "$id" ok "$text ($(tail -n 1 "$WORK/screen_$name.log"))"
  else
    first="$(grep -a -m1 '^FAIL' "$WORK/screen_$name.log" | cut -c1-300)"
    rm_say "$id" FAIL "${first:-$* exited with a failure (see $WORK/screen_$name.log)}"
    cat "$WORK/screen_$name.log" >&2
  fi
}

case_screens() {
  local s="$ROOT/tests/screen/remote"
  rm_screen_verdict RM-01 rm01 "local, shared memory, every picture uploaded once" bash "$s/remote_matrix_screen.sh" local
  rm_screen_verdict RM-04 rm04 "in tmux: wrapped graphics, split, redraw and reattach keep the placeholders, also for a terminal that reads slowly" bash "$s/remote_matrix_screen.sh" 4 6
  rm_screen_verdict RM-06 rm06 "the questions in order, each medium by its answer, silence is text mode" bash "$s/medium_screen.sh"
  rm_screen_verdict RM-07 rm07 "scroll, fold and split send 0 image bytes, a changed block uploads itself alone" bash "$s/remote_matrix_screen.sh" scroll_fold_split changed_block
  rm_screen_verdict RM-08 rm08 "a new UI and a font size change upload the visible pictures" bash "$s/reattach_screen.sh"
}

case_rows() {
  local part bad="" missing="" status
  rm_script rm12 bash "$ROOT/tests/screen/remote/remote_matrix_screen.sh" rows \
    && echo "ok rows: local and tmux: $(tail -n 1 "$WORK/screen_rm12.log")" \
    || { bad="$bad local-and-tmux"; grep -a '^FAIL' "$WORK/screen_rm12.log" | head -n 3 >&2; }
  for part in container remote_mode mosh; do
    if [ ! -s "$WORK/rowres_$part" ]; then
      missing="$missing $part"
    elif grep -q '^FAIL' "$WORK/rowres_$part"; then
      bad="$bad $part"
    else
      echo "ok rows: $part: $(grep -c '^ok' "$WORK/rowres_$part") checks of the rows against capture-pane"
    fi
  done
  for part in "$WORK"/rowres_host_*; do
    [ -s "$part" ] || continue
    grep -q '^FAIL' "$part" && bad="$bad ${part##*rowres_}"
  done
  if [ -n "$bad" ]; then
    rm_say RM-12 FAIL "the rows of the pictures on the screen are not the rows the lines give:$bad"
  elif [ -n "$missing" ]; then
    rm_say RM-12 SKIP "not run in this selection:$missing"
  else
    rm_say RM-12 ok "the rows of the picture cells equal the rows the editor's lines give them: local, tmux, ssh_nvim, remote_mode (placeholders) and mosh (half blocks)"
  fi
}

# ------------------------------------------------------------------- main ---

want=("$@")
for w in ${want[@]+"${want[@]}"}; do
  found=0
  for c in ${RM_CASES[@]+"${RM_CASES[@]}"}; do [ "${c%%|*}" = "$w" ] && found=1; done
  [ "$found" = 1 ] || { echo "remote-matrix: no case '$w' (bash $0 --list)"; exit 2; }
done
ran_all=1
[ ${#want[@]} -eq 0 ] || ran_all=0
for c in ${RM_CASES[@]+"${RM_CASES[@]}"}; do
  n="${c%%|*}"
  if [ ${#want[@]} -eq 0 ] || [[ " ${want[*]+"${want[*]}"} " == *" $n "* ]]; then
    echo "remote-matrix: case $n"
    "case_$n"
  fi
done
jnv_tmux_stop > /dev/null 2>&1 || true

# RM-09 and RM-10 are rows of other parts of the plugin (their own tests)
rm_say RM-09 SKIP "fonts on a server: the painter's own test (w3-painter)"
rm_say RM-10 SKIP "the web engine on a headless server: its own test (w3-webengine)"

# RM-13: every line RM-01 to RM-12 (and LB-02, the remote part of the library row) is ok or a SKIP that says why
fails=0
bad_ids=""
if [ "$ran_all" = 1 ]; then
  for id in RM-01 RM-02 RM-03 RM-04 RM-05 RM-06 RM-07 RM-08 RM-09 RM-10 RM-11 RM-12 LB-02; do
    if grep -q "^$id FAIL" "$RM_PUT" || ! grep -q "^$id " "$RM_PUT"; then bad_ids="$bad_ids $id"; fi
  done
fi
grep -q ' FAIL$' "$RM_PUT" && fails=1
if [ "$ran_all" = 0 ]; then
  rm_say RM-13 SKIP "only $(IFS=' '; echo "${want[*]+"${want[*]}"}") ran"
  exit $fails
elif [ -n "$bad_ids" ]; then
  rm_say RM-13 FAIL "not ok:$bad_ids"
  exit 1
elif [ "$fails" = 1 ]; then
  rm_say RM-13 FAIL "a line above is FAIL"
  exit 1
fi
rm_say RM-13 ok "RM-01 to RM-12 are ok or a SKIP with its reason"
exit 0
