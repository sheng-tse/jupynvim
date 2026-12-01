#!/usr/bin/env bash
# The bootstrap of the pinned LazyVim fixture (tests/lib/open/lazyvim.sh,
# jnv_lazyvim_home), with no network: nvim is a stand-in script that records
# how it was run and acts as lazy.nvim does where it matters: its install step
# makes the plugin dirs of a made-up fixture's lockfile at their latest commit
# (copies of a two-commit git repo) and rewrites the lockfile to nothing, as
# lazy.nvim does between the passes of its startup install; its restore step
# checks out the commits of the lockfile it finds in the config dir, so it only
# pins them when the fixture's lockfile was put back; mason's step makes three
# tools and blink's the fuzzy library. The lock, the partial dir, the steps, the
# pin checks and the rename are all the real code. What is checked, by rule:
#   B1  a fresh call runs the steps install, restore and mason in order, each with
#       JNV_LAZYVIM_BOOTSTRAP=1, the XDG dirs of the partial home (never the run's own), its npm
#       cache and no JNV_TS_SITE_DIR; it then leaves a home named for the fixture's hash with
#       .complete, the fixture's files in config/nvim (read-only), the plugins at the commits of
#       its lockfile (the install step left them elsewhere), no state, no cache, no partial dir
#       and no lock; the run's own dirs get nothing
#   B2  a second call returns the same home and starts no nvim (with no nvim to start at all)
#   B3  the hash follows the files' paths and bytes: the same files made in another order give
#       the same one; a changed byte, a new file and a renamed file each give another; a changed
#       fixture is a new home beside the old, which stays complete
#   B4  a step that fails, a step that hangs past its cap, a plugin not at its pin, a lockfile
#       lazy.nvim changed and a missing tool each print `FAIL lazyvim bootstrap: <step>`, return
#       1 and leave no home, no partial dir and no lock; the next call, with the step working,
#       succeeds
#   B5  a lock whose process is gone is taken over; one whose process lives but shows no sign of
#       life for the stale time is taken over; a partial dir of a dead process and a home with no
#       .complete are replaced
#   B6  two calls at once make one bootstrap: both get the home, nvim ran three times in all
#   B7  a call stopped by TERM during a step stops the step's process, removes its partial dir and its lock,
#       and the next call succeeds
#   B8  a lockfile with blink.cmp adds a fourth step that loads it and waits for its fuzzy library,
#       and a bootstrap whose library never comes fails as `blink`
#   B9  a home is used only when it is whole where it is: a whole home is taken at once, and one
#       with .complete whose plugins lost their .git, whose mason packages lost their node_modules,
#       whose mason/bin links became plain files, whose blink.cmp lost its target, that was moved
#       to another base, or that a merge-style copy put in another tree, is bootstrapped again
#       into a whole home, which the next call takes at once; two calls at once on a home that is
#       not whole make one bootstrap between them
#   B10 the pins check says a plugin dir with no git dir has none, rather than the commit of a
#       repo around it
#   W1  the verdict of `check` (lazyvim_check.py watch), on made-up marks and spawn logs: a clean start
#       passes; a git, curl, wget, npm, tree-sitter or cc spawn up to 2 s after VeryLazy, a node that is
#       no language server, VeryLazy over 10 s after the start or never, jupynvim not loaded before it,
#       options that are not offline, and a Neovim that does not quit each fail by name, and a spawn
#       after the 2 s, a node that is a language server and a process that is no such tool do not
#   W2  the sampler sees a process of the tree by its name (a git that runs 5 s, started 0.3 s into the
#       watch under the root), and the shims log a call by name with its arguments and run the real tool
#
#   bash tests/spec/open/lazyvim_bootstrap_spec.sh
set -u
source "$(dirname "$0")/../../lib/suite/test_env.sh"

LIB="$JNV_REPO/tests/lib/open/lazyvim.sh"
PYH="$JNV_REPO/tests/lib/open/lazyvim_check.py"
W="$(mktemp -d "$TMPDIR/jnv_lvboot.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }
fails=0
ok() { echo "  ok $1"; }
bad() { echo "FAIL $1${2:+  -- $2}"; fails=$((fails + 1)); }

# a one-commit repo every stand-in plugin is a copy of
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
TPL="$W/tpl"
mkdir -p "$TPL"
git -C "$TPL" init -q
echo x > "$TPL/a.txt"
git -C "$TPL" add a.txt
git -C "$TPL" -c user.name=t -c user.email=t@t commit -q -m one
SHA="$(git -C "$TPL" rev-parse HEAD)"
echo y > "$TPL/b.txt"
git -C "$TPL" add b.txt
git -C "$TPL" -c user.name=t -c user.email=t@t commit -q -m two
LATEST="$(git -C "$TPL" rev-parse HEAD)"

# mk_fixture DIR [TAG [blink]]: init.lua, a lockfile of two plugins (three with blink) and a nested file
mk_fixture() {
  mkdir -p "$1/lua/config"
  echo "-- fixture ${2:-a}" > "$1/init.lua"
  {
    echo "{"
    [ "${3:-}" != blink ] || echo "  \"blink.cmp\": { \"branch\": \"main\", \"commit\": \"$SHA\" },"
    echo "  \"alpha\": { \"branch\": \"main\", \"commit\": \"$SHA\" },"
    echo "  \"lazy.nvim\": { \"branch\": \"main\", \"commit\": \"$SHA\" }"
    echo "}"
  } > "$1/lazy-lock.json"
  echo "return {}" > "$1/lua/config/x.lua"
}

# the stand-in nvim; STUB_MODE picks what it does
mkdir -p "$W/stub"
cat > "$W/stub/nvim" <<'EOF'
#!/bin/sh
printf '%s|' "$@" > "$STUB_ARGS.tmp"
printf '%s XDG_CONFIG_HOME=%s XDG_DATA_HOME=%s XDG_STATE_HOME=%s XDG_CACHE_HOME=%s BOOT=%s NPMC=%s REPO=%s TS=[%s]\n' \
  "$(cat "$STUB_ARGS.tmp")" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" \
  "${JNV_LAZYVIM_BOOTSTRAP-}" "${npm_config_cache-}" "${JNV_REPO-}" "${JNV_TS_SITE_DIR-unset}" >> "$STUB_LOG"
echo $$ > "$STUB_PID"
[ -z "${STUB_SLEEP:-}" ] || sleep "$STUB_SLEEP"
mkdir -p "$XDG_STATE_HOME/nvim" "$XDG_CACHE_HOME/nvim"
echo s > "$XDG_STATE_HOME/nvim/s"
names() { sed -n 's/^ *"\([^"]*\)": *{.*/\1/p' "$XDG_CONFIG_HOME/nvim/lazy-lock.json"; }
case "$2" in
  "+qa")
    [ "${STUB_MODE:-ok}" != fail_install ] || exit 1
    mkdir -p "$XDG_DATA_HOME/nvim/lazy"
    for n in $(names); do
      cp -R "$STUB_TPL" "$XDG_DATA_HOME/nvim/lazy/$n"
    done
    # lazy.nvim drops the pins of the plugins it has not installed when a pass of its install ends
    echo '{}' > "$XDG_CONFIG_HOME/nvim/lazy-lock.json"
    ;;
  "+Lazy! restore")
    case "${STUB_MODE:-ok}" in
      fail_restore) exit 1 ;;
      hang) exec sleep 30 ;;
    esac
    for n in $(names); do
      [ "${STUB_MODE:-ok}" = wrongpin ] && [ "$n" = alpha ] && continue
      c="$(grep "\"$n\"" "$XDG_CONFIG_HOME/nvim/lazy-lock.json" | sed 's/.*"commit": *"\([0-9a-f]*\)".*/\1/')"
      git -C "$XDG_DATA_HOME/nvim/lazy/$n" checkout -q "$c"
    done
    if [ "${STUB_MODE:-ok}" = drift ]; then
      echo '{}' > "$XDG_CONFIG_HOME/nvim/lazy-lock.json"
    fi
    ;;
  "+Lazy! load mason.nvim")
    [ "${STUB_MODE:-ok}" != fail_mason ] || exit 1
    # flaky_mason: the first try fails (a network that failed for a moment), the next one works
    if [ "${STUB_MODE:-ok}" = flaky_mason ] && [ ! -e "$XDG_DATA_HOME/mason.tried" ]; then : > "$XDG_DATA_HOME/mason.tried"; exit 1; fi
    # as mason does: each tool's files in its package, a relative link to it under bin
    m="$XDG_DATA_HOME/nvim/mason"
    mkdir -p "$m/bin"
    for t in pyright pyright-langserver ruff vscode-json-language-server; do
      [ "${STUB_MODE:-ok}" = notools ] && [ "$t" = ruff ] && continue
      case "$t" in
        ruff) p="ruff/ruff-bin/ruff" ;;
        vscode-json-language-server) p="json-lsp/node_modules/.bin/$t" ;;
        *) p="pyright/node_modules/.bin/$t" ;;
      esac
      mkdir -p "$m/packages/${p%/*}"
      printf '#!/bin/sh\nexit 0\n' > "$m/packages/$p"
      chmod +x "$m/packages/$p"
      ln -s "../packages/$p" "$m/bin/$t"
    done
    ;;
  "+Lazy! load blink.cmp")
    if [ "${STUB_MODE:-ok}" = noblink ]; then exit 1; fi
    mkdir -p "$XDG_DATA_HOME/nvim/lazy/blink.cmp/target/release"
    echo v1 > "$XDG_DATA_HOME/nvim/lazy/blink.cmp/target/release/version"
    : > "$XDG_DATA_HOME/nvim/lazy/blink.cmp/target/release/libblink_cmp_fuzzy.so"
    ;;
esac
exit 0
EOF
chmod +x "$W/stub/nvim"

# run_home BASE FIXTURE [VAR=VALUE...]: jnv_lazyvim_home in a new shell with the stand-in nvim;
# prints its output, then RC= and HOME=; the stand-in's log is $BASE.log (not in the home's dir)
run_home() {
  local base="$1" fx="$2"
  shift 2
  mkdir -p "$base"
  env JNV_LAZYVIM_DIR="$base" JNV_LAZYVIM_FIXTURE="$fx" JNV_LAZYVIM_NVIM="$W/stub/nvim" JNV_LAZYVIM_NET_WAIT=0 \
    STUB_LOG="$base.stublog" STUB_ARGS="$base.stubargs" STUB_PID="$base.stubpid" STUB_TPL="$TPL" "$@" \
    bash -c 'source "$1"; jnv_lazyvim_home; rc=$?; echo "RC=$rc"; echo "HOME=${JNV_LAZYVIM_HOME-}"' _ "$LIB" 2>&1
}
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -n 1; }
nlines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
leftovers() { # BASE: partial dirs and locks left in it
  ls "$1" 2>/dev/null | grep -E '\.(partial-|lock)' | tr '\n' ' '
}
hash_of() { python3 -I "$PYH" hash "$1"; }

# ── B1 a fresh call ─────────────────────────────────────
FX="$W/fx1"
mk_fixture "$FX"
B1="$W/base1"
out="$(run_home "$B1" "$FX")"
H1="$(field "$out" HOME)"
{ [ "$(field "$out" RC)" = 0 ]; } && ok "B1 rc 0" || bad "B1 rc 0"
{ [ "$H1" = "$B1/$(hash_of "$FX")" ]; } && ok "B1 the home is <base>/<hash of the fixture>" || bad "B1 the home is <base>/<hash of the fixture>"
{ [ -f "$H1/.complete" ]; } && ok "B1 the home is complete" || bad "B1 the home is complete"
{ diff -r "$FX" "$H1/config/nvim"; } && ok "B1 the fixture is in config/nvim" || bad "B1 the fixture is in config/nvim"
{ [ ! -w "$H1/config/nvim/lazy-lock.json" ]; } && ok "B1 its files are read-only" || bad "B1 its files are read-only"
{ [ -d "$H1/data/nvim/lazy/alpha/.git" ]; } && ok "B1 the plugins are in data/nvim/lazy" || bad "B1 the plugins are in data/nvim/lazy"
{ [ -x "$H1/data/nvim/mason/bin/ruff" ]; } && ok "B1 mason's tools are in data/nvim/mason/bin" || bad "B1 mason's tools are in data/nvim/mason/bin"
{ [ ! -e "$H1/state" ] && [ ! -e "$H1/cache" ]; } && ok "B1 no state and no cache are kept" || bad "B1 no state and no cache are kept"
{ [ -z "$(leftovers "$B1")" ]; } && ok "B1 no partial dir and no lock are left" || bad "B1 no partial dir and no lock are left"
log="$B1.stublog"
{ [ "$(nlines "$log")" = 3 ]; } && ok "B1 nvim ran three times" || bad "B1 nvim ran three times"
l1="$(sed -n 1p "$log")"
l2="$(sed -n 2p "$log")"
l3="$(sed -n 3p "$log")"
case "$l1" in "--headless|+qa| "*) ok "B1 step 1 (install) is --headless +qa" ;; *) bad "B1 step 1" "$l1" ;; esac
case "$l2" in "--headless|+Lazy! restore|+qa| "*) ok "B1 step 2 (restore) is --headless +Lazy! restore +qa" ;; *) bad "B1 step 2" "$l2" ;; esac
case "$l3" in "--headless|+Lazy! load mason.nvim|+MasonUpdate|+MasonInstall pyright ruff json-lsp|+qa| "*) ok "B1 step 3 loads mason, updates its registry and installs pyright ruff json-lsp" ;; *) bad "B1 step 3" "$l3" ;; esac
{ [ "$(git -C "$H1/data/nvim/lazy/alpha" rev-parse HEAD)" = "$SHA" ] && [ "$SHA" != "$LATEST" ]; } && ok "B1 the plugins are at the commits of the fixture's lockfile, not at their latest" || bad "B1 the plugins are not at the pins"
for L in "$l1" "$l2" "$l3"; do
  P="$(printf '%s\n' "$L" | sed -n 's/.* XDG_DATA_HOME=\([^ ]*\)\/data .*/\1/p')"
  case "$P" in "$H1.partial-"*) ;; *) bad "B1 the XDG dirs are the partial home's" "$L" ;; esac
  case "$L" in
    *" XDG_CONFIG_HOME=$P/config "*" XDG_STATE_HOME=$P/state XDG_CACHE_HOME=$P/cache BOOT=1 NPMC=$P/cache/npm REPO=$JNV_REPO TS=[]") ok "B1 a step's env: partial XDG dirs, bootstrap on, npm cache inside, repo, no site dir" ;;
    *) bad "B1 a step's env" "$L" ;;
  esac
done
{ [ ! -e "$XDG_DATA_HOME/nvim/lazy" ]; } && ok "B1 the run's own data dir got nothing" || bad "B1 the run's own data dir got nothing"

# ── B2 a second call ────────────────────────────────────
out="$(run_home "$B1" "$FX" JNV_LAZYVIM_NVIM="$W/stub/no-such-nvim")"
{ [ "$(field "$out" RC)" = 0 ] && [ "$(field "$out" HOME)" = "$H1" ]; } && ok "B2 a second call returns the same home with no nvim to run" || bad "B2 a second call returns the same home with no nvim to run"
{ [ "$(nlines "$log")" = 3 ]; } && ok "B2 ... and ran nothing" || bad "B2 ... and ran nothing"

# ── B3 the hash ─────────────────────────────────────────
FA="$W/hashA"
FB="$W/hashB"
mkdir -p "$FA/lua/config" "$FA/lua/plugins" "$FB/lua/plugins" "$FB/lua/config"
echo one > "$FA/init.lua"; echo two > "$FA/lua/config/a.lua"; echo three > "$FA/lua/plugins/b.lua"
echo three > "$FB/lua/plugins/b.lua"; echo two > "$FB/lua/config/a.lua"; echo one > "$FB/init.lua"
HA="$(hash_of "$FA")"
{ [ "${#HA}" = 12 ] && printf '%s' "$HA" | grep -Eq '^[0-9a-f]{12}$'; } && ok "B3 the hash is 12 hex digits" || bad "B3 the hash is 12 hex digits"
{ [ "$HA" = "$(hash_of "$FB")" ]; } && ok "B3 the same files made in another order give the same hash" || bad "B3 the same files made in another order give the same hash"
echo ".DS_Store" > /dev/null; : > "$FB/.DS_Store"
{ [ "$HA" = "$(hash_of "$FB")" ]; } && ok "B3 a .DS_Store is no part of the fixture" || bad "B3 a .DS_Store is no part of the fixture"
echo two2 > "$FB/lua/config/a.lua"
{ [ "$HA" != "$(hash_of "$FB")" ]; } && ok "B3 a changed byte changes it" || bad "B3 a changed byte changes it"
echo two > "$FB/lua/config/a.lua"; echo x > "$FB/new.lua"
{ [ "$HA" != "$(hash_of "$FB")" ]; } && ok "B3 a new file changes it" || bad "B3 a new file changes it"
rm -f "$FB/new.lua"; mv "$FB/lua/config/a.lua" "$FB/lua/config/c.lua"
{ [ "$HA" != "$(hash_of "$FB")" ]; } && ok "B3 a renamed file changes it" || bad "B3 a renamed file changes it"
FX2="$W/fx2"
mk_fixture "$FX2" b
out="$(run_home "$B1" "$FX2")"
{ [ "$(field "$out" RC)" = 0 ] && [ "$(field "$out" HOME)" = "$B1/$(hash_of "$FX2")" ] && [ "$(field "$out" HOME)" != "$H1" ]; } && ok "B3 a changed fixture is a new home" || bad "B3 a changed fixture is a new home"
{ [ "$(nlines "$log")" = 6 ]; } && ok "B3 ... which ran its own three steps" || bad "B3 ... which ran its own three steps"
{ [ -f "$H1/.complete" ]; } && ok "B3 ... and the old home stays complete" || bad "B3 ... and the old home stays complete"

# ── B4 failures ─────────────────────────────────────────
failcase() { # MODE STEP [VAR=VALUE...]
  local mode="$1" step="$2" base out
  shift 2
  base="$W/fail_$mode"
  out="$(run_home "$base" "$FX" STUB_MODE="$mode" "$@")"
  { [ "$(field "$out" RC)" = 1 ]; } && ok "B4 $mode: rc 1" || bad "B4 $mode: rc 1"
  case "$out" in *"FAIL lazyvim bootstrap: $step"*) ok "B4 $mode: says FAIL lazyvim bootstrap: $step" ;; *) bad "B4 $mode: the FAIL line for $step" "$out" ;; esac
  { [ -z "$(field "$out" HOME)" ]; } && ok "B4 $mode: no home is set" || bad "B4 $mode: no home is set"
  { [ ! -e "$base/$(hash_of "$FX")" ] && [ -z "$(leftovers "$base")" ]; } && ok "B4 $mode: no home dir, no partial dir, no lock" || bad "B4 $mode: no home dir, no partial dir, no lock"
  FAILOUT="$out"
  out="$(run_home "$base" "$FX")"
  { [ "$(field "$out" RC)" = 0 ] && [ -f "$(field "$out" HOME)/.complete" ]; } && ok "B4 $mode: the next call, with the step working, succeeds" || bad "B4 $mode: the next call, with the step working, succeeds"
}
failcase fail_install install
failcase fail_restore restore
failcase fail_mason mason
case "$FAILOUT" in *"try 3 of 3"*) ok "B4 fail_mason: a download step that keeps failing is tried 3 times, then fails" ;; *) bad "B4 fail_mason: not tried 3 times" "$FAILOUT" ;; esac
failcase wrongpin pins
case "$FAILOUT" in *"alpha is at"*) ok "B4 wrongpin: names the plugin and both commits" ;; *) bad "B4 wrongpin: the plugin is not named" "$FAILOUT" ;; esac
failcase drift lock
failcase notools tools
case "$FAILOUT" in *ruff*) ok "B4 notools: names the missing tool" ;; *) bad "B4 notools: the tool is not named" "$FAILOUT" ;; esac
failcase hang restore JNV_LAZYVIM_STEP_CAP=2
# a download step that fails once and then works is tried again and the home is made
out="$(run_home "$W/flaky_mason" "$FX" STUB_MODE=flaky_mason)"
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$(field "$out" HOME)/.complete" ]; } && ok "B4 flaky_mason: a step that failed once is tried again and the home is made" \
  || bad "B4 flaky_mason: a step that failed once is tried again and the home is made" "$out"
case "$FAILOUT" in *"stopped by the 2 s cap"*) ok "B4 hang: the log says the cap stopped it" ;; *) bad "B4 hang: no cap line" "$FAILOUT" ;; esac

# ── B5 stale locks, dead partials, an incomplete home ───
dead_pid() { sh -c 'exit 0' & local p=$!; wait "$p"; echo "$p"; }
B5="$W/base5"
mkdir -p "$B5"
H5="$B5/$(hash_of "$FX")"
mkdir "$H5.lock"
echo "$(dead_pid)" > "$H5.lock/pid"
out="$(run_home "$B5" "$FX")"
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$H5/.complete" ]; } && ok "B5 a lock whose process is gone is taken over" || bad "B5 a lock whose process is gone is taken over"
case "$out" in *"taking over a stale lock"*) ok "B5 ... and says so" ;; *) bad "B5 no stale lock notice" "$out" ;; esac
{ [ "$(nlines "$B5.stublog")" = 3 ]; } && ok "B5 ... after one bootstrap" || bad "B5 ... after one bootstrap"

B5b="$W/base5b"
mkdir -p "$B5b"
H5b="$B5b/$(hash_of "$FX")"
perl -e 'alarm 60; exec @ARGV' sleep 50 &
SLP=$!
mkdir "$H5b.lock"
echo "$SLP" > "$H5b.lock/pid"
out="$(run_home "$B5b" "$FX" JNV_LAZYVIM_LOCK_STALE=2)"
kill "$SLP" 2>/dev/null
wait "$SLP" 2>/dev/null
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$H5b/.complete" ]; } && ok "B5 a lock whose process lives but shows no sign of life is taken over after the stale time" || bad "B5 a lock whose process lives but shows no sign of life is taken over after the stale time"

B5c="$W/base5c"
mkdir -p "$B5c"
H5c="$B5c/$(hash_of "$FX")"
mkdir -p "$H5c.partial-$(dead_pid)/data" "$H5c/config" "$B5c/other.partial-1"
echo junk > "$H5c/config/junk"
out="$(run_home "$B5c" "$FX")"
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$H5c/.complete" ] && [ ! -e "$H5c/config/junk" ]; } && ok "B5 a home with no .complete is replaced whole" || bad "B5 a home with no .complete is replaced whole"
{ [ -z "$(ls "$B5c" | grep "^$(basename "$H5c").partial-")" ]; } && ok "B5 a partial dir of a dead process is removed" || bad "B5 a partial dir of a dead process is removed"
{ [ -d "$B5c/other.partial-1" ]; } && ok "B5 a dir of another name is left alone" || bad "B5 a dir of another name is left alone"

# ── B6 two calls at once ────────────────────────────────
B6="$W/base6"
mkdir -p "$B6"
( run_home "$B6" "$FX" STUB_SLEEP=1 > "$W/b6a.out" ) &
PA=$!
( run_home "$B6" "$FX" STUB_SLEEP=1 > "$W/b6b.out" ) &
PB=$!
wait "$PA"
wait "$PB"
{ [ "$(field "$(cat "$W/b6a.out")" RC)" = 0 ] && [ "$(field "$(cat "$W/b6b.out")" RC)" = 0 ] && [ "$(field "$(cat "$W/b6a.out")" HOME)" = "$(field "$(cat "$W/b6b.out")" HOME)" ] && [ -f "$(field "$(cat "$W/b6a.out")" HOME)/.complete" ]; } && ok "B6 both calls succeed with the same home" || bad "B6 both calls succeed with the same home"
{ [ "$(nlines "$B6.stublog")" = 3 ]; } && ok "B6 together they made one bootstrap (three steps)" || bad "B6 together they made one bootstrap (three steps)"
{ [ -z "$(leftovers "$B6")" ]; } && ok "B6 nothing is left over" || bad "B6 nothing is left over"

# ── B7 stopped in a step ────────────────────────────────
B7="$W/base7"
mkdir -p "$B7"
rm -f "$B7.stublog" "$B7.stubpid"
env JNV_LAZYVIM_DIR="$B7" JNV_LAZYVIM_FIXTURE="$FX" JNV_LAZYVIM_NVIM="$W/stub/nvim" STUB_MODE=hang \
  STUB_LOG="$B7.stublog" STUB_ARGS="$B7.stubargs" STUB_PID="$B7.stubpid" STUB_TPL="$TPL" \
  perl -e 'alarm 90; exec @ARGV' bash -c 'source "$1"; jnv_lazyvim_home; echo "RC=$?"' _ "$LIB" > "$W/b7.out" 2>&1 &
P7=$!
# the stand-in of every step writes its pid; the one to wait for is the hanging restore step's, so
# poll until the pid in the file is of a process that lives (the install step's has ended by then)
i=0
SP=""
while [ "$i" -lt 300 ]; do
  grep -q 'Lazy! restore' "$B7.stublog" 2>/dev/null && SP="$(cat "$B7.stubpid" 2>/dev/null)"
  [ -n "$SP" ] && kill -0 "$SP" 2>/dev/null && break
  sleep 0.1
  i=$((i + 1))
done
{ [ -n "$SP" ] && kill -0 "$SP" 2>/dev/null; } && ok "B7 the step is running" || bad "B7 the step is running"
{ [ -n "$(ls "$B7" | grep '\.partial-')" ] && [ -n "$(ls "$B7" | grep '\.lock$')" ]; } && ok "B7 ... in a partial dir under a lock" || bad "B7 ... in a partial dir under a lock"
kill -TERM "$P7" 2>/dev/null
wait "$P7" 2>/dev/null
i=0
while [ -n "$SP" ] && kill -0 "$SP" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
{ [ -z "$SP" ] || ! kill -0 "$SP" 2>/dev/null; } && ok "B7 the step's process is stopped" || bad "B7 the step's process is stopped"
{ [ -z "$(leftovers "$B7")" ]; } && ok "B7 no partial dir and no lock are left" || bad "B7 no partial dir and no lock are left"
out="$(run_home "$B7" "$FX")"
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$(field "$out" HOME)/.complete" ]; } && ok "B7 the next call succeeds" || bad "B7 the next call succeeds"

# ── B8 blink.cmp ────────────────────────────────────────
FXB="$W/fxb"
mk_fixture "$FXB" blink blink
B8="$W/base8"
out="$(run_home "$B8" "$FXB")"
{ [ "$(field "$out" RC)" = 0 ] && [ -f "$(field "$out" HOME)/.complete" ]; } && ok "B8 a lockfile with blink.cmp: the bootstrap succeeds" || bad "B8 a lockfile with blink.cmp: the bootstrap fails" "$out"
{ [ "$(nlines "$B8.stublog")" = 4 ]; } && ok "B8 ... in four steps" || bad "B8 ... in four steps" "$(cat "$B8.stublog")"
l4="$(sed -n 4p "$B8.stublog")"
case "$l4" in "--headless|+Lazy! load blink.cmp|+lua "*"|+qa| "*) ok "B8 the fourth step loads blink.cmp and waits for its library" ;; *) bad "B8 step 4" "$l4" ;; esac
{ [ -s "$(field "$out" HOME)/data/nvim/lazy/blink.cmp/target/release/version" ]; } && ok "B8 the library's version file is in the home" || bad "B8 no version file in the home"
failcase_blink() {
  local base="$W/fail_noblink" out
  out="$(run_home "$base" "$FXB" STUB_MODE=noblink)"
  { [ "$(field "$out" RC)" = 1 ]; } && ok "B8 noblink: rc 1" || bad "B8 noblink: rc 1" "$out"
  case "$out" in *"FAIL lazyvim bootstrap: blink"*) ok "B8 noblink: says FAIL lazyvim bootstrap: blink" ;; *) bad "B8 noblink: the FAIL line" "$out" ;; esac
  { [ ! -e "$base/$(hash_of "$FXB")" ] && [ -z "$(leftovers "$base")" ]; } && ok "B8 noblink: nothing is left" || bad "B8 noblink: something is left"
}
failcase_blink

# ── B9 a home is used only when it is whole where it is ─
# Each case makes a complete home of the blink fixture in a base of its own, changes it in one
# way (a copy of a home that a tool made without some of its dirs, or a move), then calls again:
# the call must not trust the .complete file, must bootstrap again (four more steps of the
# stand-in) and leave a home that is whole, which the call after takes at once with no nvim.
b9_fresh() { # NAME: sets B9B (the base) and B9H (its complete home)
  local out
  B9B="$W/b9_$1"
  out="$(run_home "$B9B" "$FXB")"
  B9H="$(field "$out" HOME)"
  { [ "$(field "$out" RC)" = 0 ] && [ -f "$B9H/.complete" ]; } || bad "B9 $1: the first bootstrap" "$out"
}
b9_healed() { # NAME BASE: the call on BASE after the change
  local name="$1" base="$2" before out h lib
  before="$(nlines "$base.stublog")"
  out="$(run_home "$base" "$FXB")"
  h="$(field "$out" HOME)"
  { [ "$(field "$out" RC)" = 0 ] && [ "$(nlines "$base.stublog")" = $((before + 4)) ]; } \
    && ok "B9 $name: the call does not trust .complete and bootstraps again" \
    || bad "B9 $name: the call trusted the home" "steps before $before, after $(nlines "$base.stublog"); $out"
  lib="$h/data/nvim/lazy/blink.cmp/target/release/libblink_cmp_fuzzy.so"
  { [ -f "$h/.complete" ] && [ -d "$h/data/nvim/lazy/alpha/.git" ] && [ -d "$h/data/nvim/lazy/lazy.nvim/.git" ] \
    && [ "$(git -C "$h/data/nvim/lazy/alpha" rev-parse HEAD)" = "$SHA" ] \
    && [ -L "$h/data/nvim/mason/bin/pyright" ] && [ -x "$h/data/nvim/mason/bin/pyright" ] \
    && [ -x "$h/data/nvim/mason/bin/pyright-langserver" ] && [ -f "$lib" ]; } \
    && ok "B9 $name: ... and the new home is whole (git dirs, pins, tools that resolve, the library)" \
    || bad "B9 $name: the home after the call is not whole" "$h"
  out="$(run_home "$base" "$FXB" JNV_LAZYVIM_NVIM="$W/stub/no-such-nvim")"
  { [ "$(field "$out" RC)" = 0 ] && [ "$(field "$out" HOME)" = "$h" ] && [ "$(nlines "$base.stublog")" = $((before + 4)) ]; } \
    && ok "B9 $name: ... which the next call takes at once" || bad "B9 $name: the next call" "$out"
}
# a whole home of the blink fixture is taken at once
b9_fresh whole
out="$(run_home "$B9B" "$FXB" JNV_LAZYVIM_NVIM="$W/stub/no-such-nvim")"
{ [ "$(field "$out" RC)" = 0 ] && [ "$(field "$out" HOME)" = "$B9H" ] && [ "$(nlines "$B9B.stublog")" = 4 ]; } \
  && ok "B9 whole: a whole home (blink fixture) is taken at once with no nvim" || bad "B9 whole: a whole home was not taken" "$out"
# (1) the plugins without their git dirs
b9_fresh gitless
find "$B9H/data/nvim/lazy" -name .git -prune -exec rm -rf {} +
b9_healed "plugins without their .git" "$B9B"
# (2) mason's packages without their node_modules: the links under mason/bin are dead
b9_fresh nodemods
find "$B9H/data/nvim/mason/packages" -name node_modules -prune -exec rm -rf {} +
b9_healed "mason's packages without node_modules" "$B9B"
# (2b) the links under mason/bin followed by the copy: plain files that run outside their package
b9_fresh linksfollowed
for t in "$B9H"/data/nvim/mason/bin/*; do cp "$t" "$t.copy" && rm -f "$t" && mv "$t.copy" "$t"; done
b9_healed "mason/bin links copied as plain files" "$B9B"
# (3) blink.cmp without its target dir: no fuzzy library
b9_fresh notarget
rm -rf "$B9H/data/nvim/lazy/blink.cmp/target"
b9_healed "blink.cmp without target" "$B9B"
# (4) the whole base moved elsewhere, nothing left out: .complete names the dir the home was made at
b9_fresh moved
mv "$B9B" "$B9B-moved"
b9_healed "the base moved" "$B9B-moved"
# (5) what a merge of a feature copy does: every file copied into another tree as shutil.copy2
# copies it (links followed), with .git, target, node_modules and __pycache__ left out
b9_fresh merged
python3 -I -c '
import os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
skip = {".git", "target", "node_modules", "__pycache__"}
for d, dirs, fs in os.walk(src):
    dirs[:] = [x for x in dirs if x not in skip]
    for f in fs:
        s = os.path.join(d, f)
        o = os.path.join(dst, os.path.relpath(s, src))
        os.makedirs(os.path.dirname(o), exist_ok=True)
        if os.path.exists(s):
            shutil.copy2(s, o)
' "$B9B" "$B9B-merged"
b9_healed "a merge-style copy into another tree" "$B9B-merged"
# (6) two calls at once on a home that is not whole make one bootstrap between them
b9_fresh twocalls
rm -rf "$B9H/data/nvim/lazy/blink.cmp/target"
( run_home "$B9B" "$FXB" STUB_SLEEP=1 > "$W/b9a.out" ) &
PA=$!
( run_home "$B9B" "$FXB" STUB_SLEEP=1 > "$W/b9b.out" ) &
PB=$!
wait "$PA"
wait "$PB"
A9="$(cat "$W/b9a.out")"
B9o="$(cat "$W/b9b.out")"
{ [ "$(field "$A9" RC)" = 0 ] && [ "$(field "$B9o" RC)" = 0 ] && [ "$(field "$A9" HOME)" = "$B9H" ] && [ "$(field "$B9o" HOME)" = "$B9H" ] \
  && [ "$(nlines "$B9B.stublog")" = 8 ] && [ -f "$B9H/data/nvim/lazy/blink.cmp/target/release/libblink_cmp_fuzzy.so" ] && [ -z "$(leftovers "$B9B")" ]; } \
  && ok "B9 two calls at once on a home that is not whole: one bootstrap, both get the whole home" \
  || bad "B9 two calls at once on a home that is not whole" "steps $(nlines "$B9B.stublog"); $A9 / $B9o"

# ── B10 pins: a plugin dir with no git dir inside another repo ──
# git run in such a dir answers for the repo around it; the check must say the plugin has no git dir
OUTER="$W/outer"
mkdir -p "$OUTER/lazy/alpha"
git -C "$OUTER" init -q
echo z > "$OUTER/z.txt"
git -C "$OUTER" add z.txt
git -C "$OUTER" -c user.name=t -c user.email=t@t commit -q -m outer
OHEAD="$(git -C "$OUTER" rev-parse HEAD)"
printf '{\n  "alpha": { "branch": "main", "commit": "%s" }\n}\n' "$SHA" > "$OUTER/lock.json"
out="$(python3 -I "$PYH" pins "$OUTER/lock.json" "$OUTER/lazy" 2>&1)"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "alpha has no git dir" && ! printf '%s' "$out" | grep -q "$OHEAD"; } \
  && ok "B10 pins names a plugin with no git dir, not the commit of the repo around it" || bad "B10 pins on a plugin with no git dir" "$out"

# ── W1 the verdict of the check on made-up marks and spawn logs ──
WD="$W/watch"
mkdir -p "$WD"
# now_plus SECONDS: an epoch time
T0="$(python3 -I -c 'import time; print("%.6f" % time.time())')"
tp() { python3 -I -c 'import sys; print("%.6f" % (float(sys.argv[1]) + float(sys.argv[2])))' "$T0" "$1"; }
# mk_marks FILE [VERYLAZY_OFFSET] [OFFLINE_TEXT] [with_lazyload] [with_quit]
mk_marks() {
  {
    echo "t0 $T0"
    echo "vimenter $(tp 0.05)"
    [ "${2-0.1}" = none ] || echo "verylazy $(tp "${2:-0.1}")"
    [ "${4-yes}" = no ] || echo "lazyload_jupynvim $(tp 0.06)"
    echo "offline $(tp 0.1) ${3:-ok}"
    [ "${5-yes}" = no ] || echo "quit $(tp 2.7)"
  } > "$1"
}
# run_watch MARKS SPAWNS: the verdict, with no process under the root (this shell's own pid has no child that matters)
run_watch() { python3 -I "$PYH" watch --root "$$" --marks "$1" --spawns "$2" --limit 5 2>&1; }
SP="$WD/spawns"
: > "$SP"
mk_marks "$WD/m1"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 0 ] && printf '%s' "$out" | grep -q "no git, curl, wget"; } && ok "W1 a clean start passes" || bad "W1 a clean start" "$out"
mk_marks "$WD/m1"
for tool in git curl wget npm tree-sitter cc; do
  echo "$tool $(tp 1.0) fetch something" > "$SP"
  out="$(run_watch "$WD/m1" "$SP")"; rc=$?
  { [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "FAIL.*ran before 2 s after VeryLazy: $tool "; } && ok "W1 a $tool spawn 0.9 s after VeryLazy fails" || bad "W1 a $tool spawn" "$out"
done
echo "git $(tp 2.5) late" > "$SP"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 0 ]; } && ok "W1 a git spawn 2.4 s after VeryLazy is outside the window" || bad "W1 a late git spawn" "$out"
echo "git $(tp 0.05) before-verylazy" > "$SP"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 1 ]; } && ok "W1 a git spawn before VeryLazy fails" || bad "W1 an early git spawn" "$out"
echo "node $(tp 1.0) /m/packages/pyright/node_modules/.bin/pyright-langserver.js --stdio" > "$SP"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 0 ]; } && ok "W1 a node that is a language server is no spawn of the kind" || bad "W1 an LSP node" "$out"
echo "node $(tp 1.0) /m/build.js --fetch" > "$SP"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "ran before 2 s after VeryLazy: node "; } && ok "W1 a node that is no language server fails" || bad "W1 a plain node" "$out"
echo "rg $(tp 1.0) todo" > "$SP"
out="$(run_watch "$WD/m1" "$SP")"; rc=$?
{ [ "$rc" = 0 ]; } && ok "W1 a process that is no such tool is no spawn of the kind" || bad "W1 an rg spawn" "$out"
: > "$SP"
mk_marks "$WD/m2" none
out="$(run_watch "$WD/m2" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "VeryLazy was not reached"; } && ok "W1 no VeryLazy fails" || bad "W1 no VeryLazy" "$out"
mk_marks "$WD/m3" 10.5
out="$(run_watch "$WD/m3" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "VeryLazy came 10"; } && ok "W1 VeryLazy 10.5 s after the start fails" || bad "W1 a late VeryLazy" "$out"
mk_marks "$WD/m4" 0.1 "mason.nvim would install stylua" 
out="$(run_watch "$WD/m4" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "not offline: mason.nvim would install stylua"; } && ok "W1 options that would install something fail, named" || bad "W1 not offline" "$out"
mk_marks "$WD/m5" 0.1 ok no
out="$(run_watch "$WD/m5" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "jupynvim did not load"; } && ok "W1 jupynvim not loaded before VeryLazy fails" || bad "W1 jupynvim not loaded" "$out"
mk_marks "$WD/m6" 0.1 ok yes no
out="$(run_watch "$WD/m6" "$SP")"; rc=$?
{ [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "did not quit by itself"; } && ok "W1 a Neovim that does not quit fails" || bad "W1 no quit" "$out"

# ── W2 the sampler and the shims ────────────────────────
mk_marks "$WD/m7" 0.1 ok yes no
rm -f "$WD/m7"
{ echo "t0 $(python3 -I -c 'import time; print("%.6f" % time.time())')"; } > "$WD/m7"
T7="$(sed -n 's/^t0 //p' "$WD/m7")"
{
  echo "vimenter $T7"; echo "verylazy $T7"; echo "lazyload_jupynvim $T7"; echo "offline $T7 ok"
} >> "$WD/m7"
: > "$SP"
# a root shell that starts a "git" 0.3 s into the watch: an executable under the name git
sh -c 'sleep 0.3; perl -e '"'"'exec {"/bin/sleep"} "git", "5"'"'"'' &
ROOT=$!
out="$(python3 -I "$PYH" watch --root "$ROOT" --marks "$WD/m7" --spawns "$SP" --limit 3 2>&1)"
wait "$ROOT" 2>/dev/null
{ printf '%s' "$out" | grep -q "FAIL.*ran before 2 s after VeryLazy: git (pid"; } && ok "W2 the sampler sees a git under the root by its name" || bad "W2 the sampler" "$out"

SH="$WD/shim"
SL="$WD/shim.log"
: > "$SL"
made="$(python3 -I "$PYH" shims "$SH" "$SL")"
case " $made " in *" git "*) ok "W2 the shims include git" ;; *) bad "W2 no git shim" "$made" ;; esac
case " $made " in *" curl "*" cc "*|*" cc "*" curl "*) ok "W2 ... and curl and cc" ;; *) bad "W2 curl and cc shims" "$made" ;; esac
gout="$(PATH="$SH:$PATH" git --version 2>&1)"
case "$gout" in "git version "*) ok "W2 a shim runs the real tool" ;; *) bad "W2 the git shim output" "$gout" ;; esac
{ grep -Eq '^git [0-9]+\.[0-9]+ --version$' "$SL"; } && ok "W2 ... and logs its name, the time and its arguments" || bad "W2 the shim log" "$(cat "$SL")"

if [ "$fails" = 0 ]; then
  echo "ALL LAZYVIM BOOTSTRAP CHECKS PASSED"
  exit 0
fi
echo "$fails LAZYVIM BOOTSTRAP CHECKS FAILED"
exit 1
