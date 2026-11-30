#!/usr/bin/env bash
# A large direct upload does not hold the editor's keys back, on a real screen (families.md F4 of the w2-remote plan): a
# real nvim with the real library and backend, a notebook with one code cell whose output is a picture of random
# pixels (780 x 580, so the canvas does not compress: its direct upload is about 2 MB; its cell is far below the window until
# the case goes to the end of the notebook, once the kernel has started), under the relay of
# tests/lib/vkitty that stands for a terminal behind an ssh link (--no-shm --no-file: the picture goes by o=z), with
# tests/lib/stream/tty_relay.py between the relay and nvim as the link: 1 MB/s out, the answers 10 ms late. The editor
# types 40 keys (each a letter of its own, U+0100 and on, two bytes no base64 payload holds) while the upload runs, and
# the same again once the picture is up; tests/lib/remote/upload_pace.py reads, from the recording, when each key's
# echo first reached the terminal.
#
#   B1  the editor's thread uses less than 1 ms of CPU for a keystroke while the upload runs (p95 over the 40 keys, by
#       tests/lib/cells/perfclock.lua and its load rule: the editor measures itself, from a key to the next)
#   B2  the key echo p95 during the upload is at most the p95 of the same typing with no upload plus 150 ms
#   B3  a 2 MB upload over a 10 MB/s link with answers 50 ms late is complete within 1.5 x (bytes / rate) + 4 x 50 ms
# and the picture is placed (checks.py place), every segment (64 KB at most) is followed by a status request, or inside
# tmux every round of segments by one wrapped request (a round is 256 KB at most on a 1 MB/s link), no graphics command
# goes between a transmission's chunks (checks.py remote), and the stream has no cut (checks.py cuts).
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  outside   nvim in a terminal behind the link: B1, B2, the picture, the segments, no cut
#   2  tmux      nvim in a tmux pane, the terminal a tmux client behind the link (the relay of vk_client, the link
#                between it and the tmux client): B2 and the picture; the segments' requests are wrapped, so that the
#                terminal answers them and not tmux, which would buffer the upload for the slow client without a limit
#   3  fast      B3: a 10 MB/s link with answers 50 ms late
#   4  sibling   inside tmux with another pane of the window focused: the request is the raw one, the picture comes up at
#                once and the other pane reads nothing (tmux hands the terminal's answers to the pane that has the focus)
#   5  focus_moves  inside tmux, the focus moves to another pane while the picture is going up: the upload goes on with raw
#                requests, the picture resolves within UP_FOCUS_LIMIT s of the switch, the session is not left on raw
#                requests, and the other pane reads at most one status answer
#
# UP_PRE=1 runs the cases as the tree before this change would be judged: B2 must fail, the echo p95 above one
# second (the upload goes out in one write and every key's echo waits behind it); a tree that holds it back passes
# nothing there, and the case says so. UP_KEEP=DIR keeps the recordings in DIR. Every case needs tmux and a python with
# numpy and Pillow for the harness (tests/lib/vkitty/requirements.txt).
#
#   bash tests/screen/remote/upload_pace_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
UP="$ROOT/tests/lib/remote/upload_pace.py"
UP_W=780
UP_H=580
UP_SLACK_MS=150
UP_KEYS=40               # typed while the upload runs, one about every 40 ms; those inside it are what B2 reads
UP_SEGMENT_MAX=65536     # a segment is at most 64 KB (R.up.seg_max)
# inside tmux one wrapped request follows the last segment of a round (what the window's room takes at once), so what
# checks.py counts as a segment, the chunks between two requests, is a round: at most the window, which on a 1 MB/s link
# settles at 128 KB (a round of 256 KB takes over 200 ms to read, and halves it)
UP_ROUND_MAX=262144
UP_LINK_SLOW="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 1024 --answer-delay-ms 10 --"
UP_LINK_FAST="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 10240 --answer-delay-ms 50 --"

# up_init: the editor's init: the plugin, the sync, the keys' record and the CPU of each keystroke, and the file
# $WORK/up_started that says the first 150 KB of an upload were written
up_init() {
  cat > "$WORK/up_init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1 })
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
local PC = dofile("$ROOT/tests/lib/cells/perfclock.lua")
-- each typed U+0100 to U+017F: the time the editor took it, and the CPU of its thread from it to the next one (a sample for
-- perfclock.lua); the last interval ends at no key and is dropped
local samples, keys, tok, inserted = {}, {}, nil, 0
vim.on_key(function(_, typed)
  local b = typed:byte(1)
  if #typed ~= 2 or (b ~= 0xc4 and b ~= 0xc5) then return end
  local now = vim.uv.hrtime()
  if tok then samples[#samples + 1] = PC.finish(tok) end
  tok = PC.begin()
  keys[#keys + 1] = now
  if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then inserted = inserted + 1 end
end)
function _G.__up_reset() samples, keys, tok, inserted = {}, {}, nil, 0 end
-- The keys are text in Insert mode, in a scratch buffer of two lines in a split under the notebook (made at the start,
-- before the picture is in view): every letter stays on the screen, so its echo is the redraw that first shows it, also
-- for a key the editor read together with the one before it. (The notebook's own i is its edit mode, Vim's Normal mode
-- in the cell: keys typed there were no text, and their only echo was the 'showcmd' corner, which a key read together
-- with the one before it never gets: on the clamped macOS runner 3 of 40 counted. A key typed into the notebook's cell
-- costs the cell's own work, about 2 ms of CPU at p95 on the M3 Max with no upload at all, which B1, the upload's cost
-- to a keystroke, is not about.)
vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function()
  local nbwin = vim.api.nvim_get_current_win()
  vim.cmd("botright 2new")
  vim.bo.buftype, vim.bo.bufhidden, vim.bo.swapfile = "nofile", "wipe", false
  _G.__up_scratch = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(nbwin)
end })
function _G.__up_edit()
  vim.api.nvim_set_current_win(_G.__up_scratch)
  vim.cmd("startinsert!")
end
function _G.__up_dump(path)
  local lines = {}
  for _, t in ipairs(keys) do lines[#lines + 1] = ("key %d"):format(t) end
  lines[#lines + 1] = ("inserted %d"):format(inserted)
  local v = PC.verdict(samples, 1e6, 0.95, "cpu")
  lines[#lines + 1] = ("pcv cpu %s %s"):format(v.state, PC.report("keystroke", v, samples, 1e6, "ms"))
  -- (every interval's CPU and wall time in microseconds, for a look at the outliers)
  local per = {}
  for _, sm in ipairs(samples) do per[#per + 1] = ("%d/%d"):format(sm.cpu / 1e3, sm.wall / 1e3) end
  lines[#lines + 1] = "cpu_wall_us " .. table.concat(per, " ")
  local f = io.open(path .. ".tmp", "w")
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
  os.rename(path .. ".tmp", path)
end
-- UP_TRACE=1 (a look at the window, not part of any check): one line to \$WORK/trace.log at each status answer
if "${UP_TRACE:-}" == "1" then
  vim.api.nvim_create_autocmd("TermResponse", { callback = function(ev)
    local d = ev.data
    local seq = type(d) == "table" and d.sequence or d
    local f = io.open("$WORK/trace.log", "a")
    f:write(("%d TermResponse %s\\n"):format(vim.uv.now(), vim.inspect(tostring(seq):sub(1, 30))))
    f:close()
  end })
  vim.defer_fn(function()
    local R = require("jupynvim.notebook.image")._registry
    if not (R and R.up and R.up.answer) then return end
    do
      local real = vim.api.nvim_ui_send
      vim.api.nvim_ui_send = function(str)
        local c0 = PC.cpu()
        local r = real(str)
        if #str > 10000 then
          local f = io.open("$WORK/trace.log", "a")
          f:write(("%d nvim_ui_send of %d bytes: %d us of CPU, Lua heap %d KB\\n"):format(vim.uv.now(), #str, (PC.cpu() - c0) / 1e3, collectgarbage("count")))
          f:close()
        end
        return r
      end
    end
    local origsend = R.up.send
    R.up.send = function(...)
      local c0 = PC.cpu()
      local r = origsend(...)
      local f = io.open("$WORK/trace.log", "a")
      f:write(("%d send: %d us of CPU, window %d\\n"):format(vim.uv.now(), (PC.cpu() - c0) / 1e3, R.up.win))
      f:close()
      return r
    end
    local origcatch = require("jupynvim.notebook.image")._catch_up
    require("jupynvim.notebook.image")._catch_up = function(...)
      local c0 = PC.cpu()
      local r = origcatch(...)
      local f = io.open("$WORK/trace.log", "a")
      f:write(("%d catch_up: %d us of CPU\\n"):format(vim.uv.now(), (PC.cpu() - c0) / 1e3))
      f:close()
      return r
    end
    local orig = R.up.answer
    R.up.answer = function(...)
      local before = #R.up.book
      local waited = R.up.book[1] and (vim.uv.now() - R.up.book[1][2]) or -1
      local r = orig(...)
      local f = io.open("$WORK/trace.log", "a")
      f:write(("%d answer: oldest waited %d ms, book %d -> %d, in flight %d bytes, window %d\\n"):format(vim.uv.now(), waited, before, #R.up.book, R.up.bytes, R.up.win))
      f:close()
      return r
    end
  end, 200)
end
-- what the cases wait for, as files (the relay of a case outside tmux forwards nothing to the pane, so that the pane's tmux
-- does not answer the editor's status requests a second time: the screen of the pane is blank): up_text when the
-- notebook's text is in the buffer, up_kernel when its kernel has started (a message that comes with it, and the
-- work of the start, would otherwise land in the typing), up_started when the first 150 KB of an upload are written (the
-- bytes the editor handed to the terminal, nvim_ui_send's count), up_image when an image is up
do
  local t = vim.uv.new_timer()
  local function mark(name) local f = io.open("$WORK/" .. name, "w"); f:write("1"); f:close() end
  local text, started, image, kernel
  -- (a cheap look every 50 ms, and none once all three are seen: the editor's CPU is what B1 measures)
  t:start(50, 50, vim.schedule_wrap(function()
    local I = package.loaded["jupynvim.notebook.image"]
    if not text then
      for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
        if l:find("plot()", 1, true) then text = true; mark("up_text"); break end
      end
    end
    if I and not started and (I._ui_send_bytes or 0) >= 150000 then started = true; mark("up_started") end
    if I and not image then
      for _, img in pairs(I._registry.imgs) do
        if img.state == "up" then image = true; mark("up_image"); break end
      end
    end
    if not kernel then
      local ok, nb = pcall(function() return require("jupynvim.notebook").get(vim.api.nvim_get_current_buf()) end)
      if ok and nb and nb.kernel_started then kernel = true; mark("up_kernel") end
    end
    if text and image and kernel then t:stop() end
  end))
end
-- the upload's own account, for case 5: whether the session went over to raw requests, and how many wrapped requests
-- were paid as lost
function _G.__up_state(path)
  local I = require("jupynvim.notebook.image")
  local f = io.open(path .. ".tmp", "w")
  f:write(("raw=%s lost=%d\n"):format(tostring(I._registry.up.raw), I._up_lost or 0))
  f:close()
  os.rename(path .. ".tmp", path)
end
LUA
  VK_INIT="$WORK/up_init.lua"
}

# up_nbs: the notebook of the upload: a cell of 140 lines, then the one with the picture (far from the window, so nothing is
# uploaded while the kernel starts; G brings it in view and the upload starts then)
up_nbs() {
  "$VKPY" -I -B "$UP" nb "$WORK/nb_up.ipynb" "$WORK/up_big.png" "$UP_W" "$UP_H" 7 140 || { fail_later "upload_pace: no notebook"; return 1; }
}

# up_keep NAME: UP_KEEP=DIR keeps the recording of NAME in DIR
up_keep() { [ -z "${UP_KEEP:-}" ] || cp -R "$WORK/rec_$1" "$UP_KEEP/" 2>/dev/null; }

# up_type: Insert mode first, in the scratch window under the notebook (__up_edit in up_init), then, once `gate` says
# so, the keys
up_insert() { tmux send-keys -t "$S" ":lua __up_edit()" Enter; sleep 0.5; }
up_type() {
  local i lead=c4
  [ "${1:-first}" = first ] || lead=c5
  for ((i = 0; i < UP_KEYS; i++)); do
    tmux send-keys -t "$S" -l "$(printf "\\x$lead\\x$(printf %02x $((128 + i)))")"
    sleep 0.01
  done
}
# up_dump NAME: back to normal mode, and the editor writes its keys and the CPU verdict to $WORK/keys_NAME.txt
# (CTRL-\ CTRL-N leaves Insert mode as Escape does, but is no prefix of a key sequence: an Escape that the editor, busy
# with the upload, read together with the ':' after it was Alt-: and the command went into the cell as text)
up_dump() {
  rm -f "$WORK/keys_$1.txt"
  tmux send-keys -t "$S" 'C-\' C-n
  sleep 0.3
  tmux send-keys -t "$S" ":lua __up_dump('$WORK/keys_$1.txt')" Enter
  _jnv_poll 20 test -s "$WORK/keys_$1.txt" || { fail_later "upload_pace $1: the editor did not write its keys"; return 1; }
  # (every key was text: its echo is the letter drawn in the scratch window, see __up_edit)
  local nk ni
  nk="$(grep -c '^key ' "$WORK/keys_$1.txt")"
  ni="$(awk '$1 == "inserted" { print $2 }' "$WORK/keys_$1.txt")"
  [ "$nk" -gt 0 ] && [ "$nk" = "$ni" ] \
    || { fail_later "upload_pace $1: the editor took $nk keys, ${ni:-none} of them in Insert mode"; return 1; }
}
_up_started() { [ -s "$WORK/up_started" ]; }
_up_file() { [ -s "$WORK/$1" ]; }
# up_wait FILE SECS WHAT: the editor wrote $WORK/FILE (see up_init)
up_wait() { _jnv_poll "$2" _up_file "$1" || { fail_later "upload_pace: $3 within $2 s"; return 1; }; }

# up_anchor NAME: a mark of the relay of NAME (idle by now), timed by Python, for the clocks of the editor and the recording
up_anchor() {
  "$VKPY" -I -B "$UP" anchor "$WORK/ctl_$1" anchor "$WORK/anchor_$1.json" || fail_later "upload_pace $1: no anchor mark"
}
# up_echo NAME OUT [ARGS]: the echo latencies of the recording of NAME into $WORK/echo_OUT.json
up_echo() {
  local name="$1" out="$2"
  shift 2
  "$VKPY" -I -B "$UP" echo "$WORK/rec_$name" "$WORK/keys_$name.txt" "$WORK/echo_$out.json" --anchor "$WORK/anchor_$name.json" --mark anchor "$@"
}

# up_cpu NAME: B1 from the editor's own verdict (0: it holds or the host was busy, 1: a clean measurement above the limit)
up_cpu() {
  local line state
  line="$(grep '^pcv cpu' "$WORK/keys_$1.txt")"
  state="$(printf '%s\n' "$line" | awk '{print $3}')"
  echo "B1 $1: ${line#pcv cpu }"
  case "$state" in
    PASS) echo "ok B1 $1: the editor's thread used less than 1 ms of CPU for a keystroke (p95) while the upload ran" ;;
    # (over its limit, within 3 times it, on a GitHub runner: perfclock.lua's runner rule)
    REPORTED) echo "ok B1 $1: REPORTED, a keystroke's CPU (p95) while the upload ran is over its limit within 3 times it on a GitHub runner" ;;
    UNDECIDED) echo "B1 $1: UNDECIDED (the host was above the load rule: no measurement, measured again)"; return 3 ;;
    *) return 1 ;;
  esac
}

# up_judge NAME BASE UP: B2 (or, with UP_PRE=1, that it fails the way the tree before this change does); the status of
# upload_pace.py judge: 0 holds, 1 fails, 3 is over its limit on a host above the load rule (no measurement)
up_judge() {
  local name="$1" base="$2" up="$3"
  if [ "${UP_PRE:-}" = 1 ]; then
    "$VKPY" -I -B "$UP" above "$name" "$WORK/echo_$up.json" --ms 1000
  else
    "$VKPY" -I -B "$UP" judge "$name" "$WORK/echo_$base.json" "$WORK/echo_$up.json" --slack-ms "$UP_SLACK_MS"
  fi
}

# up_tries NAME FN BASE: runs `FN` (a leg of a case: it types during an upload and leaves keys_NAME.txt and echo_NAME.json
# behind, and returns 1 when the run itself failed) up to UP_TRIES times until B1 and B2 both hold. A limit passes on
# any measurement within it: a busy host only makes a keystroke's CPU or its echo slower (tests/lib/vkitty/README.md,
# Performance), so a run that holds them settles it, and a tree that does not hold them fails every run. A run over a
# limit on a host above the load rule (the 1-minute load above the cores) is no measurement: it is run again, and
# when every run was one the case passes saying so.
UP_TRIES=${UP_TRIES:-4}
up_tries() {
  local name="$1" fn="$2" base="$3" n=0 b1=0 b2=0 rc
  while [ "$n" -lt "$UP_TRIES" ]; do
    n=$((n + 1))
    echo "note $name: try $n of $UP_TRIES"
    "$fn"; rc=$?
    # (3: too few keys inside the upload on a host above the load rule: no measurement, run again)
    if [ "$rc" = 3 ]; then b1=3; b2=3; continue; fi
    [ "$rc" = 0 ] || return 1
    b1=0
    [ "${UP_PRE:-}" = 1 ] || up_cpu "$name" || b1=$?
    up_judge "$name" "$base" "$name"; b2=$?
    if [ "$b1" = 0 ] && [ "$b2" = 0 ]; then return 0; fi
    [ "$b1" = 0 ] || echo "note $name: try $n: B1 does not hold ($(grep '^pcv cpu' "$WORK/keys_$name.txt" | cut -c9-))"
  done
  [ "$b1" != 1 ] || fail_later "upload_pace $name: B1: a keystroke used 1 ms of CPU or more at p95 while the upload ran, in each of $UP_TRIES runs"
  [ "$b2" != 1 ] || fail_later "upload_pace $name: B2: the key echo during the upload is not within ${UP_SLACK_MS} ms of the echo without it (or, with UP_PRE=1, not above one second), in each of $UP_TRIES runs"
  [ "$b2" != 3 ] || echo "note $name: B2 was over its limit only on a host above the load rule, in each of $UP_TRIES runs: no measurement"
  return 0
}

# up_checks NAME MODE (outside or inside): what the recording of the upload holds: segments paced (none above UP_SEGMENT_MAX), nothing between
# chunks, no cut, every placeholder resolves, and, outside tmux, the picture is placed as the rule of the fit says (inside
# tmux the editor reads its cell from tmux's own answers, which is not the relay's cell: the placeholders resolving is what
# says the picture is placed there)
up_checks() {
  local name="$1" mode="${2:-outside}" segmax="$UP_SEGMENT_MAX"
  [ "$mode" = outside ] || segmax="$UP_ROUND_MAX"
  # (not --queries: the link hands the relay the editor's writes in pieces of its own, so the questions are no longer one read; medium_screen.sh checks them)
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" --medium d --pace-after-each --segment-max "$segmax" \
    --no-gfx-between-chunks --resolve open \
    || fail_later "upload_pace $name: the upload is not paced in segments of at most $segmax bytes with nothing between the chunks, or the placeholders do not resolve (checks.py remote)"
  "$VKPY" -I -B "$VK/checks.py" cuts "$WORK/rec_$name" || fail_later "upload_pace $name: a cut in the stream (checks.py cuts)"
  [ "$mode" = outside ] || return 0
  "$VKPY" -I -B "$VK/checks.py" place "$WORK/rec_$name" open --source "$WORK/up_big.png" --max-cols 150 \
    || fail_later "upload_pace $name: the picture is not placed as the rule of the fit gives (checks.py place)"
}

# up_notebook_up NAME NB LINK: nvim behind the link, outside tmux
up_launch() {
  local name="$1" nb="$2" link="$3"
  # (--no-forward: the pane's tmux would answer the editor's status requests too, a second time and at once)
  VK_RELAY_ARGS="--hop none --no-shm --no-file --no-forward"
  VK_ENV_OPTS="-u TMUX -u TMUX_PANE"
  VK_ENV=""
  VK_LINK="$link"
  VK_OUTER=""
  up_init
  rm -f "$WORK/up_started" "$WORK/up_text" "$WORK/up_image" "$WORK/up_kernel"
  rm -rf "$WORK/rec_$name" "$WORK/ctl_$name" "$WORK/ctl_$name.ack" "$WORK/state"
  vk_launch "$name" "$nb" 0
  up_wait up_text 30 "the notebook did not show" || return 1
  up_wait up_kernel 60 "the kernel did not start" || return 1
}

# ---------------------------------------------------------------- 1 outside ---

case_1() {
  VK_RAN=$((VK_RAN + 1))
  up_nbs || return 0
  up_tries up up_leg_outside post || return 0
  [ "${UP_PRE:-}" = 1 ] || up_checks up
}

# up_phases NAME: the two kinds of typing of one run, in the editor that is open (insert mode is the first thing): the keys
# typed once the upload has started (keys_NAME.txt), and, once the picture is up and the link is quiet, the same keys
# with no upload in flight (keys_post.txt), on the same screen: what B2 compares
up_phases() {
  local name="$1"
  tmux send-keys -t "$S" G
  sleep 0.3
  up_insert
  up_wait up_started 40 "the upload did not start" || return 1
  up_type first
  up_dump "$name" || return 1
  up_wait up_image 60 "the picture was not up" || return 1
  sleep 1.5
  tmux send-keys -t "$S" ":lua __up_reset()" Enter
  sleep 0.3
  up_insert
  up_type second
  up_dump post || return 1
  tmux send-keys -t "$S" Escape
  nv_sync || return 1
  vk_snap "$name" open || return 1
  [ ! -f "$WORK/trace.log" ] || { echo "trace:"; grep -E "nvim_ui_send|send:|catch_up" "$WORK/trace.log" | head -n 40 | cut -c1-150; }
  up_anchor "$name"
}
# up_numbers NAME: the echo latencies of both phases from the recording of NAME
up_numbers() {
  local name="$1" rc
  up_echo "$name" "$name" --min-keys 24 || { rc=$?; [ "$rc" = 3 ] && return 3; fail_later "upload_pace $name: too few keys inside the upload"; return 1; }
  # (3, as above: too few keys on a host above the load rule, no measurement, run again)
  "$VKPY" -I -B "$UP" echo "$WORK/rec_$name" "$WORK/keys_post.txt" "$WORK/echo_post.json" --anchor "$WORK/anchor_$name.json" --mark anchor --phase second --min-keys 24 --no-window \
    || { rc=$?; [ "$rc" = 3 ] && return 3; fail_later "upload_pace $name: too few keys after the upload"; return 1; }
  echo "B1 after the upload (for a look, not judged): $(grep '^pcv cpu' "$WORK/keys_post.txt" | cut -c9-)"
}

# (24 of the 40 keys inside the upload are what B2 needs: one key in a run of the tmux case was seen to leave no echo, and
# the keys typed a moment before the first chunk reaches the terminal or after the last are outside it)
# up_leg_outside: nvim behind the link
up_leg_outside() {
  up_launch up "$WORK/nb_up.ipynb" "$UP_LINK_SLOW" || return 1
  up_phases up || return 1
  vk_quit up
  up_keep up
  up_numbers up
}

# ------------------------------------------------------------------ 2 tmux ---

up_tmux_run() {
  local name="$1" nb="$2"
  stop_session
  _vk_term_stop || fail_later "upload_pace: the terminal of the case before did not stop cleanly"
  rm -rf "$WORK/state" "$WORK/rec_$name" "$WORK/ctl_$name" "$WORK/ctl_$name.ack"
  rm -f "$WORK/up_started" "$WORK/up_text" "$WORK/up_image" "$WORK/up_kernel"
  up_init
  tmux new-session -d -s "$S" -x 160 -y 50
  VK_CLIENT_ARGS="--no-shm --no-file"
  VK_CLIENT_LINK="$UP_LINK_SLOW"
  vk_client "$name" || return 1
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/up_init.lua $nb" Enter
  up_wait up_text 30 "the notebook did not show" || return 1
  up_wait up_kernel 60 "the kernel did not start" || return 1
}
up_tmux_quit() {
  local name="$1"
  tmux send-keys -t "$S" Escape
  sleep 0.3
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_nvim_exit 30 || fail_later "upload_pace $name: nvim did not exit within 30 s of :qa!"
  vk_client_quit "$name"
}

case_2() {
  VK_RAN=$((VK_RAN + 1))
  up_nbs || return 0
  up_tries tu up_leg_tmux post || return 0
  [ "${UP_PRE:-}" = 1 ] || up_checks tu inside
}

up_leg_tmux() {
  up_tmux_run tu "$WORK/nb_up.ipynb" || return 1
  up_phases tu || return 1
  up_tmux_quit tu
  up_keep tu
  up_numbers tu
}

# ------------------------------------------------------------------ 3 fast ---

case_3() {
  VK_RAN=$((VK_RAN + 1))
  up_nbs || return 0
  local n=0 rc=1
  while [ "$n" -lt "$UP_TRIES" ]; do
    n=$((n + 1))
    echo "note fast: try $n of $UP_TRIES"
    up_leg_fast || return 0
    "$VKPY" -I -B "$UP" b3 fast "$WORK/echo_fast.json" --rate-kbps 10240 --delay-ms 50
    rc=$?
    [ "$rc" = 0 ] && break
  done
  [ "$rc" != 1 ] || fail_later "upload_pace fast: B3: the upload took longer than 1.5 x bytes / rate + 4 x 50 ms, in each of $UP_TRIES runs"
  [ "$rc" != 3 ] || echo "note fast: B3 was over its limit only on a host above the load rule, in each of $UP_TRIES runs: no measurement"
  [ "${UP_PRE:-}" = 1 ] || UP_SEGMENT_MAX=2097152 up_checks fast
}

up_leg_fast() {
  up_launch fast "$WORK/nb_up.ipynb" "$UP_LINK_FAST" || return 1
  tmux send-keys -t "$S" G
  up_wait up_image 60 "the picture was not up" || return 1
  nv_sync || return 1
  vk_snap fast open || return 1
  up_anchor fast
  vk_quit fast
  up_keep fast
  : > "$WORK/keys_fast.txt"
  up_echo fast fast || { fail_later "upload_pace fast: the recording could not be read"; return 1; }
}

# ---------------------------------------------------------------- 4 sibling ---

# Another pane of the window has the focus when the picture comes in (a plot arrives from a cell that was run, the user went
# to the shell beside it): tmux hands the terminal's answers to the pane that has the focus, so a request wrapped for the
# terminal would be answered into that pane's program and never reach the editor. The editor knows its pane is not the
# active one (image_tmux reads it at each layout change) and sends the raw request, which tmux answers itself: the upload
# goes in segments at once, and the other pane reads nothing.
case_4() {
  VK_RAN=$((VK_RAN + 1))
  up_nbs || return 0
  up_tmux_run sib "$WORK/nb_up.ipynb" || return 0
  local pane t0
  pane="$(tmux list-panes -t "=$S:0" -F '#{pane_id}' | head -n 1)"
  : > "$WORK/sibling_in.txt"
  tmux split-window -h -t "$pane" "stty raw -echo; cat > $WORK/sibling_in.txt"
  sleep 2
  t0=$SECONDS
  tmux send-keys -t "$pane" G
  up_wait up_image 60 "the picture was not up" || return 0
  echo "note sibling: the picture was up $((SECONDS - t0)) s after G with another pane focused"
  sleep 1
  tmux send-keys -t "$S" C-d
  sleep 0.5
  # (the answers to the medium question, asked now that the picture comes near, go to the focused pane too: that is how tmux
  # treats every answer, and not what is looked at here; the status answer, ESC [ 0 n, is)
  if grep -aq "$(printf '\033')\[0n" "$WORK/sibling_in.txt"; then
    fail_later "upload_pace sibling: the focused pane read the terminal's status answer the editor asked for ($(od -c "$WORK/sibling_in.txt" | head -n 3 | tr '\n' ' '))"
  else
    echo "ok sibling: the focused pane read no status answer ($(wc -c < "$WORK/sibling_in.txt") bytes of other answers)"
  fi
  [ "$((SECONDS - t0))" -lt 25 ] || fail_later "upload_pace sibling: the picture took $((SECONDS - t0)) s to come up with another pane focused"
  tmux send-keys -t "$pane" Escape ":qa!" Enter
  jnv_wait_nvim_exit 20 || true
  vk_client_quit sib
}

# ------------------------------------------------------------ 5 focus_moves ---

# The focus moves to another pane of the window while the picture is going up (the user goes to the shell beside the
# editor, prefix o or a click): tmux hands the terminal's answers to the pane that has the focus, so the answer to the
# wrapped request in flight goes there. The editor learns of it (image_tmux, the window-pane-changed hook), pays that
# request as lost and goes on with raw requests, which tmux answers itself: the picture is up on the terminal within
# UP_FOCUS_LIMIT s of the switch (B5, 2 s, plus twice the link's time for the whole upload, 2 MB at 1 MB/s), not after
# the lost limit (30 s) a stalled upload waits for; the session does not go over to raw requests (up.raw stays off); and
# the other pane reads at most one status answer, since a round of segments has one wrapped request (with one after
# each segment it read one for each segment in flight). The link is case 2's, 1 MB/s: there the window holds more than
# one segment, which a slower link (one segment in flight) would not show.
UP_FOCUS_LIMIT=10
case_5() {
  VK_RAN=$((VK_RAN + 1))
  up_nbs || return 0
  up_tmux_run fm "$WORK/nb_up.ipynb" || return 0
  local pane sib t0 took n st
  pane="$(tmux list-panes -t "=$S:0" -F '#{pane_id}' | head -n 1)"
  : > "$WORK/fm_sib_in"
  sib="$(tmux split-window -h -l 30 -P -F '#{pane_id}' -t "$pane" "stty raw -echo; exec perl -e 'alarm 280; exec @ARGV' cat > $WORK/fm_sib_in")"
  tmux select-pane -t "$pane"
  # (image_tmux reads the focus back through the window-pane-changed hook; the window is narrower, laid out again)
  sleep 2
  rm -f "$WORK/up_started" "$WORK/up_image"
  tmux send-keys -t "$pane" G
  up_wait up_started 60 "the upload did not start" || return 0
  t0=$SECONDS
  tmux select-pane -t "$sib"
  echo "note focus_moves: the focus went to the other pane once 150 KB of the upload were written"
  took=""
  local i=0
  while [ $((SECONDS - t0)) -le $((UP_FOCUS_LIMIT + 20)) ]; do
    i=$((i + 1))
    vk_snap fm "fm$i" > /dev/null || break
    if "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_fm" --resolve "fm$i" > "$WORK/fm_resolve.out" 2>&1; then
      took=$((SECONDS - t0))
      break
    fi
    sleep 0.3
  done
  if [ -n "$took" ] && [ "$took" -le "$UP_FOCUS_LIMIT" ]; then
    echo "ok focus_moves: the picture resolved on the terminal $took s after the focus moved (at most $UP_FOCUS_LIMIT s)"
  else
    cat "$WORK/fm_resolve.out" >&2
    fail_later "upload_pace focus_moves: the picture did not resolve on the terminal within $UP_FOCUS_LIMIT s of the focus moving (${took:-not} within $((UP_FOCUS_LIMIT + 20)) s): the upload waited for an answer that went to the other pane"
  fi
  rm -f "$WORK/fm_state"
  tmux send-keys -t "$pane" Escape ":lua __up_state('$WORK/fm_state')" Enter
  if _jnv_poll 20 test -s "$WORK/fm_state"; then
    st="$(cat "$WORK/fm_state")"
    case "$st" in
      raw=false*) echo "ok focus_moves: the session is not left on raw requests ($st)" ;;
      *) fail_later "upload_pace focus_moves: the editor went over to raw requests for the session ($st)" ;;
    esac
  else
    fail_later "upload_pace focus_moves: the editor did not write its upload state"
  fi
  n="$("$VKPY" -I -B -c 'import sys; print(open(sys.argv[1], "rb").read().count(b"\x1b[0n"))' "$WORK/fm_sib_in")"
  if [ "${n:-9}" -le 1 ] 2>/dev/null; then echo "ok focus_moves: the other pane read $n status answer(s) (at most 1: one wrapped request in flight)"
  else fail_later "upload_pace focus_moves: the other pane read $n status answers ($(od -c "$WORK/fm_sib_in" | head -n 3 | tr '\n' ' ')), at most 1 expected"; fi
  tmux kill-pane -t "$sib"
  tmux select-pane -t "$pane"
  up_tmux_quit fm
  up_keep fm
}

up_case_numbers() {
  local a
  UP_ARGS=()
  for a in "$@"; do
    case "$a" in outside) a=1 ;; tmux) a=2 ;; fast) a=3 ;; sibling) a=4 ;; focus_moves) a=5 ;; esac
    UP_ARGS+=("$a")
  done
}
# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
up_case_numbers "$@"
run_cases ${UP_ARGS[@]+"${UP_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "upload pace screen"
