#!/usr/bin/env bash
# The signed remote deploy in a real nvim under tmux. The remote is this
# machine through tests/lib/remote/fake_ssh.sh (an `ssh` first on PATH), with a
# home of its own per case; the release is a file:// one on disk whose asset
# for this machine's arch (uname -m, under the musl name the deploy asks
# for) is the real jupynvim-core built here, signed by the real ssh-keygen
# with a throwaway key that a copy of the plugin lists in its
# keys/allowed_signers. <Space>c asks for the remote's backend with client_for,
# which deploys first, and writes the backend's answer to a ping to
# $WORK/ping; it opens nothing and prints nothing of its own. G19 has the
# commands that do.
#
# The cases run in six lanes at once, each a bash of its own with its own
# WORK and tmux server, so the section takes as long as its longest lane:
# lane 1 has G1 to G6, G20 and G19 at 80 columns, lane 2 G7 to G12 and G19 at
# 100, lane 3 G19 at 120, G13 to G18, G21 and g24, lane 4 G22 to G24, lane 5 G25
# and G26, lane 6 G27 to G30, G17b to G17d. Each lane's lines come out together when all
# six are done (tests/lib/suite/lanes.sh, proven by tests/spec/suite/lanes_spec.sh).
# JNV_SIGNING_LANE=N runs lane N alone.
#
# A WARN or an ERROR of ours is held in a float on the row right above the
# one a one-line message uses (the held row, row 23 of 24 at 'cmdheight' 0
# and 1), at the right edge, until a key is typed past its grace; an INFO is
# a plain line on the last row. So "the held row shows" a refusal, and "the
# last line" an INFO, a mode message or another plugin's line.
#
#   G1  a tampered release at 80x24: within LIM s the held row shows the
#       refusal, and still does once the backend answered; no hit-enter
#       prompt; typed text shows within 2 s; the old backend stays, byte
#       for byte, with nothing left beside it, and answers pong
#   G2  the good release: while the download runs (a curl a tenth of LIM
#       slow) its notice is the last line, with no hit-enter prompt; then
#       the update notice on the last line, no hit-enter prompt, the
#       backend answers pong, the remote's binary is the served file byte
#       for byte with its marker
#   In every case the backend runs the remote's binary, and after :qa! no
#   backend is left.
#   G3  G1 at 50 columns: the notice's short form, no hit-enter prompt
#       (control: the long form there does stop at the prompt)
#   G4  a release cache that is a regular file: the could-not-store notice,
#       the log names the dir, no hit-enter prompt, typed text shows, and
#       the old backend stays
#   G5  G2 at 50 columns: the download's notice (while it runs), the
#       upload's and the update's in their short forms, no hit-enter
#       prompt, the backend answers pong, the remote's binary is the served
#       file byte for byte
#
# G1 to G5 start the deploy from a mapping that calls Lua, where each
# message replaces the one before. G6 to G9 start it the README's way, as
# an Ex command (typed, or a mapping of one), where each message took a row
# of its own, so two one-line notices made two rows and a hit-enter prompt
# that hid the explorer and swallowed the next key.
#   G6  the good release from a typed :JupynvimConnect with the master up
#       (a second Neovim, a reconnect), at 80 and at 50 columns, and from a
#       <Cmd> and a : mapping: within LIM s the update's notice is the last
#       line and the explorer is on screen, and so it stays, with no
#       hit-enter prompt; the notices were the upload's and the update's;
#       the remote's binary is the served file. A second :JupynvimConnect,
#       the reconnect that picks up a fresh binary, stops the old backend
#       and says nothing of its exit; the next use starts a new one.
#       G6b0: G6b under 'cmdheight' 0 (no message line until a message
#       comes): the release goes up and the explorer shows, and for 2 s no
#       row has the hit-enter prompt; the backend answers pong; typed text
#       shows.
#   G7  a fresh :JupynvimConnect (no master yet) at 80 and at 50 columns:
#       the auth terminal asks for the password, its bar says to
#       authenticate there, and no hit-enter prompt; the last line is
#       -- TERMINAL -- ('showmode', the default, at 80) or the auth notice
#       in its short form ('noshowmode', at 50); once the password is
#       typed, the release goes up, the update's notice is the last line,
#       the explorer is on screen, no prompt
#   G7d the auth split's bar ends with its auth: :only in the auth split,
#       then the password: the deploy as in G7 and no row holds the bar;
#       Ctrl-D at the password prompt (ssh exits 255): the split's bar says
#       the connect failed, and after :e of a file in that split no row
#       holds it
#   G8  :JupynvimConnect user@host (a session profile) with the master up:
#       its notice, then the deploy's; the update's notice last, the
#       explorer on screen, no prompt
#   G9  :JupynvimUseJob fake 4242 with the master up at 50 columns: the
#       deploy, then the job's notice on the last line, the backend started
#       through srun --jobid=4242, no prompt; with the master down at 80
#       columns: the auth notice last, no prompt, and after the password the
#       deploy and the explorer
#   G10 a typed :JupynvimGrep that deploys first, then prints its own line:
#       the match in the quickfix list, its count on the last line, no
#       hit-enter prompt
#   G11 G1 with no backend on the remote (an empty home): the backend
#       cannot start, and the refusal, not the exit, stays on the held row
#       for 2 s, with no row saying it exited and no hit-enter prompt: at 80
#       columns the refusal itself, the cause first, and :messages has the
#       whole line, saying no backend started; the log has the exit; typed
#       text shows. Then a typed :JupynvimConnect opens the
#       explorer, whose listing fails, and a second one, the reconnect,
#       deploys again: a new probe, the refusal on the held row
#   G12 dev_core = true on a machine where cargo cannot start: within LIM s
#       the held row is the WARN that says to run :JupynvimCrossBuild, no
#       hit-enter prompt, the old backend answers pong, typed text shows;
#       the log names the program that could not start
#   G13 a typed :JupynvimConnect whose deploy (a curl LISTWAIT + 2 s slow)
#       takes longer than the explorer's listing guard (shortened to
#       LISTWAIT s): while it runs the explorer says loading; then the
#       explorer lists the remote's home with the update's notice last, and
#       so it stays until after the guard ran out, with no row saying it
#       timed out and no hit-enter prompt
#   G14 a remote that says Darwin, with a backend placed there by hand, at
#       80 and at 50 columns: the WARN is on the held row, in its short form
#       at 50, no hit-enter prompt, nothing downloaded, one channel probes,
#       the backend there stays byte for byte and answers pong. With nothing
#       at core_path, at 80 columns: the WARN claims no backend, and the
#       held row says no backend started and names local_core, in place of
#       the exit, which only the log has
#   G15 a real Ctrl-C while the download runs: the held row says it was
#       interrupted and stays so with no other key, no hit-enter prompt, the
#       old backend answers pong; a Ctrl-C with keys typed right after it
#       takes only the Ctrl-C, and neither is kept as a failed download.
#       Then a :JupynvimConnect with the explorer listed and no disconnect
#       restarts the backend and downloads and uploads at the command: the
#       update's notice shows within LIM s and stays, with the explorer on
#       screen; and after a disconnect a deploy that was not asked for
#       downloads and uploads
#   G16 one real Ctrl-C while the probe stalls says it stopped the remote
#       check; one while the upload stalls: the same as G15, with the
#       upload's line, no error out of the connect, and the upload's ssh gone.
#       Then core_path in a directory that cannot be written: a typed
#       :JupynvimConnect lists the remote and says the backend there is
#       kept; once it can be written, a :JupynvimConnect with the explorer
#       listed and no disconnect uploads, and its notice shows, at the
#       command
#   g24 the explorer's tree on a new backend: master up, the remote's home
#       listed and a directory open; a file made there shows by itself (the
#       control). A :JupynvimConnect then starts a new backend at the
#       command, and the tree is listed and watched on it: a file made in
#       the open directory and one in the home after it show by themselves
#       within LIM s, with no hit-enter prompt and nothing raised
#   G17 auto_install = false with a good release on offer: a connect
#       downloads and uploads nothing and spends no channel on it. With
#       nothing at core_path the held row says auto_install is off and no
#       backend started, in place of the exit, and :messages has nothing
#       else of auto_install; with a backend then put there by hand it
#       answers pong and for 2 s no row, nor :messages, says anything of
#       auto_install; the log has the line; no hit-enter prompt
#   G17b G17 with a setup_cmd in front, which can be what exits: with
#       nothing at core_path the held row has the exit's line, naming
#       auto_install, and no row claims no backend started; :messages has
#       it once
#   G17c G17 at 50 columns, where the line for the exit does not fit: the
#       held row names auto_install in the short form, with no row saying
#       the backend exited; :messages has it once
#   G17d G17 with a backend placed by hand that answers, then a typed
#       :JupynvimUseJob for a job that has ended (the remote's srun exits
#       1): what exited is srun, a start that failed before it answered, so
#       the held row has the start failure line alone (its whole line, with
#       srun's code and error, is in the log) and no row, nor :messages,
#       says anything of auto_install
#   G18 G11 in the snacks picker explorer, which has no row of its own for
#       a listing that failed (the stand-in for Snacks.picker of
#       tests/spec/remote/explorer_list_spec.lua): a typed :JupynvimConnect at 80 columns
#       and a reconnect at 100: the refusal (at 80 its cause first, the whole
#       line in :messages; at 100 saying no backend started) stays on the
#       held row, with no hit-enter prompt; the listing's failure is in the
#       log
#   G19 what a command says of a backend that cannot start, after a refused
#       deploy, an empty remote home, 0.2 s per ssh channel (with no delay
#       the exit beats the call, and only the dead client's line runs), each
#       command after a :JupynvimDisconnect so that it deploys: the tampered
#       release at 50, 80 and 100 columns, one not published at 120. The
#       call's failure is not said again, the start of the backend said it
#       (the log has that); within LIM s the held row has the
#       refusal in the longest form that fits, the cause first (at 50 and 80
#       :messages has the whole line, saying no backend started), and for
#       1 s it stays with no hit-enter prompt and no row saying the call
#       failed
#   G20 the local install: :JupynvimInstall of a tampered release, then of
#       the good one; the install on first use of each. A tampered one is
#       refused by name, with what ssh-keygen said in one pair of brackets,
#       and nothing is installed; the good one says the signature was
#       verified, and the binary is the served file byte for byte; a
#       notebook opened on it starts its kernel. A first use says each note
#       of its install in one line that fits, with no hit-enter prompt and
#       no Enter sent (the refusal of a tampered release held, in the form
#       that fits), and :messages has each whole line. On macOS every core
#       and library it serves passes codesign --verify, the tampered ones too
#   G21 a notice inside the BufWriteCmd or BufReadCmd of a remote file. A
#       file open and edited, then the link goes (every ssh exits 255) and
#       the backend dies: its exit (SIGKILL) is on the held row. The next
#       call starts a backend through the dead link; that start fails and
#       its one line (jupynvim: fake did not start; :JupynvimConnect fake at
#       80 columns, the whole line in :messages and the log, where the call's
#       own line is said not to be said again) is said within LIM s and
#       stays for 1 s, with no hit-enter prompt and no row holding Neovim's
#       error head: on the last row for a :w, an ERROR in ErrorMsg's color
#       said after the write, as every failed write's line is (the buffer
#       stays modified), on the held row for an :edit, a quickfix
#       jump (no "(1 of 1)" over it), :JupynvimEdit and <CR> in the explorer
#       (which go through vim.cmd: no error raised at them). A vim.notify of
#       the user's that only hands the line on: the fitted line on the last
#       row, an ERROR, no prompt. Then a first use through a typed :edit with a
#       tampered release and a working old backend: the file opens and the
#       refusal is on the held row, and stays
#   G22 G21 under 'cmdheight' 0 (no message line until a message comes),
#       where a repaint wipes what a command said: the link gone, a :edit, a
#       quickfix jump, :JupynvimEdit, a :w and a :silent w (which have no row
#       of their own to say their line on, so they hold it like the others,
#       an ERROR that :silent does not hide); a first use through
#       a typed :edit with a tampered release. Within LIM s the held row says
#       why, and for 1 s it stays, with no hit-enter prompt. The same first use
#       with auto_install = false: the old backend serves the file and for
#       1 s no row says anything of auto_install, nor does :messages; the log
#       has the line. And the good release's update notice, an INFO, which at
#       this height is the float's INFO line on the held row
#   G23 a literal :silent around a connect or a :w, which hides a plain line
#       but keeps errors, as Vim's own do: nothing at core_path from a
#       mapping, a working backend typed, a :silent w with the link gone: the
#       line of the failed start is why the write failed, an ERROR, which
#       :silent does not hide: the last row shows it after the write,
#       :messages has it once, the buffer stays modified. A :silent w whose
#       backend dies while the write waits: the exit's own WARN is hidden,
#       the write's line, an ERROR, shows the same way. A WARN (a working
#       backend in a directory that cannot be written) stays hidden, as
#       :silent says, and the log has it; it was not told, so the next
#       deploy with no :silent then says it on the held row. Control: the
#       same connect with no :silent says it once
#   G24 'cmdheight' 1. A first use through :cc with auto_install = false:
#       the old backend serves the file, the jump's own line keeps the last
#       line, and for 1 s no row says anything of auto_install, nor does
#       :messages; the log has the line. With a working backend in a
#       directory that cannot be written: the WARN is held and the jump's own
#       line keeps the last line, and :messages has each once. A
#       vim.notify that rewrites the line and hands it on to Neovim's own:
#       the rewritten whole line stays at the hit-enter prompt
#   G25 'cmdheight' 0: a notice is held until a key is typed past its
#       grace, past what paints after it. A typed :JupynvimConnect and the
#       same from a <Cmd> mapping, each with a tampered release (the remote
#       keeps its backend), the good one (an INFO: at this height the
#       float's INFO line, on the held row and not on the last line) and a
#       working backend in a directory that cannot be written (a WARN);
#       :JupynvimOpenRemote and :edit of a notebook,
#       tampered, whose kernel starts: within LIM s the held row shows the
#       notice and it stays for 1 s, past the kernel's own line, which is in
#       :messages, with no hit-enter prompt. A slow download: its line stays
#       on the held row while it runs, then the update's takes its place. A
#       key typed past the grace ends the
#       hold and leaves no floating window. A first use through
#       :JupynvimGrep, whose own line stops at the hit-enter prompt: the Enter
#       that answers it leaves the refusal on the held row, and the next key
#       ends it, with the match in the quickfix list. A resize moves a held
#       line to the row above the new message row. A failed connect in a
#       literal :silent, with a timer that ticks: nothing stays armed to read
#       :messages. A message of three lines over a held line, at each
#       height: the Enter that answers its prompt, typed past the grace,
#       leaves the line, the next key ends it.
#   G26 'cmdheight' 1, a tampered release, a working backend: a refusal stays
#       held past the line a command says later. :edit and :JupynvimOpenRemote
#       of a notebook whose kernel starts, and :edit with a failed :silent! in
#       a BufWinEnter of the user's: for 1 s after the kernel's line the held
#       row shows the refusal, which is in :messages, with no hit-enter
#       prompt. :JupynvimGrep: the same, past `found 1 matches` and the
#       quickfix window. (A good release is an INFO, so G10's line takes the
#       row.)
#   G27 another plugin's line 300 ms after the first SafeState past a held
#       refusal, at 'cmdheight' 1 and 0: a vim.notify WARN, an echo, an empty
#       echo, an execute() of an echo, a :silent echo. The last row shows the
#       later line where Neovim shows one (the WARN, the echo) and the held
#       row the refusal, both for 1 s, no hit-enter prompt; at 'cmdheight' 1
#       the last row never repeats the refusal once it is held. At 0 the
#       connect is <Space>c, which opens no explorer whose listing can repaint
#       after the later line
#   G28 a mode message while a refusal is held, 'cmdheight' 1, 'showmode':
#       :edit of a remote file with i typed right after its Enter, of a
#       remote notebook with i i typed right after it is shown (a remote
#       notebook opens behind a placeholder, which takes no edit, and shows
#       in command mode, where i edits the cell and the next i inserts), of
#       a file with v, and :terminal then i within the grace: the
#       last row is -- INSERT --, -- VISUAL -- or -- TERMINAL -- and the held
#       row the refusal, both for 1 s
#   G29 the grace: a key typed 0.5 s after the refusal is held leaves it held
#       for 1 s more; one typed 2.1 s after ends it within 1 s, with no float
#       left
#   G30 a release host that fails, then comes back (a stand-in curl first on
#       PATH that fails as a host out of reach does until $WORK/net-up
#       exists): a deploy not asked for says the download failed; one again
#       within 60 s downloads nothing and says :JupynvimConnect retries;
#       with the host back, a typed :JupynvimConnect within 60 s of the
#       failure downloads at once: within LIM s the update's notice is the
#       last line with the explorer on screen, the remote's binary is the
#       served file, and the backend runs it
#
# LIM, the wait for each deploy or connect notice, is B10's 10 s at a
# 1-minute load of 8 or less and 50 s above; the load is printed.
#
#   bash tests/screen/signing/signing_screen.sh
set -u
if [ -z "${JNV_SIGNING_LANE:-}" ]; then
  source "$(dirname "$0")/../../lib/suite/test_env.sh"
  source "$(dirname "$0")/../../lib/suite/lanes.sh"
  run_lanes "signing screen" JNV_SIGNING_LANE "$0" 6
  exit $?
fi
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"

VERSION="$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$ROOT/core/Cargo.toml" | head -n 1)"
TAG="v$VERSION"
# The remote's arch as the deploy maps it (connect.lua ARCH_TRIPLE).
case "$(uname -m)" in
  arm64|aarch64) TRIPLE=aarch64-unknown-linux-musl ;;
  x86_64|amd64) TRIPLE=x86_64-unknown-linux-musl ;;
  *) echo "FAIL signing screen: this machine's uname -m ($(uname -m)) has no musl release triple"; exit 1 ;;
esac
ASSET="jupynvim-core-$TRIPLE"
case "$(uname -s)" in Darwin) EXT=dylib ;; *) EXT=so ;; esac
LIB="$ROOT/core/target/release/libjupynvim.$EXT"
# B10: a deploy or connect notice shows within 10 s at a 1-minute load of 8
# or less, within five times that above (the load is read once, here)
if [ -r /proc/loadavg ]; then LOAD="$(cut -d' ' -f1 /proc/loadavg)"
else LOAD="$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')"; fi
if perl -e 'exit !($ARGV[0] ne "" && $ARGV[0] <= 8)' "${LOAD:-}"; then LIM=10; else LIM=50; fi
echo "load ${LOAD:-unknown}: every deploy or connect notice is awaited for $LIM s"

send() { tmux send-keys -t "=$S:" "$@"; }
cap() { tmux capture-pane -p -t "=$S:"; }
last_line() { cap | tail -n 1; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
since() { perl -e "printf '%.3f', $(now) - $1"; }
rec() { rm -f "$WORK/rec"; send ":lua __rec($1)" Enter; nv_sync; cat "$WORK/rec" 2>/dev/null; }
# poll LIMIT_SECS CMD...: CMD every 0.05 s until it succeeds or LIMIT_SECS
# passed since T0; SEEN_AT is then the seconds from T0
poll() {
  local lim="$1"; shift
  SEEN_AT=""
  while :; do
    if "$@"; then SEEN_AT="$(since "$T0")"; return 0; fi
    perl -e "exit !($(now) - $T0 > $lim)" && return 1
    sleep 0.05
  done
}
last_has() { last_line | grep -qF -- "$1"; }
# The row a held WARN or ERROR is on: connect.lua's notice() holds it in a
# float right above the row a one-line message uses, at the right edge, so
# the screen's rows minus max('cmdheight', 1), 1-based. Every case starts
# at 24 rows and 'cmdheight' 0 or 1 (launch_case sets it); a resize sets it
# anew. Up to three lines are held, the newest on this row.
HROW=23
# CH0=1 when the case runs at 'cmdheight' 0 (launch_case sets it): there an
# INFO of ours is the float's INFO line, on the held row while nothing newer
# is held, and Neovim's own line of it goes at the next repaint
CH0=
held_line() { cap | sed -n "${HROW}p"; }
# held_has TEXT: the held row, trailing blanks off, ends with TEXT
held_has() {
  local l; l="$(held_line | sed 's/ *$//')"
  case "$l" in *"$1") return 0 ;; esac
  return 1
}
# held_shows TEXT: one of the three held rows has TEXT
held_shows() { cap | sed -n "$(( HROW - 2 )),${HROW}p" | grep -qF -- "$1"; }
# in the rows as wrapped lines join them, so a needle holds wherever the
# width of a temp path puts the wrap
screen_has() { tmux capture-pane -pJ -t "=$S:" | grep -qF -- "$1"; }
no_prompt() { ! cap | grep -qF "Press ENTER"; }
# with the rows joined: a long report wraps where Neovim puts it, and tmux
# does not know those rows as wrapped. Each row whole (-N): without it tmux
# drops the blanks a row ends in, so a report whose wrap comes right after a
# space joins without it (at 80 columns the x86_64 musl core's refusal ends
# its first row with the space of "its signature")
flat_has() { tmux capture-pane -pN -t "=$S:" | tr -d '\n' | grep -qF -- "$1"; }
same_file() { [ -f "$1" ] && [ -f "$2" ] && cmp -s "$1" "$2"; }
# the files of DIR other than NAMES (an upload left behind, a marker)
others_in() {
  local dir="$1" f n keep; shift
  for f in "$dir"/* "$dir"/.[!.]*; do
    [ -e "$f" ] || continue
    n="${f##*/}"; keep=0
    for k in "$@"; do [ "$n" = "$k" ] && keep=1; done
    [ "$keep" = 1 ] || printf '%s\n' "$n"
  done
}

# ── the plugin copy, the release key, the releases ──────
# The copy holds the Lua, core/Cargo.toml (the version), the library when it
# is built (put there by hand, so no background install starts) and a
# keys/allowed_signers that lists the throwaway release key.
P="$WORK/plug"
mkdir -p "$P/core/target/release" "$P/keys"
cp -R "$ROOT/lua" "$P/lua"
cp "$ROOT/core/Cargo.toml" "$P/core/Cargo.toml"
[ -f "$LIB" ] && cp "$LIB" "$P/core/target/release/"
env -u SSH_AUTH_SOCK ssh-keygen -q -t ed25519 -N '' -C jnv-test -f "$WORK/relkey" \
  || fail_later "ssh-keygen could not make the throwaway release key"
printf 'jupynvim-release %s jnv-test\n' "$(cut -d' ' -f1,2 "$WORK/relkey.pub")" > "$P/keys/allowed_signers"
# sign FILE: FILE.sig for this release's namespace, from ssh-keygen's stdout
sign() {
  env -u SSH_AUTH_SOCK ssh-keygen -q -Y sign -f "$WORK/relkey" -n "jupynvim-release-$TAG" \
    < "$1" > "$1.sig" && [ -s "$1.sig" ] || fail_later "ssh-keygen could not sign $1"
}
GOOD="$WORK/rel-good/$TAG/$ASSET"
BAD="$WORK/rel-tampered/$TAG/$ASSET"
mkdir -p "${GOOD%/*}" "${BAD%/*}"
cp "$BIN" "$GOOD"; sign "$GOOD"
# tamper FILE: one byte of FILE changed to another value (whatever it was),
# so that FILE is no longer the bytes its .sig is over. In a Mach-O the byte
# is one of its LC_UUID, the build's id, which nothing reads when the file
# runs or loads, and the file is then signed again ad hoc: its bytes match
# its code signature again (codesigned, below) and it runs as the file it
# was copied from. In any other file it is byte 4096.
tamper() {
  local kind
  kind="$(perl -e 'open(my $f, "+<", $ARGV[0]) or die; binmode $f;
    my ($at, $kind, $h) = (4096, "other", "");
    if (read($f, $h, 32) == 32 && unpack("V", $h) == 0xfeedfacf) {
      $kind = "macho";
      my $o = 32;
      for (1 .. unpack("x16 V", $h)) {
        seek($f, $o, 0); read($f, my $lc, 8) == 8 or last;
        my ($cmd, $size) = unpack("V V", $lc);
        if ($cmd == 0x1b) { $at = $o + 8; last }
        last if $size < 8;
        $o += $size;
      }
    }
    seek($f, $at, 0); read($f, my $b, 1) == 1 or die;
    seek($f, $at, 0); print $f chr((ord($b) + 1) % 256); close($f) or die;
    print $kind' "$1")" || { fail_later "could not change a byte of $1"; return 1; }
  if [ "$kind" = macho ] && [ "$(uname -s)" = Darwin ]; then
    /usr/bin/codesign -f -s - "$1" 2> /dev/null || fail_later "codesign could not sign $1 again"
  fi
}
# the tampered release: signed, then one byte changed
cp "$BIN" "$BAD"; sign "$BAD"
tamper "$BAD"
holds "the tampered asset differs from the good one" '! cmp -s "$GOOD" "$BAD"'
# codesigned LABEL FILE...: on macOS each FILE (LABEL names them all)
# passes codesign --verify.
# macOS stops, with a crash report, a process that runs or loads a binary
# whose code signature does not match its bytes, so every binary a release
# here serves has to pass it, the tampered ones too: a check that let one
# through would then start a binary that runs. Other systems have no code
# signature.
codesigned() {
  local label="$1" f bad=""; shift
  if [ "$(uname -s)" != Darwin ]; then
    echo "   $label: $(uname -s) has no code signature to check"
    return 0
  fi
  for f in "$@"; do
    /usr/bin/codesign --verify "$f" 2> /dev/null || bad="$bad ${f#"$WORK"/}"
  done
  holds "$label pass codesign --verify (failing:${bad:- none})" '[ -z "$bad" ]'
}
codesigned "the good and the tampered asset" "$GOOD" "$BAD"

# ── the fake remote ─────────────────────────────────────
mkdir -p "$WORK/fakebin" "$WORK/remote-tmp"
printf '#!/bin/sh\nexec /bin/sh '\''%s'\'' "$@"\n' "$ROOT/tests/lib/remote/fake_ssh.sh" > "$WORK/fakebin/ssh"
chmod 755 "$WORK/fakebin/ssh"
# The remote's login shell: /bin/sh with a temp dir of this run, as a login
# environment gives one, so the backend's start-up sweep of its temp dir
# reads a dir of this run, never this machine's own.
printf '#!/bin/sh\nTMPDIR='\''%s'\''; export TMPDIR\nexec /bin/sh "$@"\n' "$WORK/remote-tmp" > "$WORK/loginsh"
# And the same 0.2 s slower per channel, as a real link is: without it the
# fake's exit wins the race with a call that is on its way.
printf '#!/bin/sh\n/bin/sleep 0.2\nTMPDIR='\''%s'\''; export TMPDIR\nexec /bin/sh "$@"\n' "$WORK/remote-tmp" > "$WORK/loginsh-slow"
chmod 755 "$WORK/loginsh" "$WORK/loginsh-slow"
# seed_home NAME OLD: the remote's home for case NAME, its backend OLD (a
# file to copy, or the text OLD)
seed_home() {
  local h="$WORK/home-$1"
  mkdir -p "$h/.local/bin"
  if [ "$2" = OLD ]; then printf 'OLD\n' > "$h/.local/bin/jupynvim-core"; else cp "$2" "$h/.local/bin/jupynvim-core"; fi
  chmod 755 "$h/.local/bin/jupynvim-core"
}

cat > "$WORK/init-plug.lua" <<LUA
vim.opt.runtimepath:prepend("$P")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false,
  remote = { fake = { host = "u@fake.invalid" } } })
local function put(name, text)
  local f = io.open("$WORK/" .. name .. ".tmp", "w"); f:write(text); f:close()
  os.rename("$WORK/" .. name .. ".tmp", "$WORK/" .. name)
end
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) put("sync", tostring(n)) end
-- the remote's backend, and its answer to a ping
vim.keymap.set("n", "<Space>c", function()
  local ok, client = pcall(require("jupynvim").client_for, "fake")
  if not ok then put("ping", "client_for failed: " .. tostring(client)); return end
  put("corepid", tostring(client.pid))
  local err, res = client:call_sync("ping", {}, 10000)
  put("ping", err and ("error: " .. tostring(err)) or tostring(res))
end)
-- the control: a notice of g:jnv_long's text, from a mapping as the
-- deploy's is
vim.keymap.set("n", "<Space>n", function() vim.notify(vim.g.jnv_long or "", vim.log.levels.ERROR) end)
-- the connect as an Ex command from a mapping, both ways
vim.keymap.set("n", "<Space>d", "<Cmd>JupynvimConnect fake<CR>")
vim.keymap.set("n", "<Space>e", ":JupynvimConnect fake<CR>")
-- and inside a literal :silent
vim.keymap.set("n", "<Space>s", "<Cmd>silent JupynvimConnect fake<CR>")
-- the explorer's listing guard, shortened to JNV_TEST_LISTWAIT s; an
-- explorer whose guard is not a field (the code before it was) arms it as a
-- literal 35000 ms deferral, shortened the same way
if vim.env.JNV_TEST_LISTWAIT then
  local ms = tonumber(vim.env.JNV_TEST_LISTWAIT) * 1000
  require("jupynvim.remote.explorer")._list_timeout_ms = ms
  local defer = vim.defer_fn
  vim.defer_fn = function(fn, t) return defer(fn, t == 35000 and ms or t) end
end
if vim.env.JNV_TEST_AUTO_OFF == "1" then require("jupynvim").config.auto_install = false end
-- the install a first use runs starts JNV_TEST_INSTALL_WAIT ms late, so what
-- the open said before it stays on screen long enough to be read
if vim.env.JNV_TEST_INSTALL_WAIT then
  local Install = require("jupynvim.backend.install")
  local run = Install.run
  Install.run = function(...)
    vim.wait(tonumber(vim.env.JNV_TEST_INSTALL_WAIT), function() return false end, 50)
    return run(...)
  end
end
if vim.env.JNV_TEST_NOSHOWMODE == "1" then vim.o.showmode = false end
if vim.env.JNV_TEST_CMDHEIGHT0 == "1" then vim.o.cmdheight = 0 end
-- the file JNV_TEST_KERNEL_MARK at the first SafeState after a kernel's line
-- or a search's: a test can wait for that with no key, and a key typed would
-- end a held line. Not a read of :messages: at 'cmdheight' 0 that blanks the
-- last row over a float, as any print does outside a typed key
if vim.env.JNV_TEST_KERNEL_MARK then
  local echo = vim.api.nvim_echo
  vim.api.nvim_echo = function(chunks, history, opts)
    local text = tostring(chunks[1] and chunks[1][1])
    if text:find("kernel '", 1, true) or text:find("^found ") then
      vim.api.nvim_create_autocmd("SafeState", { once = true, callback = vim.schedule_wrap(function()
        put(vim.fn.fnamemodify(vim.env.JNV_TEST_KERNEL_MARK, ":t"), "")
      end) })
    end
    return echo(chunks, history, opts)
  end
end
-- a timer with nothing to paint and a repaint now and then, as a statusline's
-- refresh is: each tick is a SafeState, and a read of :messages at one that
-- follows a repaint would blank the last row at 'cmdheight' 0
if vim.env.JNV_TEST_TICK == "1" then
  local n, timer = 0, vim.uv.new_timer()
  timer:start(100, 100, vim.schedule_wrap(function()
    n = n + 1
    if n % 5 == 0 then vim.cmd("redraw") end
  end))
end
-- a plugin's message of three lines, after the first SafeState that follows
-- a refusal: a hit-enter prompt over a held line, with no key typed since
if vim.env.JNV_TEST_LATE_PROMPT == "1" then
  local echo, armed = vim.api.nvim_echo, false
  vim.api.nvim_echo = function(chunks, history, opts)
    if not armed and tostring(chunks[1] and chunks[1][1]):find("refused", 1, true) then
      armed = true
      vim.api.nvim_create_autocmd("SafeState", { once = true, callback = function()
        vim.defer_fn(function() print("one\ntwo\nthree") end, 300)
      end })
    end
    return echo(chunks, history, opts)
  end
end
-- another plugin's later line, 300 ms after the first SafeState that follows
-- a refusal, from a timer, with no key typed since; then the file
-- JNV_TEST_LATER_MARK. A vim.notify WARN, a plain echo, an empty echo, an
-- execute() of an echo and a :silent echo
if vim.env.JNV_TEST_LATER then
  local echo, armed = vim.api.nvim_echo, false
  local kinds = {
    warn = function() vim.notify("jupynvim: LSP probe failed on fake", vim.log.levels.WARN) end,
    echo = function() vim.cmd("echo 'a foreign line'") end,
    blank = function() vim.cmd("echo ''") end,
    exec = function() vim.fn.execute("echo 1") end,
    silent = function() vim.cmd("silent echo 1") end,
  }
  local later = kinds[vim.env.JNV_TEST_LATER]
  vim.api.nvim_echo = function(chunks, history, opts)
    if not armed and tostring(chunks[1] and chunks[1][1]):find("refused", 1, true) then
      armed = true
      vim.api.nvim_create_autocmd("SafeState", { once = true, callback = function()
        local t = vim.uv.new_timer()
        t:start(300, 0, vim.schedule_wrap(function()
          t:close()
          later()
          local f = io.open(vim.env.JNV_TEST_LATER_MARK, "w"); f:close()
        end))
      end })
    end
    return echo(chunks, history, opts)
  end
end
-- a config's silent! loadview, which fails and shows no line
if vim.env.JNV_TEST_SILENT_FAIL == "1" then
  vim.api.nvim_create_autocmd("BufWinEnter", { pattern = "*.ipynb", command = "silent! nosuchcmd" })
end
-- dev_core = true on a machine where the cross build cannot start: its
-- program is one that is not there, as cargo is without a Rust toolchain
if vim.env.JNV_TEST_NOCARGO then
  local J = require("jupynvim")
  J.config.remote.fake.dev_core = true
  J._cross_build_cmd = function(triple)
    return { vim.env.JNV_TEST_NOCARGO, "zigbuild", "--release", "--target", triple, "--package", "jupynvim-core" }
  end
end
LUA

# A curl a tenth of LIM slow (JNV_SLOW_S seconds when that is set) for a
# release asset (not its .sig), first on PATH with SLOWCURL=1, so the screen
# can be read while the download runs: $WORK/curl-busy is there for as long
# as it waits and downloads. With $WORK/curl-fast there it does not wait.
REALCURL="$(command -v curl)" || fail_later "curl is not on PATH"
mkdir -p "$WORK/slowbin"
cat > "$WORK/slowbin/curl" <<SH
#!/bin/sh
for a in "\$@"; do last=\$a; done
case \$last in
  *.sig) exec '$REALCURL' "\$@" ;;
esac
[ ! -e '$WORK/curl-fast' ] || exec '$REALCURL' "\$@"
: > '$WORK/curl-busy'
# in steps of 0.2 s: the plugin ends a download by killing this script, and a
# single long sleep under it would run on as an orphan (the run's leftover check)
n=0; while [ \$n -lt \$(( \${JNV_SLOW_S:-$(( LIM / 10 ))} * 5 )) ]; do sleep 0.2; n=\$((n + 1)); done
'$REALCURL' "\$@"; rc=\$?
rm -f '$WORK/curl-busy'
exit \$rc
SH
chmod 755 "$WORK/slowbin/curl"

# the plugin's cache dir in case NAME: stdpath("cache") .. "/jupynvim"
cache_of() { printf '%s' "$WORK/cache-$1/nvim/jupynvim"; }
# launch_case NAME COLS RELEASE [MASTER [RPATH]]: nvim at COLS x 24 on the
# plugin copy, the fake remote's home home-NAME, the release dir RELEASE,
# and a cache and state dir of the case's own (no release cached, no deploy
# record). With MASTER, the ControlMaster is that file (JNV_FAKE_MASTER:
# down until the auth terminal makes it), else always up; with RPATH, the
# remote's PATH. NOSHOWMODE=1 sets 'noshowmode' (as a statusline plugin
# does); CMDHEIGHT0=1 sets 'cmdheight' to 0 (no message line until one is
# shown). SLOWCURL=1 puts the slow curl first on PATH, SLOW_S=N makes it N
# seconds slow; NOCARGO=1 sets dev_core = true with a cross build that
# cannot start; LISTWAIT=N shortens the explorer's listing guard to N s;
# FAKE_OS=NAME is the remote's uname -s, FAKE_MACHINE=NAME its uname -m;
# AUTO_OFF=1 sets auto_install = false;
# LOGINSH=FILE is the remote's login shell; INIT=FILE the init file; OPEN=FILE
# a file on nvim's command line, whose open owns the screen, so nothing is
# typed and the screen size is not asked; PREPATH=DIR goes first on PATH;
# KERNEL_MARK=1 writes $WORK/kernel-NAME at the first SafeState after a
# kernel's line or a search's;
# SILENT_FAIL=1 adds a failed :silent! to every BufWinEnter of a notebook.
# TICK=1 adds a timer that ticks with nothing to paint and repaints now and then.
# LATE_PROMPT=1 prints three lines 300 ms after the first SafeState past a refusal.
# LATER=KIND says KIND's later line 300 ms after the first SafeState past a
# refusal, then writes $WORK/later-NAME (warn, echo, blank, exec, silent).
KERNEL_MARK=
LATER=
SILENT_FAIL=
LOGINSH=
INIT=
OPEN=
PREPATH=
FAKE_OS=
FAKE_MACHINE=
AUTO_OFF=
NOSHOWMODE=
CMDHEIGHT0=
SLOWCURL=
SLOW_S=
NOCARGO=
LISTWAIT=
launch_case() {
  local name="$1" cols="$2" rel="$3" master="${4:-}" rpath="${5:-}"
  rm -f "$WORK/rec" "$WORK/ping" "$WORK/corepid"
  HROW=23
  CH0="${CMDHEIGHT0:+1}"
  stop_session
  # the command goes in a file: typed whole, a line this long was not even
  # echoed by the pane's shell within 20 s
  cat > "$WORK/launch-$name.sh" <<SH
cd '$WORK' || exit 1
PATH='$WORK/fakebin':"\$PATH"
JNV_FAKE_HOME='$WORK/home-$name'
JNV_FAKE_SHELL='${LOGINSH:-$WORK/loginsh}'
JNV_FAKE_SSH_LOG='$WORK/ssh-$name.log'
JUPYNVIM_RELEASE_BASE='file://$rel'
XDG_CACHE_HOME='$WORK/cache-$name'
XDG_STATE_HOME='$WORK/state-$name'
export PATH JNV_FAKE_HOME JNV_FAKE_SHELL JNV_FAKE_SSH_LOG JUPYNVIM_RELEASE_BASE XDG_CACHE_HOME XDG_STATE_HOME
${master:+JNV_FAKE_MASTER='$master'; export JNV_FAKE_MASTER}
${rpath:+JNV_FAKE_PATH='$rpath'; export JNV_FAKE_PATH}
${FAKE_OS:+JNV_FAKE_OS='$FAKE_OS'; export JNV_FAKE_OS}
${FAKE_MACHINE:+JNV_FAKE_MACHINE='$FAKE_MACHINE'; export JNV_FAKE_MACHINE}
${AUTO_OFF:+JNV_TEST_AUTO_OFF=1; export JNV_TEST_AUTO_OFF}
${NOSHOWMODE:+JNV_TEST_NOSHOWMODE=1; export JNV_TEST_NOSHOWMODE}
${CMDHEIGHT0:+JNV_TEST_CMDHEIGHT0=1; export JNV_TEST_CMDHEIGHT0}
${SLOWCURL:+PATH='$WORK/slowbin':"\$PATH"; export PATH}
${PREPATH:+PATH='$PREPATH':"\$PATH"; export PATH}
${SLOW_S:+JNV_SLOW_S='$SLOW_S'; export JNV_SLOW_S}
${NOCARGO:+JNV_TEST_NOCARGO='$WORK/no-cargo-here/cargo'; export JNV_TEST_NOCARGO}
${LISTWAIT:+JNV_TEST_LISTWAIT='$LISTWAIT'; export JNV_TEST_LISTWAIT}
${KERNEL_MARK:+JNV_TEST_KERNEL_MARK='$WORK/kernel-$name'; export JNV_TEST_KERNEL_MARK}
${SILENT_FAIL:+JNV_TEST_SILENT_FAIL=1; export JNV_TEST_SILENT_FAIL}
${TICK:+JNV_TEST_TICK=1; export JNV_TEST_TICK}
${LATE_PROMPT:+JNV_TEST_LATE_PROMPT=1; export JNV_TEST_LATE_PROMPT}
${INSTALL_WAIT:+JNV_TEST_INSTALL_WAIT='$INSTALL_WAIT'; export JNV_TEST_INSTALL_WAIT}
${LATER:+JNV_TEST_LATER='$LATER'; JNV_TEST_LATER_MARK='$WORK/later-$name'; export JNV_TEST_LATER JNV_TEST_LATER_MARK}
exec nvim -u '${INIT:-$WORK/init-plug.lua}' ${OPEN:+'$OPEN'} 2>'$WORK/stderr-$name'
SH
  tmux new-session -d -s "$S" -x "$cols" -y 24
  send "sh $WORK/launch-$name.sh" Enter
  if ! jnv_wait_nvim_up 20; then
    fail_later "$name: nvim did not start within 20s"
    cap | grep -v '^$' | tail -n 5
    return 1
  fi
  [ -z "$OPEN" ] || return 0
  nv_sync
  local room want=$(( cols - 12 ))
  room="$(rec "vim.o.columns .. ' ' .. vim.v.echospace")"
  holds "$name: the screen is $cols columns with $want cells of message room ($room)" '[ "$room" = "$cols $want" ]'
}
quit_nvim() {
  send Escape; send Escape; send ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "nvim did not quit within 15s of :qa!"
}
# connect: <Space>c, from T0
connect() {
  T0="$(now)"
  send -l " c"
}
# the ping's answer (or what came instead), once the mapping wrote one
ping_answer() { jnv_wait_lines "$WORK/ping" 0 25; cat "$WORK/ping" 2>/dev/null; }
# tree_runs PID BIN: the pids of PID and of what runs under it whose command
# begins with the path BIN, one a line. The process nvim spawned is ssh (the
# stand-in under test); the remote's shell under it waits for the backend,
# which is a process of its own: the wrapper of M._build_ssh_cmd runs the
# command word from a sh that stays, so ssh's end ends the session.
tree_runs() {
  ps -axo pid=,ppid=,command= | awk -v root="$1" -v bin="$2" '
    { pid = $1; ppid = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); par[pid] = ppid; cmd[pid] = $0 }
    END {
      for (p in cmd) {
        q = p
        while (q != "" && q != 0 && !(q in seen)) {
          if (q == root) { if (index(cmd[p], bin) == 1) print p; break }
          q = par[q]
        }
      }
    }'
}
# backend_runs LABEL NAME: the backend nvim spawned runs case NAME's remote
# binary: a process under the one the mapping wrote (PID), whose command is
# that binary. Its pids are kept for backend_gone. A backend just spawned
# (g24 looks as soon as the client has its pid) starts the binary a moment
# later, from the remote's shell under ssh, which a busy host makes long
# enough for one look to come first: the tree is looked at until the binary
# shows, PID ends or LIM seconds pass.
backend_runs() {
  PID="$(cat "$WORK/corepid" 2>/dev/null)"
  RBIN="$WORK/home-$2/.local/bin/jupynvim-core"
  BPIDS=""
  local t_end=$(( SECONDS + LIM ))
  while [ -n "$PID" ]; do
    BPIDS="$(tree_runs "$PID" "$RBIN" | tr '\n' ' ')"
    if [ -n "$BPIDS" ] || [ "$SECONDS" -ge "$t_end" ] || ! ps -p "$PID" >/dev/null 2>&1; then break; fi
    sleep 0.05
  done
  holds "$1 the backend runs the remote's binary (pid ${PID:-none}, the binary ${BPIDS:-none})" \
    '[ -n "$PID" ] && [ -n "$BPIDS" ]'
}
# quit_case LABEL: :qa!, then no backend is left within 10 s: neither the
# process nvim spawned nor the binary under it
backend_gone() {
  [ -n "$PID" ] || return 1
  ps -p "$PID" >/dev/null 2>&1 && return 1
  local b
  for b in ${BPIDS:-}; do ps -p "$b" >/dev/null 2>&1 && return 1; done
  return 0
}
quit_case() {
  quit_nvim
  T0="$(now)"
  poll 10 backend_gone
  holds "$1 after :qa! no backend is left (${SEEN_AT:-still running after 10} s)" '[ -n "$SEEN_AT" ]'
}
# typed CMD: CMD typed on the command line and run, from T0; keys KEYS:
# a mapping's keys, from T0
typed() { T0="$(now)"; send -l ":$1"; send Enter; }
keys() { T0="$(now)"; send -l "$1"; }
# settled LAST MARK: the last line is LAST (trailing blanks aside) and the
# explorer is on screen (MARK, a file in the remote's home)
last_is() { [ "$(last_line | sed 's/ *$//')" = "$1" ]; }
settled() { last_is "$1" && screen_has "$2"; }
# steady SECS CMD...: CMD holds at each check for the next SECS seconds
steady() {
  local lim="$1" t0; shift; t0="$(now)"
  while perl -e "exit !($(now) - $t0 < $lim)"; do "$@" || return 1; sleep 0.05; done
}
# the backend client_for spawned for ALIAS: its pid, also put where
# backend_runs reads it
backend_pid() {
  local pid
  pid="$(rec "(require('jupynvim').clients['$1'] or {}).pid or ''")"
  printf '%s' "$pid" > "$WORK/corepid"
  printf '%s' "$pid"
}
messages() { rec "table.concat(vim.split(vim.fn.execute('messages'), '\n', { trimempty = true }), ' | ')"; }
no_exit_row() { ! cap | grep -qF "exited (code="; }
# seed_connect NAME: case NAME's remote home with the old backend and a
# file the explorer shows
seed_connect() { seed_home "$1" OLD; : > "$WORK/home-$1/marker-$1.ipynb"; }
# connected LABEL NAME ALIAS LAST NOTICES: the connect started at T0
# deployed the good release: within LIM s the last line is LAST and the
# explorer is on screen, and both stay for half a second (a prompt would
# show at once; this is for a message scheduled after) with no hit-enter
# prompt; :messages holds NOTICES (" | " between them) in a row; the
# remote's binary is the served file; the backend runs it
connected() {
  local label="$1" name="$2" alias="$3" upd="$4" seq="$5" screen msgs
  poll "$LIM" settled "$upd" "marker-$name.ipynb"
  holds "$label within $LIM s the last line is: $upd, with the explorer on screen (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ]'
  holds "$label and so it stays for half a second, with no hit-enter prompt" \
    'steady 0.5 settled "$upd" "marker-$name.ipynb" && no_prompt'
  screen="$(cap)"
  printf '%s\n' "$screen" | tail -n 3
  holds "$label no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
  msgs="$(messages)"
  holds "$label the notices were: $seq ($msgs)" 'printf "%s\n" "$msgs" | grep -qF -- "$seq"'
  holds "$label the remote's binary is the served file byte for byte" \
    'same_file "$WORK/home-$name/.local/bin/jupynvim-core" "$GOOD"'
  backend_pid "$alias" > /dev/null
  backend_runs "$label" "$name"
}
# typing LABEL: ihello shows within 2 s and lands in the buffer
typing() {
  local label="$1" line
  send Escape
  T0="$(now)"
  send -l "ihello"
  poll 2 screen_has "hello"
  holds "$label: typed text (ihello) shows within 2 s (${SEEN_AT:-never})" '[ -n "$SEEN_AT" ]'
  send Escape
  line="$(rec "vim.api.nvim_get_current_line()")"
  holds "$label: and it is the buffer's line ($line)" '[ "$line" = hello ]'
}

# The notices more than one lane waits for.
REFUSED="jupynvim: fake: v$VERSION backend refused: bad signature"
DL80="jupynvim: downloading the signed v$VERSION backend for fake ..."
DL50="jupynvim: downloading backend ..."
UPDATED="jupynvim: backend v$VERSION updated on fake (signature checked)"
UP80="jupynvim: uploading backend to fake ..."
UP50="jupynvim: uploading backend ..."
UPD50="jupynvim: backend updated on fake"
AUTOGONE="jupynvim: fake: auto_install is off; no backend started"
# what the log has of auto_install = false, which nothing says
AUTOLOG="auto_install = false, so the signed release was neither downloaded nor uploaded"
# a backend that can run where this user cannot write: said once
KEEPRO="jupynvim: fake: could not write to core_path; it keeps its backend"
KEEPLOG="in a directory this user cannot write, so nothing was uploaded"
# no_auto_said: no row says anything of auto_install, no hit-enter prompt,
# no error head, nothing raised
no_auto_said() { ! cap | grep -qE "auto_install (is )?off" && no_prompt && no_head && no_raise; }
# auto_messages: how many :messages entries speak of auto_install, in any
# of its forms
auto_messages() {
  rec "#vim.tbl_filter(function(l) return l:find([[auto_install is off]], 1, true) ~= nil or l:find([[auto_install off]], 1, true) ~= nil end, vim.split(vim.fn.execute('messages'), '\n'))"
}
# readonly_bin NAME / writable_bin NAME: the directory of case NAME's remote
# backend made one this user cannot write, and writable again (before the
# run's own cleanup removes it)
readonly_bin() { chmod a-w "$WORK/home-$1/.local/bin"; }
writable_bin() { chmod u+w "$WORK/home-$1/.local/bin"; }
# The link goes (link_gone: the backend that answered is killed) and the next
# call starts a backend through a link that is down. That start fails, and its
# exit says one line (recover.lua, the start failure of an alias with no
# notebook): the line of what the call needed (a write, a read) is not said
# again (M._call_failed branch 1), it goes to the log. At 80 columns the held
# row has the third form of the line, and the log the whole one.
NOSTART_LINK="jupynvim: fake did not start; :JupynvimConnect fake"
NOSTART_LINK_WHOLE="jupynvim: the fake backend could not be started (connection failed: ssh: connect to host fake.invalid port 22: Operation timed out). :JupynvimConnect fake if the connection is gone"
# what the log has for a call whose backend did not start, that exit said
NOTSAID="not said again, the start of the fake backend said it: "
WFAIL="$NOSTART_LINK"
RFAIL="$NOSTART_LINK"
# A backend that answered and dies while a write waits for it (G23f): the
# write fails with the editor's own line for that exit (recover.lua, a remote
# call in flight at the exit), fitted at 80 columns, the whole line in the log
WEXIT="jupynvim: the fake backend exited (SIGKILL); :JupynvimConnect fake"
WEXIT_WHOLE="jupynvim: the fake backend exited (SIGKILL); :JupynvimConnect fake if the connection is gone"
# info_has TEXT: an INFO of ours shows TEXT where it shows: the held row at
# 'cmdheight' 0, else the last line
info_has() { if [ -n "$CH0" ]; then held_has "$1"; else last_has "$1"; fi; }
# info_where: the words for that place in a row's name
info_where() { if [ -n "$CH0" ]; then printf '%s' "the held row (an INFO at 'cmdheight' 0)"; else printf '%s' "the last line"; fi; }
# downloading LINE: LINE shows where an INFO does while the slow curl runs
downloading() { [ -e "$WORK/curl-busy" ] && info_has "$1"; }

# ssh first on PATH that fails as a dead connection does while
# $WORK/link-down is there. Only that stops a backend coming back: the fake's
# master file is asked by -O check alone.
mkdir -p "$WORK/linkbin"
cat > "$WORK/linkbin/ssh" <<SH
#!/bin/sh
if [ -e '$WORK/link-down' ]; then
  echo "ssh: connect to host fake.invalid port 22: Operation timed out" >&2
  exit 255
fi
exec '$WORK/fakebin/ssh' "\$@"
SH
chmod 755 "$WORK/linkbin/ssh"
# link_gone LABEL: the link goes and the backend with it, as when the laptop
# sleeps. Rows of link_gone and says start with $CASE.
CASE=
link_gone() {
  : > "$WORK/link-down"
  local pid; pid="$(backend_pid fake)"
  [ -z "$pid" ] || kill -9 "$pid"
  T0="$(now)"
  poll "$LIM" held_shows "exited (SIGKILL)"
  holds "$CASE $1: the backend's exit is held (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
}
no_head() { ! cap | grep -qF "Autocommands for"; }
no_raise() { ! cap | grep -qE "E5108|stack traceback"; }
# says LABEL LINE: a WARN or an ERROR of ours: within LIM s the held row
# shows LINE, and so it stays
says() {
  WANT="$2"
  poll "$LIM" held_has "$WANT"
  holds "$CASE $1: within $LIM s the held row shows: $WANT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  holds "$CASE $1: for 1 s after it stays, no hit-enter prompt, no error head, nothing raised" \
    'steady 1 held_has "$WANT" && no_prompt && no_head && no_raise'
  cap | grep -v '^ *$' | tail -n 3
}
# says_plain LABEL LINE: a line of the editor's own a write at 'cmdheight' 1
# in Normal mode says on the message row (M._say_own; why the write failed is
# an ERROR, said after the write): on the last row, not a held one. Within LIM
# s the last line is LINE, and so it stays, with no hit-enter prompt, no error
# head, nothing raised
says_plain() {
  WANT="$2"
  poll "$LIM" last_has "$WANT"
  holds "$CASE $1: within $LIM s the last line shows: $WANT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  holds "$CASE $1: for 1 s after it stays, no hit-enter prompt, no error head, nothing raised" \
    'steady 1 last_has "$WANT" && no_prompt && no_head && no_raise'
  cap | grep -v '^ *$' | tail -n 3
}
# err_sgr: the foreground tmux writes for ErrorMsg in this Neovim, as the
# parameters of its escape (38;2;R;G;B with 'termguicolors', else the cterm
# color's). rec types a line, which takes the last row: read it before what it
# is compared with is on screen.
err_sgr() {
  rec "(function() local h = vim.api.nvim_get_hl(0, { name = 'ErrorMsg', link = false }) if vim.o.termguicolors then return h.fg and ('38;2;%d;%d;%d'):format(math.floor(h.fg / 65536), math.floor(h.fg / 256) % 256, h.fg % 256) or '' end local c = h.ctermfg if not c then return '' end if c < 8 then return 30 + c elseif c < 16 then return 82 + c end return '38;5;' .. c end)()"
}
# last_painted SGR: the last row is drawn in that foreground (an ERROR's
# color, not a WARN's); held_painted SGR: the held row is
last_painted() {
  [ -n "$1" ] && tmux capture-pane -e -p -t "=$S:" | tail -n 1 | grep -qE -- "(\[|;)$1(m|;)"
}
held_painted() {
  [ -n "$1" ] && tmux capture-pane -e -p -t "=$S:" | sed -n "${HROW}p" | grep -qE -- "(\[|;)$1(m|;)"
}
# says_info LABEL LINE: an INFO of ours, which is never held: within LIM s
# it shows LINE where an INFO shows (info_has), and so it stays; at
# 'cmdheight' 0 the last line does not have it too (on screen once)
once_info() { [ -z "$CH0" ] || ! last_has "$WANT"; }
says_info() {
  WANT="$2"
  poll "$LIM" info_has "$WANT"
  holds "$CASE $1: within $LIM s $(info_where) shows: $WANT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  if [ -n "$CH0" ]; then
    holds "$CASE $1: for 1 s after it stays there and not on the last line (on screen once), no hit-enter prompt, no error head, nothing raised" \
      'steady 1 info_has "$WANT" && once_info && no_prompt && no_head && no_raise'
  else
    holds "$CASE $1: for 1 s after it stays, no hit-enter prompt, no error head, nothing raised" \
      'steady 1 last_has "$WANT" && no_prompt && no_head && no_raise'
  fi
  cap | grep -v '^ *$' | tail -n 2
}
gone() { ! held_has "$WANT"; }
at_prompt() { ! no_prompt; }
floating() { rec "#vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative ~= '' end, vim.api.nvim_list_wins())"; }
# until_after SECS: wait until SECS past the moment the last poll saw its line
# (T0 + SEEN_AT)
until_after() {
  local at; at="$(perl -e "printf '%.3f', $T0 + ${SEEN_AT:-0} + $1")"
  while perl -e "exit !($(now) < $at)"; do sleep 0.05; done
}
# a_key LABEL: past the grace (2.1 s after the line was seen held) a key
# typed; within 1 s the held row has no $WANT and no float is left. rec
# types keys, so it comes last.
a_key() {
  local c was=
  until_after 2.1
  held_has "$WANT" && was=1
  T0="$(now)"
  send -l j
  poll 1 gone
  holds "$CASE $1: held until a key typed past the grace, and within 1 s of it the held row has no: $WANT (${SEEN_AT:-never} s)" \
    '[ -n "$was" ] && [ -n "$SEEN_AT" ]'
  c="$(floating)"
  holds "$CASE $1: and no floating window is left ($c)" '[ -n "$was" ] && [ "$c" = 0 ]'
}
# clear_held: end what is held before a command that says the same line
# again, so the poll after it reads only a line said after it (a command
# typed within the grace leaves a held line on screen): Escape, typed every
# half second, until the held row has no $WANT, which the first key past
# the grace of the newest line brings; at most 6 s
cleared() { gone && return 0; send Escape; sleep 0.5; return 1; }
clear_held() {
  T0="$(now)"
  poll 6 cleared
  holds "$CASE before the next command, a key past the grace ends the hold: the held row has no $WANT (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ]'
}
# shown LABEL: within LIM s of T0 the held row shows the refusal
shown() {
  poll "$LIM" held_has "$REFUSED"
  holds "$CASE $1: within $LIM s the held row shows: $REFUSED (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
}
# stays LABEL: the held row shows the refusal, and so it stays for 1 s
stays() {
  holds "$CASE $1: and for 1 s the held row shows the refusal, no hit-enter prompt, no error head, nothing raised" \
    'steady 1 held_has "$REFUSED" && no_prompt && no_head && no_raise'
}
# messages_has LINE: how many :messages entries are LINE
messages_has() {
  rec "#vim.tbl_filter(function(l) return vim.trim(l) == [[$1]] end, vim.split(vim.fn.execute('messages'), '\n'))"
}

# G19: a command, and what it left on the two bottom rows
log_count() { cat "$(cache_of "$NAME")/lua.log" 2>/dev/null | grep -cF -- "$1"; }
logged_more() { [ "$(log_count "$1")" -gt "$2" ]; }
no_call_row() { ! cap | tail -n 2 | grep -qE " failed: |backend not running|exited \(code="; }
# route LABEL LOGGED DO...: DO runs a command with the remote's backend out of
# reach, and LOGGED, the line the log has for that (the caller's failure is not
# said again, the start of the backend said it), goes to the log; then
# the last line is $WANT and stays
# (WANT and WHOLE, or for the explorer's / RWANT and RWHOLE): when WHOLE is
# set, :messages has one more WHOLE after it, the whole line of what the
# held row has in a shorter form
route() {
  local label="$1" logged="$2" n w0 w1 want="${RWANT:-$WANT}" whole="${RWHOLE:-$WHOLE}"; shift 2
  n="$(log_count "$logged")"
  [ -z "$whole" ] || w0="$(messages_has "$whole")"
  "$@"
  poll "$LIM" logged_more "$logged" "$n"
  holds "G19 $NAME $label: within $LIM s the log has: $logged (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  T0="$(now)"
  poll "$LIM" held_has "$want"
  holds "G19 $NAME $label: within $LIM s the held row shows: $want (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  holds "G19 $NAME $label: for 1 s after it stays, no row says the call failed, no hit-enter prompt" \
    'steady 1 held_has "$want" && no_call_row && no_prompt'
  if [ -n "$whole" ]; then
    w1="$(messages_has "$whole")"
    holds "G19 $NAME $label: :messages has one more whole line: $whole ($w0 then $w1)" '[ "$w1" -gt "$w0" ]'
  fi
}
# redeploy: the next command deploys, as the first of a session does
redeploy() {
  typed "JupynvimDisconnect fake"
  poll "$LIM" last_has "control socket closed"
  holds "G19 $NAME a :JupynvimDisconnect says so (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
}
# g19 NAME COLS RELEASE WANT [WHOLE]: the commands, each deploying, at COLS
# columns
g19() {
  NAME="$1"; WANT="$4"; WHOLE="${5:-}"
  echo "-- G19 $NAME: the commands with a refused deploy and an empty remote home, ${2}x24"
  mkdir -p "$WORK/home-$NAME"
  LOGINSH="$WORK/loginsh-slow"
  launch_case "$NAME" "$2" "$3"
  LOGINSH=
  route ":JupynvimOpenRemote" "$NOTSAID" typed "JupynvimOpenRemote fake:nb.ipynb"
  redeploy
  route ":edit of a remote notebook" "$NOTSAID" typed "edit jupynvim://fake/nb.ipynb"
  redeploy
  route ":edit of a remote file" "$NOTSAID" typed "edit jupynvim://fake/a.py"
  typing "G19 $NAME"
  redeploy
  route ":JupynvimGrep" "$NOTSAID" typed "JupynvimGrep fake needle"
  redeploy
  typed "JupynvimConnect fake"
  poll "$LIM" screen_has "[fake] error"
  holds "G19 $NAME :JupynvimConnect: within $LIM s the explorer says its listing failed (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  RWANT="${G19_SLASH_WANT:-}" RWHOLE="${G19_SLASH_WHOLE:-}" route "/ in the explorer" "$NOTSAID" keys "/"
  quit_nvim
}
# At 80 columns the line for a backend that could not start after the
# refusal does not fit: the held row has the refusal itself, the cause
# first, and :messages has the whole line (WHOLE80), once
NOSTART80="$REFUSED"
WHOLE80="$REFUSED; no backend started"
# kernel_home R: a notebook in the remote's home R and the python3 kernel
# there. A fake home has no user site, so the kernelspec of this run gets
# ipykernel's site dir on its PYTHONPATH.
KERNEL_SITE=
kernel_home() {
  local R="$1" d
  [ -n "$KERNEL_SITE" ] || KERNEL_SITE="$(cd / && "$JNV_KERNEL_PYTHON" -c 'import ipykernel,os;print(os.path.dirname(os.path.dirname(ipykernel.__file__)))')"
  printf '%s\n' '{"cells":[{"cell_type":"code","execution_count":null,"id":"a","metadata":{},"outputs":[],"source":["1+1"]}],"metadata":{"language_info":{"name":"python"}},"nbformat":4,"nbformat_minor":5}' > "$R/n.ipynb"
  for d in "$R/Library/Jupyter/kernels/python3" "$R/.local/share/jupyter/kernels/python3"; do
    mkdir -p "$d"
    (cd / && "$JNV_KERNEL_PYTHON" -I -c 'import json,sys
k=json.load(open(sys.argv[1])); k.setdefault("env",{})["PYTHONPATH"]=sys.argv[3]
json.dump(k,open(sys.argv[2],"w"))' "$JUPYTER_PATH/kernels/python3/kernel.json" "$d/kernel.json" "$KERNEL_SITE") \
      || fail_later "kernel_home: could not write $d/kernel.json"
  done
}

if [ "$JNV_SIGNING_LANE" = 1 ]; then
# ── G1 a tampered release, 80x24 ────────────────────────
echo "-- G1 a tampered release at 80x24"
seed_home g1 "$BIN"
launch_case g1 80 "$WORK/rel-tampered"
connect
poll "$LIM" held_has "$REFUSED"
holds "G1 within $LIM s the held row shows: $REFUSED (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G1 the old backend still runs and answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G1 once it answered, the held row still shows the refusal" \
  'printf "%s\n" "$screen" | sed -n "${HROW}p" | grep -qF -- "$REFUSED"'
holds "G1 no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
typing G1
holds "G1 the remote keeps its old backend byte for byte" 'same_file "$WORK/home-g1/.local/bin/jupynvim-core" "$BIN"'
left="$(others_in "$WORK/home-g1/.local/bin" jupynvim-core)"
holds "G1 and nothing is left beside it (${left:-nothing})" '[ -z "$left" ]'
runs="$(grep -c '^run ' "$WORK/ssh-g1.log" 2>/dev/null)"
holds "G1 one ssh channel probes and one runs the backend, none uploads ($runs)" '[ "$runs" = 2 ]'
C="$(cache_of g1)"
holds "G1 nothing of the tampered release is cached (in $C)" \
  '[ -f "$C/lua.log" ] && [ -z "$(find "$C" -path "*release*" -type f 2>/dev/null)" ]'
backend_runs G1 g1
quit_case G1

# ── G2 the good release ─────────────────────────────────
# The download runs on the UI thread, so its notice is what the message
# line shows while it runs: here curl takes a tenth of LIM more.
echo "-- G2 the good release"
seed_home g2 OLD
SLOWCURL=1
launch_case g2 80 "$WORK/rel-good"
SLOWCURL=
connect
poll "$LIM" downloading "$DL80"
holds "G2 within $LIM s, while the download runs, the last line shows: $DL80 (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G2 and no row has the hit-enter prompt then" no_prompt
cap | tail -n 2
poll "$LIM" last_has "$UPDATED"
holds "G2 within $LIM s the last line shows: $UPDATED (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G2 the new backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G2 once it answered, the last line still shows the update" \
  'printf "%s\n" "$screen" | tail -n 1 | grep -qF -- "$UPDATED"'
holds "G2 no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
RB="$WORK/home-g2/.local/bin/jupynvim-core"
holds "G2 the remote's binary is the served file byte for byte" 'same_file "$RB" "$GOOD"'
sha="$(shasum -a 256 "$GOOD" 2>/dev/null || sha256sum "$GOOD")"; sha="${sha%% *}"
holds "G2 its marker is the served file's sha256" '[ "$(cat "$RB.sha256" 2>/dev/null)" = "$sha" ]'
left="$(others_in "$WORK/home-g2/.local/bin" jupynvim-core jupynvim-core.sha256)"
holds "G2 and nothing else is left there (${left:-nothing})" '[ -z "$left" ]'
runs="$(grep -c '^run ' "$WORK/ssh-g2.log" 2>/dev/null)"
holds "G2 two ssh channels deploy (the probe, the upload) and one runs the backend ($runs)" '[ "$runs" = 3 ]'
backend_runs G2 g2
quit_case G2

# ── G3 G1 at 50 columns ─────────────────────────────────
echo "-- G3 the tampered release at 50 columns"
seed_home g3 "$BIN"
launch_case g3 50 "$WORK/rel-tampered"
connect
poll "$LIM" held_has "jupynvim: fake: backend refused"
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G3 within $LIM s the held row shows the short form: jupynvim: fake: backend refused (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ] && printf "%s\n" "$screen" | sed -n "${HROW}p" | grep -qF "jupynvim: fake: backend refused"'
holds "G3 no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
holds "G3 the old backend answers ($ans)" '[ "$ans" = pong ]'
typing G3
# control: the harness sees a hit-enter prompt when there is one, and the
# long form of the refusal at 50 columns is one
send ":let g:jnv_long = '$REFUSED'" Enter
nv_sync
T0="$(now)"
send -l " n"
poll 2 screen_has "Press ENTER"
holds "G3 control: the long form ($REFUSED) from a mapping stops at the hit-enter prompt" '[ -n "$SEEN_AT" ]'
send Enter
poll 2 no_prompt || fail_later "G3 control: the hit-enter prompt did not go away"
backend_runs G3 g3
quit_case G3

# ── G4 a release cache that is a regular file ───────────
echo "-- G4 a release cache that is a regular file"
seed_home g4 "$BIN"
C="$(cache_of g4)"
mkdir -p "$C"
printf 'a file, not a dir\n' > "$C/release"
launch_case g4 80 "$WORK/rel-good"
STORE="jupynvim: fake: could not store the backend download; see the log"
connect
poll "$LIM" held_has "$STORE"
holds "G4 within $LIM s the held row shows: $STORE (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G4 once the old backend answered ($ans), the held row still shows the notice" \
  '[ "$ans" = pong ] && printf "%s\n" "$screen" | sed -n "${HROW}p" | grep -qF -- "$STORE"'
holds "G4 no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
typing G4
holds "G4 the log names the dir it could not make" \
  'grep -qF "could not make $C/release/$TAG" "$C/lua.log"'
holds "G4 the regular file is left as it was" '[ "$(cat "$C/release")" = "a file, not a dir" ]'
runs="$(grep -c '^run ' "$WORK/ssh-g4.log" 2>/dev/null)"
holds "G4 one ssh channel probes and one runs the backend, none uploads ($runs)" '[ "$runs" = 2 ]'
holds "G4 the remote keeps its old backend byte for byte" 'same_file "$WORK/home-g4/.local/bin/jupynvim-core" "$BIN"'
left="$(others_in "$WORK/home-g4/.local/bin" jupynvim-core)"
holds "G4 and nothing is left beside it (${left:-nothing})" '[ -z "$left" ]'
backend_runs G4 g4
quit_case G4

# ── G5 G2 at 50 columns ─────────────────────────────────
# The first connect after an update, from a narrow window (a vertical
# split, a phone over mosh): neither the upload's notice nor the update's
# fits 38 cells whole, so both go up in their short forms and the connect
# never waits on a hit-enter prompt.
echo "-- G5 the good release at 50 columns"
seed_home g5 OLD
SLOWCURL=1
launch_case g5 50 "$WORK/rel-good"
SLOWCURL=
SHORT="jupynvim: backend updated on fake"
connect
poll "$LIM" downloading "$DL50"
holds "G5 within $LIM s, while the download runs, the last line shows the short form: $DL50 (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G5 and no row has the hit-enter prompt then" no_prompt
poll "$LIM" last_has "$SHORT"
holds "G5 within $LIM s the last line shows the short form: $SHORT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G5 no row has the hit-enter prompt" '! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
holds "G5 the new backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G5 once it answered, the last line is the short form and only that" \
  '[ "$(printf "%s\n" "$screen" | tail -n 1 | sed "s/ *\$//")" = "$SHORT" ]'
# the message history: the download's notice, the upload's, then the
# update's, each in the short form that fits, right after its whole line
msgs="$(rec "table.concat(vim.split(vim.fn.execute('messages'), '\n', { trimempty = true }), ' | ')")"
holds "G5 the notices were the download's, the upload's and the update's short forms, each after its whole line ($msgs)" \
  'printf "%s\n" "$msgs" | grep -qF "$DL80 | $DL50 | $UP80 | jupynvim: uploading backend ... | $UPDATED | $SHORT"'
RB="$WORK/home-g5/.local/bin/jupynvim-core"
holds "G5 the remote's binary is the served file byte for byte" 'same_file "$RB" "$GOOD"'
sha="$(shasum -a 256 "$GOOD" 2>/dev/null || sha256sum "$GOOD")"; sha="${sha%% *}"
holds "G5 its marker is the served file's sha256" '[ "$(cat "$RB.sha256" 2>/dev/null)" = "$sha" ]'
left="$(others_in "$WORK/home-g5/.local/bin" jupynvim-core jupynvim-core.sha256)"
holds "G5 and nothing else is left there (${left:-nothing})" '[ -z "$left" ]'
runs="$(grep -c '^run ' "$WORK/ssh-g5.log" 2>/dev/null)"
holds "G5 two ssh channels deploy (the probe, the upload) and one runs the backend ($runs)" '[ "$runs" = 3 ]'
typing G5
backend_runs G5 g5
quit_case G5

# ── G6 a typed :JupynvimConnect with the master up ──────
echo "-- G6 a typed :JupynvimConnect, the master up, 80 columns"
seed_connect g6a
launch_case g6a 80 "$WORK/rel-good"
typed "JupynvimConnect fake"
connected G6a g6a fake "$UPDATED" "$UP80 | $UPDATED"
runs="$(grep -c '^run ' "$WORK/ssh-g6a.log" 2>/dev/null)"
holds "G6a two ssh channels deploy (the probe, the upload) and one runs the backend ($runs)" '[ "$runs" = 3 ]'
# the reconnect: the old backend stops, and its exit is not reported as if
# it had died; the next use (here <Space>c) starts a new one
OLDPID="$PID"
typed "JupynvimConnect fake"
poll 10 eval '! ps -p "$OLDPID" > /dev/null 2>&1'
holds "G6a a second :JupynvimConnect stops the old backend within 10 s (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G6a and for half a second after its exit no row says it exited, with no hit-enter prompt" \
  'steady 0.5 no_exit_row && no_prompt'
msgs="$(messages)"
holds "G6a nor does :messages ($msgs)" '! printf "%s\n" "$msgs" | grep -qF "exited (code="'
connect
ans="$(ping_answer)"
NEWPID="$(cat "$WORK/corepid" 2>/dev/null)"
holds "G6a the next use starts a new backend, which answers ($ans; pid $OLDPID, then $NEWPID)" \
  '[ "$ans" = pong ] && [ -n "$NEWPID" ] && [ "$NEWPID" != "$OLDPID" ]'
backend_runs G6a g6a
quit_case G6a

echo "-- G6 a typed :JupynvimConnect, the master up, 50 columns"
seed_connect g6b
launch_case g6b 50 "$WORK/rel-good"
typed "JupynvimConnect fake"
connected G6b g6b fake "$UPD50" "$UP80 | $UP50 | $UPDATED | $UPD50"
quit_case G6b

# G6 under 'cmdheight' 0 at 50 columns: no message line until a message
# comes, and a message that does not fit is the one that asks for Enter
echo "-- G6 a typed :JupynvimConnect under cmdheight=0, the master up, 50 columns"
seed_connect g6b0
CMDHEIGHT0=1
launch_case g6b0 50 "$WORK/rel-good"
CMDHEIGHT0=
ch=$(rec "vim.o.cmdheight")
holds "G6b0 'cmdheight' is 0 ($ch)" '[ "$ch" = 0 ]'
typed "JupynvimConnect fake"
# deployed_ch0: the served file is on the remote and the explorer on screen
deployed_ch0() { same_file "$WORK/home-g6b0/.local/bin/jupynvim-core" "$GOOD" && screen_has "marker-g6b0.ipynb"; }
poll "$LIM" deployed_ch0
holds "G6b0 within $LIM s the release is up and the explorer on screen (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G6b0 and for 2 s after, no row has the hit-enter prompt" 'steady 2 no_prompt'
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
msgs="$(messages)"
holds "G6b0 the notices were the upload's and the update's short forms, each after its whole line ($msgs)" \
  'printf "%s\n" "$msgs" | grep -qF -- "$UP80 | $UP50 | $UPDATED | $UPD50"'
connect
ans="$(ping_answer)"
holds "G6b0 the new backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G6b0 and still no row has the hit-enter prompt" 'no_prompt'
# typing goes to a new buffer of its own (at 50 columns the explorer has
# the whole screen)
typed "new"
nv_sync
typing G6b0
backend_runs G6b0 g6b0
quit_case G6b0

echo "-- G6 a <Cmd> mapping of :JupynvimConnect, 80 columns"
seed_connect g6c
launch_case g6c 80 "$WORK/rel-good"
keys " d"
connected G6c g6c fake "$UPDATED" "$UP80 | $UPDATED"
quit_case G6c

echo "-- G6 a : mapping of :JupynvimConnect, 80 columns"
seed_connect g6d
launch_case g6d 80 "$WORK/rel-good"
keys " e"
connected G6d g6d fake "$UPDATED" "$UP80 | $UPDATED"
quit_case G6d

g19 g19a 80 "$WORK/rel-tampered" "$NOSTART80" "$WHOLE80"
# at 50 columns the refusal's short form, the whole line in :messages
g19 g19d 50 "$WORK/rel-tampered" "jupynvim: fake: backend refused" "$WHOLE80"

# ── G21W an arch with no release on a 50 column message line ──
# A remote whose arch has no release (ppc64le) and nothing at core_path, at
# 50 columns (38 cells of message room): the short form with the alias does
# not fit, so the deploy's WARN and the line for the exit are the form with
# no alias, the arch whole (a cut read "arch ppc64", another arch). The
# held row has it, :messages has the whole arch line, and nothing waits for
# Enter.
G21W_WANT="jupynvim: unsupported arch ppc64le"
G21W_LINE="jupynvim: unsupported remote arch 'ppc64le' on fake; deploy jupynvim-core yourself"
echo "-- G21W an arch with no release (ppc64le), nothing at core_path, :edit of a remote file, 50x24"
mkdir -p "$WORK/home-g21w"
FAKE_MACHINE=ppc64le
launch_case g21w 50 "$WORK/rel-good"
FAKE_MACHINE=
typed "edit jupynvim://fake/a.py"
poll "$LIM" held_has "$G21W_WANT"
holds "G21W within $LIM s the held row shows: $G21W_WANT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G21W and for 1 s it stays, with no hit-enter prompt" 'steady 1 held_has "$G21W_WANT" && no_prompt'
G21W_N="$(messages_has "$G21W_LINE")"
holds "G21W :messages has the whole arch line ($G21W_N)" '[ "${G21W_N:-0}" -ge 1 ]'
G21W_CUT="$(rec "#vim.tbl_filter(function(l) return vim.trim(l):match('arch ppc64\$') ~= nil end, vim.split(vim.fn.execute('messages'), '\n'))")"
holds "G21W no :messages line ends in a cut arch, arch ppc64 ($G21W_CUT)" '[ "$G21W_CUT" = 0 ]'
holds "G21W no hit-enter prompt" 'no_prompt'
quit_nvim

# ── G20 the local install ───────────────────────────────
case "$(uname -s) $(uname -m)" in
  "Darwin arm64") CT=aarch64-apple-darwin LT=aarch64-apple-darwin ;;
  "Linux x86_64") CT=x86_64-unknown-linux-musl LT=x86_64-unknown-linux-gnu ;;
  "Linux aarch64"|"Linux arm64") CT=aarch64-unknown-linux-musl LT=aarch64-unknown-linux-gnu ;;
  *) CT="" LT="" ;;
esac
if [ -z "$CT" ]; then
  echo "   G20: no core prebuilt is made for $(uname -s) $(uname -m)"
elif [ ! -f "$LIB" ]; then
  fail_later "G20 the library is not built: $LIB"
else
  CA="jupynvim-core-$CT"
  LA="libjupynvim-$LT.$EXT"
  # rel-iNAME: this machine's core and library, as a release has them
  for r in good tampered; do
    d="$WORK/rel-i$r/$TAG"
    mkdir -p "$d"
    cp "$BIN" "$d/$CA"; sign "$d/$CA"
    cp "$LIB" "$d/$LA"; sign "$d/$LA"
  done
  tamper "$WORK/rel-itampered/$TAG/$CA"
  tamper "$WORK/rel-itampered/$TAG/$LA"
  codesigned "G20 the cores and libraries it serves" \
    "$WORK/rel-igood/$TAG/$CA" "$WORK/rel-igood/$TAG/$LA" "$WORK/rel-itampered/$TAG/$CA" "$WORK/rel-itampered/$TAG/$LA"
  make_nb plain
  # After a refused prebuilt :JupynvimInstall builds with cargo: one that
  # fails at once, so that the build's output stays out of the report.
  mkdir -p "$WORK/badcargo"
  printf '#!/bin/sh\nexit 1\n' > "$WORK/badcargo/cargo"
  chmod 755 "$WORK/badcargo/cargo"
  # first_fetch NAME: a first use (the open, with no key sent) says that it
  # fetches the release, in one line on the screen, before any hit-enter
  # prompt; the whole line, which names the long path, is in :messages
  fetching_shown() { cap | grep -qF "jupynvim: fetching jupynvim-core v$VERSION ..." && no_prompt; }
  first_fetch() {
    poll "$LIM" fetching_shown
    holds "G20 first use: within $LIM s the screen shows: jupynvim: fetching jupynvim-core v$VERSION ..., with no hit-enter prompt and no key sent (${SEEN_AT:-never} s)" \
      '[ -n "$SEEN_AT" ]'
  }
  # iplug NAME: a plugin copy with no core and no library, its init file
  # $WORK/init-NAME.lua: no core_path, so the plugin looks for its own
  iplug() {
    local p="$WORK/plug-$1"
    mkdir -p "$p/core/target/release"
    cp -R "$P/lua" "$P/keys" "$p/"
    cp "$P/core/Cargo.toml" "$p/core/Cargo.toml"
    sed -e "s|prepend(\"$P\")|prepend(\"$p\")|" -e "s|core_path = \"$BIN\", ||" "$WORK/init-plug.lua" > "$WORK/init-$1.lua"
    grep -qF "prepend(\"$p\")" "$WORK/init-$1.lua" && ! grep -qF "core_path" "$WORK/init-$1.lua" \
      || fail_later "G20 $1: the init file does not load that copy with no core_path"
  }
  installed() { others_in "$WORK/plug-$1/core/target/release"; }
  ICHECK="$CA from $TAG failed its signature check ("
  mkdir -p "$WORK/home-g20"

  echo "-- G20 :JupynvimInstall of a tampered release, then of the good one, 80x24"
  iplug g20
  INIT="$WORK/init-g20.lua"; PREPATH="$WORK/badcargo"
  launch_case g20 80 "$WORK/rel-itampered"
  INIT=; PREPATH=
  typed "JupynvimInstall"
  poll "$LIM" flat_has "$ICHECK"
  holds "G20 within $LIM s the screen shows: jupynvim: $ICHECK (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  poll "$LIM" screen_has "Press ENTER"
  holds "G20 a long report ends at the hit-enter prompt, as any command's does (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  cap | grep -v '^ *$' | tail -n 8
  holds "G20 what ssh-keygen said is in one pair of brackets" '! flat_has "(bad signature ("'
  send Enter
  msgs="$(messages)"
  holds "G20 and :messages has the refusal of the library too ($msgs)" \
    'printf "%s\n" "$msgs" | grep -qF "$LA from $TAG failed its signature check ("'
  left="$(installed g20)"
  holds "G20 nothing is installed (${left:-nothing})" '[ -z "$left" ]'
  rec "(function() vim.env.JUPYNVIM_RELEASE_BASE = 'file://$WORK/rel-igood'; return 'set' end)()" > /dev/null
  typed "JupynvimInstall"
  poll "$LIM" screen_has "jupynvim: libjupynvim $LT installed"
  holds "G20 the good release: within $LIM s the library is installed (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  send Enter
  msgs="$(messages)"
  holds "G20 the signature was verified before the core went in ($msgs)" \
    'printf "%s\n" "$msgs" | grep -qF "jupynvim: signature verified | jupynvim: prebuilt $CT installed"'
  holds "G20 the core and the library are the served files byte for byte" \
    'same_file "$WORK/plug-g20/core/target/release/jupynvim-core" "$WORK/rel-igood/$TAG/$CA" \
      && same_file "$WORK/plug-g20/core/target/release/libjupynvim.$EXT" "$WORK/rel-igood/$TAG/$LA"'
  quit_nvim

  echo "-- G20 the install on first use of a tampered release, 80x24"
  iplug g20t
  mkdir -p "$WORK/home-g20t"
  INIT="$WORK/init-g20t.lua"; OPEN="$WORK/nb.ipynb"; INSTALL_WAIT=1500
  launch_case g20t 80 "$WORK/rel-itampered"
  INIT=; OPEN=; INSTALL_WAIT=
  T0="$(now)"
  first_fetch g20t
  # the refusal in one line that fits, held, then the open's own line;
  # the whole refusal, with what ssh-keygen said, is in :messages
  CREFUSED="jupynvim: jupynvim-core download refused: bad signature"
  CFAILED="jupynvim: jupynvim-core install failed; :JupynvimInstall"
  refusal_held() { held_shows "$CREFUSED" && no_prompt; }
  poll "$LIM" refusal_held
  holds "G20 first use: within $LIM s the held row shows: $CREFUSED, with no hit-enter prompt and no key sent (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ]'
  poll "$LIM" held_shows "$CFAILED"
  cap | grep -v '^ *$' | tail -n 8
  holds "G20 first use: then the held rows show: $CFAILED, and no row has the hit-enter prompt (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ] && no_prompt'
  msgs="$(messages)"
  holds "G20 first use: :messages has jupynvim: $ICHECK ($msgs)" 'printf "%s\n" "$msgs" | grep -qF "jupynvim: $ICHECK"'
  holds "G20 first use: what ssh-keygen said is in one pair of brackets in :messages" \
    '! printf "%s\n" "$msgs" | grep -qF "(bad signature ("'
  left="$(installed g20t)"
  holds "G20 first use: nothing is installed (${left:-nothing})" '[ -z "$left" ]'
  quit_nvim

  echo "-- G20 the install on first use of the good release, 80x24"
  iplug g20g
  mkdir -p "$WORK/home-g20g"
  INIT="$WORK/init-g20g.lua"; OPEN="$WORK/nb.ipynb"; INSTALL_WAIT=1500
  launch_case g20g 80 "$WORK/rel-igood"
  INIT=; OPEN=; INSTALL_WAIT=
  T0="$(now)"
  first_fetch g20g
  poll "$LIM" screen_has "kernel 'python3' started"
  cap | grep -v '^ *$' | tail -n 8
  holds "G20 first use: within $LIM s the notebook is open and its kernel started (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  holds "G20 first use: no row has the hit-enter prompt" no_prompt
  msgs="$(messages)"
  holds "G20 first use: the signature was verified before the core went in ($msgs)" \
    'printf "%s\n" "$msgs" | grep -qF "jupynvim: signature verified | jupynvim: prebuilt $CT installed"'
  holds "G20 first use: :messages has the downloading line whole, right before the form that fits" \
    'printf "%s\n" "$msgs" | grep -qF "jupynvim: downloading prebuilt binary $TAG ($CT)... | jupynvim: downloading jupynvim-core $TAG ..."'
  holds "G20 first use: the core is the served file byte for byte" \
    'same_file "$WORK/plug-g20g/core/target/release/jupynvim-core" "$WORK/rel-igood/$TAG/$CA"'
  quit_nvim
fi
fi

if [ "$JNV_SIGNING_LANE" = 2 ]; then
# ── G7 a fresh :JupynvimConnect: the auth terminal ──────
# fresh_connect LABEL NAME COLS AUTH LAST BAR UPLOADING UPDATED
fresh_connect() {
  local label="$1" name="$2" cols="$3" auth="$4" last="$5" bar="$6" up="$7" upd="$8" screen
  seed_connect "$name"
  launch_case "$name" "$cols" "$WORK/rel-good" "$WORK/master-$name"
  typed "JupynvimConnect fake"
  auth_wait "$label" "$last" "$bar"
  connected "$label" "$name" fake "$upd" "$auth | jupynvim: fake connected | $up | $upd"
  holds "$label the password was asked for once, by ssh -N" \
    '[ "$(grep -c "^master " "$WORK/ssh-$name.log")" = 1 ] && [ -e "$WORK/master-$name" ]'
  holds "$label the auth split is gone" '! screen_has "password:"'
  quit_case "$label"
}
# auth_shown: auth_wait's password prompt, bar and last line are on screen
auth_shown() { screen_has "u@fake.invalid's password:" && screen_has " $bar" && last_is "$last"; }
# auth_wait LABEL LAST BAR: within LIM s the auth terminal asks for the
# password, its bar shows BAR and the last line is LAST, and so they stay
# for half a second with no hit-enter prompt; then the password goes in
auth_wait() {
  local label="$1" last="$2" bar="$3" screen
  poll "$LIM" auth_shown
  holds "$label within $LIM s the auth terminal asks for the password, its bar says: $bar, the last line is: $last (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ]'
  holds "$label and so they stay for half a second, with no hit-enter prompt" 'steady 0.5 auth_shown && no_prompt'
  screen="$(cap)"
  printf '%s\n' "$screen" | tail -n 3
  send -l "pw"; send Enter
}
echo "-- G7 a fresh :JupynvimConnect, 80 columns"
AUTH80="jupynvim: authenticate fake in the split below (press i to type)"
AUTH50="jupynvim: authenticate fake below"
BAR80="jupynvim: authenticate fake here; press i if you clicked away"
BAR50="authenticate fake here; press i to type"
fresh_connect G7a g7a 80 "$AUTH80" "-- TERMINAL --" "$BAR80" "$DL80 | $UP80" "$UPDATED"
echo "-- G7 a fresh :JupynvimConnect, 50 columns, 'noshowmode'"
NOSHOWMODE=1
# (at 50 columns each notice's whole line is in :messages right before it)
fresh_connect G7b g7b 50 "$AUTH80 | $AUTH50" "$AUTH50" "$BAR50" "$DL80 | $DL50 | $UP80 | $UP50 | $UPDATED" "$UPD50"
NOSHOWMODE=

# ── G7d the auth split's bar once its auth is over ──────
# The bar belongs to the auth terminal, not to the window it was in.
# (i) :only in the auth split, then the password: the good auth deletes
# the terminal but keeps the window (the only one), which shows another
# buffer with no bar. (ii) Ctrl-D at the password prompt (ssh exits 255):
# the split's bar says the connect failed; :e of a file in that split
# shows the file with no such bar.
echo "-- G7d :only in the auth split, then the password, 80 columns"
seed_connect g7d1
launch_case g7d1 80 "$WORK/rel-good" "$WORK/master-g7d1"
typed "JupynvimConnect fake"
poll "$LIM" screen_has "u@fake.invalid's password:"
holds "G7d (i) within $LIM s the auth terminal asks for the password (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send 'C-\' C-n
typed "only"
nv_sync
wins="$(rec "#vim.api.nvim_tabpage_list_wins(0) .. ' ' .. vim.bo.buftype")"
holds "G7d (i) the auth split is the only window ($wins), and its bar is on screen" \
  '[ "$wins" = "1 terminal" ] && screen_has " $BAR80"'
send -l "i"
send -l "pw"; send Enter
T0="$(now)"
connected "G7d (i)" g7d1 fake "$UPDATED" "jupynvim: fake connected | $DL80 | $UP80 | $UPDATED"
screen="$(cap)"
printf '%s\n' "$screen" | head -n 2
holds "G7d (i) no row holds the auth bar (authenticate fake here)" \
  '! printf "%s\n" "$screen" | grep -qF "authenticate fake here"'
quit_case "G7d (i)"

echo "-- G7d Ctrl-D at the password prompt, then :e in the split, 80 columns"
seed_connect g7d2
printf 'g7d plain text\n' > "$WORK/g7d-file.txt"
launch_case g7d2 80 "$WORK/rel-good" "$WORK/master-g7d2"
typed "JupynvimConnect fake"
poll "$LIM" screen_has "u@fake.invalid's password:"
holds "G7d (ii) within $LIM s the auth terminal asks for the password (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
FAILBAR="jupynvim: fake connect failed (code=255); :q closes this split"
T0="$(now)"
send C-d
poll "$LIM" screen_has " $FAILBAR"
holds "G7d (ii) within $LIM s of Ctrl-D the split's bar says: $FAILBAR (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send 'C-\' C-n
nv_sync
split_win="$(rec "vim.api.nvim_get_current_win()")"
typed "e $WORK/g7d-file.txt"
nv_sync
shown="$(rec "vim.api.nvim_get_current_win() .. ' ' .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t')")"
holds "G7d (ii) the split shows the file ($shown; the split was window $split_win)" \
  '[ "$shown" = "$split_win g7d-file.txt" ] && screen_has "g7d plain text"'
screen="$(cap)"
printf '%s\n' "$screen" | grep -n . | tail -n 4
# the connect's WARN is held at the end of the held row until a key past its
# grace: that is the one place connect failed may show
holds "G7d (ii) no row holds the bar's connect failed: it shows once, as the held WARN" \
  '[ "$(printf "%s\n" "$screen" | grep -oF "connect failed" | wc -l | tr -d " ")" = 1 ] && printf "%s\n" "$screen" | sed -n "${HROW}p" | sed "s/ *\$//" | grep -qF -- "jupynvim: fake connect failed (code=255)"'
quit_nvim

# ── G8 a session profile ────────────────────────────────
echo "-- G8 :JupynvimConnect user@host, the master up, 80 columns"
seed_connect g8
launch_case g8 80 "$WORK/rel-good"
typed "JupynvimConnect u@fake.invalid"
# (each notice longer than the message line after its whole line)
connected G8 g8 u_fake_invalid "jupynvim: backend updated on u_fake_invalid" \
  "jupynvim: session profile u_fake_invalid -> u@fake.invalid; add it to config.remote to keep it | jupynvim: session profile u_fake_invalid | jupynvim: downloading the signed v$VERSION backend for u_fake_invalid ... | $DL50 | jupynvim: uploading backend to u_fake_invalid ... | jupynvim: backend v$VERSION updated on u_fake_invalid (signature checked) | jupynvim: backend updated on u_fake_invalid"
quit_case G8

# ── G9 :JupynvimUseJob ──────────────────────────────────
# srun on the fake remote notes its arguments and runs the job step
mkdir -p "$WORK/rbin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> '\''%s'\''\nwhile [ $# -gt 0 ]; do case $1 in --*) shift ;; *) break ;; esac; done\nexec "$@"\n' \
  "$WORK/srun.log" > "$WORK/rbin/srun"
chmod 755 "$WORK/rbin/srun"
JOB="jupynvim: fake -> job 4242"
# the notice before it, from the start of the backend in the job (use_job): its
# two forms, the whole line first
JOBSTART80="jupynvim: starting the fake backend in job 4242"
JOBSTART50="jupynvim: starting in job 4242"
srun_ran() { grep -q -- "^--jobid=4242 --overlap --unbuffered " "$WORK/srun.log" 2>/dev/null; }
echo "-- G9 :JupynvimUseJob fake 4242, the master up, 50 columns"
seed_connect g9a
rm -f "$WORK/srun.log"
launch_case g9a 50 "$WORK/rel-good" "" "$WORK/rbin:/usr/bin:/bin"
typed "JupynvimUseJob fake 4242"
connected G9a g9a fake "$JOB" "$DL80 | $DL50 | $UP80 | $UP50 | $UPDATED | $UPD50 | $JOBSTART80 | $JOBSTART50 | $JOB"
holds "G9a the backend started through srun --jobid=4242 ($(head -n 1 "$WORK/srun.log" 2>/dev/null))" srun_ran
quit_case G9a
echo "-- G9 :JupynvimUseJob fake 4242, the master down, 80 columns"
seed_connect g9b
rm -f "$WORK/srun.log"
launch_case g9b 80 "$WORK/rel-good" "$WORK/master-g9b" "$WORK/rbin:/usr/bin:/bin"
typed "JupynvimUseJob fake 4242"
auth_wait G9b "-- TERMINAL --" "$BAR80"
connected G9b g9b fake "$UPDATED" \
  "jupynvim: fake -> job 4242 (connecting) | $AUTH80 | jupynvim: fake connected | $DL80 | $UP80 | $UPDATED"
holds "G9b the backend started through srun --jobid=4242 ($(head -n 1 "$WORK/srun.log" 2>/dev/null))" srun_ran
quit_case G9b

# ── G10 a command that prints after the deploy ──────────
# :JupynvimGrep asks for the backend (which deploys) and then says it is
# searching: a line of its own right after the update's notice.
echo "-- G10 a typed :JupynvimGrep that deploys first, 80 columns"
seed_home g10 OLD
printf 'a jnvneedle here\n' > "$WORK/home-g10/needle.txt"
launch_case g10 80 "$WORK/rel-good"
typed "JupynvimGrep fake jnvneedle"
FOUND="found 1 matches"
poll "$LIM" settled "$FOUND" "needle.txt|1 col"
holds "G10 within $LIM s the match is in the quickfix list and the last line is: $FOUND (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G10 and so it stays for half a second, with no hit-enter prompt" \
  'steady 0.5 settled "$FOUND" "needle.txt|1 col" && no_prompt'
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
msgs="$(messages)"
holds "G10 the notices were the upload's, the update's, the search's ($msgs)" \
  'printf "%s\n" "$msgs" | grep -qF -- "$UP80 | $UPDATED | jupynvim: searching fake:~ for jnvneedle | $FOUND"'
holds "G10 the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g10/.local/bin/jupynvim-core" "$GOOD"'
backend_pid fake > /dev/null
backend_runs G10 g10
quit_case G10

# ── G11 a refused deploy and no backend on the remote ───
# A first connect to a remote with no backend yet, while the signed release
# is refused: the backend cannot start (exit 127, or 126 under macOS's bash
# 3.2), and the refusal, its cause, stays the last line in place of the
# exit, which goes to the log, saying what only the exit knows. At 80
# columns that takes the refusal's short form, and :messages has it whole.
echo "-- G11 a tampered release and an empty remote home, 80x24"
mkdir -p "$WORK/home-g11"
launch_case g11 80 "$WORK/rel-tampered"
NOSTART="$NOSTART80"
connect
poll "$LIM" held_has "$NOSTART"
holds "G11 within $LIM s the held row shows: $NOSTART (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G11 no backend started: the ping got no answer from one ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
holds "G11 for 2 s after, the held row keeps the refusal, no row says the backend exited, no hit-enter prompt" \
  'steady 2 held_has "$NOSTART" && no_exit_row && no_prompt'
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
msgs="$(messages)"
holds "G11 nor does :messages say it exited ($msgs)" '! printf "%s\n" "$msgs" | grep -qF "exited (code="'
holds "G11 and :messages has the refusal with its cause" 'printf "%s\n" "$msgs" | grep -qF "$REFUSED"'
n="$(messages_has "$WHOLE80")"
holds "G11 and the whole line, saying no backend started, once ($n)" '[ "$n" = 1 ]'
# the exit of a missing backend: 127 (dash, bash 4 or newer), or 126 under
# macOS's bash 3.2, whose exec says it cannot execute a file that is not
# there
C="$(cache_of g11)"
exitline="$(grep -F "before it answered, after the deploy said: $REFUSED" "$C/lua.log" 2>/dev/null | head -n 1)"
holds "G11 the log has the exit, after the refusal (${exitline#*] })" \
  'printf "%s\n" "$exitline" | grep -qE "remote fake: jupynvim-core exited \(code=12[67]\) before it answered"'
typing G11
# A typed :JupynvimConnect (the master up) deploys again, as a reconnect
# does, and opens the explorer, whose listing fails: there is no backend.
# A second one, the reconnect after a fix, must try again rather than only
# focus that explorer: a new probe, and the refusal is the last line again.
probes() { grep -c '^run .*uname -sm' "$WORK/ssh-g11.log" 2>/dev/null; }
probed_again() { [ "$(probes)" -gt "$1" ] && held_has "$NOSTART"; }
p0="$(probes)"
typed "JupynvimConnect fake"
poll "$LIM" screen_has "[fake] error"
holds "G11 a typed :JupynvimConnect: within $LIM s the explorer says its listing failed (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G11 and it deployed again: one more probe, the refusal on the held row ($p0 then $(probes))" 'probed_again "$p0"'
CASE=G11 WANT="$NOSTART"
clear_held
CASE=
p1="$(probes)"
typed "JupynvimConnect fake"
poll "$LIM" probed_again "$p1"
holds "G11 the reconnect with that explorer on screen deploys again: within $LIM s one more probe and the refusal on the held row ($p1 then $(probes); ${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G11 and for 2 s after, no row says the backend exited, no hit-enter prompt" \
  'steady 2 held_has "$NOSTART" && no_exit_row && no_prompt'
holds "G11 and the explorer's own row gives the refusal" 'screen_has "fake: v$VERSION backend"'
cap | grep -v '^ *$' | tail -n 3
quit_nvim

# ── G12 dev_core with no cargo ──────────────────────────
# dev_core = true on a machine with no Rust toolchain: the cross build
# cannot start. That is a failed build with no build left: the WARN that
# says what to do is the last line, in one line, and the old backend runs.
echo "-- G12 dev_core = true and the cross build cannot start, 80x24"
seed_home g12 "$BIN"
NOCARGO=1
launch_case g12 80 "$WORK/rel-good"
NOCARGO=
NOBUILD="jupynvim: fake: no cross build for dev_core; run :JupynvimCrossBuild"
connect
poll "$LIM" held_has "$NOBUILD"
holds "G12 within $LIM s the held row shows: $NOBUILD (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
screen="$(cap)"
printf '%s\n' "$screen" | tail -n 3
holds "G12 the old backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G12 once it answered, the held row still shows the WARN, with no hit-enter prompt" \
  'printf "%s\n" "$screen" | sed -n "${HROW}p" | grep -qF -- "$NOBUILD" && ! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
C="$(cache_of g12)"
holds "G12 the log names the program that could not start" \
  'grep -qF "could not start $WORK/no-cargo-here/cargo (" "$C/lua.log"'
holds "G12 the remote keeps its old backend byte for byte" 'same_file "$WORK/home-g12/.local/bin/jupynvim-core" "$BIN"'
typing G12
backend_runs G12 g12
quit_case G12

g19 g19b 100 "$WORK/rel-tampered" "$REFUSED; no backend started"
fi

if [ "$JNV_SIGNING_LANE" = 3 ]; then
mkdir -p "$WORK/rel-empty"
g19 g19c 120 "$WORK/rel-empty" "jupynvim: fake: no signed v$VERSION backend for $(uname -m); dev_core uploads yours; no backend started"

# ── G13 a deploy longer than the explorer's guard ───────
# The explorer asks for the backend before it lists, and on the first use
# after a connect that deploys it: on a slow link the download and upload
# alone take longer than the explorer's guard, which must time only the
# backend's answer. Here the guard is LISTWAIT s (3 s, or 15 s above a load
# of 8) and the download LISTWAIT + 2 s.
LW=$(( LIM * 3 / 10 ))
echo "-- G13 a typed :JupynvimConnect whose deploy outlasts the explorer's guard ($LW s), 80x24"
seed_connect g13
SLOWCURL=1; SLOW_S=$(( LW + 2 )); LISTWAIT=$LW
launch_case g13 80 "$WORK/rel-good"
SLOWCURL=; SLOW_S=; LISTWAIT=
lw="$(rec "require('jupynvim.remote.explorer')._list_timeout_ms")"
holds "G13 the explorer's guard is $LW s ($lw ms)" '[ "$lw" = "$(( LW * 1000 ))" ]'
typed "JupynvimConnect fake"
# loading_while_dl: the download runs, its notice the last line, and the
# explorer says it is loading
loading_while_dl() { [ -e "$WORK/curl-busy" ] && last_has "$DL80" && screen_has "loading ~ ..."; }
poll "$LIM" loading_while_dl
holds "G13 while the download runs, the explorer says loading and the last line: $DL80 (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
poll $(( LIM + LW + 2 )) settled "$UPDATED" "marker-g13.ipynb"
holds "G13 then the explorer lists the remote's home and the last line is: $UPDATED (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
# timed_out_row: a row of the screen says the listing timed out
timed_out_row() { screen_has "[fake] timed out"; }
holds "G13 and so it stays until after the guard ran out ($(( LW + 1 )) s), no row saying it timed out, no hit-enter prompt" \
  'steady $(( LW + 1 )) settled "$UPDATED" "marker-g13.ipynb" && ! timed_out_row && no_prompt'
# the explorer's rows that say what it shows, and the last line
cap | grep -E 'timed out|did not respond|loading|marker-g13' | head -n 3
last_line
holds "G13 the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g13/.local/bin/jupynvim-core" "$GOOD"'
backend_pid fake > /dev/null
backend_runs G13 g13
quit_case G13

# ── G14 a remote other than Linux ───────────────────────
# macOS prints the arch names the release is keyed by, so only the OS says
# that a Linux binary would not run there.
for w in "80 jupynvim: fake: Darwin: nothing uploaded; local_core uploads yours" \
         "50 jupynvim: fake: Darwin, not uploaded"; do
  cols="${w%% *}"; KEPT="${w#* }"; name="g14-$cols"
  echo "-- G14 a remote that says Darwin at $cols columns"
  seed_home "$name" "$BIN"
  FAKE_OS=Darwin
  launch_case "$name" "$cols" "$WORK/rel-good"
  FAKE_OS=
  connect
  poll "$LIM" held_has "$KEPT"
  holds "G14 at $cols: within $LIM s the held row shows: $KEPT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  ans="$(ping_answer)"
  screen="$(cap)"
  printf '%s\n' "$screen" | tail -n 2
  holds "G14 at $cols: the backend there answers the ping ($ans)" '[ "$ans" = pong ]'
  holds "G14 at $cols: once it answered, the held row still shows the WARN, with no hit-enter prompt" \
    'printf "%s\n" "$screen" | sed -n "${HROW}p" | grep -qF -- "$KEPT" && ! printf "%s\n" "$screen" | grep -qF "Press ENTER"'
  holds "G14 at $cols: the remote keeps its backend byte for byte" \
    'same_file "$WORK/home-$name/.local/bin/jupynvim-core" "$BIN"'
  left="$(others_in "$WORK/home-$name/.local/bin" jupynvim-core)"
  holds "G14 at $cols: and nothing is left beside it (${left:-nothing})" '[ -z "$left" ]'
  runs="$(grep -c '^run ' "$WORK/ssh-$name.log" 2>/dev/null)"
  holds "G14 at $cols: one ssh channel probes and one runs the backend ($runs)" '[ "$runs" = 2 ]'
  C="$(cache_of "$name")"
  holds "G14 at $cols: nothing was downloaded" '[ -z "$(find "$C" -path "*release*" -type f 2>/dev/null)" ]'
  backend_runs "G14 at $cols:" "$name"
  quit_case "G14 at $cols:"
done

# The same remote with nothing at core_path: the first connect of a Mac
# nobody set up by hand. The probe cannot tell it from the one above, so the
# WARN claims nothing; the backend's exit is what shows none started.
echo "-- G14 a remote that says Darwin with nothing at core_path, 80x24"
GONE="jupynvim: fake: Darwin: no backend started; local_core uploads yours"
mkdir -p "$WORK/home-g14-none"
FAKE_OS=Darwin
launch_case g14-none 80 "$WORK/rel-good"
FAKE_OS=
connect
poll "$LIM" held_has "$GONE"
holds "G14 nothing there: within $LIM s the held row shows: $GONE (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G14 nothing there: no backend answered the ping ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
holds "G14 nothing there: for 1 s after, the held row keeps it, no row says the backend exited, no hit-enter prompt" \
  'steady 1 held_has "$GONE" && no_exit_row && no_prompt'
msgs="$(messages)"
holds "G14 nothing there: :messages has the WARN, and nothing claims a backend ($msgs)" \
  'printf "%s\n" "$msgs" | grep -qF "jupynvim: fake: Darwin: nothing uploaded; local_core uploads yours" \
    && ! printf "%s\n" "$msgs" | grep -qF "keeps its"'
C="$(cache_of g14-none)"
exitline="$(grep -F "before it answered, after the deploy said: jupynvim: fake: Darwin: nothing uploaded" "$C/lua.log" 2>/dev/null | head -n 1)"
holds "G14 nothing there: the log has the exit (${exitline#*] })" \
  'printf "%s\n" "$exitline" | grep -qE "remote fake: jupynvim-core exited \(code=12[67]\) before it answered"'
quit_nvim

# ── G15 a Ctrl-C during the download ────────────────────
echo "-- G15 a Ctrl-C while the download runs, 80x24"
seed_home g15 "$BIN"
: > "$WORK/home-g15/marker-g15.ipynb"
SLOWCURL=1; SLOW_S=30
launch_case g15 80 "$WORK/rel-good"
SLOWCURL=; SLOW_S=
DLINT="jupynvim: fake: download interrupted; the next connect retries"
connect
poll "$LIM" downloading "$DL80"
holds "G15 within $LIM s the download runs and its notice is the last line (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send C-c
T0="$(now)"
poll "$LIM" held_has "$DLINT"
holds "G15 after a Ctrl-C the held row shows: $DLINT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G15 and for 2 s after, with no other key, it stays" 'steady 2 held_has "$DLINT"'
ans="$(ping_answer)"
holds "G15 the old backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G15 no row has the hit-enter prompt" no_prompt
C="$(cache_of g15)"
holds "G15 nothing of the download is left" '[ -z "$(find "$C" -path "*release*" -type f 2>/dev/null)" ]'
# A Ctrl-C with keys typed right after it, in one go: only the Ctrl-C is
# taken, and the keys run.
rm -f "$WORK/curl-busy"
typed "JupynvimConnect fake"
poll "$LIM" downloading "$DL80"
holds "G15 a :JupynvimConnect downloads again: its notice is the last line (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send C-c ":let g:jnv_after = 1" Enter
T0="$(now)"
after_ran() { [ "$(rec "vim.g.jnv_after or 0")" = 1 ]; }
poll "$LIM" after_ran
holds "G15 a Ctrl-C and keys right after it: the keys ran (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
: > "$WORK/curl-fast"
rm -f "$WORK/curl-busy"
# Neither Ctrl-C was kept as a failed download: the plugin holds none, and a
# deploy not asked for skips only a download it holds as failed less than
# 60 s ago.
kept="$(rec "vim.inspect({ next(require('jupynvim')._release_dl_failed or {}), (require('jupynvim')._dl_failed_for or {}).fake })")"
holds "G15 neither Ctrl-C was kept as a failed download: none is held ($kept)" '[ "$kept" = "{}" ]'
# That connect listed the remote with the old backend. A :JupynvimConnect
# with the explorer listed and no disconnect stops that backend and makes
# the start itself, so the download, the upload and the update's notice
# come at the command, with the explorer on screen.
OLDPID="$(backend_pid fake)"
holds "G15 the explorer lists the remote's home, and the old backend runs (${OLDPID:-none})" \
  'screen_has "marker-g15.ipynb" && [ -n "$OLDPID" ]'
typed "JupynvimConnect fake"
CASE=G15
says_info "a :JupynvimConnect with the explorer listed and no disconnect" "$UPDATED"
CASE=
holds "G15 and the explorer is still on screen" 'screen_has "marker-g15.ipynb"'
NEWPID="$(backend_pid fake)"
old_gone() { ! ps -p "$OLDPID" > /dev/null 2>&1; }
T0="$(now)"
poll 5 old_gone
holds "G15 the command restarted the backend: a new one runs (${NEWPID:-none}) and the old one ($OLDPID) is gone (${SEEN_AT:-still running after 5} s)" \
  '[ -n "$NEWPID" ] && [ "$NEWPID" != "$OLDPID" ] && [ -n "$SEEN_AT" ]'
RB="$WORK/home-g15/.local/bin/jupynvim-core"
holds "G15 the remote's binary is the served file byte for byte" 'same_file "$RB" "$GOOD"'
sha="$(shasum -a 256 "$GOOD" 2>/dev/null || sha256sum "$GOOD")"; sha="${sha%% *}"
holds "G15 its marker is the served file's sha256" '[ "$(cat "$RB.sha256" 2>/dev/null)" = "$sha" ]'
# The disconnect route: a :JupynvimDisconnect, and then a deploy that was
# not asked for (<Space>c), of a remote whose marker is gone (it needs the
# release again) with nothing cached here: it downloads and uploads.
typed "JupynvimDisconnect fake"
poll "$LIM" last_has "control socket closed"
holds "G15 a :JupynvimDisconnect says so (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
rm -f "$WORK/ping" "$RB.sha256" "$C/release/$TAG/$ASSET" "$C/release/$TAG/$ASSET.sig"
connect
poll "$LIM" last_has "$UPDATED"
holds "G15 then a deploy not asked for downloads and uploads: $UPDATED (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G15 and the new backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G15 the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g15/.local/bin/jupynvim-core" "$GOOD"'
rm -f "$WORK/curl-fast"
backend_pid fake > /dev/null
backend_runs G15 g15
quit_case G15

# ── G16 a Ctrl-C during a stalled upload ────────────────
# The remote's cat, reading the upload, waits instead (30 s at most); the
# probe's cat of the marker works, unless the file probe-stall says it waits
# too.
echo "-- G16 one Ctrl-C while the probe stalls, then one while the upload stalls, 80x24"
mkdir -p "$WORK/stallbin"
# The stall ends with the shell that ran it (30 s at most), as a remote's cat
# ends when its ssh session hangs up: a plain sleep outlived the editor's
# Ctrl-C here, where no session hangs up, and the run's leftover check
# found it.
cat > "$WORK/stallbin/cat" <<SH
#!/bin/sh
stall() { p=\$PPID; n=0; while [ \$n -lt 150 ] && kill -0 \$p 2>/dev/null; do /bin/sleep 0.2; n=\$((n + 1)); done; exit 0; }
if [ \$# -ne 0 ] && [ -e '$WORK/probe-stall' ]; then : > '$WORK/probe-stalled'; stall; fi
[ \$# -eq 0 ] || exec /bin/cat "\$@"
: > '$WORK/upload-stalled'
stall
SH
chmod 755 "$WORK/stallbin/cat"
seed_home g16 "$BIN"
: > "$WORK/home-g16/marker-g16.ipynb"
launch_case g16 80 "$WORK/rel-good" "" "$WORK/stallbin:/usr/bin:/bin"
CHECKINT="jupynvim: fake: remote check interrupted; the next connect retries"
UPINT="jupynvim: fake: upload interrupted; the next connect retries"
: > "$WORK/probe-stall"
connect
poll "$LIM" test -e "$WORK/probe-stalled"
holds "G16 within $LIM s the probe stalls (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send C-c
T0="$(now)"
poll "$LIM" held_has "$CHECKINT"
holds "G16 after one Ctrl-C at the probe the held row shows: $CHECKINT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G16 and it stays, with no hit-enter prompt" 'steady 0.5 held_has "$CHECKINT" && no_prompt'
ans="$(ping_answer)"
holds "G16 the old backend answers the ping ($ans)" '[ "$ans" = pong ]'
rm -f "$WORK/probe-stall" "$WORK/ping" "$WORK/corepid"
typed "JupynvimDisconnect fake"
poll "$LIM" last_has "control socket closed"
holds "G16 a :JupynvimDisconnect says so (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
stalled() { [ -e "$WORK/upload-stalled" ] && last_has "uploading backend to fake"; }
connect
poll "$LIM" stalled
holds "G16 within $LIM s the upload stalls and its notice is the last line (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send C-c
T0="$(now)"
poll "$LIM" held_has "$UPINT"
holds "G16 after one Ctrl-C the held row shows: $UPINT (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
# the upload's ssh, which the remote's cat would hold for 30 s, is stopped:
# no process this Neovim started runs the upload (a killed one may need a
# moment to be reaped)
NV_PID="$(rec "vim.fn.getpid()")"
upload_gone() { ! pgrep -P "$NV_PID" -f jnv-deploy > /dev/null; }
T0="$(now)"
poll 3 upload_gone
holds "G16 no process of this Neovim ($NV_PID) runs the upload (${SEEN_AT:-one still does after 3} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G16 the old backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G16 no row has the hit-enter prompt" no_prompt
C="$(cache_of g16)"
holds "G16 the connect raised no error" '! grep -qF "attempt to index" "$C/lua.log" && ! grep -qF "deploy failed" "$C/lua.log"'
holds "G16 the remote keeps its old backend byte for byte" 'same_file "$WORK/home-g16/.local/bin/jupynvim-core" "$BIN"'
rec "(function() vim.env.JNV_FAKE_PATH = nil; return 'unset' end)()" > /dev/null
# Then a core_path in a directory that cannot be written: a typed
# :JupynvimConnect lists the remote's home, and the deploy of the start its
# listing makes keeps the backend there and says so. Once the directory can
# be written, the next :JupynvimConnect, with the explorer listed and no
# disconnect, uploads at the command and says so.
readonly_bin g16
typed "JupynvimConnect fake"
CASE=G16
says "a typed :JupynvimConnect, core_path in a directory that cannot be written" "$KEEPRO"
CASE=
holds "G16 the explorer lists the remote's home" 'screen_has "marker-g16.ipynb"'
writable_bin g16
holds "G16 the remote keeps its old backend byte for byte, with no marker" \
  'same_file "$WORK/home-g16/.local/bin/jupynvim-core" "$BIN" && [ ! -e "$WORK/home-g16/.local/bin/jupynvim-core.sha256" ]'
typed "JupynvimConnect fake"
poll "$LIM" settled "$UPDATED" "marker-g16.ipynb"
holds "G16 once it can be written, a :JupynvimConnect with the explorer listed and no disconnect uploads at the command: $UPDATED (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G16 the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g16/.local/bin/jupynvim-core" "$GOOD"'
sha="$(shasum -a 256 "$GOOD" 2>/dev/null || sha256sum "$GOOD")"; sha="${sha%% *}"
holds "G16 its marker is the served file's sha256" \
  '[ "$(cat "$WORK/home-g16/.local/bin/jupynvim-core.sha256" 2>/dev/null)" = "$sha" ]'
backend_pid fake > /dev/null
backend_runs G16 g16
quit_case G16

# ── g24 the tree on a new backend ───────────────────────
# The explorer watches each directory it shows on the backend it listed it
# on. A :JupynvimConnect on a live master stops that backend and starts
# another at the command (G15, G16); the tree on screen is listed and
# watched again on the new one, so a file made on the remote after the
# connect shows by itself, as one made before it does (the control).
echo "-- g24 a :JupynvimConnect with the tree shown and a directory open, master up, 80x24"
seed_home g24 "$BIN"
mkdir -p "$WORK/home-g24/sub"
: > "$WORK/home-g24/sub/b.py"
: > "$WORK/home-g24/marker-g24.ipynb"
launch_case g24 80 "$WORK/rel-good"
typed "JupynvimConnect fake"
poll "$LIM" screen_has "marker-g24.ipynb"
holds "g24 within $LIM s the explorer lists the remote's home (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
# Enter on sub, in the explorer's window, through its own mapping
EXST="require('jupynvim.remote.explorer')._states.fake"
line="$(rec "(function() local st = $EXST; for l, n in pairs(st and st.line_nodes or {}) do if n.name == 'sub' then vim.api.nvim_set_current_win(st.win); vim.api.nvim_win_set_cursor(st.win, { l, 0 }); return l end end; return 'none' end)()")"
holds "g24 the cursor is on sub in the explorer (line ${line:-none})" '[ -n "$line" ] && [ "$line" != none ]'
send Enter
T0="$(now)"
poll "$LIM" screen_has "b.py"
holds "g24 Enter on sub lists it: b.py shows (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
# sub is watched once the backend answered its fs_watch, which goes after
# the listing shows: a file made before that answer is in no watch's view
watches() { rec "(function() local st = $EXST; local n = 0; for _ in pairs(st and st.watchers or {}) do n = n + 1 end; return n end)()"; }
T0="$(now)"
poll "$LIM" eval '[ "$(watches)" = 2 ]'
holds "g24 the explorer watches the home and sub (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
: > "$WORK/home-g24/sub/c1.py"
T0="$(now)"
poll "$LIM" screen_has "c1.py"
holds "g24 the control: a file made in sub shows by itself (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
OLDPID="$(backend_pid fake)"
holds "g24 a backend runs (${OLDPID:-none})" '[ -n "$OLDPID" ]'
typed "JupynvimConnect fake"
newpid() { NEWPID="$(backend_pid fake)"; [ -n "$NEWPID" ] && [ "$NEWPID" != "$OLDPID" ]; }
poll "$LIM" newpid
holds "g24 the :JupynvimConnect started a new backend (${NEWPID:-none}; the old one $OLDPID) (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
backend_runs g24 g24
# the new backend's watches are in place before the files are made, so they
# can only show by a watch, not by the new backend's first listing
watched() {
  [ "$(rec "(function() local st = $EXST; local n = 0; for _ in pairs(st and st.watchers or {}) do n = n + 1 end; return n .. ' ' .. tostring(st ~= nil and st.cl ~= nil and st.cl == require('jupynvim').clients.fake) end)()")" = "2 true" ]
}
T0="$(now)"
poll "$LIM" watched
holds "g24 the tree is watched on the new backend: 2 watches (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
: > "$WORK/home-g24/sub/c2.py"
: > "$WORK/home-g24/r2.py"
both_new() { screen_has "c2.py" && screen_has "r2.py"; }
T0="$(now)"
poll "$LIM" both_new
holds "g24 after the :JupynvimConnect a file made in sub and one in the home show by themselves (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
cap | head -n 8
holds "g24 sub still shows b.py and c1.py" 'screen_has "b.py" && screen_has "c1.py"'
holds "g24 no row has the hit-enter prompt, nothing raised" 'no_prompt && no_raise'
old_gone() { ! ps -p "$OLDPID" > /dev/null 2>&1; }
holds "g24 the old backend ($OLDPID) is gone" old_gone
quit_case g24

# ── G17 auto_install = false ────────────────────────────
# The README's way to run no prebuilt code: a connect fetches and uploads
# nothing, though the release on offer is good, and says nothing of it, so a
# backend put there by hand runs with no word about auto_install; the log
# has the line. With nothing at core_path no backend starts, and that
# start's exit says why on the held row.
CASE=G17
echo "-- G17 auto_install = false, nothing at core_path, then a backend placed by hand, 80x24"
mkdir -p "$WORK/home-g17"
AUTO_OFF=1
launch_case g17 80 "$WORK/rel-good"
AUTO_OFF=
connect
poll "$LIM" held_has "$AUTOGONE"
holds "G17 nothing there: within $LIM s the held row shows: $AUTOGONE (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G17 nothing there: no backend answered the ping ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
holds "G17 nothing there: for half a second after, the held row keeps it, no row says the backend exited, no hit-enter prompt" \
  'steady 0.5 held_has "$AUTOGONE" && no_exit_row && no_prompt'
n="$(messages_has "$AUTOGONE")"
m="$(auto_messages)"
holds "G17 nothing there: :messages has that line once ($n) and nothing else of auto_install ($m)" \
  '[ "$n" = 1 ] && [ "$m" = 1 ]'
WANT="$AUTOGONE"
clear_held
seed_home g17 "$BIN"
rm -f "$WORK/ping"
connect
ans="$(ping_answer)"
holds "G17 the backend there answers the ping ($ans)" '[ "$ans" = pong ]'
T0="$(now)"
holds "G17 for 2 s after it answered no row says anything of auto_install, no hit-enter prompt" 'steady 2 no_auto_said'
m="$(auto_messages)"
holds "G17 nor does :messages, past the first connect's line ($m)" '[ "$m" = 1 ]'
C="$(cache_of g17)"
n="$(grep -cF "$AUTOLOG" "$C/lua.log" 2>/dev/null)"
holds "G17 the log has the line for each connect ($n)" '[ "$n" = 2 ]'
holds "G17 the remote keeps its backend byte for byte" 'same_file "$WORK/home-g17/.local/bin/jupynvim-core" "$BIN"'
left="$(others_in "$WORK/home-g17/.local/bin" jupynvim-core)"
holds "G17 and nothing is left beside it (${left:-nothing})" '[ -z "$left" ]'
runs="$(grep -c '^run ' "$WORK/ssh-g17.log" 2>/dev/null)"
holds "G17 each of the two connects ran the backend on one ssh channel, none probed or uploaded ($runs)" '[ "$runs" = 2 ]'
C="$(cache_of g17)"
holds "G17 nothing was downloaded" '[ -z "$(find "$C" -path "*release*" -type f 2>/dev/null)" ]'
holds "G17 the log says how to upload one" \
  'grep -qF "set dev_core = true or local_core = <path> in remote.fake" "$C/lua.log"'
backend_pid fake > /dev/null
backend_runs G17 g17
quit_case G17

# ── G21 a notice inside :w and :edit ────────────────────
CASE=G21
R="$WORK/home-g21"
echo "-- G21 a remote file, then the link goes, 80x24"
seed_home g21 "$BIN"
printf 'hello there\n' > "$R/x.txt"
printf 'one more\n' > "$R/u.txt"
PREPATH="$WORK/linkbin"
launch_case g21 80 "$WORK/rel-good"
PREPATH=
typed "edit jupynvim://fake$R/x.txt"
poll "$LIM" screen_has "hello there"
holds "G21 the file opens (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
EMSG="$(err_sgr)"
holds "G21 ErrorMsg has a foreground (${EMSG:-none})" '[ -n "$EMSG" ]'
send -l "Oedited"; send Escape
link_gone ":w"
typed "w"
# a write at 'cmdheight' 1 in Normal mode says the start failure's line on the
# last row after the write, an ERROR as every failed write's line is (the
# backend's exit above it is the held row)
says_plain ":w" "$WFAIL"
holds "G21 :w: an ERROR: the last row is painted in ErrorMsg's color ($EMSG)" 'last_painted "$EMSG"'
holds "G21 :w: the buffer stays modified" '[ "$(rec "vim.bo.modified")" = true ]'
# the held lines cover the right end of the statusline row at 'cmdheight' 1
# until a key typed past their grace ends them
until_after 2.1
T0="$(now)"
send Escape
poll 1 screen_has "[+]"
holds "G21 :w: once a key past the grace ends the hold, the statusline says modified ([+], ${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'

msgs="$(messages)"
holds "G21 :w: :messages has it" 'printf "%s\n" "$msgs" | grep -qF -- "$WFAIL"'
holds "G21 :w: the log has the whole line" 'grep -qF -- "$NOSTART_LINK_WHOLE" "$(cache_of g21)/lua.log"'
holds "G21 :w: the log has that the write's own line was not said again" 'grep -qF -- "$NOTSAID" "$(cache_of g21)/lua.log"'
# a vim.notify of the user's that filters some lines and hands the rest on
typed "lua _G.__own = vim.notify; vim.notify = function(m, l, o) return _G.__own(m, l, o) end"
nv_sync
typed "w"
# a notifier that only passes the line on (it reaches Neovim's own as it was
# fitted, M._say_own) leaves the fitted line on the last row, an ERROR, with
# no prompt
says_plain ":w with a vim.notify that hands it on" "$WFAIL"
holds "G21 :w with a vim.notify that hands it on: an ERROR: the last row is painted in ErrorMsg's color ($EMSG)" \
  'last_painted "$EMSG"'
typed "lua vim.notify = _G.__own"
nv_sync
typed "edit jupynvim://fake$R/y.txt"
says ":edit" "$RFAIL"
holds "G21 :edit: the file's buffer is the current one, and empty" \
  '[ "$(rec "vim.fs.basename(vim.api.nvim_buf_get_name(0)) .. vim.api.nvim_get_current_line()")" = y.txt ]'
typing "G21 :edit"
typed "lua vim.fn.setqflist({ { filename = 'jupynvim://fake$R/z.txt', lnum = 1, text = 'needle' } })"
nv_sync
clear_held
typed "cc"
says "a quickfix jump" "$RFAIL"
clear_held
typed "JupynvimEdit fake:$R/v.txt"
says ":JupynvimEdit" "$RFAIL"
# the link is back for the explorer, and goes again with its row under the cursor
rm -f "$WORK/link-down"
typed "JupynvimConnect fake"
poll "$LIM" screen_has "u.txt"
holds "G21 with the link back the explorer shows the remote's files (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
typed "call search('u.txt')"
nv_sync
link_gone "<CR> in the explorer"
T0="$(now)"; send Enter
# a fs_event just after a connect refreshes the explorer, and that refresh's
# exit is a newer line, so here the line need only be one of the held rows
poll "$LIM" held_shows "$RFAIL"
holds "G21 <CR> in the explorer: within $LIM s a held row shows: $RFAIL (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G21 <CR> in the explorer: for 1 s after, no hit-enter prompt, no error head, nothing raised" \
  'steady 1 no_prompt && no_head && no_raise'
cap | grep -v '^ *$' | tail -n 2
quit_nvim
echo "-- G21 a first use through a typed :edit, a tampered release, 80x24"
seed_home g21c "$BIN"
printf 'hello there\n' > "$WORK/home-g21c/x.txt"
launch_case g21c 80 "$WORK/rel-tampered"
typed "edit jupynvim://fake$WORK/home-g21c/x.txt"
poll "$LIM" screen_has "hello there"
holds "G21 first use: the old backend serves the file (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
says "first use" "$REFUSED"
holds "G21 first use: the remote keeps its backend byte for byte" \
  'same_file "$WORK/home-g21c/.local/bin/jupynvim-core" "$BIN"'
nv_sync
quit_nvim

# ── G18 the snacks picker explorer ──────────────────────
# Last in its lane: the stand-in for Snacks.picker goes in init-plug.lua, and
# with it the explorer is the picker one (explorer.lua). That explorer has no row of its
# own for a listing that failed, so what it says must not stop at a prompt or
# cover the refusal, which is why no backend answered.
cat >> "$WORK/init-plug.lua" <<'LUA'
-- tests/spec/remote/explorer_list_spec.lua's stand-in for Snacks.picker
local function stub_picker(opts)
  local p = { opts = opts, closed = false, pattern = "", items = {} }
  p.matcher = { opts = {} }
  p.input = { filter = { meta = {} } }
  p.list = { set_target = function() end, win = { win = vim.api.nvim_get_current_win() } }
  function p.focus() end
  function p.close(self)
    self.closed = true
    if opts.on_close then opts.on_close() end
  end
  function p.find(self)
    local filter = { is_empty = function() return self.pattern == "" end }
    self.items = opts.finder(opts, { picker = self, filter = filter })
  end
  return p
end
_G.Snacks = { picker = {
  pick = function(opts)
    local p = stub_picker(opts)
    p:find()
    return p
  end,
  get = function() return {} end,
} }
package.loaded["snacks"] = _G.Snacks
LUA
echo "-- G18 a tampered release and an empty remote home in the picker explorer, 80x24"
mkdir -p "$WORK/home-g18"
launch_case g18 80 "$WORK/rel-tampered"
NOSTART="$NOSTART80"
typed "JupynvimConnect fake"
poll "$LIM" held_has "$NOSTART"
holds "G18 at 80: within $LIM s the held row shows: $NOSTART (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G18 at 80: for 1 s after, it stays on the held row, no row says the backend exited, no hit-enter prompt" \
  'steady 1 held_has "$NOSTART" && no_exit_row && no_prompt'
cap | grep -v '^ *$' | tail -n 2
C="$(cache_of g18)"
holds "G18 at 80: the log has that the listing's failure was not said again" 'grep -qF -- "$NOTSAID" "$C/lua.log"'
n="$(messages_has "$WHOLE80")"
holds "G18 at 80: :messages has the whole line, saying no backend started ($n)" '[ "$n" -ge 1 ]'
# the reconnect on a screen where the whole notice fits, and where the
# listing's line would too
echo "-- G18 the reconnect at 100 columns"
tmux resize-window -t "=$S:" -x 100 -y 24
wide() { [ "$(rec "vim.o.columns .. ' ' .. vim.v.echospace")" = "100 88" ]; }
T0="$(now)"
poll 5 wide
holds "G18 the screen is 100 columns with 88 cells of message room (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
NOSTART="$REFUSED; no backend started"
typed "JupynvimConnect fake"
poll "$LIM" held_has "$NOSTART"
holds "G18 at 100: within $LIM s the held row shows: $NOSTART (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G18 at 100: for half a second after, it stays on the held row, no row says the backend exited, no hit-enter prompt" \
  'steady 0.5 held_has "$NOSTART" && no_exit_row && no_prompt'
cap | grep -v '^ *$' | tail -n 2
typing G18
quit_nvim
fi

if [ "$JNV_SIGNING_LANE" = 4 ]; then
# ── G22 a notice under 'cmdheight' 0 ────────────────────
# A repaint wipes what a command said: nothing holds the message row.
CASE=G22
echo "-- G22 cmdheight=0, a remote file, then the link goes, 80x24"
R="$WORK/home-g22"
seed_home g22 "$BIN"
printf 'hello there\n' > "$R/x.txt"
CMDHEIGHT0=1
PREPATH="$WORK/linkbin"
launch_case g22 80 "$WORK/rel-good"
PREPATH=
typed "edit jupynvim://fake$R/x.txt"
poll "$LIM" screen_has "hello there"
holds "G22 the file opens (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
EMSG="$(err_sgr)"
holds "G22 ErrorMsg has a foreground (${EMSG:-none})" '[ -n "$EMSG" ]'
send -l "Oedited"; send Escape
link_gone ":w"
typed "w"
# the line is why the write failed: an ERROR, held (H0747)
says ":w" "$WFAIL"
holds "G22 :w: an ERROR: the held row is painted in ErrorMsg's color ($EMSG)" 'held_painted "$EMSG"'
# a :silent w: the same ERROR, which :silent does not hide
clear_held
typed "silent w"
says ":silent w" "$WFAIL"
holds "G22 :silent w: an ERROR: the held row is painted in ErrorMsg's color ($EMSG)" 'held_painted "$EMSG"'
holds "G22 :silent w: the buffer stays modified" '[ "$(rec "vim.bo.modified")" = true ]'
clear_held
typed "edit jupynvim://fake$R/y.txt"
says ":edit" "$RFAIL"
clear_held
typed "lua vim.fn.setqflist({ { filename = 'jupynvim://fake$R/z.txt', lnum = 1, text = 'needle' } })"
nv_sync
typed "cc"
says "a quickfix jump" "$RFAIL"
clear_held
typed "JupynvimEdit fake:$R/v.txt"
says ":JupynvimEdit" "$RFAIL"
quit_nvim
echo "-- G22 cmdheight=0, a first use through a typed :edit, a tampered release, 80x24"
seed_home g22b "$BIN"
printf 'hello there\n' > "$WORK/home-g22b/x.txt"
launch_case g22b 80 "$WORK/rel-tampered"
typed "edit jupynvim://fake$WORK/home-g22b/x.txt"
poll "$LIM" screen_has "hello there"
holds "G22 first use: the old backend serves the file (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
says "first use" "$REFUSED"
holds "G22 first use: the remote keeps its backend byte for byte" \
  'same_file "$WORK/home-g22b/.local/bin/jupynvim-core" "$BIN"'
quit_nvim
echo "-- G22 cmdheight=0, a first use through :edit with auto_install = false, 80x24"
seed_home g22c "$BIN"
printf 'hello there\n' > "$WORK/home-g22c/x.txt"
AUTO_OFF=1
launch_case g22c 80 "$WORK/rel-good"
AUTO_OFF=
typed "edit jupynvim://fake$WORK/home-g22c/x.txt"
poll "$LIM" screen_has "hello there"
holds "G22 auto_install off: the old backend serves the file (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
T0="$(now)"
holds "G22 auto_install off: for 1 s after, no row says anything of auto_install, no hit-enter prompt, no error head, nothing raised" \
  'steady 1 no_auto_said'
m="$(auto_messages)"
holds "G22 auto_install off: nor does :messages ($m)" '[ "$m" = 0 ]'
n="$(grep -cF "$AUTOLOG" "$(cache_of g22c)/lua.log" 2>/dev/null)"
holds "G22 auto_install off: the log has the line ($n)" '[ "$n" = 1 ]'
quit_nvim
echo "-- G22 cmdheight=0, the good release, 80x24"
seed_home g22d OLD
launch_case g22d 80 "$WORK/rel-good"
CMDHEIGHT0=
connect
says_info "the good release" "$UPDATED"
ans="$(ping_answer)"
holds "G22 the good release: the new backend answers the ping ($ans)" '[ "$ans" = pong ]'
holds "G22 the good release: the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g22d/.local/bin/jupynvim-core" "$GOOD"'
backend_runs G22 g22d
quit_case G22

# ── G23 a literal :silent ───────────────────────────────
# It hides a plain line and keeps errors, and a plain echo is a plain line,
# so an ERROR comes back once the command is done; a WARN stays hidden.
CASE=G23
echo "-- G23 a mapping of :silent JupynvimConnect, a tampered release, nothing at core_path, 80x24"
mkdir -p "$WORK/home-g23a"
launch_case g23a 80 "$WORK/rel-tampered"
keys " s"
says "a mapping, nothing at core_path" "$NOSTART80"
n="$(messages_has "$WHOLE80")"
holds "G23 a mapping, nothing at core_path: :messages has its whole line exactly once ($n)" '[ "$n" = 1 ]'
connect
ans="$(ping_answer)"
holds "G23 a mapping, nothing at core_path: the ping gets no pong ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
quit_nvim
echo "-- G23 a typed :silent JupynvimConnect, a tampered release, a working backend, 80x24"
seed_home g23b "$BIN"
launch_case g23b 80 "$WORK/rel-tampered"
typed "silent JupynvimConnect fake"
says "typed, a working backend" "$REFUSED"
n="$(messages_has "$REFUSED")"
holds "G23 typed, a working backend: :messages has it exactly once ($n)" '[ "$n" = 1 ]'
holds "G23 typed, a working backend: the remote keeps its backend byte for byte" \
  'same_file "$WORK/home-g23b/.local/bin/jupynvim-core" "$BIN"'
quit_nvim
echo "-- G23 a typed :silent JupynvimConnect, a working backend in a directory that cannot be written, 80x24"
seed_home g23c "$BIN"
readonly_bin g23c
launch_case g23c 80 "$WORK/rel-good"
typed "silent JupynvimConnect fake"
T0="$(now)"
nothing_said() { ! cap | grep -qF "could not write to core_path" && no_prompt; }
holds "G23 a WARN: for 1 s the screen has no could not write to core_path, no hit-enter prompt" 'steady 1 nothing_said'
n="$(messages_has "$KEEPRO")"
holds "G23 a WARN: nor does :messages ($n)" '[ "$n" = 0 ]'
n="$(grep -cF "$KEEPLOG" "$(cache_of g23c)/lua.log" 2>/dev/null)"
holds "G23 a WARN: it was given, the log has it ($n)" '[ "$n" = 1 ]'
# what :silent hid was not told: the next deploy with no :silent says it
# (after a :JupynvimDisconnect, so that <Space>c deploys: until then it
# uses the backend that connect started)
typed "JupynvimDisconnect fake"
poll "$LIM" last_has "control socket closed"
holds "G23 a WARN: a :JupynvimDisconnect says so (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
connect
says "a WARN, then a deploy with no :silent" "$KEEPRO"
n="$(grep -cF "$KEEPLOG" "$(cache_of g23c)/lua.log" 2>/dev/null)"
holds "G23 a WARN: that deploy probed again, the log has it twice ($n)" '[ "$n" = 2 ]'
quit_nvim
writable_bin g23c
holds "G23 a WARN: the remote keeps its backend byte for byte" 'same_file "$WORK/home-g23c/.local/bin/jupynvim-core" "$BIN"'
echo "-- G23 control: the same as the mapping, typed with no :silent, 80x24"
mkdir -p "$WORK/home-g23d"
launch_case g23d 80 "$WORK/rel-tampered"
typed "JupynvimConnect fake"
says "plain, nothing at core_path" "$NOSTART80"
n="$(messages_has "$WHOLE80")"
holds "G23 plain, nothing at core_path: :messages has its whole line exactly once ($n)" '[ "$n" = 1 ]'
quit_nvim
echo "-- G23 a remote file edited, the link gone, :silent w, 80x24"
rm -f "$WORK/link-down"
R="$WORK/home-g23e"
seed_home g23e "$BIN"
printf 'hello there\n' > "$R/x.txt"
PREPATH="$WORK/linkbin"
launch_case g23e 80 "$WORK/rel-good"
PREPATH=
typed "edit jupynvim://fake$R/x.txt"
poll "$LIM" screen_has "hello there"
holds "G23 the file opens (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send -l "Oedited"; send Escape
link_gone ":silent w"
typed "silent w"
# The write's line is the start failure's, why the write failed: an ERROR,
# said after the write, which a literal :silent does not hide (H0747; MAIN's
# held ERROR before the restart work). The log has it whole.
says_plain ":silent w" "$WFAIL"
holds "G23 :silent w: the buffer stays modified" '[ "$(rec "vim.bo.modified")" = true ]'
n="$(messages_has "$WFAIL")"
holds "G23 :silent w: :messages has it exactly once ($n)" '[ "$n" = 1 ]'
holds "G23 :silent w: the log has the start failure's whole line" 'grep -qF -- "$NOSTART_LINK_WHOLE" "$(cache_of g23e)/lua.log"'
quit_nvim
echo "-- G23 a remote file edited, its backend dies while :silent w waits, 80x24"
R="$WORK/home-g23f"
seed_home g23f "$BIN"
printf 'hello there\n' > "$R/x.txt"
launch_case g23f 80 "$WORK/rel-good"
typed "edit jupynvim://fake$R/x.txt"
poll "$LIM" screen_has "hello there"
holds "G23 the file opens (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send -l "Oedited"; send Escape
backend_pid fake > /dev/null
backend_runs G23f g23f
# the backend stops answering (as a link that is gone but not yet noticed),
# the write goes out and waits, and the backend dies under it
for b in $BPIDS; do kill -STOP "$b"; done
send -l ":silent w"; send Enter
T0="$(now)"
perl -e 'select undef, undef, undef, 0.6'
for b in $BPIDS; do kill -9 "$b"; done
# The exit's own line is a WARN, which :silent hides; the write's line names
# the way back and is why the write failed: an ERROR said after the write,
# which :silent does not hide.
says_plain ":silent w, the backend dead while it waits" "$WEXIT"
holds "G23 :silent w, the backend dead while it waits: the buffer stays modified" '[ "$(rec "vim.bo.modified")" = true ]'
n="$(messages_has "$WEXIT")"
holds "G23 :silent w, the backend dead while it waits: :messages has it exactly once ($n)" '[ "$n" = 1 ]'
n="$(grep -cF -- "$WEXIT_WHOLE" "$(cache_of g23f)/lua.log" 2>/dev/null)"
holds "G23 :silent w, the backend dead while it waits: the log has the whole line ($n)" '[ "$n" -ge 1 ]'
quit_case G23f

# ── G24 'cmdheight' 1, the command's own line ───────────
CASE=G24
echo "-- G24 a first use through :cc with auto_install = false, 80x24"
R="$WORK/home-g24a"
seed_home g24a "$BIN"
printf 'hello there\n' > "$R/x.txt"
AUTO_OFF=1
launch_case g24a 80 "$WORK/rel-good"
AUTO_OFF=
typed "lua vim.fn.setqflist({ { filename = 'jupynvim://fake$R/x.txt', lnum = 1, text = 'needle' } })"
nv_sync
typed "cc"
opened() { screen_has "hello there" && last_has "(1 of 1)"; }
poll "$LIM" opened
holds "G24 :cc, auto_install off: within $LIM s the old backend serves the file and the jump's own (1 of 1) is the last line (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
T0="$(now)"
holds "G24 :cc, auto_install off: for 1 s after, (1 of 1) keeps the last line and no row says anything of auto_install" \
  'steady 1 last_has "(1 of 1)" && no_auto_said'
m="$(auto_messages)"
msgs="$(messages)"
holds "G24 :cc, auto_install off: :messages has nothing of auto_install ($m)" '[ "$m" = 0 ]'
holds "G24 :cc, auto_install off: and (1 of 1) ($msgs)" 'printf "%s\n" "$msgs" | grep -qF "(1 of 1)"'
n="$(grep -cF "$AUTOLOG" "$(cache_of g24a)/lua.log" 2>/dev/null)"
holds "G24 :cc, auto_install off: the log has the line ($n)" '[ "$n" = 1 ]'
quit_nvim
echo "-- G24 a first use through :cc, a working backend in a directory that cannot be written, 80x24"
R="$WORK/home-g24c"
seed_home g24c "$BIN"
printf 'hello there\n' > "$R/x.txt"
readonly_bin g24c
launch_case g24c 80 "$WORK/rel-good"
typed "lua vim.fn.setqflist({ { filename = 'jupynvim://fake$R/x.txt', lnum = 1, text = 'needle' } })"
nv_sync
typed "cc"
says ":cc" "$KEEPRO"
holds "G24 :cc: the jump's own (1 of 1) keeps the last line, under the held WARN" 'last_has "(1 of 1)" && held_has "$KEEPRO"'
n="$(messages_has "$KEEPRO")"
msgs="$(messages)"
holds "G24 :cc: :messages has the WARN once ($n)" '[ "$n" = 1 ]'
holds "G24 :cc: and (1 of 1) too ($msgs)" 'printf "%s\n" "$msgs" | grep -qF "(1 of 1)"'
quit_nvim
writable_bin g24c
echo "-- G24 a vim.notify that rewrites the line and hands it on, the link gone, :w, 80x24"
rm -f "$WORK/link-down"
R="$WORK/home-g24b"
seed_home g24b "$BIN"
printf 'hello there\n' > "$R/x.txt"
PREPATH="$WORK/linkbin"
launch_case g24b 80 "$WORK/rel-good"
PREPATH=
typed "edit jupynvim://fake$R/x.txt"
poll "$LIM" screen_has "hello there"
holds "G24 the file opens (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
send -l "Oedited"; send Escape
link_gone ":w"
typed "lua _G.__own = vim.notify; vim.notify = function(m, l, o) return _G.__own('[app] ' .. m, l, o) end"
nv_sync
typed "w"
# a notifier that is not Neovim's own gets the whole line, which wraps
NOSTART_APP="[app] jupynvim: the fake backend could not be started"
reason_at_prompt() { screen_has "$NOSTART_APP" && ! no_prompt; }
poll "$LIM" reason_at_prompt
holds "G24 a vim.notify that rewrites and hands on: within $LIM s $NOSTART_APP is at the hit-enter prompt (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G24 a vim.notify that rewrites and hands on: and it stays there for 1 s" 'steady 1 reason_at_prompt'
cap | grep -v '^ *$' | tail -n 3
send Enter
quit_nvim
fi

if [ "$JNV_SIGNING_LANE" = 5 ]; then
# In this lane rec and messages_has come after the screen is read: they type
# keys, and a key typed past the grace ends a held line.
# late_prompt NAME: a refusal, then a message of three lines stops at the
# hit-enter prompt with no key typed since; the Enter that answers it leaves
# the refusal on the last line
late_prompt() {
  seed_home "$1" "$BIN"
  LATE_PROMPT=1
  launch_case "$1" 80 "$WORK/rel-tampered"
  LATE_PROMPT=
  typed "JupynvimConnect fake"
  poll "$LIM" at_prompt
  holds "$CASE a later prompt: within $LIM s three lines stop at the hit-enter prompt (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  # past the grace (the refusal was held before the prompt came), so only
  # the prompt keeps this Enter from ending the hold
  until_after 2.1
  T0="$(now)"
  send Enter
  WANT="$REFUSED"
  poll "$LIM" held_has "$REFUSED"
  holds "$CASE a later prompt: the Enter that answers it past the grace leaves the refusal on the held row (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  stays "a later prompt"
}
# refused_keeps LABEL NAME: the remote kept its backend
refused_keeps() {
  local home="$WORK/home-$2"
  holds "$CASE $1: the remote keeps its backend byte for byte" \
    'same_file "$home/.local/bin/jupynvim-core" "$BIN"'
}
# over_kernel LABEL NAME CMD: at each 'cmdheight', with the release refused
# and a working backend, CMD opens a notebook whose kernel starts. A refusal
# was lost to that kernel's line.
over_kernel() {
  local label="$1" name="$2" R="$WORK/home-$2" msgs
  seed_home "$name" "$BIN"
  kernel_home "$R"
  KERNEL_MARK=1
  launch_case "$name" 80 "$WORK/rel-tampered"
  KERNEL_MARK=
  typed "$3$R/n.ipynb"
  shown "$label"
  T0="$(now)"
  poll "$LIM" test -e "$WORK/kernel-$name"
  holds "$CASE $label: within $LIM s the kernel has said something (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  stays "$label"
  refused_keeps "$label" "$name"
  msgs="$(messages)"
  holds "$CASE $label: :messages has the kernel's line and the refusal ($msgs)" \
    'printf "%s\n" "$msgs" | grep -qF "jupynvim: kernel '"'"'python3'"'"' started" && printf "%s\n" "$msgs" | grep -qF -- "$REFUSED"'
  quit_nvim
}
# connects LABEL SUFFIX START...: START runs :JupynvimConnect at each of the
# three notices a connect can leave
connects() {
  local label="$1" n="$2" c; shift 2
  echo "-- $CASE $label, a tampered release, a working backend, 80x24"
  seed_home "g25${n}1" "$BIN"
  launch_case "g25${n}1" 80 "$WORK/rel-tampered"
  "$@"
  says "$label, refused" "$REFUSED"
  refused_keeps "$label, refused" "g25${n}1"
  if [ "$n" = a ]; then
    a_key "$label, refused"
    c="$(messages_has "$REFUSED")"
    holds "$CASE $label, refused: :messages has it exactly once ($c)" '[ "$c" = 1 ]'
  fi
  quit_nvim
  echo "-- $CASE $label, the good release, an old backend, 80x24"
  seed_connect "g25${n}2"
  launch_case "g25${n}2" 80 "$WORK/rel-good"
  "$@"
  says_info "$label, the update" "$UPDATED"
  quit_nvim
  echo "-- $CASE $label, a working backend in a directory that cannot be written, 80x24"
  seed_home "g25${n}3" "$BIN"
  readonly_bin "g25${n}3"
  launch_case "g25${n}3" 80 "$WORK/rel-good"
  "$@"
  says "$label, kept" "$KEEPRO"
  quit_nvim
  writable_bin "g25${n}3"
}

# ── G25 a hold at 'cmdheight' 0 ─────────────────────────
CASE=G25
CMDHEIGHT0=1
connects "a typed :JupynvimConnect" a typed "JupynvimConnect fake"
connects "a <Cmd> mapping" d keys " d"
echo "-- G25 :JupynvimOpenRemote of a notebook, a kernel that starts, 80x24"
over_kernel ":JupynvimOpenRemote" g25e "JupynvimOpenRemote fake:"
echo "-- G25 :edit of a notebook, a kernel that starts, 80x24"
over_kernel ":edit" g25f "edit jupynvim://fake"
echo "-- G25 a slow download, 80x24"
seed_connect g25g
SLOWCURL=1
SLOW_S=3
launch_case g25g 80 "$WORK/rel-good"
SLOWCURL=
SLOW_S=
typed "JupynvimConnect fake"
poll "$LIM" downloading "$DL80"
holds "G25 a slow download: within $LIM s $(info_where) shows: $DL80 (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
holds "G25 a slow download: and it stays there for 1 s while the download runs" 'steady 1 downloading "$DL80"'
says_info "a slow download, then the update" "$UPDATED"
holds "G25 a slow download, then the update: the update took the download's line (no row shows $DL80)" \
  '! screen_has "$DL80"'
quit_nvim
echo "-- G25 a first use through :JupynvimGrep, a tampered release, 80x24"
seed_home g25i "$BIN"
printf 'a jnvneedle here\n' > "$WORK/home-g25i/needle.txt"
launch_case g25i 80 "$WORK/rel-tampered"
typed "JupynvimGrep fake jnvneedle"
poll "$LIM" at_prompt
holds "G25 :JupynvimGrep: within $LIM s its own line stops at the hit-enter prompt (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
T0="$(now)"
send Enter
WANT="$REFUSED"
poll "$LIM" held_has "$REFUSED"
holds "G25 :JupynvimGrep: the Enter that answers the prompt leaves the refusal on the held row (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
a_key ":JupynvimGrep"
T0="$(now)"
qf_has() { qf="$(rec "(vim.fn.getqflist()[1] or {}).text or ''")"; printf "%s\n" "$qf" | grep -qF jnvneedle; }
poll "$LIM" qf_has
holds "G25 :JupynvimGrep: within $LIM s the quickfix list has the match ($qf, ${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
quit_nvim
echo "-- G25 a resize while a line is held, 80x24 to 100x30"
seed_home g25j "$BIN"
launch_case g25j 80 "$WORK/rel-tampered"
typed "JupynvimConnect fake"
says "a resize" "$REFUSED"
tmux resize-window -t "=$S:" -x 100 -y 30
T0="$(now)"
HROW=29
moved() { held_has "$REFUSED" && [ "$(cap | wc -l | tr -d ' ')" = 30 ] && ! cap | sed -n 23p | grep -qF -- "$REFUSED"; }
poll 2 moved
holds "G25 a resize: within 2 s row 29 of 30, above the new message row, has the refusal and row 23 does not (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
quit_nvim
echo "-- G25 a mapping of :silent JupynvimConnect, nothing at core_path, a timer that ticks, 80x24"
mkdir -p "$WORK/home-g25k"
TICK=1
launch_case g25k 80 "$WORK/rel-tampered"
TICK=
keys " s"
says "a literal :silent, a timer that ticks" "$NOSTART80"
holds "G25 a literal :silent, a timer that ticks: and it stays for 1 s more" 'steady 1 held_has "$NOSTART80"'
n="$(messages_has "$WHOLE80")"
holds "G25 a literal :silent, a timer that ticks: :messages has its whole line exactly once ($n)" '[ "$n" = 1 ]'
quit_nvim
echo "-- G25 a message of three lines over a held line, 80x24"
late_prompt g25l
a_key "a later prompt"
refused_keeps "a later prompt" g25l
quit_nvim
CMDHEIGHT0=

# ── G26 a refusal over a later line, 'cmdheight' 1 ──────
CASE=G26
echo "-- G26 :edit of a notebook, a kernel that starts, 80x24"
over_kernel ":edit" g26a "edit jupynvim://fake"
echo "-- G26 :JupynvimOpenRemote of a notebook, a kernel that starts, 80x24"
over_kernel ":JupynvimOpenRemote" g26b "JupynvimOpenRemote fake:"
echo "-- G26 a first use through :JupynvimGrep, 80x24"
seed_home g26c "$BIN"
kernel_home "$WORK/home-g26c"
printf 'a jnvneedle here\n' > "$WORK/home-g26c/needle.txt"
KERNEL_MARK=1
launch_case g26c 80 "$WORK/rel-tampered"
KERNEL_MARK=
typed "JupynvimGrep fake jnvneedle"
shown ":JupynvimGrep"
T0="$(now)"
poll "$LIM" test -e "$WORK/kernel-g26c"
holds "G26 :JupynvimGrep: within $LIM s the search has said something (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
poll "$LIM" screen_has "needle.txt|1 col"
holds "G26 :JupynvimGrep: within $LIM s the quickfix window is open (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
stays ":JupynvimGrep"
msgs="$(messages)"
holds "G26 :JupynvimGrep: :messages has its own line and the refusal ($msgs)" \
  'printf "%s\n" "$msgs" | grep -qF "found 1 matches" && printf "%s\n" "$msgs" | grep -qF -- "$REFUSED"'
quit_nvim
echo "-- G26 a message of three lines over a held line, 80x24"
late_prompt g26e
refused_keeps "a later prompt" g26e
quit_nvim
echo "-- G26 :edit of a notebook with a failed :silent! in a BufWinEnter, 80x24"
SILENT_FAIL=1
over_kernel ":edit, a failed :silent!" g26d "edit jupynvim://fake"
SILENT_FAIL=
fi

if [ "$JNV_SIGNING_LANE" = 6 ]; then
# A held refusal and what comes after it, at 80x24 with a tampered release
# and a working backend: neither hides the other.
# LCH: the case's 'cmdheight'; norep: at 'cmdheight' 1 the last row does not
# repeat a held refusal (REPEAT says one did); both LINE: the last row shows
# LINE and the held row the refusal
LCH=1
REPEAT=
HELD=
norep() { [ "$LCH" = 0 ] || ! last_has "$REFUSED"; }
watch() { norep || REPEAT=1; "$@"; }
both() { last_has "$1" && held_has "$REFUSED"; }
# ── G27 a later line while a refusal is held ────────────
CASE=G27
# later NAME KIND CH: KIND's line comes 300 ms after the first SafeState past
# the refusal, from a timer, with no key typed since
later() {
  local name="$1" kind="$2" said="" lab
  LCH="$3"; REPEAT=; HELD=
  lab="$kind, cmdheight $LCH"
  case "$kind" in
    warn) said="jupynvim: LSP probe failed on fake" ;;
    echo) said="a foreign line" ;;
  esac
  # at 'cmdheight' 0 the connect is <Space>c (client_for, no explorer): the
  # explorer's listing can repaint after the later line, and at that height
  # a repaint wipes any foreign echo
  if [ "$LCH" = 0 ]; then
    echo "-- G27 a later line ($kind) at 'cmdheight' 0, the connect by <Space>c, 80x24"
  else
    echo "-- G27 a later line ($kind) at 'cmdheight' $LCH, a typed :JupynvimConnect, 80x24"
  fi
  seed_home "$name" "$BIN"
  LATER="$kind"
  [ "$LCH" = 0 ] && CMDHEIGHT0=1
  launch_case "$name" 80 "$WORK/rel-tampered"
  LATER=
  CMDHEIGHT0=
  if [ "$LCH" = 0 ]; then connect; else typed "JupynvimConnect fake"; fi
  poll "$LIM" held_has "$REFUSED"
  holds "$CASE $lab: within $LIM s the held row shows: $REFUSED (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  [ -z "$SEEN_AT" ] || HELD=1
  T0="$(now)"
  poll "$LIM" watch test -e "$WORK/later-$name"
  holds "$CASE $lab: within $LIM s the later line came (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  if [ -n "$said" ]; then
    T0="$(now)"
    poll 1 watch both "$said"
    holds "$CASE $lab: within 1 s of it the last row shows: $said, and the held row: $REFUSED (${SEEN_AT:-never} s)" \
      '[ -n "$SEEN_AT" ]'
    holds "$CASE $lab: and both stay for 1 s, no hit-enter prompt" 'steady 1 watch both "$said" && no_prompt'
  else
    holds "$CASE $lab: for 1 s after it the held row shows the refusal, no hit-enter prompt" \
      'steady 1 watch held_has "$REFUSED" && no_prompt'
  fi
  cap | sed -n '22,24p'
  if [ "$LCH" = 1 ]; then
    holds "$CASE $lab: once held, the last row never repeated the refusal" '[ -n "$HELD" ] && [ -z "$REPEAT" ]'
  fi
  quit_nvim
}
for ch in 1 0; do
  for kind in warn echo blank exec silent; do
    later "g27-$kind-$ch" "$kind" "$ch"
  done
done
LCH=1

# ── G28 a mode message while a refusal is held ──────────
CASE=G28
# moded MODE: the last row starts with MODE and the held row is the refusal
moded() { last_line | grep -q -- "^$1" && held_has "$REFUSED"; }
# a_mode NAME KEYS MODE FILE [SHOWN]: :edit of the remote's FILE, whose
# first use deploys the tampered release, KEYS typed right after its Enter,
# or once SHOWN is on the screen. A notebook (a kernel that starts) for
# Insert mode, which shows its mode again after the kernel's own line; a
# plain file for Visual mode, where that later line keeps the row as any
# later line does. A remote notebook opens behind a placeholder (v0.5.0
# w2-fastopen), its own buffer that takes no edit until the backend's answer
# fills it: its keys are typed once its cell is shown, and it shows in
# command mode (i edits the cell, the next i inserts)
a_mode() {
  local name="$1" keys="$2" mode="$3" R="$WORK/home-$1" first="${5:-}"
  echo "-- G28 $mode while a refusal is held, 'cmdheight' 1, 80x24, $4"
  seed_home "$name" "$BIN"
  kernel_home "$R"
  printf 'hello there\n' > "$R/x.txt"
  launch_case "$name" 80 "$WORK/rel-tampered"
  T0="$(now)"
  send -l ":edit jupynvim://fake$R/$4"; send Enter
  if [ -n "$first" ]; then
    poll "$LIM" screen_has "$first"
    holds "$CASE $mode: within $LIM s the notebook is shown (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
  fi
  send -l "$keys"
  poll "$LIM" moded "$mode"
  holds "$CASE $mode: within $LIM s the last row is $mode and the held row shows: $REFUSED (${SEEN_AT:-never} s)" \
    '[ -n "$SEEN_AT" ]'
  holds "$CASE $mode: and both stay for 1 s, no hit-enter prompt" 'steady 1 moded "$mode" && no_prompt'
  cap | sed -n '22,24p'
  quit_nvim
}
a_mode g28i ii "-- INSERT --" n.ipynb "1+1"
a_mode g28x i "-- INSERT --" x.txt
a_mode g28v v "-- VISUAL --" x.txt
echo "-- G28 -- TERMINAL -- while a refusal is held, 'cmdheight' 1, 80x24"
R="$WORK/home-g28t"
seed_home g28t "$BIN"
printf 'hello there\n' > "$R/x.txt"
launch_case g28t 80 "$WORK/rel-tampered"
typed "edit jupynvim://fake$R/x.txt"
shown "a terminal"
# within the grace, so the keys do not end the hold
typed "terminal sh"
send -l i
T0="$(now)"
poll "$LIM" moded "-- TERMINAL --"
holds "$CASE -- TERMINAL --: within $LIM s the last row is -- TERMINAL -- and the held row shows: $REFUSED (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "$CASE -- TERMINAL --: and both stay for 1 s, no hit-enter prompt" 'steady 1 moded "-- TERMINAL --" && no_prompt'
cap | sed -n '22,24p'
send 'C-\' C-n
quit_nvim

# ── G29 the grace ───────────────────────────────────────
CASE=G29
echo "-- G29 a key within the grace and one past it, 'cmdheight' 1, 80x24"
seed_home g29 "$BIN"
launch_case g29 80 "$WORK/rel-tampered"
typed "JupynvimConnect fake"
WANT="$REFUSED"
shown "the grace"
until_after 0.5
send -l j
holds "$CASE a key 0.5 s after the line was held: for 1 s after it, it stays held" 'steady 1 held_has "$REFUSED"'
a_key "the grace"
quit_nvim

# ── G17b, G17c auto_install = false: the reason at the exit ─
# Nothing said the reason before the backend's start (G17), so the line
# for its exit keeps it wherever that line goes: behind a setup_cmd, which
# can be what exits 126 or 127, the exit's own line names auto_install and
# claims nothing of what exited; on a message line too narrow for the whole
# line, its short form names auto_install.
CASE=G17b
echo "-- G17b auto_install = false, a setup_cmd, nothing at core_path, 80x24"
mkdir -p "$WORK/home-g17b"
AUTO_OFF=1
launch_case g17b 80 "$WORK/rel-good"
AUTO_OFF=
rec "(function() require('jupynvim').config.remote.fake.setup_cmd = 'true'; return 'set' end)()" > /dev/null
AUTOEXIT="exited (code=12[67]); auto_install is off"
auto_exit() { held_has "jupynvim-core (fake) exited (code=126); auto_install is off" \
  || held_has "jupynvim-core (fake) exited (code=127); auto_install is off"; }
connect
poll "$LIM" auto_exit
holds "G17b a setup_cmd in front: within $LIM s the held row shows: jupynvim-core (fake) $AUTOEXIT (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G17b no backend answered the ping ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
holds "G17b for half a second after, the held row keeps it, no row says no backend started, no hit-enter prompt" \
  'steady 0.5 auto_exit && ! cap | grep -qF "no backend started" && no_prompt'
m="$(auto_messages)"
holds "G17b :messages names auto_install once ($m)" '[ "$m" = 1 ]'
quit_nvim
CASE=G17c
echo "-- G17c auto_install = false, nothing at core_path, 50x24"
mkdir -p "$WORK/home-g17c"
AUTO_OFF=1
launch_case g17c 50 "$WORK/rel-good"
AUTO_OFF=
AUTO50="jupynvim: fake: auto_install is off"
connect
poll "$LIM" held_has "$AUTO50"
holds "G17c at 50 columns: within $LIM s the held row shows: $AUTO50 (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G17c no backend answered the ping ($ans)" '[ -n "$ans" ] && [ "$ans" != pong ]'
holds "G17c for half a second after, the held row keeps it, no row says the backend exited, no hit-enter prompt" \
  'steady 0.5 held_has "$AUTO50" && no_exit_row && no_prompt'
n="$(messages_has "$AUTO50")"
w="$(messages_has "$AUTOGONE")"
m="$(auto_messages)"
holds "G17c :messages has that line once ($n), its whole line once ($w), and nothing else of auto_install ($m)" \
  '[ "$n" = 1 ] && [ "$w" = 1 ] && [ "$m" = 2 ]'
quit_nvim
# A backend there has answered, so core_path is there: the early exit of
# the srun in front of it is srun's own, said alone.
CASE=G17d
echo "-- G17d auto_install = false, a backend placed by hand answers, then :JupynvimUseJob for a job that has ended, 80x24"
mkdir -p "$WORK/srunbin-ended"
printf '#!/bin/sh\necho "srun: error: Unable to confirm allocation for job 4242: Invalid job id specified" >&2\nexit 1\n' \
  > "$WORK/srunbin-ended/srun"
chmod 755 "$WORK/srunbin-ended/srun"
seed_home g17d "$BIN"
AUTO_OFF=1
launch_case g17d 80 "$WORK/rel-good" "" "$WORK/srunbin-ended:/usr/bin:/bin"
AUTO_OFF=
connect
ans="$(ping_answer)"
holds "G17d the backend placed by hand answers the ping ($ans)" '[ "$ans" = pong ]'
JOBEXIT="jupynvim: fake did not start; :JupynvimUseJob fake <new jobid>"
JOBEXIT_WHOLE="jupynvim: the fake backend could not be started (code=1: srun: error: Unable to confirm allocation for job 4242: Invalid job id specified). :JupynvimUseJob fake <new jobid> if its job ended, :JupynvimConnect fake if the connection is gone"
typed "JupynvimUseJob fake 4242"
poll "$LIM" held_has "$JOBEXIT"
holds "G17d :JupynvimUseJob, its srun exits 1: within $LIM s the held row shows: $JOBEXIT (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
holds "G17d for half a second after, the held row keeps it, no row says anything of auto_install, no hit-enter prompt" \
  'steady 0.5 held_has "$JOBEXIT" && no_auto_said'
m="$(auto_messages)"
holds "G17d :messages has nothing of auto_install ($m)" '[ "$m" = 0 ]'
holds "G17d the log has the whole line, with the srun's code" 'grep -qF -- "$JOBEXIT_WHOLE" "$(cache_of g17d)/lua.log"'
quit_nvim

# ── G30 a failed download, then :JupynvimConnect ────────
CASE=G30
echo "-- G30 a release host that fails, then comes back, and a typed :JupynvimConnect within 60 s, 80x24"
REALCURL="$(command -v curl)"
mkdir -p "$WORK/flakybin"
cat > "$WORK/flakybin/curl" <<SH
#!/bin/sh
printf 'curl\n' >> '$WORK/curl-g30.log'
[ -e '$WORK/net-up' ] && exec '$REALCURL' "\$@"
echo 'curl: (7) Failed to connect to the release host: Connection refused' >&2
exit 7
SH
chmod 755 "$WORK/flakybin/curl"
rm -f "$WORK/net-up" "$WORK/curl-g30.log"
curls() { [ -e "$WORK/curl-g30.log" ] && wc -l < "$WORK/curl-g30.log" | tr -d ' ' || printf 0; }
seed_home g30 "$BIN"
: > "$WORK/home-g30/marker-g30.ipynb"
DLFAIL="jupynvim: fake: backend download failed; set dev_core or local_core"
DLAGAIN="jupynvim: fake: backend download failed; :JupynvimConnect retries"
PREPATH="$WORK/flakybin"
launch_case g30 80 "$WORK/rel-good"
PREPATH=
connect
poll "$LIM" held_has "$DLFAIL"
T_FAIL="$(now)"
holds "G30 the host down, a deploy not asked for: within $LIM s the held row shows: $DLFAIL (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
holds "G30 the old backend answers the ping ($ans)" '[ "$ans" = pong ]'
n1="$(curls)"
holds "G30 that deploy ran curl ($n1)" '[ "$n1" -ge 1 ]'
WANT="$DLFAIL"
clear_held
typed "JupynvimDisconnect fake"
poll "$LIM" last_has "control socket closed"
holds "G30 a :JupynvimDisconnect says so (${SEEN_AT:-never} s)" '[ -n "$SEEN_AT" ]'
rm -f "$WORK/ping"
connect
poll "$LIM" held_has "$DLAGAIN"
holds "G30 a deploy not asked for within 60 s: within $LIM s the held row shows: $DLAGAIN (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
ans="$(ping_answer)"
n2="$(curls)"
holds "G30 it ran no curl ($n1 then $n2) and the old backend answers the ping ($ans)" \
  '[ "$n2" = "$n1" ] && [ "$ans" = pong ]'
WANT="$DLAGAIN"
clear_held
: > "$WORK/net-up"
typed "JupynvimConnect fake"
poll "$LIM" settled "$UPDATED" "marker-g30.ipynb"
holds "G30 the host back, a typed :JupynvimConnect: within $LIM s the last line is: $UPDATED, with the explorer on screen (${SEEN_AT:-never} s)" \
  '[ -n "$SEEN_AT" ]'
dt="$(since "$T_FAIL")"
holds "G30 and that was within 60 s of the failure ($dt s), so the connect tried the download at once" \
  'perl -e "exit !($dt < 60)"'
holds "G30 no row has the hit-enter prompt" no_prompt
holds "G30 the remote's binary is the served file byte for byte" \
  'same_file "$WORK/home-g30/.local/bin/jupynvim-core" "$GOOD"'
backend_pid fake > /dev/null
backend_runs G30 g30
quit_case G30
fi

finish "signing screen, lane $JNV_SIGNING_LANE"
