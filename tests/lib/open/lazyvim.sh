# shellcheck shell=bash
# The pinned LazyVim fixture (tests/fixtures/lazyvim), installed once and then
# used read-only and offline: the config a LazyVim user has (LazyVim, five
# extras, the jupynvim plugin) that the fast-open measurements and the
# first-frame screen start Neovim on.
#
#   source "$(dirname "$0")/../../lib/open/lazyvim.sh"   # from tests/spec/<area>/
#   jnv_lazyvim_home || exit 1                           # sets JNV_LAZYVIM_HOME
#   XDG_CONFIG_HOME=$JNV_LAZYVIM_HOME/config XDG_DATA_HOME=$JNV_LAZYVIM_HOME/data \
#     JNV_TS_SITE_DIR=... nvim
#
#   bash tests/lib/open/lazyvim.sh check   # bootstrap if needed, then check it
#   bash tests/lib/open/lazyvim.sh home    # bootstrap if needed, print the dir
#
# jnv_lazyvim_home: the home is ${JNV_LAZYVIM_DIR:-$JNV_REPO/tests/.tmp/lazyvim}/<hash>,
# where <hash> is 12 hex digits of the fixture's files (their paths and
# bytes), so a changed fixture is a new home. A home that is whole where it is
# is used as it is: the call sets JNV_LAZYVIM_HOME and returns at once, with no
# process started but a short python and a sed. Whole means its .complete names
# the physical path the home was made at (a home copied or moved from another
# place is not trusted), every plugin of the lockfile has its git dir, every
# tool under mason/bin is a link that resolves to an executable, and blink.cmp
# has its fuzzy library; all stat checks. Otherwise the call takes the lock
# <home>.lock (a mkdir; one bootstrap at a time, the others wait for it; a
# lock whose process is gone, or whose heartbeat is 15 minutes old, is taken
# over) and fills <home>.partial-<pid>, with the XDG dirs of the home in it
# and the network on, in four steps of a Neovim each (each under a cap of
# 900 s, JNV_LAZYVIM_STEP_CAP):
#   install  nvim --headless +qa
#            lazy.nvim (JNV_LAZYVIM_BOOTSTRAP=1) installs every missing plugin
#   restore  nvim --headless "+Lazy! restore" +qa
#            every plugin at the commit of the fixture's lazy-lock.json
#   mason    nvim --headless "+Lazy! load mason.nvim" +MasonUpdate "+MasonInstall pyright ruff json-lsp" +qa
#            (the fixture turns mason's own refresh of its registry off, so
#            the registry is fetched here, once, by :MasonUpdate)
#   blink    nvim --headless "+Lazy! load blink.cmp" "+lua <wait for its library>" +qa
#            (only when the lockfile has blink.cmp: its fuzzy library is
#            fetched on its first load, which a test's first `:` would do)
# The install step cannot leave the pins as they are: lazy.nvim rewrites
# the lockfile with the plugins it has installed so far each time a pass of
# its startup install ends (the plugins of the extras are known only after
# LazyVim is there), so the plugins of the later passes come at their latest
# commits and the lockfile no longer holds their pins. So the fixture's
# lockfile is put back after the install step, and the restore step has
# lazy.nvim check out every plugin at its pin.
# Then the call checks that every plugin of the fixture's lock is at its
# commit (git rev-parse HEAD), that lazy.nvim wrote the same lockfile back,
# that the language servers and the library are there, drops the state and
# cache of the bootstrap (they name the partial dir), makes the config files
# read-only, writes the home's physical path into .complete, renames the dir
# into place and checks the home is whole by the test the next call makes. A
# home that is there but not whole (copied or moved here, or missing a part)
# is removed first and made again. A failure prints `FAIL lazyvim bootstrap:
# <step>` (install, restore, mason, blink, pins, lock, tools, rename or
# whole), the log's tail and returns 1; the partial dir is removed and the log
# is kept as <home>.log.
#
# The home holds config/nvim (the fixture's files) and data/nvim (the plugins
# and mason's packages). A test points XDG_CONFIG_HOME and XDG_DATA_HOME at
# them and keeps XDG_STATE_HOME and XDG_CACHE_HOME in its own run.
#
# jnv_lazyvim_check: the home, then a real Neovim in a pane of the private
# tmux server with no bootstrap variable, no file and the fixture's hooks
# (lazyvim_check_hooks.lua), while lazyvim_check.py watch samples its process
# tree and reads its marks: VimEnter and VeryLazy within 10 s, jupynvim
# loaded, the merged options offline, no git, curl, wget, npm, tree-sitter, cc
# or non-LSP node until 2 s after VeryLazy, and every pin holds.
#
# Knobs: JNV_LAZYVIM_DIR (the base dir), JNV_LAZYVIM_NVIM (the nvim to run),
# JNV_LAZYVIM_FIXTURE (the fixture dir, for the bootstrap's own test),
# JNV_LAZYVIM_STEP_CAP (900), JNV_LAZYVIM_LOCK_STALE (900).
source "$(dirname "${BASH_SOURCE[0]}")/../suite/test_env.sh" || return 1

_JNV_LV_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_JNV_LV_STEP_PID=""
_JNV_LV_PARTIAL=""
_JNV_LV_LOCK=""
_JNV_LV_HOOKED=""

_jnv_lv_py() { python3 -I "$_JNV_LV_DIR/lazyvim_check.py" "$@"; }

# the tools of `:MasonInstall pyright ruff json-lsp`, by their names under mason/bin
_JNV_LV_TOOLS="pyright ruff vscode-json-language-server"

# _jnv_lv_tools_bad DATA: sets _JNV_LV_BAD to the tools under DATA/nvim/mason/bin that are
# missing or do not run where they are: each of _JNV_LV_TOOLS must be there, and every entry must
# be a link that resolves to an executable (mason links each tool into its package, so a package
# copied without its node_modules leaves a dead link, and a copy that followed the links leaves a
# plain file that runs outside its package). Empty when all is well.
_jnv_lv_tools_bad() {
  local bin="$1/nvim/mason/bin" t
  _JNV_LV_BAD=""
  for t in $_JNV_LV_TOOLS; do
    { [ -L "$bin/$t" ] && [ -x "$bin/$t" ]; } || _JNV_LV_BAD="$_JNV_LV_BAD $t"
  done
  for t in "$bin"/*; do
    case " $_JNV_LV_TOOLS " in *" ${t##*/} "*) continue ;; esac
    [ -L "$t" ] || [ -e "$t" ] || continue
    { [ -L "$t" ] && [ -x "$t" ]; } || _JNV_LV_BAD="$_JNV_LV_BAD ${t##*/}"
  done
}

# _jnv_lv_blink_ready PLUGIN_DIR: 0 when blink.cmp in PLUGIN_DIR has its fuzzy library in
# target/release with the version file it writes once the library is there (it writes v0.0.0
# before the fetch).
_jnv_lv_blink_ready() {
  local t="$1/target/release" v="" e
  [ -s "$t/version" ] || return 1
  IFS= read -r v < "$t/version" || :
  [ -n "$v" ] && [ "$v" != v0.0.0 ] || return 1
  for e in dylib so dll; do
    [ -f "$t/libblink_cmp_fuzzy.$e" ] && return 0
  done
  return 1
}

# _jnv_lv_names LOCKFILE: the plugin names of LOCKFILE, one a line, read as lazy.nvim writes it
# (one plugin a line; the bootstrap checks lazy.nvim wrote the fixture's back unchanged).
_jnv_lv_names() { sed -n 's/^ *"\([^"]*\)": *{.*/\1/p' "$1"; }

# _jnv_lv_whole HOME LOCKFILE MADE: 0 when HOME is a finished home that is whole where it is: its
# .complete names MADE, the physical path of this very home (a home copied or moved here from
# another place is not trusted: nothing proves the copy took all of it), every plugin of LOCKFILE
# has its git dir (with none, git answers for the repo around it), the tools under mason/bin run
# in their packages and blink.cmp, when LOCKFILE has it, has its fuzzy library. Stat checks and
# one sed, so a call on a whole home stays instant. A lockfile read as no plugin at all is no
# whole home.
_jnv_lv_whole() {
  local home="$1" lockf="$2" want="$3" made="" names n blink=""
  [ -f "$home/.complete" ] || return 1
  IFS= read -r made < "$home/.complete" || :
  [ -n "$made" ] && [ "$made" = "$want" ] || return 1
  names="$(_jnv_lv_names "$lockf")"
  [ -n "$names" ] || return 1
  for n in $names; do
    [ -e "$home/data/nvim/lazy/$n/.git" ] || return 1
    [ "$n" != blink.cmp ] || blink=1
  done
  _jnv_lv_tools_bad "$home/data"
  [ -z "$_JNV_LV_BAD" ] || return 1
  [ -z "$blink" ] || _jnv_lv_blink_ready "$home/data/nvim/lazy/blink.cmp"
}

# _jnv_lv_cleanup: an exit hook, for a bootstrap that is cut short (INT, TERM,
# HUP): the step's process tree is stopped, the partial dir and our lock removed.
_jnv_lv_cleanup() {
  local snap
  if [ -n "${_JNV_LV_STEP_PID:-}" ]; then
    snap="$(python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" snapshot "$_JNV_LV_STEP_PID" 2>/dev/null)"
    kill "$_JNV_LV_STEP_PID" 2>/dev/null
    printf '%s\n' "$snap" | python3 -I "$JNV_REPO/tests/lib/suite/run_procs.py" reap --timeout 10 --label "lazyvim bootstrap" >/dev/null 2>&1
  fi
  [ -z "${_JNV_LV_PARTIAL:-}" ] || rm -rf "$_JNV_LV_PARTIAL"
  if [ -n "${_JNV_LV_LOCK:-}" ] && [ "$(cat "$_JNV_LV_LOCK/pid" 2>/dev/null)" = "$$" ]; then
    rm -rf "$_JNV_LV_LOCK"
  fi
}

# _jnv_lv_stale LOCK SECS: 0 when the lock's holder is gone (its pid is not
# running) or has not shown a sign of life for SECS seconds.
_jnv_lv_stale() {
  local pid age
  pid="$(cat "$1/pid" 2>/dev/null)"
  if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  age="$(perl -e 'my $f = -e "$ARGV[0]/alive" ? "$ARGV[0]/alive" : $ARGV[0]; my @s = stat($f) or exit 1; print time - $s[9]' "$1" 2>/dev/null)" || return 1
  [ -n "$age" ] && [ "$age" -ge "$2" ]
}

# _jnv_lv_fail STEP LOG [DETAIL...]: the failure line, what is known, the log's tail.
_jnv_lv_fail() {
  local step="$1" log="$2" l
  shift 2
  echo "FAIL lazyvim bootstrap: $step"
  for l in "$@"; do echo "  $l"; done
  if [ -s "$log" ]; then
    echo "  log: $log"
    tail -n 20 "$log" | sed 's/^/  | /'
  fi
}

# _jnv_lv_step NAME PARTIAL LOG LOCK CMD...: CMD in the partial home's XDG dirs, with the
# network on, under the cap; the lock's heartbeat is kept while it runs.
# _jnv_lv_step_net NAME PARTIAL LOG LOCK CMD...: a step that downloads (install, restore, mason): one that failed
# for a moment of the network is tried again, up to JNV_LAZYVIM_NET_TRIES (3) times, JNV_LAZYVIM_NET_WAIT (15) s
# apart; one stopped by its cap is not. (A CI runner's mason once failed GitHub's download of ruff, wget exit 8,
# and on the next try ended 1 without a word.)
_jnv_lv_step_net() {
  local name="$1" log="$3" try=1 tries="${JNV_LAZYVIM_NET_TRIES:-3}" pause="${JNV_LAZYVIM_NET_WAIT:-15}" rc
  while :; do
    _jnv_lv_step "$@"
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 142 ] && return "$rc"
    [ "$try" -ge "$tries" ] && return "$rc"
    try=$((try + 1))
    echo "== step $name failed (rc=$rc): try $try of $tries in $pause s" >> "$log"
    sleep "$pause"
  done
}

_jnv_lv_step() {
  local name="$1" partial="$2" log="$3" lock="$4" cap="${JNV_LAZYVIM_STEP_CAP:-900}" rc
  shift 4
  echo "== step $name: $*" >> "$log"
  env XDG_CONFIG_HOME="$partial/config" XDG_DATA_HOME="$partial/data" \
    XDG_STATE_HOME="$partial/state" XDG_CACHE_HOME="$partial/cache" \
    JNV_LAZYVIM_BOOTSTRAP=1 JNV_REPO="$JNV_REPO" JNV_TS_SITE_DIR= \
    npm_config_cache="$partial/cache/npm" npm_config_update_notifier=false \
    npm_config_fund=false npm_config_audit=false GIT_TERMINAL_PROMPT=0 \
    perl -e "alarm $cap; exec @ARGV" "$@" >> "$log" 2>&1 < /dev/null &
  _JNV_LV_STEP_PID=$!
  while kill -0 "$_JNV_LV_STEP_PID" 2>/dev/null; do
    : > "$lock/alive"
    sleep 0.5
  done
  wait "$_JNV_LV_STEP_PID"
  rc=$?
  _JNV_LV_STEP_PID=""
  echo "== step $name ended rc=$rc" >> "$log"
  [ "$rc" -ne 142 ] || echo "  (stopped by the ${cap} s cap)" >> "$log"
  return "$rc"
}

# _jnv_lv_bootstrap FIXTURE HOME LOCK MADE: the work of one bootstrap, under the lock; MADE is
# the physical path of HOME, which .complete records.
_jnv_lv_bootstrap() {
  local fixture="$1" home="$2" lock="$3" made="$4"
  local partial="$home.partial-$$" log="$home.log" nvim="${JNV_LAZYVIM_NVIM:-nvim}" t wait_lib
  _JNV_LV_PARTIAL="$partial"
  rm -rf "$partial"
  : > "$log"
  if ! mkdir -p "$partial/config/nvim" "$partial/data" "$partial/state" "$partial/cache" \
    || ! cp -R "$fixture/." "$partial/config/nvim/"; then
    _jnv_lv_fail prepare "$log" "could not copy $fixture into $partial"
    return 1
  fi
  echo "lazyvim fixture: bootstrapping $home (the network is used; log $log)" >&2
  if ! _jnv_lv_step_net install "$partial" "$log" "$lock" "$nvim" --headless +qa; then
    _jnv_lv_fail install "$log" "the nvim that installs the plugins did not end well"
    return 1
  fi
  # lazy.nvim's own pass of the install rewrote the lockfile: the fixture's is the one to restore
  if ! cp "$fixture/lazy-lock.json" "$partial/config/nvim/lazy-lock.json"; then
    _jnv_lv_fail install "$log" "could not put the fixture's lazy-lock.json back"
    return 1
  fi
  if ! _jnv_lv_step_net restore "$partial" "$log" "$lock" "$nvim" --headless "+Lazy! restore" +qa; then
    _jnv_lv_fail restore "$log" "the nvim that restores the plugins did not end well"
    return 1
  fi
  if ! _jnv_lv_step_net mason "$partial" "$log" "$lock" "$nvim" --headless "+Lazy! load mason.nvim" +MasonUpdate \
    "+MasonInstall pyright ruff json-lsp" +qa; then
    _jnv_lv_fail mason "$log" "the nvim that installs pyright, ruff and json-lsp did not end well"
    return 1
  fi
  if _jnv_lv_names "$fixture/lazy-lock.json" | grep -qx 'blink\.cmp'; then
    # blink.cmp writes version v0.0.0 first, then fetches the library, then writes its own version
    wait_lib="local d = vim.fn.stdpath('data') .. '/lazy/blink.cmp/target/release/'"
    wait_lib="$wait_lib; local function ready() local f = io.open(d .. 'version'); if not f then return false end"
    wait_lib="$wait_lib; local v = f:read('*l'); f:close(); if v == nil or v == '' or v == 'v0.0.0' then return false end"
    wait_lib="$wait_lib; for _, e in ipairs({ 'dylib', 'so', 'dll' }) do if vim.uv.fs_stat(d .. 'libblink_cmp_fuzzy.' .. e) then return true end end; return false end"
    wait_lib="$wait_lib; if not vim.wait(180000, ready, 200) then vim.cmd('cquit 1') end"
    if ! _jnv_lv_step blink "$partial" "$log" "$lock" "$nvim" --headless "+Lazy! load blink.cmp" "+lua $wait_lib" +qa; then
      _jnv_lv_fail blink "$log" "the nvim that loads blink.cmp did not see its fuzzy library come"
      return 1
    fi
    if ! _jnv_lv_blink_ready "$partial/data/nvim/lazy/blink.cmp"; then
      _jnv_lv_fail blink "$log" "blink.cmp has no fuzzy library in $partial/data/nvim/lazy/blink.cmp/target/release"
      return 1
    fi
  fi
  : > "$lock/alive"
  if ! t="$(_jnv_lv_py pins "$fixture/lazy-lock.json" "$partial/data/nvim/lazy" 2>&1)"; then
    _jnv_lv_fail pins "$log" "$t"
    return 1
  fi
  # lazy.nvim must not have changed the pins: a changed lockfile means the
  # fixture's no longer says what is installed (copy the new one into the fixture)
  if ! cmp -s "$fixture/lazy-lock.json" "$partial/config/nvim/lazy-lock.json"; then
    _jnv_lv_fail lock "$log" "lazy.nvim wrote another lazy-lock.json than the fixture's; the pinned set is not the installed one" \
      "diff: $(diff "$fixture/lazy-lock.json" "$partial/config/nvim/lazy-lock.json" 2>&1 | head -n 8 | tr '\n' '|')"
    return 1
  fi
  _jnv_lv_tools_bad "$partial/data"
  if [ -n "$_JNV_LV_BAD" ]; then
    _jnv_lv_fail tools "$log" "not installed under mason/bin, or not a link that runs:$_JNV_LV_BAD"
    return 1
  fi
  # the files nothing may change when a test runs, and no state of the bootstrap
  find "$partial/config" -type f -exec chmod a-w {} + 2>/dev/null
  rm -rf "$partial/state" "$partial/cache"
  printf '%s\n' "$made" > "$partial/.complete"
  # a rename onto a home some other process finished first fails, and that one stays when whole
  if ! perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$partial" "$home"; then
    if _jnv_lv_whole "$home" "$fixture/lazy-lock.json" "$made"; then
      rm -rf "$partial"
      _JNV_LV_PARTIAL=""
      return 0
    fi
    _jnv_lv_fail rename "$log" "could not rename $partial to $home"
    return 1
  fi
  _JNV_LV_PARTIAL=""
  # the home must pass the test the next call makes, or every call would bootstrap again
  if ! _jnv_lv_whole "$home" "$fixture/lazy-lock.json" "$made"; then
    _jnv_lv_fail whole "$log" "$home does not pass the check of a whole home (.complete, the plugins' git dirs, mason/bin, blink.cmp's library)"
    rm -rf "$home"
    return 1
  fi
  rm -f "$log"
  return 0
}

jnv_lazyvim_home() {
  local fixture base base_p hash home made lock stale rc d pid
  fixture="${JNV_LAZYVIM_FIXTURE:-$JNV_REPO/tests/fixtures/lazyvim}"
  base="${JNV_LAZYVIM_DIR:-$JNV_REPO/tests/.tmp/lazyvim}"
  stale="${JNV_LAZYVIM_LOCK_STALE:-900}"
  if [ ! -d "$fixture" ]; then
    echo "FAIL lazyvim bootstrap: fixture ($fixture is not a directory)"
    return 1
  fi
  if ! hash="$(_jnv_lv_py hash "$fixture")" || [ -z "$hash" ]; then
    echo "FAIL lazyvim bootstrap: hash"
    return 1
  fi
  if ! mkdir -p "$base" || ! base_p="$(CDPATH='' cd "$base" && pwd -P)" || ! base="$(CDPATH='' cd "$base" && pwd)"; then
    echo "FAIL lazyvim bootstrap: base dir $base"
    return 1
  fi
  home="$base/$hash"
  made="$base_p/$hash"
  lock="$home.lock"
  while :; do
    if _jnv_lv_whole "$home" "$fixture/lazy-lock.json" "$made"; then
      JNV_LAZYVIM_HOME="$home"
      export JNV_LAZYVIM_HOME
      return 0
    fi
    mkdir "$lock" 2>/dev/null && break
    if _jnv_lv_stale "$lock" "$stale"; then
      echo "lazyvim fixture: taking over a stale lock ($lock)" >&2
      rm -rf "$lock"
      continue
    fi
    sleep 0.3
  done
  printf '%s\n' "$$" > "$lock/pid"
  : > "$lock/alive"
  _JNV_LV_LOCK="$lock"
  if [ -z "$_JNV_LV_HOOKED" ]; then
    _JNV_LV_HOOKED=1
    jnv_on_exit '_jnv_lv_cleanup'
  fi
  rc=0
  if ! _jnv_lv_whole "$home" "$fixture/lazy-lock.json" "$made"; then
    # what a bootstrap that died left (partial dirs of processes that are gone, a home with no
    # .complete), or a home that is not whole where it is (copied or moved here, or missing a part)
    for d in "$home".partial-*; do
      [ -d "$d" ] || continue
      pid="${d##*.partial-}"
      kill -0 "$pid" 2>/dev/null || rm -rf "$d"
    done
    [ ! -e "$home" ] || rm -rf "$home"
    _jnv_lv_bootstrap "$fixture" "$home" "$lock" "$made" || rc=1
  fi
  rm -rf "$lock"
  _JNV_LV_LOCK=""
  if [ "$rc" -eq 0 ]; then
    JNV_LAZYVIM_HOME="$home"
    export JNV_LAZYVIM_HOME
  else
    rm -rf "$home.partial-$$"
    _JNV_LV_PARTIAL=""
  fi
  return "$rc"
}

# jnv_lazyvim_check: see the header.
jnv_lazyvim_check() {
  local fixture home nvim d out srv wpid rc site
  fixture="${JNV_LAZYVIM_FIXTURE:-$JNV_REPO/tests/fixtures/lazyvim}"
  nvim="${JNV_LAZYVIM_NVIM:-nvim}"
  site="${JNV_TS_SITE_DIR:-${XDG_DATA_HOME:-}/nvim/site}"
  jnv_lazyvim_home || return 1
  home="$JNV_LAZYVIM_HOME"
  if ! out="$(_jnv_lv_py pins "$fixture/lazy-lock.json" "$home/data/nvim/lazy" 2>&1)"; then
    echo "FAIL lazyvim check: pins"
    printf '%s\n' "$out" | sed 's/^/  /'
    return 1
  fi
  echo "ok lazyvim check: $out"

  declare -F tmux >/dev/null 2>&1 || source "$JNV_REPO/tests/lib/screen/tmux.sh"
  d="$(mktemp -d "$TMPDIR/jnv_lvcheck.XXXXXX")" || { echo "FAIL lazyvim check: mktemp"; return 1; }
  mkdir -p "$d/state" "$d/cache"
  : > "$d/marks"
  : > "$d/spawns"
  _jnv_lv_py shims "$d/shim" "$d/spawns" > /dev/null || { echo "FAIL lazyvim check: shims"; return 1; }
  {
    echo '#!/bin/sh'
    printf 'export PATH=%q\n' "$d/shim:$PATH"
    printf 'export XDG_CONFIG_HOME=%q XDG_DATA_HOME=%q\n' "$home/config" "$home/data"
    printf 'export XDG_STATE_HOME=%q XDG_CACHE_HOME=%q\n' "$d/state" "$d/cache"
    printf 'export JNV_TS_SITE_DIR=%q JNV_REPO=%q\n' "$site" "$JNV_REPO"
    printf 'export JNV_FASTOPEN_HOOKS=%q JNV_FASTOPEN_MARKS=%q\n' "$_JNV_LV_DIR/lazyvim_check_hooks.lua" "$d/marks"
    echo 'unset JNV_LAZYVIM_BOOTSTRAP'
    printf 'exec perl -MTime::HiRes=time -e %q %q\n' \
      'open(my $f, ">>", $ENV{JNV_FASTOPEN_MARKS}) or die "marks: $!"; printf $f "t0 %.6f\n", time; close $f; exec @ARGV' "$nvim"
  } > "$d/launch.sh"
  srv="$(_jnv_server_pid)"
  S="lvcheck"
  perl -e 'alarm 120; exec @ARGV' python3 -I "$_JNV_LV_DIR/lazyvim_check.py" watch \
    --root "$srv" --marks "$d/marks" --spawns "$d/spawns" --limit 40 &
  wpid=$!
  tmux new-session -d -s "$S" -x 160 -y 45 "exec sh $d/launch.sh"
  wait "$wpid"
  rc=$?
  jnv_stop_session "$S" || rc=1
  if [ "$rc" -eq 0 ]; then
    echo "ALL LAZYVIM FIXTURE CHECKS PASSED"
  else
    echo "LAZYVIM FIXTURE CHECK FAILED"
    echo "  marks ($d/marks):"
    sed 's/^/    /' "$d/marks"
    echo "  tools run by name ($d/spawns):"
    sed 's/^/    /' "$d/spawns" | cut -c1-200
  fi
  return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    check) jnv_lazyvim_check; exit $? ;;
    home) jnv_lazyvim_home && echo "$JNV_LAZYVIM_HOME"; exit $? ;;
    *) echo "usage: bash tests/lib/open/lazyvim.sh check|home" >&2; exit 2 ;;
  esac
fi
