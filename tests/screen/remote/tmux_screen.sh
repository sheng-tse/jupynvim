#!/usr/bin/env bash
# tmux and the pictures on a real screen (families.md F3 of the w2-remote plan): a real nvim with the real library
# and backend runs directly in a pane of the run's private tmux server (no relay in the pane), and each tmux client
# of that server is a terminal: a relay of tests/lib/vkitty in a second private tmux server, answering as Ghostty
# would (vk_client), recording what tmux sends it. What the editor does for a pane that tmux does not show, or for a
# terminal that attaches, is read from what such a terminal holds: its placeholders resolve (checks.py remote
# --resolve) and the uploads reached it. Two notebooks of four plots each (480 x 330 pixels, a cell 13 x 33 pixels, all different, the first two
# of each on the screen); a case opens the second notebook while the pane is hidden, so its images are written then
# (an editor command through a file channel, since the keys of a case go to tmux's own mode in some of them).
# B5: after a terminal attaches, or a hidden pane is shown, the first upload starts within 500 ms and every visible
# image is up within 2 s.
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  reattach       A: the editor's only client detaches and another terminal attaches: it gets the uploads of
#                     the visible images, its placeholders resolve, the editor names its terminal by the client's
#                     name (M9), allow-passthrough on
#   2  reattach_same  B: the client detaches and the same terminal attaches again; images came into view while no
#                     client was attached (tmux dropped them)
#   3  second_client  C: a second terminal attaches while the first stays: it gets the images; the first still has them
#   4  switch_client  D: the client switches to another session and back; images came into view meanwhile
#   5  hidden_window  E: another window is current while images come into view, then select-window: the writes are
#                     held while hidden (nothing is written for them) and the images resolve after it
#   6  zoom           F: a sibling pane is zoomed while images come into view, then unzoomed
#   7  copy_mode      H: the pane is in copy mode while images come into view (tmux drops a pane in a mode)
#   8  popup          I: a popup is over the pane while images come into view (tmux does not drop them: no hold)
#   9  passthrough_off G, M10: allow-passthrough off: text at once (no question, nothing written), one message that
#                     fits the message line (no hit-enter prompt, no key typed) at 160 columns, at 80
#                     and at 80 on Neovim 0.11.5 (vk_nvim_0115_dir; one SKIP line without it); then
#                     tmux set -g allow-passthrough on: the images are placed within 5 s, still one message
#   10 hooks          what jupynvim sets in tmux while it runs (entries tagged with the editor's pid, the user's own
#                     hook kept) and no entry of it left after :qa
#   11 passthrough_all J: allow-passthrough all: another window is current while images come into view: nothing is
#                     held, tmux passes them and they reach the terminal while the window is not shown
#   13 sibling_reattach  F10: a sibling pane (a recorder: raw tty, cat to a file) has the focus when the only client
#                     detaches and another terminal attaches: the images are up on it within 2 s with no question
#                     written (direct transmission, a stand-in decision, and text mode is never decided on the way),
#                     the sibling reads 0 bytes; select-pane back to the editor: the three questions within 500 ms
#                     (B8), the medium becomes shared memory, nothing is uploaded again
#   14 sibling_first  F10: a notebook with 120 lines above its plots (40 leave the first plot near a window at the open,
#                     which asks the question before the sibling exists) and a 4-frame gif is opened at its
#                     top, the recorder pane is split and focused, then the editor is scrolled to the end: the images
#                     resolve within 2 s, the gif plays, no question and no animation fence is written, the sibling
#                     reads 0 bytes; select-pane back: one question
#   15 sibling_011    F10 guard: case 14 on Neovim 0.11.5 (one SKIP line without it), which asks with q=2 so that
#                     nothing is answered: the sibling reads 0 bytes and the images are placed (the plots only: a gif's
#                     frames beside the editor's redraws can cut a sequence on 0.11, known issue 33)
#   16 sibling_kill  F10: case 13 with the focus coming back because the sibling pane is killed
#   17 sibling_focus_event  F10: case 13 with the editor's window-pane-changed hook entries removed and tmux focus-events
#                     on: the terminal's focus event alone brings the question
#
# The suite's environment names a kitty terminal by KITTY_WINDOW_ID, so the editor could know its terminal without
# tmux's help; case 1 checks that it takes the name of the tmux client instead (M9). TS_PANE_ENV='VAR=VALUE ...'
# adds variables to the editor's environment; TS_KEEP=DIR keeps the terminals' recordings.
# Every case needs tmux and a python with numpy and Pillow for the harness (tests/lib/vkitty/requirements.txt).
#
#   bash tests/screen/remote/tmux_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
TS_PLOTS=4

# ---------------------------------------------------------------- helpers ---

# the checks and the numbers the cases read from a recording (a script of its own: the harness python)
cat > "$WORK/ts_check.py" <<'PY'
import json
import sys

sys.path.insert(0, sys.argv[1] + "/tests/lib")
from vkitty import checks
from vkitty.recording import Recording


def load(path):
    rec = Recording.load(path)
    raw = rec._data.get("tui", b"")
    spans = [(ev["off"], ev["off"] + ev["n"], ev["t"]) for ev in rec.events
             if ev.get("e") == "data" and ev.get("ch") == "tui"]
    return rec, raw, spans


def time_of(spans, off):
    for lo, hi, t in spans:
        if lo <= off < hi:
            return t
    return spans[-1][2] if spans else 0.0


def origin(rec, spans, name):
    if name == "start":
        return spans[0][2]
    if name not in rec.marks:
        sys.exit("no mark %s in the recording" % name)
    return rec.events[rec.marks[name]]["t"]


def offset_of(rec, spans, name):
    if name == "start":
        return 0
    t = origin(rec, spans, name)
    for lo, hi, ts in spans:
        if ts >= t:
            return lo
    return spans[-1][1] if spans else 0


cmd = sys.argv[2]
if cmd == "visible":
    # the image ids of the placeholders on the screen at a mark
    rec, raw, spans = load(sys.argv[3])
    snap = rec.snapshot(at=sys.argv[4])
    print(",".join(str(i) for i in sorted({v["image_id"] for v in snap.virtual})))
elif cmd == "txids":
    # the ids transmitted after a mark (or from the start) and how many transmissions there were
    rec, raw, spans = load(sys.argv[3])
    since = offset_of(rec, spans, sys.argv[4]) if len(sys.argv) > 4 else 0
    items = [i for i in checks._scan(raw) if i.kind == "gfx" and i.start >= since
             and i.role == "tx" and i.action in ("t", "T") and i.image is not None]
    ids = [i.image for i in items]
    print(",".join(str(i) for i in sorted(set(ids))), len(ids))
elif cmd == "b5":
    # B5: from a mark (or the first byte the terminal got): the first transmission within FIRST ms, and the images
    # of IDS (a comma list, may be empty) each transmitted and given its placement within ALL ms
    rec, raw, spans = load(sys.argv[3])
    t0 = origin(rec, spans, sys.argv[4])
    since = offset_of(rec, spans, sys.argv[4])
    first_max, all_max = float(sys.argv[5]), float(sys.argv[6])
    ids = [int(x) for x in sys.argv[7].split(",") if x] if len(sys.argv) > 7 else []
    items = [i for i in checks._scan(raw) if i.kind == "gfx" and i.start >= since]
    tx = [(time_of(spans, i.start), i.image) for i in items
          if i.role == "tx" and i.action in ("t", "T") and i.image is not None]
    put = [(time_of(spans, i.start), i.image) for i in items if i.role == "put" and i.image is not None]
    if not tx:
        sys.exit("B5: nothing was transmitted after %s" % sys.argv[4])
    first = (min(t for t, _ in tx) - t0) * 1000
    print("B5: the first upload %.0f ms after %s (within %.0f ms expected)" % (first, sys.argv[4], first_max))
    bad = first > first_max
    last = 0.0
    for image in ids:
        ups = [t for t, i in tx if i == image]
        pls = [t for t, i in put if i == image]
        if not ups or not pls:
            print("B5: image %d was %s" % (image, "not transmitted" if not ups else "not placed"))
            bad = True
            continue
        last = max(last, max(min(ups), min(pls)) - t0)
    if ids:
        print("B5: the last of %d visible images is up %.0f ms after %s (within %.0f ms expected)"
              % (len(ids), last * 1000, sys.argv[4], all_max))
        bad = bad or last * 1000 > all_max
    sys.exit(1 if bad else 0)
elif cmd == "gfx_in":
    # graphics commands in a raw pane stream (a file) after a byte offset: the number (a third word, nodel, leaves
    # the deletes out: the editor clears the placements of other programs when a notebook is opened, before it
    # has had tmux's answer; tmux drops that one when it passes nothing)
    import re
    data = open(sys.argv[3], "rb").read()
    start = int(sys.argv[4]) if len(sys.argv) > 4 else 0
    cmds = re.findall(rb"\x1b\x1b_G([^\x1b]*)", data[start:])
    if len(sys.argv) > 5 and sys.argv[5] == "nodel":
        cmds = [c for c in cmds if not c.startswith(b"a=d")]
    print(len(cmds))
elif cmd == "queries":
    # the a=q questions after a mark (or from the start): their number, and the time of the first and of the last in ms
    # after the mark
    rec, raw, spans = load(sys.argv[3])
    mark = sys.argv[4] if len(sys.argv) > 4 else "start"
    t0 = origin(rec, spans, mark)
    since = offset_of(rec, spans, mark)
    qs = [i for i in checks._scan(raw) if i.kind == "gfx" and i.start >= since and i.role == "query"]
    if qs:
        print(len(qs), "%.0f" % ((time_of(spans, qs[0].start) - t0) * 1000), "%.0f" % ((time_of(spans, qs[-1].start) - t0) * 1000))
    else:
        print(0, "-", "-")
else:
    sys.exit("usage")
PY

# ts_py ARGS...: the helper
ts_py() { "$VKPY" -I -B "$WORK/ts_check.py" "$ROOT" "$@"; }

# ts_notebook: two notebooks of plots, 480 x 330 pixels each and all different: nb_tmux.ipynb (plot1() to plotN())
# and nb_tmux2.ipynb (other1() to otherN()), the one a case opens while the pane is hidden
ts_notebook() {
  "$VKPY" -I -B - "$WORK" "$TS_PLOTS" <<'PYNB' || { fail_later "tmux: cannot write the notebooks"; return 1; }
import base64
import io
import json
import sys
from PIL import Image, ImageDraw

work, n = sys.argv[1], int(sys.argv[2])
for name, word, seed in (("nb_tmux", "plot", 0), ("nb_tmux2", "other", 50)):
    cells = [{"cell_type": "markdown", "id": "m0", "metadata": {}, "source": "# " + word + "s"}]
    for k in range(1, n + 1):
        im = Image.new("RGB", (480, 330), (255, 255, 255))
        d = ImageDraw.Draw(im)
        j = k + seed
        for y in range(0, 330, 3):
            d.line([(0, y), (479, (y * (j + 2)) % 330)], fill=((j * 37) % 256, (y * 5) % 256, (j * 91) % 256))
        d.rectangle([10, 10, 100 + j * 3, 60], fill=((j * 70) % 256, 40, 200))
        buf = io.BytesIO()
        im.save(buf, "PNG")
        out = {"output_type": "display_data", "metadata": {},
               "data": {"image/png": base64.b64encode(buf.getvalue()).decode("ascii"), "text/plain": "<Figure>"}}
        cells.append({"cell_type": "code", "id": "c%d" % k, "metadata": {}, "source": "%s%d()" % (word, k),
                      "execution_count": k, "outputs": [out]})
    nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
          "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
    with open("%s/%s.ipynb" % (work, name), "w", encoding="ascii") as fh:
        json.dump(nb, fh)
PYNB
}

# ts_init: the editor's init: screen_lib's, then the state dump, the log of the decision and the command channel
ts_init() {
  cat > "$WORK/ts_init.lua" <<LUA
dofile("$WORK/init.lua")
-- the editor's own process (the one the hooks name)
do local f = io.open("$WORK/nvim_pid", "w"); f:write(tostring(vim.fn.getpid())); f:close() end
local function ms() return math.floor(vim.uv.hrtime() / 1e6) end
local function put(s) local f = io.open("$WORK/events.log", "a"); if f then f:write(s .. "\n"); f:close() end end
vim.api.nvim_create_autocmd("User", { pattern = "JupynvimGraphics", callback = function(ev)
  put(("graphics %s %s %d"):format(tostring(ev.data.graphics), tostring(ev.data.medium), ms()))
end })
-- the first image request and the first half block of text mode, on the editor's clock
do
  local req, text
  local t = vim.uv.new_timer()
  t:start(10, 10, vim.schedule_wrap(function()
    local I = package.loaded["jupynvim.notebook.image"]
    if I and not req and next(I._registry.entries) ~= nil then req = true; put("request " .. ms()) end
    if req and not text then
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(b) then
          for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, -1, 0, -1, { details = true })) do
            for _, vl in ipairs(m[4].virt_lines or {}) do
              for _, chunk in ipairs(vl) do
                if not text and chunk[1]:find("\u{2580}", 1, true) then text = true; put("text_rows " .. ms()) end
              end
            end
          end
        end
      end
    end
  end))
end
-- the editor's own account, for a case to read back
function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end end
  local id, why = I.identity()
  local st = try(I.stats) or {}
  local msgs = 0
  for _ in (vim.fn.execute("messages") or ""):gmatch("tmux passes no images") do msgs = msgs + 1 end
  -- the whole line (with the command), plain text, as many times as :messages holds it
  local msgs_whole, whole = 0, I._registry.TMUX_OFF_MSG or ""
  if whole ~= "" then
    local all, at = vim.fn.execute("messages") or "", 1
    while true do
      local i, j = all:find(whole, at, true)
      if not i then break end
      msgs_whole, at = msgs_whole + 1, j + 1
    end
  end
  local out = { graphics = I.graphics(), medium = try(I.medium), identity = id, identity_why = why, why = I.why(),
                images = st.images, held_n = I._held_n or 0, writes_held = try(I._writes_held), tmux = st.tmux,
                probe_asks = I._probe_asks or 0, msgs = msgs, msgs_whole = msgs_whole, modified = vim.bo.modified,
                version = tostring(vim.version()), fences = I._fences or 0, provisional = I._registry.provisional == true,
                ask_owed = I._registry.ask_owed == true }
  -- the animations that play (a placement with a timer)
  local anim = 0
  for _, p in pairs(I._placements or {}) do if p.timer then anim = anim + 1 end end
  out.anim = anim
  if out.graphics == nil then out.graphics = vim.NIL end
  local f = io.open("$WORK/state_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/state_" .. name .. ".tmp", "$WORK/state_" .. name .. ".json")
end
-- the command channel: a case writes cmd.lua and cmd.go; the editor runs the first when the second appears
do
  local t = vim.uv.new_timer()
  t:start(20, 20, vim.schedule_wrap(function()
    local f = io.open("$WORK/cmd.go")
    if not f then return end
    f:close()
    os.remove("$WORK/cmd.go")
    local ok, err = pcall(dofile, "$WORK/cmd.lua")
    local g = io.open("$WORK/cmd.res.tmp", "w")
    g:write(ok and "ok" or tostring(err))
    g:close()
    os.rename("$WORK/cmd.res.tmp", "$WORK/cmd.res")
  end))
end
LUA
}

# ts_do 'LUA': the editor runs it (its own clock, no key typed)
ts_do() {
  rm -f "$WORK/cmd.res"
  printf '%s\n' "$1" > "$WORK/cmd.lua"
  : > "$WORK/cmd.go"
  _jnv_poll 20 test -s "$WORK/cmd.res" || { fail_later "tmux: the editor did not run a command within 20 s"; return 1; }
  [ "$(cat "$WORK/cmd.res")" = ok ] || { fail_later "tmux: the editor's command failed: $(cat "$WORK/cmd.res")"; return 1; }
}
# ts_new_images: the second notebook is opened (its images are new to every terminal)
ts_new_images() { ts_do "vim.cmd('edit $WORK/nb_tmux2.ipynb')"; }

# ts_state NAME / ts_get NAME EXPR: the editor's account (python over d)
ts_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "tmux $1: the state of the editor was not written"; return 1; }
}
ts_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}
# ts_state_via_do NAME: the same through the command channel (the pane may be in a mode that takes the keys)
ts_state_do() {
  rm -f "$WORK/state_$1.json"
  ts_do "__state('$1')" || return 1
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "tmux $1: the state of the editor was not written"; return 1; }
}

# ts_snap CLIENT MARK: a mark in the recording of the terminal CLIENT with the pane settled (the editor's pane is the
# one the session shows)
ts_snap() { vk_snap "$1" "$2"; }

# ts_resolves CLIENT PREFIX SECS: until the placeholders on the terminal's screen all resolve (a snapshot and the
# check, repeated for SECS seconds); the mark that passed is in TS_MARK
ts_resolves() {
  local name="$1" prefix="$2" secs="$3" i=0 end=$((SECONDS + $3))
  TS_MARK=""
  while :; do
    i=$((i + 1))
    TS_MARK="$prefix$i"
    vk_snap "$name" "$TS_MARK" > /dev/null || return 1
    if "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" --resolve "$TS_MARK" > "$WORK/resolve_$name.out" 2>&1; then
      echo "ok $name resolves at $TS_MARK: $(grep '^remote: resolve ' "$WORK/resolve_$name.out" | head -n 1)"
      return 0
    fi
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  cat "$WORK/resolve_$name.out" >&2
  return 1
}

# ts_attach_all: the wait for an attach that was not asked for; the client's own name (for switch-client, popup)
ts_client_name() {
  local pid
  pid="$(cat "$WORK/clientpid_$1" 2>/dev/null)"
  tmux list-clients -F '#{client_pid} #{client_name}' 2>/dev/null | awk -v p="$pid" '$1 == p { print $2; exit }'
}

# ts_pane_id: the editor's pane
ts_pane() { tmux list-panes -t "=$S:0" -F '#{pane_id}' | head -n 1; }

# ts_fresh: no terminal of an earlier case is left, and no recording of one: a case starts its clients as c1 and c2
ts_fresh() {
  _vk_term_stop || fail_later "tmux: the terminals of the case before did not stop cleanly"
  rm -rf "$WORK/rec_c1" "$WORK/rec_c2" "$WORK/ctl_c1" "$WORK/ctl_c2" "$WORK/ctl_c1.ack" "$WORK/ctl_c2.ack"
  rm -f "$WORK/events.log" "$WORK/cmd.go" "$WORK/cmd.res" "$WORK/nvim_pid"
  # (the editor remembers where the cursor was in a notebook: a case that went to the end would open the next there)
  rm -rf "$WORK/state"
}

# ts_open NAME: the notebook in the editor, in a new session whose first client is the terminal c1; the first four
# plots are on the screen and resolve; TS_VIS holds the image ids of c1's screen
ts_open() {
  local name="$1" pane_env="${TS_PANE_ENV:-}"
  ts_notebook || return 1
  ts_init
  stop_session
  ts_fresh
  tmux new-session -d -s "$S" -x 160 -y 50
  [ -z "${TS_PASS:-}" ] || tmux set -g allow-passthrough "$TS_PASS"
  if [ -n "${TS_USER_HOOK:-}" ]; then
    tmux set-hook -g client-attached 'run-shell -b "true"'
    TS_HOOKS_BEFORE="$(tmux show-hooks -g client-attached)"
  fi
  vk_pane_log ed || return 1
  vk_client c1 || return 1
  tmux send-keys -t "$S" "cd $WORK && env $pane_env XDG_STATE_HOME=$WORK/state nvim -u $WORK/ts_init.lua $WORK/nb_tmux.ipynb" Enter
  vk_wait_text "plot1()" 30 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "tmux $name: the notebook did not show within 30 s"
    return 1
  }
  vk_wait_placeholders 40 || {
    tmux capture-pane -t "=$S:" -p >&2
    # (what the editor made of it: the decision and its reason, and what it knows of tmux)
    ts_state_do open_fail > /dev/null 2>&1 \
      && echo "editor: graphics $(ts_get open_fail 'd["graphics"]'), medium $(ts_get open_fail 'd["medium"]'), why: $(ts_get open_fail 'd["why"]'), tmux: $(ts_get open_fail 'd.get("tmux")')" >&2
    fail_later "tmux $name: no placeholder appeared within 40 s"
    return 1
  }
  nv_sync || return 1
  ts_resolves c1 open 20 || { fail_later "tmux $name: the first terminal's placeholders do not resolve"; return 1; }
  TS_VIS="$(ts_py visible "$WORK/rec_c1" "$TS_MARK")"
  echo "ok $name: the first terminal shows images $TS_VIS"
  [ -n "$TS_VIS" ] || { fail_later "tmux $name: the first terminal shows no image"; return 1; }
}

# ts_new_images CLIENT PREFIX: after images came into view (ts_new_images): the placeholders of the terminal resolve, and
# TS_VIS is what it shows now
ts_gets_them() {
  local name="$1" prefix="$2" secs="${3:-12}"
  ts_resolves "$name" "$prefix" "$secs" \
    || { fail_later "tmux $prefix: the placeholders of $name do not all resolve ($(tail -n 3 "$WORK/resolve_$name.out" | tr '\n' ' '))"; return 1; }
  TS_VIS="$(ts_py visible "$WORK/rec_$name" "$TS_MARK")"
}

# ts_b5 CLIENT FROM [IDS]: B5 from a mark of the terminal's recording
# (500 ms and 2 s on the M3 Max they were set on, held at this machine's speed: times the run's machine factor, which a
# macOS runner clamped below the default QoS reads from its timers' lateness)
ts_b5() {
  local name="$1" from="$2" ids="${3:-}" first all
  jnv_machine_factor
  first="$(jnv_mf_scale 500)"
  all="$(jnv_mf_scale 2000)"
  ts_py b5 "$WORK/rec_$name" "$from" "$first" "$all" "$ids" \
    || fail_later "tmux $name: B5 does not hold after $from (the first upload within $first ms, the visible images within $all ms$(jnv_mf_note))"
}

# ts_quit: :qa! and the recordings finish
ts_quit() {
  k Escape
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_nvim_exit 30 || fail_later "tmux: nvim did not exit within 30 s of :qa!"
}

# ts_keep NAME: TS_KEEP=DIR keeps the recording of terminal NAME
ts_keep() { [ -z "${TS_KEEP:-}" ] || cp -R "$WORK/rec_$1" "$TS_KEEP/" 2>/dev/null; }

# ts_hooks_ours PID: the entries of the editor's pid in the global hook table
# (tmux lists the hooks of a session with show-hooks -g and those of a window, such as window-layout-changed and
# pane-mode-changed, with -gw)
ts_hooks_list() { tmux show-hooks -g 2>/dev/null; tmux show-hooks -gw 2>/dev/null; }
ts_hooks_ours() { ts_hooks_list | grep -c "jupynvim-$1\""; }
_ts_hooks_ge() { [ "$(ts_hooks_ours "$1")" -ge "$2" ]; }
_ts_hooks_none() { [ "$(ts_hooks_ours "$1")" = 0 ]; }
# ts_nvim_pid: the editor's server process (the one the hooks name), the child of the terminal UI that runs in the pane
ts_nvim_pid() { cat "$WORK/nvim_pid" 2>/dev/null; }

# ts_new_ids BEFORE AFTER: the ids of AFTER that BEFORE does not have (comma lists)
ts_new_ids() {
  "$VKPY" -I -B -c 'import sys
a = {x for x in sys.argv[1].split(",") if x}
print(",".join(x for x in sys.argv[2].split(",") if x and x not in a))' "$1" "$2"
}

# the editor's account says the pane is held (nothing written for it)
ts_expect_held() {
  local name="$1" want="$2"
  ts_state_do "$name" || return 1
  local got
  got="$(ts_get "$name" 'd.get("tmux") and d["tmux"].get("hidden")')"
  if [ "$got" = "$want" ]; then echo "ok $name: the editor takes the pane for $( [ "$want" = True ] && echo hidden || echo shown )"
  else fail_later "tmux $name: the editor's account of the pane: hidden=$got, $want expected ($(ts_get "$name" 'd.get("tmux")'))"; fi
}

# ---------------------------------------------------------------- 1 reattach ---

case_1() {
  VK_RAN=$((VK_RAN + 1))
  ts_open reattach || return 0
  ts_state reattach_a || return 0
  echo "note reattach: Neovim $(ts_get reattach_a 'd["version"]'), tmux $(tmux display-message -p '#{version}')"
  if [ "$(ts_get reattach_a 'd["identity"]')" = kitty ] && ts_get reattach_a 'd["identity_why"]' | grep -q '^tmux client'; then
    echo "ok reattach: the editor names the terminal by its tmux client ($(ts_get reattach_a 'd["identity_why"]'))"
  else
    fail_later "tmux reattach: the identity is $(ts_get reattach_a 'd["identity"]') ($(ts_get reattach_a 'd["identity_why"]')), a kitty named by the tmux client expected (M9)"
  fi
  local vis="$TS_VIS"
  # the only client detaches; the editor lives on with no terminal
  vk_client_quit c1
  ts_keep c1
  sleep 1
  # another terminal attaches
  vk_client c2 || return 0
  ts_gets_them c2 reattach_b 12 || { ts_keep c2; return 0; }
  ts_keep c2
  local tx
  tx="$(ts_py txids "$WORK/rec_c2")"
  echo "ok reattach: the second terminal got the uploads (ids ${tx% *}, ${tx##* } transmissions); it shows images $TS_VIS"
  "$VKPY" -I -B - "$vis" "${tx% *}" <<'PY' || fail_later "tmux reattach: the visible images were not all uploaded to the new terminal"
import sys
vis = {int(x) for x in sys.argv[1].split(",") if x}
got = {int(x) for x in sys.argv[2].split(",") if x}
sys.exit(0 if vis <= got else "missing: %s" % sorted(vis - got))
PY
  ts_b5 c2 start "$TS_VIS"
  ts_quit
}

# ---------------------------------------------------------- 2 reattach_same ---

# ts_client_again NAME: a terminal that attaches, and attaches again, in the same terminal, when go_NAME appears
ts_client_again() {
  local name="$1" script="$WORK/client_$1.sh" attach="$WORK/client_attach_$1.sh" loop="$WORK/client_loop_$1.sh"
  rm -f "$WORK/clientpid_$name" "$WORK/ctl_$name.ack" "$WORK/detached_$name" "$WORK/go_$name"
  [ -f "$WORK/term_tmux.conf" ] \
    || printf '%s\n' 'set -g status off' 'set -g default-terminal xterm-256color' \
      'set -g remain-on-exit off' 'set -g history-limit 2000' > "$WORK/term_tmux.conf"
  cat > "$attach" <<EOF_ATTACH
echo \$\$ > $WORK/clientpid_$name
exec env -u TMUX -u TMUX_PANE TMUX_TMPDIR='${JNV_TMUX_TMPDIR:-}' tmux -u -T RGB -L $JNV_TMUX_SOCKET attach-session -t '=$S'
EOF_ATTACH
  cat > "$loop" <<EOF_LOOP
sh $attach
: > $WORK/detached_$name
while [ ! -e $WORK/go_$name ]; do sleep 0.1; done
exec sh $attach
EOF_LOOP
  printf '%s\n' "cd $WORK && exec perl -e 'alarm ${VK_CLIENT_CAP:-900}; exec @ARGV' $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --hop none --no-forward -- sh $loop" > "$script"
  _vk_term_tmux new-session -d -s "$name" -x "${VK_COLS:-160}" -y "${VK_ROWS:-50}" "sh $script" \
    || { fail_later "tmux $name: the terminal did not start"; return 1; }
  _vk_term_record || return 1
  _jnv_poll 30 _vk_client_attached "$name" || { fail_later "tmux $name: no client attached within 30 s"; return 1; }
  _jnv_poll 10 _vk_client_named "$name" || true
}

case_2() {
  VK_RAN=$((VK_RAN + 1))
  # (the first terminal is the loop's: ts_open starts c1, so this case opens its own)
  ts_notebook || return 0
  ts_init
  stop_session
  ts_fresh
  tmux new-session -d -s "$S" -x 160 -y 50
  vk_pane_log ed || return 0
  ts_client_again c1 || return 0
  tmux send-keys -t "$S" "cd $WORK && env ${TS_PANE_ENV:-} XDG_STATE_HOME=$WORK/state nvim -u $WORK/ts_init.lua $WORK/nb_tmux.ipynb" Enter
  vk_wait_text "plot1()" 30 || { fail_later "tmux reattach_same: the notebook did not show within 30 s"; return 0; }
  vk_wait_placeholders 40 || { fail_later "tmux reattach_same: no placeholder appeared within 40 s"; return 0; }
  nv_sync || return 0
  ts_resolves c1 first 20 || { fail_later "tmux reattach_same: the first attach does not resolve"; return 0; }
  echo "ok reattach_same: the terminal shows images $(ts_py visible "$WORK/rec_c1" "$TS_MARK")"
  # detach (the terminal stays), and images come into view while no client is attached: tmux drops them
  tmux detach-client -t "$(ts_client_name c1)"
  _jnv_poll 20 test -e "$WORK/detached_c1" || { fail_later "tmux reattach_same: the client did not detach"; return 0; }
  sleep 0.8
  ts_new_images || return 0
  sleep 1.5
  vk_mark c1 again || return 0
  : > "$WORK/go_c1"
  _jnv_poll 30 _vk_client_attached c1 || { fail_later "tmux reattach_same: the terminal did not attach again"; return 0; }
  ts_gets_them c1 again_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok reattach_same: after the same terminal attached again it shows images $TS_VIS and they resolve"
  ts_b5 c1 again "$TS_VIS"
  ts_quit
}

# --------------------------------------------------------- 3 second_client ---

case_3() {
  VK_RAN=$((VK_RAN + 1))
  ts_open second_client || return 0
  vk_client c2 || return 0
  ts_gets_them c2 second_b 12 || { ts_keep c2; return 0; }
  ts_keep c2
  echo "ok second_client: the second terminal shows images $TS_VIS and they resolve"
  ts_b5 c2 start "$TS_VIS"
  # the first terminal still has its images (its screen resolves)
  ts_resolves c1 second_a 8 || fail_later "tmux second_client: the first terminal lost its images when the second attached"
  ts_py txids "$WORK/rec_c2" > /dev/null
  ts_quit
}

# --------------------------------------------------------- 4 switch_client ---

case_4() {
  VK_RAN=$((VK_RAN + 1))
  ts_open switch_client || return 0
  tmux new-session -d -s jnv_other "sleep 600" || { fail_later "tmux switch_client: no second session"; return 0; }
  local cn
  cn="$(ts_client_name c1)"
  tmux switch-client -c "$cn" -t "=jnv_other" || { fail_later "tmux switch_client: switch-client failed"; return 0; }
  sleep 1
  ts_new_images || return 0
  sleep 1.5
  vk_mark c1 back || return 0
  tmux switch-client -c "$cn" -t "=$S" || { fail_later "tmux switch_client: switch-client back failed"; return 0; }
  ts_gets_them c1 back_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok switch_client: after the client came back the terminal shows images $TS_VIS and they resolve"
  ts_b5 c1 back "$TS_VIS"
  tmux kill-session -t "=jnv_other" 2>/dev/null
  ts_quit
}

# --------------------------------------------------------- 5 hidden_window ---

case_5() {
  VK_RAN=$((VK_RAN + 1))
  ts_open hidden_window || return 0
  local pane glog vis0="$TS_VIS"
  pane="$(ts_pane)"
  tmux new-window -d -t "=$S:" "sleep 600" || { fail_later "tmux hidden_window: no second window"; return 0; }
  tmux select-window -t "=$S:1"
  sleep 1
  ts_state_do hidden_a || return 0
  glog="$(wc -c < "$WORK/pane_ed.log" | tr -d ' ')"
  ts_new_images || return 0
  sleep 1.5
  ts_expect_held hidden_b True
  local n
  n="$(ts_py gfx_in "$WORK/pane_ed.log" "$glog")"
  if [ "$n" = 0 ]; then echo "ok hidden_window: nothing was written to the hidden pane for the new images"
  else fail_later "tmux hidden_window: $n graphics commands were written to the pane while its window was not shown"; fi
  vk_mark c1 shown || return 0
  tmux select-window -t "=$S:0"
  ts_gets_them c1 shown_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok hidden_window: after select-window the terminal shows images $TS_VIS and they resolve"
  ts_b5 c1 shown "$(ts_new_ids "$vis0" "$TS_VIS")"
  ts_expect_held hidden_c False
  ts_quit
}

# ----------------------------------------------------------------- 6 zoom ---

case_6() {
  VK_RAN=$((VK_RAN + 1))
  ts_open zoom || return 0
  local pane sib glog n vis0="$TS_VIS"
  pane="$(ts_pane)"
  tmux split-window -d -v -l 8 -t "$pane" "sleep 600" || { fail_later "tmux zoom: no sibling pane"; return 0; }
  sib="$(tmux list-panes -t "=$S:0" -F '#{pane_id}' | grep -v "^$pane$" | head -n 1)"
  sleep 1
  tmux select-pane -t "$sib"
  tmux resize-pane -Z -t "$sib"
  sleep 1
  glog="$(wc -c < "$WORK/pane_ed.log" | tr -d ' ')"
  ts_new_images || return 0
  sleep 1.5
  ts_expect_held zoom_a True
  n="$(ts_py gfx_in "$WORK/pane_ed.log" "$glog")"
  if [ "$n" = 0 ]; then echo "ok zoom: nothing was written for the pane a zoomed sibling hides"
  else fail_later "tmux zoom: $n graphics commands were written to the pane while a sibling was zoomed"; fi
  vk_mark c1 unzoomed || return 0
  tmux resize-pane -Z -t "$sib"
  tmux select-pane -t "$pane"
  ts_gets_them c1 unzoomed_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok zoom: after the unzoom the terminal shows images $TS_VIS and they resolve"
  ts_b5 c1 unzoomed "$(ts_new_ids "$vis0" "$TS_VIS")"
  ts_expect_held zoom_b False
  ts_quit
}

# ------------------------------------------------------------ 7 copy_mode ---

case_7() {
  VK_RAN=$((VK_RAN + 1))
  ts_open copy_mode || return 0
  local pane glog n vis0="$TS_VIS"
  pane="$(ts_pane)"
  tmux copy-mode -t "$pane"
  sleep 1
  glog="$(wc -c < "$WORK/pane_ed.log" | tr -d ' ')"
  ts_new_images || return 0
  sleep 1.5
  ts_expect_held copy_a True
  n="$(ts_py gfx_in "$WORK/pane_ed.log" "$glog")"
  if [ "$n" = 0 ]; then echo "ok copy_mode: nothing was written for the pane in copy mode"
  else fail_later "tmux copy_mode: $n graphics commands were written to the pane while it was in copy mode"; fi
  vk_mark c1 left || return 0
  tmux send-keys -t "$pane" -X cancel
  ts_gets_them c1 left_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok copy_mode: after copy mode ended the terminal shows images $TS_VIS and they resolve"
  ts_b5 c1 left "$(ts_new_ids "$vis0" "$TS_VIS")"
  ts_expect_held copy_b False
  ts_quit
}

# ---------------------------------------------------------------- 8 popup ---

case_8() {
  VK_RAN=$((VK_RAN + 1))
  ts_open popup || return 0
  local cn
  cn="$(ts_client_name c1)"
  ( tmux display-popup -c "$cn" -E -w 40% -h 30% "sleep 4" > /dev/null 2>&1 & )
  sleep 1
  ts_new_images || return 0
  sleep 1
  ts_expect_held popup_a False
  # the popup closes by itself; the images are on the terminal's screen
  sleep 3.5
  vk_mark c1 closed || return 0
  ts_gets_them c1 closed_ 12 || { ts_keep c1; return 0; }
  ts_keep c1
  echo "ok popup: a popup does not hide the pane from tmux's passthrough: the terminal shows images $TS_VIS and they resolve"
  ts_expect_held popup_b False
  ts_quit
}

# ------------------------------------------------------ 9 passthrough_off ---

# The forms of the message the message line shows (lua/jupynvim/notebook/image.lua, R.TMUX_OFF_FORMS), spelled out here
# as the screen's own oracle: the widest fits 160 columns (102 cells), the second 80 (64 cells, the room is 68 with
# Neovim's defaults). The whole line, with the command, is in :messages.
TS_OFF_FORM_160="jupynvim: images show as text until tmux allow-passthrough is on: run tmux set -g allow-passthrough on"
TS_OFF_FORM_80="jupynvim: images show as text until tmux allow-passthrough is on"

# ts_off_watch: polls the editor's pane every 100 ms from the open (no key is typed): TS_OFF_ENTER is 1 when a capture
# ever showed "Press ENTER" (TS_OFF_ENTER_SCR is that screen), TS_OFF_MSG_SCR the screen the message first showed on
# (empty when it did not within 30 s); the poll ends 3 s after the message, or at the prompt (nothing more happens
# on that screen until a key is typed)
ts_off_watch() {
  local scr seen="" end=$((SECONDS + 30))
  TS_OFF_ENTER=0 TS_OFF_ENTER_SCR="" TS_OFF_MSG_SCR=""
  while :; do
    scr="$(tmux capture-pane -t "=$S:" -p)"
    if [[ "$scr" == *"Press ENTER"* ]]; then TS_OFF_ENTER=1; TS_OFF_ENTER_SCR="$scr"; return 0; fi
    if [ -z "$seen" ] && [[ "$scr" == *"jupynvim: images"* ]]; then seen="$SECONDS"; TS_OFF_MSG_SCR="$scr"; fi
    # (SECONDS counts whole seconds: four of them are at least three)
    [ -z "$seen" ] || [ "$SECONDS" -lt $((seen + 4)) ] || return 0
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.1
  done
}

# ts_off_run COLS [NVIM_DIR]: allow-passthrough is off when the notebook opens, in a pane COLS wide (the terminal too),
# on the Neovim of NVIM_DIR when given, else the PATH's. The rule: the message never raises a hit-enter
# prompt and never stops the open, so no key is sent from the open until the message has been on the screen for 3 s
ts_off_run() {
  local cols="$1" nvim_dir="${2:-}" label VK_COLS="$1" pane_env="${TS_PANE_ENV:-}" form want
  label="passthrough_off $cols columns"
  [ -z "$nvim_dir" ] || { label="$label, Neovim 0.11.5"; pane_env="$pane_env \"PATH=$nvim_dir:\$PATH\""; }
  form="$TS_OFF_FORM_80"
  [ "$cols" -ge 160 ] && form="$TS_OFF_FORM_160"
  ts_notebook || return 0
  ts_init
  stop_session
  ts_fresh
  tmux new-session -d -s "$S" -x "$cols" -y 50
  tmux set -g allow-passthrough off
  vk_pane_log ed || return 0
  vk_client c1 || return 0
  tmux send-keys -t "$S" "cd $WORK && env $pane_env XDG_STATE_HOME=$WORK/state nvim -u $WORK/ts_init.lua $WORK/nb_tmux.ipynb" Enter
  # the message is on the screen with no key typed, and nothing from the open to 3 s after it asks for Enter
  ts_off_watch || fail_later "tmux $label: no message about allow-passthrough on the screen within 30 s"
  if [ "$TS_OFF_ENTER" = 0 ]; then
    echo "ok $label: no hit-enter prompt from the open to 3 s after the message"
    want="$(printf '%s\n' "$TS_OFF_MSG_SCR" | grep -m 1 'jupynvim: images' | sed -e 's/^.*\(jupynvim: images\)/\1/' -e 's/[[:space:]]*$//')"
    if [ "$want" = "$form" ]; then echo "ok $label: the message line shows the form of $(printf '%s' "$form" | wc -c | tr -d ' ') cells"
    else fail_later "tmux $label: the message line shows '$want', '$form' expected"; fi
  else
    printf '%s\n' "$TS_OFF_ENTER_SCR" | tail -n 8 >&2
    fail_later "tmux $label: Press ENTER is on the screen (the message stopped the open until a key is typed)"
  fi
  vk_wait_text "plot1()" 30 || { fail_later "tmux $label: the notebook did not show within 30 s"; tmux set -g allow-passthrough on; return 0; }
  # text at once: half blocks on the screen
  _jnv_poll 30 ms_text_rows || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "tmux $label: no half block of text mode on the screen within 30 s"
    tmux set -g allow-passthrough on
    return 0
  }
  nv_sync || { tmux set -g allow-passthrough on; return 0; }
  ts_state off_a || { tmux set -g allow-passthrough on; return 0; }
  if [ -n "$nvim_dir" ]; then
    case "$(ts_get off_a 'd["version"]')" in
      0.11.5*) echo "ok $label: the editor is Neovim $(ts_get off_a 'd["version"]')" ;;
      *) fail_later "tmux $label: the editor is Neovim $(ts_get off_a 'd["version"]'), 0.11.5 expected" ;;
    esac
  else echo "note $label: Neovim $(ts_get off_a 'd["version"]')"; fi
  "$VKPY" -I -B - "$WORK/events.log" <<'PY' || fail_later "tmux $label: the decision did not come at once (events.log above)"
import sys
req = text = None
for line in open(sys.argv[1]):
    p = line.split()
    print("events:", line.strip())
    if p[0] == "request" and req is None:
        req = int(p[1])
    elif p[0] == "graphics" and p[1] == "false" and text is None:
        text = int(p[3])
if req is None or text is None:
    sys.exit("no request or no decision of text mode: %r %r" % (req, text))
print("events: text mode decided %d ms after the first image was asked for (within 800 ms expected)" % (text - req))
sys.exit(0 if text - req <= 800 else 1)
PY
  if [ "$(ts_get off_a 'd["graphics"]')" = False ]; then echo "ok $label: the editor decided text mode ($(ts_get off_a 'd["why"]'))"
  else fail_later "tmux $label: graphics is $(ts_get off_a 'd["graphics"]'), False expected ($(ts_get off_a 'd["why"]'))"; fi
  if [ "$(ts_get off_a 'd["probe_asks"]')" = 0 ]; then echo "ok $label: no question was asked of the terminal"
  else fail_later "tmux $label: the terminal was asked $(ts_get off_a 'd["probe_asks"]') time(s); nothing is asked while tmux passes nothing"; fi
  # :messages holds the whole line (with the command) once
  if [ "$(ts_get off_a 'd["msgs"]')" = 1 ] && [ "$(ts_get off_a 'd["msgs_whole"]')" = 1 ]; then echo "ok $label: :messages holds the whole line once"
  else fail_later "tmux $label: :messages holds the message $(ts_get off_a 'd["msgs"]') times and the whole line $(ts_get off_a 'd["msgs_whole"]') times, once each expected"; fi
  local n
  n="$(ts_py gfx_in "$WORK/pane_ed.log" 0 nodel)"
  if [ "$n" = 0 ]; then echo "ok $label: no question and no picture was written to the pane"
  else fail_later "tmux $label: $n graphics commands were written to the pane in text mode"; fi
  # the user turns it on: the images are placed within 5 s
  vk_mark c1 on0 || { tmux set -g allow-passthrough on; return 0; }
  tmux set -g allow-passthrough on
  vk_wait_placeholders 8 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "tmux $label: no placeholder within 8 s of allow-passthrough on"
    return 0
  }
  nv_sync || return 0
  ts_resolves c1 on_ 6 || { fail_later "tmux $label: the images are not placed after allow-passthrough on"; return 0; }
  ts_keep c1
  ts_py b5 "$WORK/rec_c1" on0 5000 5000 "$(ts_py visible "$WORK/rec_c1" "$TS_MARK")" \
    || fail_later "tmux $label: the first image was not placed within 5 s of allow-passthrough on"
  ts_state off_b || return 0
  if [ "$(ts_get off_b 'd["msgs"]')" = 1 ]; then echo "ok $label: still one message"
  else fail_later "tmux $label: the message came $(ts_get off_b 'd["msgs"]') times in all"; fi
  if [ "$(ts_get off_b 'd["graphics"]')" = True ]; then echo "ok $label: graphics again ($(ts_get off_b 'd["why"]'))"
  else fail_later "tmux $label: graphics is $(ts_get off_b 'd["graphics"]') after allow-passthrough on"; fi
  ts_quit
}

# the rule at 160 columns, at 80, and at 80 on Neovim 0.11.5 (one SKIP line without it)
case_9() {
  VK_RAN=$((VK_RAN + 1))
  local d
  ts_off_run 160
  ts_off_run 80
  d="$(vk_nvim_0115_dir)"
  if [ -n "$d" ]; then ts_off_run 80 "$d"
  else echo "SKIP tmux passthrough_off 80 columns, Neovim 0.11.5: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"; fi
}
ms_text_rows() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xe2\x96\x80')"; }

# ----------------------------------------------------------------- 10 hooks ---

case_10() {
  VK_RAN=$((VK_RAN + 1))
  # a hook of the user's own, which must be there after the editor is gone, unchanged
  TS_USER_HOOK=1
  ts_open hooks || { TS_USER_HOOK=""; return 0; }
  TS_USER_HOOK=""
  local pid n
  pid="$(ts_nvim_pid)"
  [ -n "$pid" ] || { fail_later "tmux hooks: no editor process found for $WORK/ts_init.lua"; return 0; }
  _jnv_poll 10 _ts_hooks_ge "$pid" 6
  n="$(ts_hooks_ours "$pid")"
  if [ "$n" -ge 6 ]; then echo "ok hooks: the editor ($pid) has $n entries in the global hook table"
  else fail_later "tmux hooks: $n entries tagged jupynvim-$pid in show-hooks -g, at least 6 expected"; fi
  ts_hooks_list | grep "jupynvim-$pid\"" | sed 's/^/  hook: /'
  case "$(tmux show-hooks -g client-attached)" in
    *'run-shell -b true'*) echo "ok hooks: the user's own hook is still in the table" ;;
    *) fail_later "tmux hooks: the user's client-attached hook is gone while the editor runs" ;;
  esac
  ts_quit
  _jnv_poll 5 _ts_hooks_none "$pid"
  n="$(ts_hooks_ours "$pid")"
  if [ "$n" = 0 ]; then echo "ok hooks: no entry of the editor is left after :qa"
  else fail_later "tmux hooks: $n entries of the editor are left in show-hooks -g after :qa"; ts_hooks_list | grep jupynvim >&2; fi
  if [ "$(tmux show-hooks -g client-attached)" = "$TS_HOOKS_BEFORE" ]; then echo "ok hooks: the user's hook table is as it was"
  else fail_later "tmux hooks: the user's client-attached table changed: before '$TS_HOOKS_BEFORE', after '$(tmux show-hooks -g client-attached)'"; fi
}

# ------------------------------------------------------ 11 passthrough_all ---

case_11() {
  VK_RAN=$((VK_RAN + 1))
  TS_PASS=all
  ts_open passthrough_all || { TS_PASS=""; tmux set -g allow-passthrough on; return 0; }
  TS_PASS=""
  tmux new-window -d -t "=$S:" "sleep 600" || { fail_later "tmux passthrough_all: no second window"; tmux set -g allow-passthrough on; return 0; }
  tmux select-window -t "=$S:1"
  sleep 1
  vk_mark c1 away || { tmux set -g allow-passthrough on; return 0; }
  ts_new_images || { tmux set -g allow-passthrough on; return 0; }
  sleep 2
  # tmux passes the images of a window that is not shown with allow-passthrough all: nothing is held, and they
  # reached the terminal while the window was hidden
  ts_expect_held all_a False
  local tx
  tx="$(ts_py txids "$WORK/rec_c1" away)"
  if [ -n "${tx% *}" ]; then echo "ok passthrough_all: the new images (ids ${tx% *}) reached the terminal while the window was not shown"
  else fail_later "tmux passthrough_all: nothing reached the terminal while the window was not shown (all passes it, and the editor holds nothing)"; fi
  tmux select-window -t "=$S:0"
  ts_gets_them c1 allback_ 12 || { tmux set -g allow-passthrough on; return 0; }
  echo "ok passthrough_all: after select-window the terminal shows images $TS_VIS and they resolve"
  ts_keep c1
  tmux set -g allow-passthrough on
  ts_quit
}

# -------------------------------------------- 13, 14, 15: a sibling pane ---

# Inside tmux the terminal's answer to a wrapped a=q or a wrapped status request goes to the active pane of the window,
# never to the pane that asked while another pane is active (that pane reads it as typed text: families.md F10). A
# sibling pane that takes the focus is a recorder here: its tty is raw and it writes what it is handed to a file. The
# editor asks the terminal nothing then, and the images are up at once by direct transmission (a stand-in decision);
# the question is written when its pane gets the focus again.

# ts_sibling: a pane beside the editor's, with the focus, whose input is $WORK/sib_in; TS_ED_PANE is the editor's pane.
# (a narrow one on the right: the editor keeps its width)
ts_sibling_active() { [ "$(tmux display-message -p -t "=$S:0" '#{pane_id}')" != "$TS_ED_PANE" ]; }
ts_sibling() {
  TS_ED_PANE="$(ts_pane)"
  : > "$WORK/sib_in"
  tmux split-window -h -l 30 -t "$TS_ED_PANE" "stty raw -echo; exec perl -e 'alarm 280; exec @ARGV' cat > $WORK/sib_in" \
    || { fail_later "tmux sibling: the sibling pane could not be split"; return 1; }
  _jnv_poll 10 ts_sibling_active || { fail_later "tmux sibling: the sibling pane did not take the focus"; return 1; }
  TS_SIB_PANE="$(tmux display-message -p -t "=$S:0" '#{pane_id}')"
}
# ts_sib_empty LABEL: the sibling has read nothing (the answers of the terminal would be typed into it)
ts_sib_empty() {
  local n
  n="$(wc -c < "$WORK/sib_in" | tr -d ' ')"
  if [ "$n" = 0 ]; then echo "ok $1: the sibling pane has read 0 bytes"
  else fail_later "tmux $1: the sibling pane read $n bytes ($(od -c "$WORK/sib_in" | head -n 3 | tr '\n' ' ')): the terminal's answers were typed into it"; fi
}
# ts_answers_is WANT SECS: within SECS seconds the editor's account says the terminal's answers come to its pane (True)
# or not (False). The editor learns of a focus change after it: tmux's window-pane-changed hook signals it and it asks
# tmux (image_tmux.lua, at most one query every GAP_MS), which a loaded machine stretches, so the account is read
# until it says WANT
ts_answers_is() {
  local end=$((SECONDS + $2))
  while :; do
    ts_state_do answers_probe || return 1
    [ "$(ts_get answers_probe 'd.get("tmux") and d["tmux"].get("answers")')" = "$1" ] && return 0
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.2
  done
}
# ts_no_queries CLIENT MARK LABEL: the recording of the terminal has no a=q after the mark
ts_no_queries() {
  local q
  q="$(ts_py queries "$WORK/rec_$1" "$2")"
  if [ "${q%% *}" = 0 ]; then echo "ok $3: no question reached the terminal $1 after $2"
  else fail_later "tmux $3: the terminal $1 was asked after $2: $q (count, first and last ms)"; fi
}
# ts_asked CLIENT MARK LABEL: the three questions are in the recording of the terminal within 500 ms of the mark (B8)
ts_asked() {
  local q n first
  # (the relay writes the times of what it read when a mark is made: a mark after the wait, then the numbers)
  sleep 2
  vk_mark "$1" "${2}_end" || return 0
  q="$(ts_py queries "$WORK/rec_$1" "$2")"
  n="${q%% *}"; first="${q#* }"; first="${first%% *}"
  if [ "$n" = 3 ] && [ "$first" -ge 0 ] && [ "$first" -le 500 ] 2>/dev/null; then echo "ok $3: the three questions reached the terminal $1 $first ms after $2 (B8: within 500 ms)"
  else fail_later "tmux $3: after $2 the terminal $1 was asked: count, first, last ms = '$q' (three within 500 ms expected)"; fi
}
# ts_state_expect NAME LABEL EXPR WANT: one value of the editor's account
ts_state_expect() {
  local got
  got="$(ts_get "$1" "$3")"
  if [ "$got" = "$4" ]; then echo "ok $2: $3 is $got"
  else fail_later "tmux $2: $3 is '$got', '$4' expected ($(ts_get "$1" 'd["why"]'))"; fi
}

# ts_sib_reattach MODE LABEL: the first terminal detaches and another attaches while a sibling pane has the focus; then the
# focus comes back to the editor's pane by MODE: select (select-pane), kill (kill-pane of the sibling), or event (no hook of
# ours is left: only the terminal's focus event, which tmux hands the editor with focus-events on, tells it)
ts_sib_reattach() {
  local mode="$1" label="$2" asks_a
  [ "$mode" != event ] || tmux set -g focus-events on
  ts_open "$label" || { tmux set -g focus-events off; return 0; }
  ts_state_do sib_a || return 0
  asks_a="$(ts_get sib_a 'd["probe_asks"]')"
  ts_sibling || return 0
  ts_answers_is False 10 || fail_later "tmux $label: the editor does not take the focus to be elsewhere within 10 s"
  # the only client detaches, another terminal attaches, the sibling still has the focus
  vk_client_quit c1
  ts_keep c1
  sleep 1
  vk_client c2 || return 0
  ts_gets_them c2 sib_b 12 || { ts_keep c2; return 0; }
  ts_keep c2
  echo "ok $label: the second terminal shows images $TS_VIS and they resolve"
  ts_b5 c2 start "$TS_VIS"
  ts_sib_empty "$label"
  ts_no_queries c2 start "$label"
  ts_state_do sib_b || return 0
  ts_state_expect sib_b "$label" 'd["graphics"]' True
  ts_state_expect sib_b "$label" 'd["medium"]' direct
  ts_state_expect sib_b "$label" 'd["probe_asks"]' "$asks_a"
  if ts_get sib_b 'd["why"]' | grep -q 'another pane has the focus'; then echo "ok $label: the reason names the focus ($(ts_get sib_b 'd["why"]'))"
  else fail_later "tmux $label: the reason does not name the focus: $(ts_get sib_b 'd["why"]')"; fi
  # the editor never decided text mode on the way (the new terminal's name was known: no flash of half blocks)
  if grep -q '^graphics false' "$WORK/events.log" 2>/dev/null; then
    fail_later "tmux $label: the editor decided text mode during the reattach ($(grep '^graphics' "$WORK/events.log" | tr '\n' ';'))"
  else echo "ok $label: text mode was never decided during the reattach ($(grep -c '^graphics' "$WORK/events.log") decisions, all pixels)"; fi
  if [ "$mode" = event ]; then
    # nothing of ours is left in the hook that says the focus moved: the focus event is all there is
    tmux set-hook -gu window-pane-changed
    if [ "$(tmux show-hooks -gw window-pane-changed 2>/dev/null | grep -c 'jupynvim-')" = 0 ]; then echo "ok $label: no window-pane-changed hook of the editor is left"
    else fail_later "tmux $label: an entry of the editor is still in window-pane-changed"; fi
  fi
  # the focus comes back: the question follows within 500 ms, and only the medium changes
  vk_mark c2 focus || return 0
  case "$mode" in
    kill) tmux kill-pane -t "$TS_SIB_PANE" ;;
    *) tmux select-pane -t "$TS_ED_PANE" ;;
  esac
  ts_asked c2 focus "$label"
  sleep 1
  ts_state_do sib_c || return 0
  ts_state_expect sib_c "$label" 'd["medium"]' shm
  ts_state_expect sib_c "$label" 'd["graphics"]' True
  ts_state_expect sib_c "$label" 'd["probe_asks"]' "$((asks_a + 1))"
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_c2" --since focus --uploaded-ids "" > "$WORK/focus_ids.out" 2>&1 \
    && echo "ok $label: nothing was uploaded again when the question was answered (B6)" \
    || { cat "$WORK/focus_ids.out" >&2; fail_later "tmux $label: images were uploaded again after the focus came back and the medium changed"; }
  [ "$mode" = kill ] || ts_sib_empty "$label"
  ts_keep c2
  [ "$mode" != event ] || tmux set -g focus-events off
  ts_quit
}

case_13() {
  VK_RAN=$((VK_RAN + 1))
  ts_sib_reattach select sibling_reattach
}

# the lines of text above the plots: a code cell, so that each is one line of the buffer
TS_FAR_LINES=${TS_FAR_LINES:-120}

# ts_notebook_far [nogif]: nb_tmux3.ipynb: a code cell of TS_FAR_LINES lines, then the plots of nb_tmux.ipynb's kind (all
# different), then a gif of 4 frames (tests/lib/outputs/make_gif.py; none with nogif): no image is near a window at the
# top
ts_notebook_far() {
  local gif=1
  [ "${1:-}" = nogif ] && gif=0
  "$VKPY" -I -B "$ROOT/tests/lib/outputs/make_gif.py" "$WORK/far.gif" 480 330 4 20 \
    || { fail_later "tmux: make_gif.py could not make the gif"; return 1; }
  "$VKPY" -I -B - "$WORK" "$TS_PLOTS" "$TS_FAR_LINES" "$gif" <<'PYNB' || { fail_later "tmux: cannot write the far notebook"; return 1; }
import base64
import io
import json
import sys
from PIL import Image, ImageDraw

work, n, lines, with_gif = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == "1"
cells = [{"cell_type": "code", "id": "t0", "metadata": {}, "execution_count": None, "outputs": [],
          "source": "\n".join("row_%03d = %d" % (i, i) for i in range(1, lines + 1))}]
for k in range(1, n + 1):
    im = Image.new("RGB", (480, 330), (255, 255, 255))
    d = ImageDraw.Draw(im)
    j = k + 100
    for y in range(0, 330, 3):
        d.line([(0, y), (479, (y * (j + 2)) % 330)], fill=((j * 37) % 256, (y * 5) % 256, (j * 91) % 256))
    d.rectangle([10, 10, 100 + j, 60], fill=((j * 70) % 256, 40, 200))
    buf = io.BytesIO()
    im.save(buf, "PNG")
    cells.append({"cell_type": "code", "id": "c%d" % k, "metadata": {}, "source": "far%d()" % k, "execution_count": k,
                  "outputs": [{"output_type": "display_data", "metadata": {},
                               "data": {"image/png": base64.b64encode(buf.getvalue()).decode("ascii"), "text/plain": "<Figure>"}}]})
if with_gif:
    gif = base64.b64encode(open(work + "/far.gif", "rb").read()).decode("ascii")
    cells.append({"cell_type": "code", "id": "g1", "metadata": {}, "source": "show_gif()", "execution_count": n + 1,
                  "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/gif": gif, "text/plain": "<img>"}}]})
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(work + "/nb_tmux3.ipynb", "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PYNB
}

# ts_far_run [NVIM_DIR]: the far notebook is opened at its top with no sibling; the sibling is split and takes the focus; the
# editor is scrolled to the end through the command channel; then the focus goes back. NVIM_DIR: the Neovim of that folder.
ts_far_run() {
  local nvim_dir="${1:-}" label=sibling_first pane_env="${TS_PANE_ENV:-}" ed011=0
  [ -z "$nvim_dir" ] || { label=sibling_011; ed011=1; pane_env="$pane_env \"PATH=$nvim_dir:\$PATH\""; }
  # (Neovim 0.11 has no fence and no animation member of the rule, and a gif's frames written beside the editor's own
  # redraws can cut a sequence there, known issue 33: that run has the plots only)
  if [ "$ed011" = 1 ]; then ts_notebook_far nogif || return 0; else ts_notebook_far || return 0; fi
  ts_init
  stop_session
  ts_fresh
  tmux new-session -d -s "$S" -x 160 -y 50
  vk_pane_log ed || return 0
  vk_client c1 || return 0
  tmux send-keys -t "$S" "cd $WORK && env $pane_env XDG_STATE_HOME=$WORK/state nvim -u $WORK/ts_init.lua $WORK/nb_tmux3.ipynb" Enter
  vk_wait_text "row_001" 30 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "tmux $label: the notebook did not show within 30 s"
    return 0
  }
  nv_sync || return 0
  ts_state_do far_a || return 0
  if [ "$ed011" = 1 ]; then
    case "$(ts_get far_a 'd["version"]')" in
      0.11.5*) echo "ok $label: the editor is Neovim $(ts_get far_a 'd["version"]')" ;;
      *) fail_later "tmux $label: the editor is Neovim $(ts_get far_a 'd["version"]'), 0.11.5 expected" ;;
    esac
  else echo "note $label: Neovim $(ts_get far_a 'd["version"]'), tmux $(tmux display-message -p '#{version}')"; fi
  # no image is near a window yet, so nothing has been asked (the question comes with the first image to prepare)
  ts_state_expect far_a "$label" 'd["probe_asks"]' 0
  ts_sibling || return 0
  if [ "$ed011" = 1 ]; then sleep 1   # (a guard: nothing on 0.11 depends on what the editor makes of the focus)
  else ts_answers_is False 10 || fail_later "tmux $label: the editor does not take the focus to be elsewhere within 10 s"; fi
  # the editor is scrolled to the end: its images are asked for, with the sibling focused
  vk_mark c1 scroll0 || return 0
  ts_do "vim.cmd('normal! G')" || return 0
  if [ "${TS_FAR_SOFT:-0}" = 1 ]; then
    # (Neovim 0.11 writes the images beside its own redraws, and a cut sequence leaves a stray character in a cell where a
    # placeholder belongs: known issue 33, which a loaded machine makes likely and which happens on the tree before this rule
    # too. The caller runs the case again, up to three times; what the sibling read is judged in every run)
    if ! ts_resolves c1 far_ 12 > "$WORK/far_soft.out" 2>&1; then
      TS_FAR_CUT=1
      ts_keep c1
      ts_sib_empty "$label"
      echo "note $label: the placeholders do not all resolve ($(tail -n 1 "$WORK/far_soft.out" | cut -c1-120)): a cut sequence, known issue 33"
      tmux select-pane -t "$TS_ED_PANE"
      ts_quit
      return 0
    fi
    TS_VIS="$(ts_py visible "$WORK/rec_c1" "$TS_MARK")"
  else
    ts_gets_them c1 far_ 12 || { ts_keep c1; return 0; }
  fi
  ts_keep c1
  echo "ok $label: the terminal shows images $TS_VIS and they resolve"
  ts_b5 c1 scroll0 "$TS_VIS"
  ts_sib_empty "$label"
  ts_state_do far_b || return 0
  ts_state_expect far_b "$label" 'd["graphics"]' True
  if [ "$ed011" = 1 ]; then
    # 0.11 asks with q=2 whoever has the focus: nothing is answered, the question is asked as before
    ts_state_expect far_b "$label" 'd["probe_asks"]' 1
    ts_state_expect far_b "$label" 'd["provisional"]' False
  else
    ts_no_queries c1 scroll0 "$label"
    ts_state_expect far_b "$label" 'd["probe_asks"]' 0
    ts_state_expect far_b "$label" 'd["medium"]' direct
    ts_state_expect far_b "$label" 'd["fences"]' 0
    if grep -q '^graphics false' "$WORK/events.log" 2>/dev/null; then fail_later "tmux $label: the editor decided text mode on the way ($(grep '^graphics' "$WORK/events.log" | tr '\n' ';'))"
    else echo "ok $label: text mode was never decided ($(grep '^graphics' "$WORK/events.log" | tr '\n' ';'))"; fi
    if ts_get far_b 'd["why"]' | grep -q 'another pane has the focus'; then echo "ok $label: the reason names the focus ($(ts_get far_b 'd["why"]'))"
    else fail_later "tmux $label: the reason does not name the focus: $(ts_get far_b 'd["why"]')"; fi
    # the gif plays: a placement with a timer
    if [ "$(ts_get far_b 'd["anim"]')" -ge 1 ] 2>/dev/null; then echo "ok $label: the gif plays ($(ts_get far_b 'd["anim"]') animation)"
    else fail_later "tmux $label: no animation plays ($(ts_get far_b 'd["anim"]'))"; fi
  fi
  # the focus comes back
  vk_mark c1 focus || return 0
  tmux select-pane -t "$TS_ED_PANE"
  if [ "$ed011" = 0 ]; then
    ts_asked c1 focus "$label"
    sleep 1
    ts_state_do far_c || return 0
    ts_state_expect far_c "$label" 'd["probe_asks"]' 1
    ts_state_expect far_c "$label" 'd["medium"]' shm
    "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_c1" --since focus --uploaded-ids "" > "$WORK/focus_ids.out" 2>&1 \
      && echo "ok $label: nothing was uploaded again when the question was answered (B6)" \
      || { cat "$WORK/focus_ids.out" >&2; fail_later "tmux $label: images were uploaded again after the focus came back"; }
  fi
  ts_sib_empty "$label"
  ts_quit
}

case_14() {
  VK_RAN=$((VK_RAN + 1))
  ts_far_run
}

case_15() {
  VK_RAN=$((VK_RAN + 1))
  local d try
  d="$(vk_nvim_0115_dir)"
  if [ -z "$d" ]; then echo "SKIP tmux sibling_011: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"; return 0; fi
  # (a run that met a cut sequence of known issue 33 is run again, up to three times; every run judges the sibling's input)
  TS_FAR_SOFT=1
  for try in 1 2 3; do
    TS_FAR_CUT=0
    ts_far_run "$d"
    [ "$TS_FAR_CUT" = 1 ] || break
    echo "note sibling_011: run $try met a cut sequence"
  done
  TS_FAR_SOFT=0
  [ "$TS_FAR_CUT" = 0 ] || fail_later "tmux sibling_011: the placeholders did not resolve in three runs in a row (cut sequences, known issue 33)"
}

# 16: case 13, the focus coming back because the sibling pane is killed (the hooks window-pane-changed and
# window-layout-changed run)
case_16() {
  VK_RAN=$((VK_RAN + 1))
  ts_sib_reattach kill sibling_kill
}

# 17: case 13 with no hook of the editor left for the focus: tmux's focus event (focus-events on) is what tells the editor
case_17() {
  VK_RAN=$((VK_RAN + 1))
  ts_sib_reattach event sibling_focus_event
}


# ts_case_numbers NAME...: the cases named on the command line, by number
ts_case_numbers() {
  local a
  TS_ARGS=()
  for a in "$@"; do
    case "$a" in
      reattach) a=1 ;; reattach_same) a=2 ;; second_client) a=3 ;; switch_client) a=4 ;; hidden_window) a=5 ;;
      zoom) a=6 ;; copy_mode) a=7 ;; popup) a=8 ;; passthrough_off) a=9 ;; hooks) a=10 ;; passthrough_all) a=11 ;;
      sibling_reattach) a=13 ;; sibling_first) a=14 ;; sibling_011) a=15 ;; sibling_kill) a=16 ;; sibling_focus_event) a=17 ;;
    esac
    TS_ARGS+=("$a")
  done
}

# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
ts_case_numbers "$@"
run_cases ${TS_ARGS[@]+"${TS_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "pane visibility screen"
