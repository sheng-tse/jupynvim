#!/bin/sh
# run.sh <outdir> <engines> <packages> [<filter>...]
#
# Runs inside one distribution container that tests/container/web/check.sh
# starts, with the working tree mounted read-only at its own path (and its
# core/target writable): installs the distribution's packages, makes a
# normal user, and runs every test executable listed in <outdir>/../tests.txt
# twice as that user under xvfb-run, with JNV_WEB_ENGINES=<engines> and the
# filter given (for example "restricted:: --ignored"); <engines> "-" runs
# none of them. Each run's output goes to <outdir>/<executable>-<run>.log
# and its exit status to <outdir>/summary.txt. The timing program
# (harness = false, it takes no filter) runs only when JNV_TIMING_ENGINES
# names its engines, once, into <outdir>/timing.log. JNV_HEADLESS_EXPECT
# (wpe, chrome or none) adds the headless pass: the engine suite's
# `headless::auto_without_a_display` twice with no display at all (no
# xvfb-run, DISPLAY and WAYLAND_DISPLAY unset), into
# <outdir>/headless-<run>.log; with JNV_HEADLESS_WAYLAND=1 each run is
# followed by `headless::wayland_only_picks_webkitgtk` (a Wayland session
# without XWayland), into <outdir>/headless-wayland-<run>.log, and by
# `headless::forwarded_x_is_never_drawn_on` (an X display forwarded by ssh,
# DISPLAY=localhost:<n>.0, that nothing may connect to), into
# <outdir>/headless-forwarded-<run>.log.
# JNV_WAYLAND_ENGINES (webkitgtk) adds the Wayland pass, a Wayland session
# without XWayland: each named engine's cases of the engine suite
# (`<engine>::`) once, and the timing program for the engines
# JNV_WAYLAND_TIMING names, with no xvfb-run, DISPLAY unset,
# WAYLAND_DISPLAY=wayland-0 and XDG_RUNTIME_DIR the user's own 0700 dir
# (/run/user/<uid>), into <outdir>/wayland-<engine>.log and
# <outdir>/wayland-timing.log. A listener (as root, capped at an hour)
# stands in for the session's compositor on $XDG_RUNTIME_DIR/wayland-0 and
# logs a line "connection <epoch secs>" for each connection into
# <outdir>/wayland-listener.log; the summary gets "wayland listener
# connections <n> rc=<0 if n is 0>". The engine must never connect to it.
# The pass then runs each named engine's E1 once more with WAYLAND_SOCKET=97
# in its environment (a descriptor that is not open, which libwayland-client
# would take before any display name), with its output, into
# <outdir>/wayland-socket-<engine>.log: "wayland socket <engine> rc=<rc>".
# WebKitGTK's E1 prints the GDK types of its pointer devices: the precise
# pointer (the source of its wheels) must be a GdkWaylandDevice there
# ("wayland device webkitgtk rc=<0 or 1>"), and a GdkX11DeviceCore under
# xvfb-run, where, with no filter given, WebKitGTK's E1 runs once more with
# its output into <outdir>/e01-webkitgtk.log ("x11 device webkitgtk
# rc=<0 or 1>").
# JNV_HEADLESS_ONLY=1 installs the common packages without xvfb and xauth.
# Unless JNV_DNS=0, once the packages are in, the container's only name
# server is tests/container/web/resolver.pl (as root, on 127.0.0.1, ended at
# the end), which answers every name NXDOMAIN and logs each one into
# <outdir>/dns.log, named to every test run as JNV_DNS_LOG; then, with no
# filter given, E45 (a page without the network asks no name) runs once
# more for each engine but fake, with its output, into
# <outdir>/e45-<engine>.log, so its observer line can be checked.
# When <outdir>/host-load exists (check.sh's sampler of the host's load),
# every test run gets JNV_HOST_LOAD naming it.
# JNV_LUA_EXPECT (wpe or none) adds the Lua run, twice:
# tests/container/web/headless_note.lua in the Neovim mounted at /opt/jnv-nvim,
# as the normal user with no display, the library and the helper of the
# cross build, XDG_* under <outdir>/lua-<run>, into <outdir>/lua-<run>.log
# and <outdir>/lua-<run>/note.json; it runs in <outdir>/lua-<run>.
# Writes only under <outdir>, core/target and the container's own temp dir.
set -u
out=$1
engines=$2
packages=$3
shift 3
filter="$*"
here=$(cd "$(dirname "$0")" && pwd)
wc=$(cd "$here/../../.." && pwd)
tests=$(dirname "$out")/tests.txt
mkdir -p "$out"
: > "$out/summary.txt"
note() { echo "$*" >> "$out/summary.txt"; }

export DEBIAN_FRONTEND=noninteractive
common="bubblewrap fonts-dejavu-core libegl-mesa0 libgl1-mesa-dri ca-certificates procps"
[ "${JNV_HEADLESS_ONLY:-0}" = 1 ] || common="xvfb xauth $common"
if ! { apt-get update && apt-get install -y --no-install-recommends $packages $common; } > "$out/apt.log" 2>&1; then
  note "apt rc=1"
  exit 1
fi
dpkg -l | grep -E 'webkit|wpe|chromium|libgtk-3' > "$out/packages.txt" 2>&1
useradd -m jnv
chromium=/usr/bin/chromium
[ -x "$chromium" ] || chromium=

# The host's load (check.sh's sampler rewrites <outdir>/host-load every
# 2 s): every test run reads its wall-clock limits by it too.
hostenv=
[ -e "$out/host-load" ] && hostenv="JNV_HOST_LOAD='$out/host-load'"

dnsenv=
resolver=
if [ "${JNV_DNS:-1}" != 0 ]; then
  : > "$out/dns.log" && chmod 0644 "$out/dns.log"
  echo "nameserver 127.0.0.1" > /etc/resolv.conf
  perl "$here/resolver.pl" "$out/dns.log" > "$out/resolver.log" 2>&1 &
  resolver=$!
  dnsenv="JNV_DNS_LOG='$out/dns.log'"
fi
# What every test run gets in its environment.
runenv="$dnsenv $hostenv"

run_as_jnv() {
  # $1: the log file; the rest: the command, run in core/web as jnv.
  log=$1
  shift
  su jnv -s /bin/sh -c "cd '$wc/core/web' && xvfb-run -a -s '-screen 0 1280x1024x24' env JNV_WEB_ENGINES='$engines' JUPYNVIM_CHROME='$chromium' $runenv $*" > "$log" 2>&1
}

status=0
for exe in $(cat "$tests"); do
  name=$(basename "$exe")
  case "$name" in
    timing-*) continue ;;
  esac
  [ "$engines" = - ] && continue
  for run in 1 2; do
    run_as_jnv "$out/$name-$run.log" "'$exe' $filter"
    rc=$?
    note "$name run $run rc=$rc"
    [ "$rc" -eq 0 ] || status=1
  done
done
if [ -n "$resolver" ] && [ "$engines" != - ] && [ -z "$filter" ]; then
  for exe in $(cat "$tests"); do
    case "$(basename "$exe")" in
      engines-*) e45_exe=$exe ;;
    esac
  done
  for eng in $(echo "$engines" | tr ',' ' '); do
    [ "$eng" = fake ] && continue
    run_as_jnv "$out/e45-$eng.log" "'${e45_exe:-none}' --exact '$eng::e45_network_false_asks_no_name' --nocapture"
    rc=$?
    note "e45 $eng rc=$rc"
    [ "$rc" -eq 0 ] || status=1
  done
fi
# The engine's line in a log of E1 with its output: the GDK type of the
# precise pointer is $3.
precise_is() {
  grep -q "E1 $2 pointer devices: .*precise $3\$" "$1" 2> /dev/null
}
case ",$engines," in
  *,webkitgtk,*)
    if [ -z "$filter" ]; then
      x11_exe=
      for exe in $(cat "$tests"); do
        case "$(basename "$exe")" in
          engines-*) x11_exe=$exe ;;
        esac
      done
      run_as_jnv "$out/e01-webkitgtk.log" "'${x11_exe:-none}' --exact 'webkitgtk::e01_solid_box_at_scale_1_and_2' --nocapture"
      rc=$?
      precise_is "$out/e01-webkitgtk.log" webkitgtk GdkX11DeviceCore || rc=1
      note "x11 device webkitgtk rc=$rc"
      [ "$rc" -eq 0 ] || status=1
    fi
    ;;
esac
if [ -n "${JNV_TIMING_ENGINES:-}" ]; then
  for exe in $(cat "$tests"); do
    case "$(basename "$exe")" in
      timing-*)
        su jnv -s /bin/sh -c "cd '$wc/core/web' && xvfb-run -a -s '-screen 0 1280x1024x24' env JNV_WEB_ENGINES='$JNV_TIMING_ENGINES' JUPYNVIM_CHROME='$chromium' $runenv '$exe'" > "$out/timing.log" 2>&1
        rc=$?
        note "timing rc=$rc"
        [ "$rc" -eq 0 ] || status=1
        ;;
    esac
  done
fi
if [ -n "${JNV_WAYLAND_ENGINES:-}" ]; then
  wl_exe=
  for exe in $(cat "$tests"); do
    case "$(basename "$exe")" in
      engines-*) wl_exe=$exe ;;
    esac
  done
  # The user's runtime dir, as a session has it, and the stand-in for the
  # session's compositor on its wayland-0.
  rt=/run/user/$(id -u jnv)
  mkdir -p "$rt" && chown jnv "$rt" && chmod 0700 "$rt"
  : > "$out/wayland-listener.log" && chmod 0644 "$out/wayland-listener.log"
  perl -e '
    use strict; use warnings; use Socket;
    alarm 3600;
    my ($path, $log) = @ARGV;
    unlink $path;
    socket(my $s, PF_UNIX, SOCK_STREAM, 0) or die "socket: $!";
    bind($s, pack_sockaddr_un($path)) or die "bind $path: $!";
    listen($s, 16) or die "listen: $!";
    chown((getpwnam("jnv"))[2, 3], $path) or die "chown $path: $!";
    open(my $l, ">>", $log) or die "$log: $!";
    select((select($l), $| = 1)[0]);
    print $l "listening $path\n";
    while (accept(my $c, $s)) { print $l "connection " . time() . "\n"; close($c); }
  ' "$rt/wayland-0" "$out/wayland-listener.log" > "$out/wayland-listener.err" 2>&1 &
  listener=$!
  tries=0
  until grep -q '^listening ' "$out/wayland-listener.log" 2> /dev/null || [ "$tries" -ge 100 ]; do
    tries=$((tries + 1))
    sleep 0.05
  done
  wlenv="env -u DISPLAY WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR='$rt' JUPYNVIM_CHROME='$chromium' $runenv"
  if ! grep -q '^listening ' "$out/wayland-listener.log" 2> /dev/null; then
    note "wayland listener did not start rc=1"
    status=1
  elif [ -z "$wl_exe" ]; then
    note "wayland: no engines executable rc=1"
    status=1
  else
    for eng in $(echo "$JNV_WAYLAND_ENGINES" | tr ',' ' '); do
      su jnv -s /bin/sh -c "cd '$wc/core/web' && $wlenv JNV_WEB_ENGINES='$eng' '$wl_exe' '$eng::'" > "$out/wayland-$eng.log" 2>&1
      rc=$?
      note "wayland $eng rc=$rc"
      [ "$rc" -eq 0 ] || status=1
      su jnv -s /bin/sh -c "cd '$wc/core/web' && $wlenv WAYLAND_SOCKET=97 JNV_WEB_ENGINES='$eng' '$wl_exe' --exact '$eng::e01_solid_box_at_scale_1_and_2' --nocapture" > "$out/wayland-socket-$eng.log" 2>&1
      rc=$?
      note "wayland socket $eng rc=$rc"
      [ "$rc" -eq 0 ] || status=1
      if [ "$eng" = webkitgtk ]; then
        rc=0
        precise_is "$out/wayland-socket-$eng.log" webkitgtk GdkWaylandDevice || rc=1
        note "wayland device $eng rc=$rc"
        [ "$rc" -eq 0 ] || status=1
      fi
    done
    if [ -n "${JNV_WAYLAND_TIMING:-}" ]; then
      for exe in $(cat "$tests"); do
        case "$(basename "$exe")" in
          timing-*)
            su jnv -s /bin/sh -c "cd '$wc/core/web' && $wlenv JNV_WEB_ENGINES='$JNV_WAYLAND_TIMING' '$exe'" > "$out/wayland-timing.log" 2>&1
            rc=$?
            note "wayland timing rc=$rc"
            [ "$rc" -eq 0 ] || status=1
            ;;
        esac
      done
    fi
  fi
  kill "$listener" 2> /dev/null
  n=$(grep -c '^connection ' "$out/wayland-listener.log" 2> /dev/null)
  if [ "${n:-0}" -eq 0 ]; then
    note "wayland listener connections 0 rc=0"
  else
    note "wayland listener connections $n rc=1"
    status=1
  fi
fi
if [ -n "${JNV_HEADLESS_EXPECT:-}" ]; then
  engines_exe=
  for exe in $(cat "$tests"); do
    case "$(basename "$exe")" in
      engines-*) engines_exe=$exe ;;
    esac
  done
  if [ -z "$engines_exe" ]; then
    note "headless: no engines executable rc=1"
    status=1
  else
    for run in 1 2; do
      su jnv -s /bin/sh -c "cd '$wc/core/web' && env -u DISPLAY -u WAYLAND_DISPLAY JNV_WEB_HEADLESS_EXPECT='$JNV_HEADLESS_EXPECT' JUPYNVIM_CHROME='$chromium' $runenv '$engines_exe' --ignored --exact headless::auto_without_a_display" > "$out/headless-$run.log" 2>&1
      rc=$?
      note "headless $JNV_HEADLESS_EXPECT run $run rc=$rc"
      [ "$rc" -eq 0 ] || status=1
      if [ "${JNV_HEADLESS_WAYLAND:-0}" = 1 ]; then
        su jnv -s /bin/sh -c "cd '$wc/core/web' && env -u DISPLAY -u WAYLAND_DISPLAY JUPYNVIM_CHROME='$chromium' $runenv '$engines_exe' --ignored --exact headless::wayland_only_picks_webkitgtk --nocapture" > "$out/headless-wayland-$run.log" 2>&1
        rc=$?
        note "headless wayland run $run rc=$rc"
        [ "$rc" -eq 0 ] || status=1
        su jnv -s /bin/sh -c "cd '$wc/core/web' && env -u DISPLAY -u WAYLAND_DISPLAY JUPYNVIM_CHROME='$chromium' $runenv '$engines_exe' --ignored --exact headless::forwarded_x_is_never_drawn_on --nocapture" > "$out/headless-forwarded-$run.log" 2>&1
        rc=$?
        note "headless forwarded run $run rc=$rc"
        [ "$rc" -eq 0 ] || status=1
      fi
    done
  fi
fi
if [ -n "${JNV_LUA_EXPECT:-}" ]; then
  rel=$wc/core/target/aarch64-unknown-linux-gnu/release
  for run in 1 2; do
    d=$out/lua-$run
    mkdir -p "$d/config" "$d/data" "$d/state" "$d/cache"
    chmod -R 0777 "$d"
    su jnv -s /bin/sh -c "cd '$d' && env -u DISPLAY -u WAYLAND_DISPLAY -u JUPYNVIM_CHROME XDG_CONFIG_HOME='$d/config' XDG_DATA_HOME='$d/data' XDG_STATE_HOME='$d/state' XDG_CACHE_HOME='$d/cache' JUPYNVIM_NATIVE='$rel/libjupynvim.so' JUPYNVIM_WEB='$rel/jupynvim-web' $runenv /opt/jnv-nvim/bin/nvim --headless --clean -l '$wc/tests/container/web/headless_note.lua' '$d/note.json' '$JNV_LUA_EXPECT'" > "$out/lua-$run.log" 2>&1
    rc=$?
    note "lua $JNV_LUA_EXPECT run $run rc=$rc"
    [ "$rc" -eq 0 ] || status=1
  done
fi
[ -n "$resolver" ] && kill "$resolver" 2> /dev/null
note "end rc=$status"
exit $status
