#!/bin/sh
# check.sh <logdir> [<row>...]
#
# The Linux runtime check of the web engine helper, run on a macOS or Linux
# machine with Docker: one cross build of jupynvim-web's tests and helper
# (cargo zigbuild for aarch64-unknown-linux-gnu.2.17, the release's glibc
# floor), and of libjupynvim for the Lua runs, then the test executables in
# distribution containers, each as a normal user, twice:
#   trixie          debian:trixie-slim     fake, webkitgtk, wpe, chrome (and the timing budgets of webkitgtk, wpe and chrome), then the Wayland pass: webkitgtk (and its timing budgets), then the headless pass: wpe, and a Wayland session without XWayland, then the Lua run: wpe
#   bookworm        debian:bookworm-slim   fake, webkitgtk, wpe, chrome, then the Wayland pass: webkitgtk
#   jammy           ubuntu:22.04           fake, webkitgtk, wpe, then the Wayland pass: webkitgtk
#   restricted      debian:trixie-slim with Docker's default security: restricted:: --ignored
#   headless-chrome debian:trixie-slim, Chromium and no display server: the headless pass: chrome
#   headless-none   debian:trixie-slim, no engine and no display server: the headless pass: none, then the Lua run: none
# The Lua run (tests/container/web/headless_note.lua, twice) is the plugin seen
# from Neovim 0.11.5 with no display: setup({}) and one render, then the
# result, the note and the notices (RM-10: WPE renders where it is
# installed; with no engine the request fails at once and the note and
# the one notice offer :JupynvimWeb install). Neovim is the release's
# nvim-linux-arm64.tar.gz, checked against the SHA-256 its release publishes
# before it is unpacked into the log dir and mounted read-only;
# JNV_LINUX_NVIM names a folder holding the tarball and the release's
# shasum.txt or its GitHub record, release.json (else they are fetched into
# the log dir).
# In the trixie, bookworm and jammy rows the container's only name server
# is tests/container/web/resolver.pl (run.sh, JNV_DNS=1), which logs every
# name asked: each of the row's engines but fake must print its E45 line
# with that observer, "E45 <engine> DNS observed (resolver): view 0,
# render 0, control <k>" with k at least 1, in <row>/e45-<engine>.log.
# No test asks a name outside .jnvdns.test, so every other name in the
# resolver's log (<row>/dns.log) is an engine's own lookup and fails the
# row: "row <row>: names no test asked: <name> x<count>".
# The Wayland pass (run.sh, JNV_WAYLAND_ENGINES) is a Wayland session
# without XWayland: every webkitgtk:: case of the engine suite once (and in
# the trixie row webkitgtk's timing budgets), with no xvfb-run, DISPLAY
# unset and WAYLAND_DISPLAY=wayland-0 in the user's runtime dir, where a
# listener stands in for the session's compositor: the row fails unless
# the pass ran and passed tests and the listener saw 0 connections (B31,
# <row>/wayland-listener.log), E1 passed once more with WAYLAND_SOCKET=97
# inherited (<row>/wayland-socket-webkitgtk.log) and WebKitGTK's precise
# pointer was a GdkWaylandDevice there; under xvfb-run it must be a
# GdkX11DeviceCore (<row>/e01-webkitgtk.log). The headless pass runs the engine suite's
# headless::auto_without_a_display twice with no display at all
# (core/web/tests/engines.rs, JNV_WEB_HEADLESS_EXPECT); in the trixie row
# each run is followed by headless::wayland_only_picks_webkitgtk
# (WAYLAND_DISPLAY only, WebKitGTK installed) and by
# headless::forwarded_x_is_never_drawn_on (DISPLAY=localhost:<n>.0, an X
# display forwarded by ssh, where a listener counts connections: WebKitGTK
# draws on displays of the helper's own and nothing connects). Every
# row but restricted gets --security-opt seccomp=unconfined and
# systempaths=unconfined, the least the browser sandbox (bubblewrap) needs
# in a container; the restricted row runs without them, where the sandbox
# cannot start. The working tree is mounted read-only at its own path (the
# test executables name their files by it) and its core/target writable
# (with --mount: Docker Desktop's -v did not mount this tree at its own path
# when a second mount was nested in it). Each container has an init that
# reaps orphans, as every host has: a helper's engine processes are its
# grandchildren and outlive it for a moment.
# While a row runs, a sampler on the host writes the host's load every 2 s
# into <row>/host-load as "<load1> <ncpu>" (a whole file each time), which
# run.sh names to every test run as JNV_HOST_LOAD: the tests read each
# wall-clock limit by the larger of the container's load and the host's
# (core/web/tests/support/mod.rs, load_factor_now). The sampler stops with
# the row.
#
# Environment: CARGO_ZIGBUILD (default: cargo zigbuild) is the build command
# prefix. Never starts Docker: when `docker info` does not answer it stops.
# Fails when a row fails, when the restricted row ran no test, when a
# headless pass ran no test (or the Wayland or forwarded X test not exactly
# one), when a
# Wayland pass ran no test, failed or saw a connection to the session's
# socket, when E1 with an inherited WAYLAND_SOCKET failed, when WebKitGTK's
# precise pointer is not its backend's device type in either pass, when a
# Lua run did not pass twice, when an engine row's E45 line names no
# resolver or no control lookup, when a row's resolver was asked a name no
# test asks, when a jnv-w3web container is left, or when a
# file of the tree outside core/target changed. Each run needs a log dir of its own (a row's folder
# is never overwritten).
set -u
here=$(cd "$(dirname "$0")" && pwd)
wc=$(cd "$here/../../.." && pwd)
logdir=${1:?usage: check.sh <logdir> [row...]}
shift
rows=${*:-"trixie bookworm jammy restricted headless-chrome headless-none"}
mkdir -p "$logdir"
logdir=$(cd "$logdir" && pwd)
fail=0
say() { echo "check.sh: $*" | tee -a "$logdir/check.txt"; }
cap() { perl -e 'alarm shift; exec @ARGV' "$@"; }
# The host's load sampler for one row: "<load1> <ncpu>" into the file $1
# every 2 s, written to a new file renamed over the old one, so a reader
# never sees half a line. Started in the background, capped at 2 h; its pid
# in $hostp.
host_sampler() {
  perl -e 'alarm 7200; exec @ARGV' sh -c '
    while :; do
      if [ -r /proc/loadavg ]; then
        l=$(cut -d" " -f1 /proc/loadavg); n=$(getconf _NPROCESSORS_ONLN)
      else
        l=$(sysctl -n vm.loadavg | awk "{ print \$2 }"); n=$(sysctl -n hw.logicalcpu)
      fi
      echo "$l $n" > "$1.new" && mv -f "$1.new" "$1"
      sleep 2
    done' sh "$1" > /dev/null 2>&1 &
  hostp=$!
}

if ! cap 30 docker info > "$logdir/docker-info.txt" 2>&1; then
  say "docker info does not answer: start Docker first (this check never starts it)"
  exit 2
fi

manifest() {
  # Every file of the tree outside core/target with its size and mtime.
  (cd "$wc" && find . -path ./core/target -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do
    if stat -c '%s %Y' "$f" > /dev/null 2>&1; then
      printf '%s %s\n' "$(stat -c '%s %Y' "$f")" "$f"
    else
      printf '%s %s\n' "$(stat -f '%z %m' "$f")" "$f"
    fi
  done)
}
manifest > "$logdir/tree-before.txt"
git -C "$wc" status --porcelain > "$logdir/git-status-before.txt" 2>&1

# One build for every row.
zb=${CARGO_ZIGBUILD:-cargo zigbuild}
(cd "$wc/core" && cap 3600 $zb --release -p jupynvim-web --tests --bins --target aarch64-unknown-linux-gnu.2.17 --message-format=json) \
  > "$logdir/build.json" 2> "$logdir/build.log"
rc=$?
if [ "$rc" -ne 0 ]; then
  say "the cross build failed (rc $rc): $logdir/build.log"
  exit 1
fi
python3 -I -c '
import json, sys
for line in open(sys.argv[1]):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if m.get("reason") == "compiler-artifact" and (m.get("profile") or {}).get("test") and m.get("executable"):
        print(m["executable"])
' "$logdir/build.json" > "$logdir/tests.txt"
if [ ! -s "$logdir/tests.txt" ]; then
  say "the build listed no test executable"
  exit 1
fi
say "test executables: $(wc -l < "$logdir/tests.txt" | tr -d ' ')"
# The library the Lua runs load (the release's glibc floor too).
(cd "$wc/core" && cap 3600 $zb --release -p libjupynvim --target aarch64-unknown-linux-gnu.2.17) >> "$logdir/build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -f "$wc/core/target/aarch64-unknown-linux-gnu/release/libjupynvim.so" ]; then
  say "the library's cross build failed (rc $rc): $logdir/build.log"
  exit 1
fi

# Neovim for the Lua runs, checked before it is unpacked against the
# SHA-256 its release publishes: the release's shasum.txt when it has one,
# else the asset's digest in the release's record on GitHub (v0.11.5 has
# no shasum.txt; GitHub keeps a SHA-256 of every asset).
nvim_ver=v0.11.5
nvim_tar=nvim-linux-arm64.tar.gz
nvim_src=${JNV_LINUX_NVIM:-$logdir/nvim-dist}
mkdir -p "$nvim_src"
fetch_to() {
  # fetch_to <file> <url>: into <file>, whole or not at all
  cap 600 curl --proto '=https' --proto-redir '=https' -fsSL -o "$1.part" "$2" >> "$logdir/nvim-fetch.log" 2>&1 \
    && mv "$1.part" "$1"
}
if [ ! -f "$nvim_src/$nvim_tar" ] && ! fetch_to "$nvim_src/$nvim_tar" "https://github.com/neovim/neovim/releases/download/$nvim_ver/$nvim_tar"; then
  say "cannot fetch Neovim $nvim_ver's $nvim_tar: $logdir/nvim-fetch.log"
  exit 1
fi
if [ ! -f "$nvim_src/shasum.txt" ] && [ ! -f "$nvim_src/release.json" ]; then
  fetch_to "$nvim_src/shasum.txt" "https://github.com/neovim/neovim/releases/download/$nvim_ver/shasum.txt" \
    || fetch_to "$nvim_src/release.json" "https://api.github.com/repos/neovim/neovim/releases/tags/$nvim_ver" \
    || { say "cannot fetch Neovim $nvim_ver's checksum (no shasum.txt, no release record): $logdir/nvim-fetch.log"; exit 1; }
fi
if [ -f "$nvim_src/shasum.txt" ]; then
  nvim_from=shasum.txt
  nvim_want=$(awk -v f="$nvim_tar" '$2 == f || $2 == "*" f { print $1 }' "$nvim_src/shasum.txt")
else
  nvim_from="the release record's digest"
  nvim_want=$(python3 -I -c '
import json, sys
for a in json.load(open(sys.argv[1])).get("assets", []):
    d = a.get("digest") or ""
    if a.get("name") == sys.argv[2] and d.startswith("sha256:"):
        print(d[7:])
' "$nvim_src/release.json" "$nvim_tar")
fi
nvim_got=$( (shasum -a 256 "$nvim_src/$nvim_tar" 2>/dev/null || sha256sum "$nvim_src/$nvim_tar") | awk '{ print $1 }')
if [ -z "$nvim_want" ] || [ "$nvim_want" != "$nvim_got" ]; then
  say "Neovim $nvim_ver's $nvim_tar does not match $nvim_from (want ${nvim_want:-none}, got $nvim_got)"
  exit 1
fi
say "Neovim $nvim_ver $nvim_tar: SHA-256 $nvim_got matches $nvim_from"
mkdir "$logdir/nvim" && tar -xzf "$nvim_src/$nvim_tar" -C "$logdir/nvim" || { say "cannot unpack $nvim_tar"; exit 1; }
nvim_dir=$logdir/nvim/nvim-linux-arm64
if [ ! -x "$nvim_dir/bin/nvim" ]; then
  say "no bin/nvim in $nvim_tar"
  exit 1
fi

trixie_pkgs="libwebkit2gtk-4.1-0 libwpewebkit-2.0-1 libwpebackend-fdo-1.0-1 chromium"
for row in $rows; do
  headless=""; only=0; wayland=0; lua=""; dns=0; wl=""; wl_timing=""
  case "$row" in
    trixie) image=debian:trixie-slim; engines=fake,webkitgtk,wpe,chrome; pkgs=$trixie_pkgs; opts=1; filter=""; timing=webkitgtk,wpe,chrome; headless=wpe; wayland=1; lua=wpe; dns=1; wl=webkitgtk; wl_timing=webkitgtk ;;
    bookworm) image=debian:bookworm-slim; engines=fake,webkitgtk,wpe,chrome; pkgs="libwebkit2gtk-4.1-0 libwpewebkit-1.1-0 libwpebackend-fdo-1.0-1 chromium"; opts=1; filter=""; timing=""; dns=1; wl=webkitgtk ;;
    jammy) image=ubuntu:22.04; engines=fake,webkitgtk,wpe; pkgs="libwebkit2gtk-4.0-37 libwpewebkit-1.0-3 libwpebackend-fdo-1.0-1"; opts=1; filter=""; timing=""; dns=1; wl=webkitgtk ;;
    restricted) image=debian:trixie-slim; engines=fake,webkitgtk,wpe,chrome; pkgs=$trixie_pkgs; opts=0; filter="restricted:: --ignored"; timing="" ;;
    headless-chrome) image=debian:trixie-slim; engines=-; pkgs=chromium; opts=1; filter=""; timing=""; headless=chrome; only=1 ;;
    headless-none) image=debian:trixie-slim; engines=-; pkgs=""; opts=1; filter=""; timing=""; headless=none; only=1; lua=none ;;
    *) say "unknown row $row"; fail=1; continue ;;
  esac
  name=jnv-w3web-$row
  docker rm -f "$name" > /dev/null 2>&1
  if [ -e "$logdir/$row" ]; then
    say "row $row: $logdir/$row exists; give a new log dir"
    fail=1
    continue
  fi
  set --
  if [ "$opts" -eq 1 ]; then
    set -- --security-opt seccomp=unconfined --security-opt systempaths=unconfined
  fi
  say "row $row: $image, engines $engines${filter:+, filter $filter}${wl:+, Wayland pass $wl}${headless:+, headless pass $headless}${lua:+, Lua run $lua}"
  mkdir -p "$logdir/$row"
  host_sampler "$logdir/$row/host-load"
  cap 3600 docker run --rm --init --name "$name" "$@" -e JNV_TIMING_ENGINES="$timing" \
    -e JNV_HEADLESS_EXPECT="$headless" -e JNV_HEADLESS_ONLY="$only" -e JNV_HEADLESS_WAYLAND="$wayland" \
    -e JNV_LUA_EXPECT="$lua" -e JNV_DNS="$dns" -e JNV_WAYLAND_ENGINES="$wl" -e JNV_WAYLAND_TIMING="$wl_timing" \
    --mount "type=bind,src=$wc,dst=$wc,readonly" --mount "type=bind,src=$wc/core/target,dst=$wc/core/target" \
    --mount "type=bind,src=$logdir,dst=$logdir" --mount "type=bind,src=$nvim_dir,dst=/opt/jnv-nvim,readonly" \
    "$image" sh "$wc/tests/container/web/run.sh" "$logdir/$row" "$engines" "$pkgs" $filter > "$logdir/$row.docker.log" 2>&1
  rc=$?
  kill "$hostp" 2> /dev/null
  wait "$hostp" 2> /dev/null
  counts=$(awk '/^end / { next } / rc=0$/ { ok++ } / rc=[1-9]/ { bad++ } END { printf "%d runs passed, %d failed", ok, bad }' "$logdir/$row/summary.txt" 2>/dev/null)
  say "row $row: rc $rc; ${counts:-no summary}"
  [ "$rc" -eq 0 ] || fail=1
  if [ "$row" = restricted ]; then
    ran=$(cat "$logdir/$row"/engines-*-1.log 2>/dev/null | grep -c '^test restricted::sandbox_unavailable_is_a_reason_not_a_crash ... ok')
    if [ "$ran" -lt 1 ]; then
      say "the restricted row ran no passing restricted test"
      fail=1
    fi
  fi
  if [ -n "$headless" ]; then
    for run in 1 2; do
      ran=$(grep -c '^test headless::auto_without_a_display ... ok' "$logdir/$row/headless-$run.log" 2>/dev/null)
      if [ "${ran:-0}" -lt 1 ]; then
        say "row $row: headless pass $run ($headless) ran no passing headless test"
        fail=1
      fi
      if [ "$wayland" -eq 1 ]; then
        ok=$(grep -c '^test headless::wayland_only_picks_webkitgtk ... ok' "$logdir/$row/headless-wayland-$run.log" 2>/dev/null)
        one=$(grep -c '^test result: ok. 1 passed' "$logdir/$row/headless-wayland-$run.log" 2>/dev/null)
        if [ "${ok:-0}" -ne 1 ] || [ "${one:-0}" -ne 1 ]; then
          say "row $row: headless pass $run did not run exactly one passing Wayland test"
          fail=1
        fi
        ok=$(grep -c '^test headless::forwarded_x_is_never_drawn_on ... ok' "$logdir/$row/headless-forwarded-$run.log" 2>/dev/null)
        one=$(grep -c '^test result: ok. 1 passed' "$logdir/$row/headless-forwarded-$run.log" 2>/dev/null)
        if [ "${ok:-0}" -ne 1 ] || [ "${one:-0}" -ne 1 ]; then
          say "row $row: headless pass $run did not run exactly one passing forwarded X test"
          fail=1
        fi
      fi
    done
  fi
  for eng in $(echo "$wl" | tr ',' ' '); do
    # Every case of the engine ran once and passed, with no connection to
    # the session's compositor socket.
    res=$(grep -E '^test result: ' "$logdir/$row/wayland-$eng.log" 2>/dev/null | tail -n 1)
    if ! grep -qx "wayland $eng rc=0" "$logdir/$row/summary.txt" 2>/dev/null || ! echo "$res" | grep -qE '^test result: ok\. [1-9][0-9]* passed; 0 failed'; then
      say "row $row: the Wayland pass of $eng did not pass or ran no test: ${res:-no result} ($logdir/$row/wayland-$eng.log)"
      fail=1
    fi
  done
  for eng in $(echo "$wl" | tr ',' ' '); do
    if ! grep -qx "wayland socket $eng rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
      say "row $row: $eng's E1 did not pass in the Wayland pass with WAYLAND_SOCKET=97 inherited: $logdir/$row/wayland-socket-$eng.log"
      fail=1
    fi
    if [ "$eng" = webkitgtk ] && ! grep -qx "wayland device $eng rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
      dev=$(grep -o 'pointer devices: .*' "$logdir/$row/wayland-socket-$eng.log" 2>/dev/null | head -n 1)
      say "row $row: WebKitGTK's precise pointer is not a GdkWaylandDevice in the Wayland pass: ${dev:-no line} ($logdir/$row/wayland-socket-$eng.log)"
      fail=1
    fi
  done
  case ",$engines," in
    *,webkitgtk,*)
      if [ -z "$filter" ] && ! grep -qx "x11 device webkitgtk rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
        dev=$(grep -o 'pointer devices: .*' "$logdir/$row/e01-webkitgtk.log" 2>/dev/null | head -n 1)
        say "row $row: WebKitGTK's precise pointer is not a GdkX11DeviceCore under xvfb-run: ${dev:-no line} ($logdir/$row/e01-webkitgtk.log)"
        fail=1
      fi
      ;;
  esac
  if [ -n "$wl" ]; then
    if [ -n "$wl_timing" ] && ! grep -qx "wayland timing rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
      say "row $row: the Wayland pass's timing budgets did not hold: $logdir/$row/wayland-timing.log"
      fail=1
    fi
    if ! grep -qx "wayland listener connections 0 rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
      say "row $row: the Wayland pass's listener on the session's compositor socket saw a connection or reported nothing: $(grep '^wayland listener' "$logdir/$row/summary.txt" 2>/dev/null || echo 'no line') ($logdir/$row/wayland-listener.log)"
      fail=1
    fi
  fi
  if [ "$dns" -eq 1 ]; then
    for eng in $(echo "$engines" | tr ',' ' '); do
      [ "$eng" = fake ] && continue
      line=$(grep -E "^E45 $eng DNS observed \(resolver\): " "$logdir/$row/e45-$eng.log" 2>/dev/null | tail -n 1)
      if ! echo "$line" | grep -qE '^E45 [a-z]+ DNS observed \(resolver\): view 0, render 0, control [1-9][0-9]*$'; then
        say "row $row: $eng's E45 line does not show the resolver seeing the control and nothing else: ${line:-none} ($logdir/$row/e45-$eng.log)"
        fail=1
      fi
    done
    # Every name the resolver was asked is one a test asked.
    if [ ! -f "$logdir/$row/dns.log" ]; then
      say "row $row: the resolver left no log ($logdir/$row/dns.log)"
      fail=1
    else
      own=$(awk 'NF >= 2 && $NF !~ /\.jnvdns\.test$/ { n[$NF]++ } END { for (h in n) printf "%s x%d\n", h, n[h] }' "$logdir/$row/dns.log" | LC_ALL=C sort)
      if [ -n "$own" ]; then
        for name in $(echo "$own" | tr ' ' '~'); do
          say "row $row: names no test asked: $(echo "$name" | tr '~' ' ') ($logdir/$row/dns.log)"
        done
        fail=1
      fi
    fi
  fi
  if [ -n "$lua" ]; then
    for run in 1 2; do
      if ! grep -qx "lua $lua run $run rc=0" "$logdir/$row/summary.txt" 2>/dev/null; then
        say "row $row: Lua run $run ($lua) did not pass: $logdir/$row/lua-$run.log"
        fail=1
      fi
    done
  fi
done

left=$(docker ps -a --filter name=jnv-w3web --format '{{.Names}}')
if [ -n "$left" ]; then
  say "containers left: $left"
  fail=1
fi
manifest > "$logdir/tree-after.txt"
git -C "$wc" status --porcelain > "$logdir/git-status-after.txt" 2>&1
if ! cmp -s "$logdir/tree-before.txt" "$logdir/tree-after.txt"; then
  say "files outside core/target changed:"
  diff "$logdir/tree-before.txt" "$logdir/tree-after.txt" | head -20 | tee -a "$logdir/check.txt"
  fail=1
fi
if [ "$fail" -eq 0 ]; then
  say "every row passed"
else
  say "FAILED"
fi
exit $fail
