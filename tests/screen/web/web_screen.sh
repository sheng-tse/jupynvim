#!/usr/bin/env bash
# The offscreen web engine in a real nvim under tmux, for each engine
# preference: JUPYNVIM_WEB_ENGINE=webkit (the system WebKit: WKWebView on
# macOS, WebKitGTK or WPE on Linux) and chrome.
#
#   S0  the screen barrier itself (drawn, below), first: in the pane in
#       place of nvim, tests/fixtures/web/lagging_tui.sh takes a command at
#       once and draws it a second later; after nv_sync and drawn the screen
#       holds its late line
#   S1  a render of solid.html from :lua: its callback says ok with the
#       exact size and the box's colour, and the screen after it equals the
#       screen before it but for the command line (the helper writes
#       nothing to the terminal)
#   S2  a render whose page is ready only after 1500 ms is in flight while
#       ihello<Esc> is typed: hello shows within 300 ms of the last key, the
#       render still in flight, and it then ends ok
#   S3  the helper killed (SIGKILL, by the pid web.state() gives): the next
#       render is ok, from the second start
#   S4  :qa with a live view open: the helper and every engine process its
#       DEBUG listed are gone within B10 (2 s; Chrome 5 s), its temp dir
#       too, and no process this run started names that dir or runs this
#       tree's helper (leftovers, below)
#   S5  :JupynvimWeb status prints one line naming the engine, with no
#       hit-enter prompt
#   S6  the check of S4 itself, once: a stand-in for a helper this run's
#       nvim leaves running after :qa is counted, and the same stand-in
#       started outside the run (as another run's helper is) is not
#
# Engines: those JNV_WEB_ENGINES names, as for the engine suite
# (core/web/tests/support/fixtures.rs): wkwebview, webkitgtk or wpe stand
# for webkit; by default webkit and chrome. An engine that is named but
# cannot run here fails its cases with the reason.
#
#   bash tests/screen/web/web_screen.sh
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

HELPER="$ROOT/core/target/release/jupynvim-web"
case "$(uname -s)" in Darwin) EXT=dylib ;; *) EXT=so ;; esac
LIB="$ROOT/core/target/release/libjupynvim.$EXT"
for f in "$LIB" "$HELPER"; do
  if [ ! -f "$f" ]; then
    echo "FAIL web screen: $f is not built: cd core && cargo build --release"
    exit 1
  fi
done
FIX="$ROOT/tests/fixtures/web"

# The engines to run, from JNV_WEB_ENGINES (the engine suite's list).
case "$(uname -s)" in Darwin) DEF="fake,wkwebview,chrome" ;; *) DEF="fake,webkitgtk,chrome" ;; esac
ENGINES=""
case ",${JNV_WEB_ENGINES:-$DEF}," in *,wkwebview,*|*,webkitgtk,*|*,wpe,*) ENGINES="webkit" ;; esac
case ",${JNV_WEB_ENGINES:-$DEF}," in *,chrome,*) ENGINES="$ENGINES chrome" ;; esac

# The Lua side. A result reaches a file through a tmp file and a rename,
# so a reader never sees half of it.
cat >> "$WORK/init.lua" <<LUA
local function __put(name, text)
  local f = io.open("$WORK/" .. name .. ".tmp", "w"); f:write(text); f:close()
  os.rename("$WORK/" .. name .. ".tmp", "$WORK/" .. name)
end
-- a fixture by name, or a file by its absolute path
local function __read(name)
  local f = assert(io.open(name:sub(1, 1) == "/" and name or "$FIX/" .. name, "rb"))
  local s = f:read("*a"); f:close(); return s
end
-- __web_render(name, file, opts): the callback's ok, size, engine, the
-- pixel a quarter across and half down, and the time to the callback, as
-- JSON in file name; a refused request too. File sent marks the request
-- as sent.
function _G.__web_render(name, doc, opts)
  local html = __read(doc)
  local t0 = vim.uv.hrtime()
  local id, why = require("jupynvim.web").render(html, opts, function(ok, info, err)
    local r = { ok = ok, err = err, ms = (vim.uv.hrtime() - t0) / 1e6 }
    if ok and info then
      for _, k in ipairs({ "width", "height", "css_width", "css_height", "engine", "cached" }) do r[k] = info[k] end
      local b, w, h = info.buf, info.width, info.height
      if b ~= nil and tonumber(b.len) == w * h * 4 then
        local o = (math.floor(h / 2) * w + math.floor(w / 4)) * 4
        r.pixel = { b.ptr[o], b.ptr[o + 1], b.ptr[o + 2], b.ptr[o + 3] }
      end
    end
    __put(name, vim.json.encode(r))
  end)
  if not id then __put(name, vim.json.encode({ ok = false, refused = tostring(why) })) end
  __put("sent", "1")
end
-- The state's pid, starts and engine, as JSON in file name.
function _G.__web_state(name)
  local t = require("jupynvim.web").state()
  __put(name, vim.json.encode({ state = t.state, pid = t.pid, starts = t.starts, crashes = t.crashes,
    engine = type(t.hello) == "table" and t.hello.engine or vim.NIL }))
end
-- A live view of widget_a.html, then the helper's DEBUG (its engine
-- processes and the helper's pid), as JSON in file name.
function _G.__web_view_and_debug(name)
  local web, N = require("jupynvim.web"), require("jupynvim.native")
  web.open(__read("widget_a.html"), { width = 320, scale = 2 }, {
    on_open = function(ok, _, err)
      if not ok then __put(name, vim.json.encode({ ok = false, err = err })) return end
      N.web_send(N.WEB.DEBUG, 0, 0, "{}", "", function(dok, text)
        local d = dok and vim.json.decode(text) or {}
        __put(name, vim.json.encode({ ok = dok, pids = d.pids or {}, helper = web.state().pid, nvim = vim.fn.getpid() }))
      end)
    end,
  })
end
-- S6: a stand-in for a helper this nvim leaves running: a process of a
-- group of its own (as the helper is) whose command line is this tree's
-- helper, which outlives nvim (it ends by itself after 30 s); its pid and
-- nvim's, as JSON in file name.
function _G.__leave(name)
  local _, pid = vim.uv.spawn("perl", {
    args = { "-e", "setpgrp(0, 0); exec { 'sleep' } \$ARGV[0], '30'", "$HELPER" },
  }, function() end)
  __put(name, vim.json.encode({ own = pid, nvim = vim.fn.getpid() }))
end
LUA

# S2's page: ready 1500 ms after its script runs
cat > "$WORK/slow.html" <<'HTML'
<!doctype html>
<html><head><meta charset="utf-8"><style>html,body{margin:0;padding:0}#d{width:100px;height:40px;background:#9ece6a}</style></head>
<body><script>
jupynvim.ready(new Promise(function (resolve) {
  setTimeout(function () {
    var d = document.createElement('div');
    d.id = 'd';
    document.body.appendChild(d);
    resolve();
  }, 1500);
}));
</script></body></html>
HTML

# seconds since T0, and a time
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
since() { perl -e "printf '%.3f', $(now) - $1"; }
# json FILE EXPR: EXPR (Python over r, the file's JSON) printed
json() { python3 -I -c 'import json,sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
# wait_file NAME SECS: $WORK/NAME exists within SECS
wait_file() { local i; for i in $(seq 1 $(($2 * 20))); do [ -f "$WORK/$1" ] && return 0; sleep 0.05; done; [ -f "$WORK/$1" ]; }
alive() { kill -0 "$1" 2>/dev/null; }
# gone_within SECS PID...: every PID gone within SECS (polled every 50 ms)
gone_within() {
  local secs="$1" t p left; shift
  t="$(now)"
  while :; do
    left=""
    for p in "$@"; do alive "$p" && left="$left $p"; done
    [ -z "$left" ] && return 0
    perl -e "exit !($(now) - $t > $secs)" && { GONE_LEFT="$left"; return 1; }
    sleep 0.05
  done
}

# sid_of PID: the session of PID (empty when it is gone)
sid_of() { python3 -I -c 'import os, sys; print(os.getsid(int(sys.argv[1])))' "$1" 2>/dev/null; }
# leftovers TMPD SID: "pid args", one line each, of every process this run
# started that names TMPD (a helper's temp dir; empty for none) or runs this
# tree's helper. SID is the session of this run's nvim (the nvim that runs
# the plugin: since 0.10 the --embed server, which leads a session of its
# own). Another run on this same tree runs this tree's helper too (the
# parallel suite starts web_spec beside this section), so a helper is this
# run's only when this run's nvim started it, which shows after nvim has
# gone: the helper stays in nvim's session (core/native/src/web/spawn.rs
# gives it only a process group of its own), and a session keeps its id
# while a process of it runs. A temp dir is its helper's own
# (jupynvim-web-<pid>-*), so whatever names it is this run's. The two are
# given in the environment, so the scan's own command line names neither.
leftovers() {
  JNV_TMPD="$1" JNV_SID="$2" JNV_HELPER="$HELPER" python3 -I -c '
import os, subprocess
tmpd, sid, helper = os.environ["JNV_TMPD"], os.environ["JNV_SID"], os.environ["JNV_HELPER"]
out = subprocess.run(["ps", "-axww", "-o", "pid=,args="], capture_output=True, text=True).stdout
for line in out.splitlines():
    pid, _, args = line.strip().partition(" ")
    if not pid.isdigit() or int(pid) == os.getpid():
        continue
    if tmpd and tmpd in args:
        print(pid, args)
    elif helper in args and sid.isdigit():
        try:
            if os.getsid(int(pid)) == int(sid):
                print(pid, args)
        except OSError:
            pass
'
}

# drawn: after nv_sync, wait (polling the pane every 50 ms, at most 10 s)
# until its last non-empty line ends with that sync's command, __sync(N)
# (N from $WORK/sync_n). nv_sync proves nvim ran the command; this proves
# the screen shows it. The pane shows what nvim wrote in the order it wrote
# it, so once the echo of the last command line is on it, every draw before
# it (the intro, the logo) is too.
drawn() {
  local n i last
  read -r n < "$WORK/sync_n"
  for i in $(seq 1 200); do
    last="$(tmux capture-pane -t "=$S:" -p | awk '{ sub(/[ \t]+$/, "") } NF { l = $0 } END { print l }')"
    case "$last" in *"__sync($n)") return 0 ;; esac
    sleep 0.05
  done
  fail_later "the screen of sync $n was not drawn within 10 s"
  return 1
}

# nvim with the engine preference $1, once it takes commands and its
# screen is drawn
launch_engine() {
  rm -f "$WORK/rec"
  stop_session
  tmux new-session -d -s "$S" -x 120 -y 30
  tmux send-keys -t "=$S:" "cd $WORK && JUPYNVIM_WEB_ENGINE=$1 JUPYNVIM_WEB= JUPYNVIM_CHROME= XDG_STATE_HOME=$WORK/state nvim -u $WORK/init.lua 2>$WORK/stderr" Enter
  jnv_wait_nvim_up 20 || fail_later "nvim did not start within 20s ($1)"
  nv_sync
  drawn
}

# ── S0 the barrier: a stand-in that takes a command at once and draws it
# a second later; the screen after nv_sync and drawn holds the late line ──
echo "-- the screen barrier"
stop_session
tmux new-session -d -s "$S" -x 120 -y 30
tmux send-keys -t "=$S:" "sh $FIX/lagging_tui.sh $WORK" Enter
for _ in $(seq 1 200); do screen | grep -qx "first line" && break; sleep 0.05; done
holds "S0 the stand-in runs" 'screen | grep -qx "first line"'
nv_sync
drawn
s0="$(screen)"
read -r n0 < "$WORK/sync_n"
holds "S0 after nv_sync and drawn the screen holds the stand-in's late line ($n0)" 'printf "%s\n" "$s0" | grep -qx "late line $n0"'
printf "%s\n" "$s0" | grep -qx "late line $n0" || printf '%s\n' "$s0" | awk 'NF' | tail -n 5
tmux send-keys -t "=$S:" ":qa" Enter
stop_session

for ENG in $ENGINES; do
  echo "-- engine preference $ENG"
  case "$ENG" in chrome) B10=5; WANT_ENG="chrome" ;; *) B10=2; WANT_ENG="wkwebview webkitgtk wpe" ;; esac
  rm -f "$WORK"/s1 "$WORK"/s2 "$WORK"/s3* "$WORK"/s4* "$WORK"/sent
  launch_engine "$ENG"

  # ── S1 a render, and nothing written to the terminal ──
  nv_sync
  drawn
  before="$(screen)"
  tmux send-keys -t "=$S:" ":lua __web_render('s1', 'solid.html', { width = 120, scale = 2 })" Enter
  wait_file s1 30 || fail_later "S1 ($ENG) no callback within 30 s"
  nv_sync
  drawn
  after="$(screen)"
  printf '   S1 callback: %s\n' "$(cat "$WORK/s1" 2>/dev/null)"
  holds "S1 ($ENG) the render is ok, 240 x 80 pixels of 120 x 40 CSS px" \
    '[ "$(json "$WORK/s1" "(r.get(\"ok\"), r.get(\"width\"), r.get(\"height\"), r.get(\"css_width\"), r.get(\"css_height\"))")" = "(True, 240, 80, 120, 40)" ]'
  holds "S1 ($ENG) by the engine of the preference" \
    'case " $WANT_ENG " in *" $(json "$WORK/s1" "r.get(\"engine\")") "*) true ;; *) false ;; esac'
  holds "S1 ($ENG) the box's colour, #7aa2f7" '[ "$(json "$WORK/s1" "r.get(\"pixel\")")" = "[122, 162, 247, 255]" ]'
  b="$(printf '%s\n' "$before" | sed '$d')"; a="$(printf '%s\n' "$after" | sed '$d')"
  holds "S1 ($ENG) the screen is the same but for the command line" '[ "$b" = "$a" ]'
  [ "$b" = "$a" ] || diff <(printf '%s\n' "$b") <(printf '%s\n' "$a") | head -n 10

  # ── S2 typing while a slow render is in flight ──
  # into a scratch buffer, so the :qa of S4 has nothing to save
  tmux send-keys -t "=$S:" ":enew | setlocal buftype=nofile" Enter
  nv_sync
  rm -f "$WORK/sent"
  tmux send-keys -t "=$S:" ":lua __web_render('s2', '$WORK/slow.html', { width = 120, scale = 2, cache = false })" Enter
  wait_file sent 10 || fail_later "S2 ($ENG) the render was not sent"
  tmux send-keys -t "=$S:" -l "ihello"
  tmux send-keys -t "=$S:" Escape
  T0="$(now)"
  seen=""
  for _ in $(seq 1 100); do
    if screen | grep -q "^hello"; then seen="$(since "$T0")"; break; fi
    sleep 0.01
  done
  inflight=no; [ -f "$WORK/sent" ] && [ ! -f "$WORK/s2" ] && inflight=yes
  echo "   S2 hello on screen $seen s after the last key; render in flight then: $inflight"
  holds "S2 ($ENG) hello shows within 300 ms of the last key" '[ -n "$seen" ] && perl -e "exit !($seen <= 0.3)"'
  holds "S2 ($ENG) the render was still in flight" '[ "$inflight" = yes ]'
  wait_file s2 30 || fail_later "S2 ($ENG) no callback within 30 s"
  printf '   S2 callback: %s\n' "$(cat "$WORK/s2" 2>/dev/null)"
  holds "S2 ($ENG) the slow render then ends ok after its 1500 ms" \
    '[ "$(json "$WORK/s2" "r.get(\"ok\") and r.get(\"ms\", 0) >= 1500")" = True ]'
  nv_sync

  # ── S3 the helper killed ──
  tmux send-keys -t "=$S:" ":lua __web_state('s3a')" Enter
  wait_file s3a 10
  pid="$(json "$WORK/s3a" "r.get('pid')")"
  echo "   S3 helper before: $(cat "$WORK/s3a" 2>/dev/null)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && [ "$(ps -o comm= -p "$pid" 2>/dev/null | sed 's|.*/||')" = jupynvim-web ]; then
    kill -KILL "$pid"
    gone_within 5 "$pid" || fail_later "S3 ($ENG) the killed helper $pid still runs"
  else
    fail_later "S3 ($ENG) web.state() gives no helper pid ($pid)"
  fi
  tmux send-keys -t "=$S:" ":lua __web_render('s3', 'solid.html', { width = 120, scale = 2, cache = false })" Enter
  wait_file s3 30 || fail_later "S3 ($ENG) no callback within 30 s"
  tmux send-keys -t "=$S:" ":lua __web_state('s3b')" Enter
  wait_file s3b 10
  echo "   S3 after: $(cat "$WORK/s3" 2>/dev/null); $(cat "$WORK/s3b" 2>/dev/null)"
  holds "S3 ($ENG) the render after the kill is ok, its box drawn" \
    '[ "$(json "$WORK/s3" "(r.get(\"ok\"), r.get(\"pixel\"))")" = "(True, [122, 162, 247, 255])" ]'
  holds "S3 ($ENG) from the second start, a new helper" \
    '[ "$(json "$WORK/s3b" "(r.get(\"starts\"), r.get(\"pid\") not in (None, $pid))")" = "(2, True)" ]'
  nv_sync

  # ── S5 :JupynvimWeb status ──
  tmux send-keys -t "=$S:" ":JupynvimWeb status" Enter
  for _ in $(seq 1 100); do screen | grep -q "jupynvim web:" && break; sleep 0.05; done
  sleep 0.2
  st="$(screen)"
  line="$(printf '%s\n' "$st" | grep "jupynvim web:" | tail -n 1)"
  echo "   S5 $line"
  re="^jupynvim web: running \(($(printf '%s' "$WANT_ENG" | tr ' ' '|')), pid [0-9]+\)"
  holds "S5 ($ENG) one status line, naming the engine" \
    '[ "$(printf "%s\n" "$st" | grep -c "jupynvim web:")" = 1 ] && printf "%s\n" "$line" | grep -qE "$re"'
  holds "S5 ($ENG) no hit-enter prompt" '! printf "%s\n" "$st" | grep -q "Press ENTER"'
  nv_sync

  # ── S4 :qa with a live view open ──
  tmux send-keys -t "=$S:" ":lua __web_view_and_debug('s4')" Enter
  wait_file s4 30 || fail_later "S4 ($ENG) the view did not open within 30 s"
  echo "   S4 before :qa: $(cat "$WORK/s4" 2>/dev/null)"
  hp="$(json "$WORK/s4" "r.get('helper')")"
  eps="$(json "$WORK/s4" "' '.join(str(p) for p in r.get('pids', []))")"
  tmpd=""; [[ "$hp" =~ ^[0-9]+$ ]] && tmpd="$(ls -d "${TMPDIR%/}"/jupynvim-web-"$hp"-* 2>/dev/null | head -n 1)"
  holds "S4 ($ENG) the view is open and the helper ($hp) has its temp dir" '[ "$(json "$WORK/s4" "r.get(\"ok\")")" = True ] && [ -n "$tmpd" ]'
  holds "S4 ($ENG) DEBUG lists the engine's processes ($eps)" '[ -n "$eps" ]'
  nvp="$(json "$WORK/s4" "r.get('nvim')")"
  sid=""; [[ "$nvp" =~ ^[0-9]+$ ]] && sid="$(sid_of "$nvp")"
  holds "S4 ($ENG) the session of this run's nvim ($nvp) is known ($sid), not this script's own" \
    '[[ "$sid" =~ ^[0-9]+$ ]] && [ "$sid" != "$(sid_of $$)" ]'
  T0="$(now)"
  tmux send-keys -t "=$S:" ":qa" Enter
  if [[ "$hp" =~ ^[0-9]+$ ]] && gone_within "$B10" "$hp" $eps; then
    echo "   S4 the helper and its engine processes gone $(since "$T0") s after :qa"
    holds "S4 ($ENG) the helper and every DEBUG pid gone within $B10 s of :qa" true
  else
    holds "S4 ($ENG) the helper and every DEBUG pid gone within $B10 s of :qa (left:${GONE_LEFT:-?})" false
  fi
  # What ran with the temp dir (Chrome's crash handler leaves Chrome's
  # process group and is not in DEBUG's list), any helper this run's nvim
  # started, and the dir itself: gone within the same B10.
  naming=""
  while :; do
    naming="$(leftovers "$tmpd" "$sid")"
    [ -z "$naming" ] && [ -n "$tmpd" ] && [ ! -e "$tmpd" ] && break
    perl -e "exit !($(now) - $T0 > $B10)" && break
    sleep 0.05
  done
  echo "   S4 the temp dir gone and nothing naming it $(since "$T0") s after :qa"
  holds "S4 ($ENG) the helper's temp dir is gone within $B10 s" '[ -n "$tmpd" ] && [ ! -e "$tmpd" ]'
  holds "S4 ($ENG) no process this run started names the temp dir or runs this tree's helper" '[ -z "$naming" ]'
  [ -z "$naming" ] || printf '%s\n' "$naming"
  jnv_wait_nvim_exit 15 || fail_later "S4 ($ENG) nvim did not quit within 15 s of :qa"
  holds "S4 ($ENG) nothing on nvim's stderr" '[ ! -s "$WORK/stderr" ]'
  [ -s "$WORK/stderr" ] && head -n 5 "$WORK/stderr"
done

# ── S6 the leftover check counts what this run started, and only that:
# a stand-in this run's nvim leaves running after :qa is counted; the same
# stand-in started outside the run (as another run's helper is) is not ──
echo "-- the leftover check"
rm -f "$WORK"/s6
perl -e 'chdir "/" or die "chdir: $!"; setpgrp(0, 0); exec { "sleep" } $ARGV[0], "30"' "$HELPER" &
other=$!
launch_engine webkit
tmux send-keys -t "=$S:" ":lua __leave('s6')" Enter
wait_file s6 10 || fail_later "S6 the stand-in was not started"
own="$(json "$WORK/s6" "r.get('own')")"
nvp="$(json "$WORK/s6" "r.get('nvim')")"
sid=""; [[ "$nvp" =~ ^[0-9]+$ ]] && sid="$(sid_of "$nvp")"
tmux send-keys -t "=$S:" ":qa" Enter
jnv_wait_nvim_exit 15 || fail_later "S6 nvim did not quit within 15 s of :qa"
left="$(leftovers "" "$sid")"
echo "   S6 this run's stand-in $own, the other $other, the session of this run's nvim ($nvp) $sid; counted: $(printf '%s' "$left" | awk '{ print $1 }' | tr '\n' ' ')"
holds "S6 the session of this run's nvim is known, not this script's own" '[[ "$sid" =~ ^[0-9]+$ ]] && [ "$sid" != "$(sid_of $$)" ]'
holds "S6 both stand-ins run this tree's helper's command line" \
  '[[ "$own" =~ ^[0-9]+$ ]] && ps -o args= -p "$own" | grep -qF "$HELPER" && ps -o args= -p "$other" | grep -qF "$HELPER"'
holds "S6 the stand-in this run's nvim left running is counted" \
  '[[ "$own" =~ ^[0-9]+$ ]] && printf "%s\n" "$left" | grep -q "^$own "'
holds "S6 the one started outside the run is not" '! printf "%s\n" "$left" | grep -q "^$other "'
kill "$other" 2>/dev/null
wait "$other" 2>/dev/null
if [[ "$own" =~ ^[0-9]+$ ]]; then
  kill "$own" 2>/dev/null
  gone_within 5 "$own" || fail_later "S6 the stand-in $own still runs"
fi
[ -n "$ENGINES" ] || fail_later "no engine to run: JNV_WEB_ENGINES='${JNV_WEB_ENGINES:-}' names none of wkwebview, webkitgtk, wpe, chrome"

finish "web screen"
