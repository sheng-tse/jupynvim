#!/usr/bin/env bash
# What a new terminal and a new cell size cost, on a real screen (families.md F5 of the w2-remote plan, showcase row
# RM-08): a real nvim with the real library and backend runs under the relay of tests/lib/vkitty (160 x 70 cells, a
# cell 13 x 33 pixels, image_scale = 1, answering as Ghostty would, recording what the editor writes), and
# checks.py remote reads the recording. A new terminal (a UI attached with nvim --remote-ui after :detach) holds none
# of the editor's images, and a new cell size (a font size change) makes every box another one, so each is uploaded
# again; the rule these cases hold: what is on the screen goes up, first, and what is far from it does not go at all
# (a notebook of six plots: three on the screen and three far below, a filler cell of 150 lines between, which puts
# the three beyond a window height of the shown lines; a near plot is one more, a filler of 25 lines below the
# screen: within a window height, so it is prepared after the plots on the screen, never before).
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  remote_ui       the editor listens on a socket under relay A; :detach; relay B runs nvim --remote-ui. B is
#                      sent exactly the images on its screen (--uploaded-ids: the three ids its placeholders name,
#                      none of the three far ones), its placeholders resolve (--resolve), and A receives no image
#                      byte after the detach
#   2  remote_ui_near  the same notebook with a near plot (tiny, so that it would be ready first): B is sent the
#                      three on the screen first and the near one after them, the far ones never
#   3  font            a font size change of the terminal (relay ctl cell 16 40): the editor reads the new cell and
#                      uploads exactly the plots on its screen, at the new box (checks.py place with the new cell,
#                      the stored canvas is cols x 16 by rows x 40 pixels)
#   4  font_near       a font size change with a near plot: the plots on the screen first, then the near one, none
#                      of the far
#   5  same_cell       VimResized (a new grid, the same cell) and FocusGained (the focus report a terminal sends):
#                      each reaches the editor (its own autocmd log) and nothing is transmitted (--image-bytes-max 0)
#   6  remote_ui_direct the terminal that attaches reads neither shared memory nor files (as over ssh): the medium is
#                      asked again, and B is sent exactly the images on its screen, direct (--medium d)
#
# Cases 1 and 3 end at the end of the notebook: the three far plots go up then, once each and exactly them, which says
# they were not sent before (a far plot sent early would not be new at that mark).
#
# JNV_RA_KEEP=DIR keeps the recordings. Every case needs tmux, Neovim 0.12 (--remote-ui, :detach) and a python with
# numpy and Pillow for the harness (tests/lib/vkitty/requirements.txt).
#
#   bash tests/screen/remote/reattach_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
RA_NVIM="${JNV_RA_NVIM:-nvim}"
# the pane: 160 x 70 cells of 13 x 33 pixels, so that three plots (about 17 rows each with their frame) and a filler of
# lines are on the screen, and still three of them after a font size change to a cell 16 x 40 (57 rows)
VK_ROWS="${VK_ROWS:-70}"
"$RA_NVIM" --headless -u NONE -c 'lua io.stdout:write((vim.api.nvim_ui_send and vim.fn.exists(":detach") == 2) and "y" or "n")' \
  -c 'qa!' 2>/dev/null | grep -q y || { echo "SKIP reattach screen: $RA_NVIM has no nvim_ui_send and :detach (Neovim 0.12+)"; exit 0; }

# ---------------------------------------------------------------- helpers ---

# the editors this test started (the server of a :detach goes on with no terminal, in a session of its own, and
# stopping the tmux server does not reach it): each case writes its pid, and the exit stops those whose command line
# still names this run's folder
ra_stop_editors() {
  local f ep n
  for f in "$WORK"/nvim_pid*; do
    [ -f "$f" ] || continue
    ep="$(cat "$f" 2>/dev/null)"
    case "$ep" in ''|*[!0-9]*) continue ;; esac
    ps -p "$ep" -o command= 2>/dev/null | grep -qF "$WORK" || continue
    kill "$ep" 2>/dev/null
    for n in $(seq 1 30); do ps -p "$ep" -o command= 2>/dev/null | grep -qF "$WORK" || break; sleep 0.1; done
    ps -p "$ep" -o command= 2>/dev/null | grep -qF "$WORK" && kill -KILL "$ep" 2>/dev/null
  done
  return 0
}
jnv_on_exit ra_stop_editors

# the checks and the numbers the cases read from a recording (a script of its own: the harness python)
cat > "$WORK/ra_check.py" <<'PY'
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


def offset_of(rec, spans, name):
    if name == "start":
        return 0
    if name not in rec.marks:
        sys.exit("no mark %s in the recording" % name)
    t = rec.events[rec.marks[name]]["t"]
    for lo, hi, ts in spans:
        if ts >= t:
            return lo
    return spans[-1][1] if spans else 0


cmd = sys.argv[2]
if cmd == "visible":
    # the image ids of the placeholders on the screen at a mark, top down (one id once)
    rec, raw, spans = load(sys.argv[3])
    snap = rec.snapshot(at=sys.argv[4])
    seen = []
    for v in sorted(snap.virtual, key=lambda v: (v["y"], v["x"])):
        if v["image_id"] not in seen:
            seen.append(v["image_id"])
    print(",".join(str(i) for i in seen))
elif cmd == "txorder":
    # the ids transmitted after a mark (or from the start), in the order their first command was written
    rec, raw, spans = load(sys.argv[3])
    since = offset_of(rec, spans, sys.argv[4]) if len(sys.argv) > 4 else 0
    ids = []
    for i in checks._scan(raw):
        if i.kind == "gfx" and i.start >= since and i.role == "tx" and i.action in ("t", "T") and i.image is not None:
            if i.image not in ids:
                ids.append(i.image)
    print(",".join(str(i) for i in ids))
else:
    sys.exit("usage")
PY
ra_py() { "$VKPY" -I -B "$WORK/ra_check.py" "$ROOT" "$@"; }

# ra_nb NAME NEAR: the notebook nb_NAME.ipynb. Three plots first (p1 to p3: on the screen of a 160 x 50 pane, a box of
# 37 x 8 cells each, and 30 x 7 cells in a cell 16 x 40), then, when NEAR is 1, a filler cell of 25 lines and one tiny plot (n1: its anchor lies within a
# window height of the lines the window shows), then a filler cell of 150 lines and three plots (f1 to f3) far below.
# Each plot is noise (incompressible, 480 x 264 pixels, a different seed each), saved as img_<name>.png as well, the
# picture a check reads the placement against
ra_nb() {
  "$VKPY" -I -B - "$WORK" "$1" "$2" <<'PYNB' || { fail_later "reattach: cannot write the notebook $1"; return 1; }
import base64
import io
import json
import random
import sys
from PIL import Image

work, name, near = sys.argv[1], sys.argv[2], int(sys.argv[3])


def plot(label, seed, size):
    rng = random.Random(seed)
    im = Image.frombytes("RGB", size, rng.randbytes(size[0] * size[1] * 3))
    path = "%s/img_%s.png" % (work, label)
    im.save(path, "PNG")
    buf = io.BytesIO()
    im.save(buf, "PNG")
    return base64.b64encode(buf.getvalue()).decode("ascii")


count = [0]


def code(src, out=None, label=None, seed=0, size=(480, 264)):
    count[0] += 1
    outputs = []
    if label:
        outputs = [{"output_type": "display_data", "metadata": {},
                    "data": {"image/png": plot(label, seed, size), "text/plain": "<Figure>"}}]
    return {"cell_type": "code", "id": "c%d" % count[0], "metadata": {}, "source": src,
            "execution_count": count[0] if outputs else None, "outputs": outputs}


cells = [{"cell_type": "markdown", "id": "m0", "metadata": {}, "source": "# plots"}]
for k in (1, 2, 3):
    cells.append(code("p%d()" % k, label="p%d" % k, seed=10 + k))
if near:
    cells.append(code("\n".join("filler_a%d = %d" % (i, i) for i in range(25))))
    cells.append(code("n1()", label="n1", seed=20, size=(64, 40)))
cells.append(code("\n".join("filler_b%d = %d" % (i, i) for i in range(150))))
for k in (1, 2, 3):
    cells.append(code("f%d()" % k, label="f%d" % k, seed=30 + k))
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open("%s/nb_%s.ipynb" % (work, name), "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PYNB
}

# ra_init: the editor's init: screen_lib's, then the pid of the editor's own process, a log of the events a case
# waits for (UIEnter, UILeave, VimResized, FocusGained: a name and the time on the editor's clock), and the state
# dump a case reads back
ra_init() {
  cat > "$WORK/ra_init.lua" <<LUA
dofile("$WORK/init.lua")
do local f = io.open("$WORK/nvim_pid", "w"); f:write(tostring(vim.fn.getpid())); f:close() end
local function ms() return math.floor(vim.uv.hrtime() / 1e6) end
local function put(s) local f = io.open("$WORK/events.log", "a"); if f then f:write(s .. "\n"); f:close() end end
vim.api.nvim_create_autocmd({ "UIEnter", "UILeave", "VimResized", "FocusGained" }, {
  callback = function(ev) put(ev.event .. " " .. ms()) end,
})
function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...) local ok, v = pcall(f, ...); if ok then return v end end
  local R = I._registry
  local cols = {}
  for _, e in pairs(R.entries) do cols[#cols + 1] = e.max_cols or -1 end
  local cl = I.cell_px()
  local out = { graphics = try(I.graphics), medium = try(I.medium), images = (try(I.stats) or {}).images,
                max_cols = cols, cell = { cl.w, cl.h }, uis = #vim.api.nvim_list_uis(), modified = vim.bo.modified }
  if out.graphics == nil then out.graphics = vim.NIL end
  local f = io.open("$WORK/state_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/state_" .. name .. ".tmp", "$WORK/state_" .. name .. ".json")
end
LUA
}

# ra_events WHAT: how many times the editor logged WHAT (a word of events.log)
ra_events() { grep -c "^$1 " "$WORK/events.log" 2>/dev/null || true; }
_ra_events_ge() { [ "$(ra_events "$1")" -ge "$2" ]; }

# ra_state NAME / ra_get NAME EXPR: the editor's account, from a UI of its own (the keys go to the pane)
ra_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "reattach $1: the state of the editor was not written"; return 1; }
}
ra_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}

# ra_script NAME CMD...: the pane runs CMD (a relay's command line) as a script, the way vk_launch does
ra_relay() {
  local name="$1" cmd="$2" args="${3:-}"
  printf '%s\n' "cd $WORK && perl -e 'alarm 900; exec @ARGV' $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty $args -- $cmd" > "$WORK/launch_$name.sh"
}

# ra_start NAME NB [LISTEN]: a fresh session; nvim (listening on $WORK/sock when LISTEN is 1) under the relay NAME
# shows the notebook; its first plots are on the screen, placed and resolved, and RA_VIS holds their image ids
ra_start() {
  local name="$1" nb="$2" listen="${3:-0}" lopt=""
  [ "$listen" = 1 ] && lopt="--listen $WORK/sock"
  ra_init
  rm -f "$WORK/events.log" "$WORK/nvim_pid"
  rm -rf "$WORK/state" "$WORK/rec_$name" "$WORK/sock"
  ra_relay "$name" "env XDG_STATE_HOME=$WORK/state $RA_NVIM $lopt -u $WORK/ra_init.lua $nb"
  stop_session
  tmux new-session -d -s "$S" -x "${VK_COLS:-160}" -y "${VK_ROWS:-50}"
  tmux send-keys -t "$S" "sh $WORK/launch_$name.sh" Enter
  ra_shown "$name"
}

# ra_shown NAME: the first plots are on the terminal NAME's screen and resolve; RA_VIS holds their ids
ra_shown() {
  local name="$1"
  vk_wait_text "p1()" 30 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "reattach $name: the notebook did not show within 30 s"; return 1; }
  vk_wait_placeholders 40 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "reattach $name: no placeholder within 40 s"; return 1; }
  ra_resolves "$name" "${name}_open" 30 || { fail_later "reattach $name: the placeholders do not all resolve"; return 1; }
  RA_VIS="$(ra_py visible "$WORK/rec_$name" "$RA_MARK")"
}

# ra_resolves NAME PREFIX SECS: until the placeholders on the terminal's screen all resolve (a snapshot and the check,
# repeated for SECS seconds); the mark that passed is in RA_MARK
ra_resolves() {
  local name="$1" prefix="$2" secs="$3" i=0 end=$((SECONDS + $3))
  RA_MARK=""
  while :; do
    i=$((i + 1))
    RA_MARK="$prefix$i"
    vk_snap "$name" "$RA_MARK" > /dev/null || return 1
    if "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" --resolve "$RA_MARK" > "$WORK/resolve_$name.out" 2>&1; then
      echo "ok $name resolves at $RA_MARK: $(grep '^remote: resolve ' "$WORK/resolve_$name.out" | head -n 1)"
      return 0
    fi
    [ "$SECONDS" -ge "$end" ] && break
    sleep 0.3
  done
  cat "$WORK/resolve_$name.out" >&2
  return 1
}

# ra_count LIST: how many ids a comma list holds
ra_count() { printf '%s' "$1" | tr ',' '\n' | grep -c .; }

# ra_minus A B: the ids of the comma list B that are not in A (in B's order)
ra_minus() {
  "$VKPY" -I -B -c 'import sys
a = {x for x in sys.argv[1].split(",") if x}
print(",".join(x for x in sys.argv[2].split(",") if x and x not in a))' "$1" "$2"
}

# ra_same_set A B: the two comma lists hold the same ids (any order)
ra_same_set() {
  "$VKPY" -I -B -c 'import sys
a = sorted(x for x in sys.argv[1].split(",") if x)
b = sorted(x for x in sys.argv[2].split(",") if x)
sys.exit(0 if a == b else 1)' "$1" "$2"
}

# ra_end NAME: the cursor goes to the end of the notebook, where the three far plots are; they are placed and resolve,
# and exactly their ids were transmitted since (RA_VIS is what the screen shows)
ra_end() {
  local name="$1" far
  vk_mark "$name" endpre || return 1
  k Escape
  k G
  ra_resolves "$name" "${name}_end" 30 || { fail_later "reattach $name: the plots at the end of the notebook do not resolve"; return 1; }
  far="$(ra_py visible "$WORK/rec_$name" "$RA_MARK")"
  [ "$(ra_count "$far")" = 3 ] || fail_later "reattach $name: $(ra_count "$far") plots on the screen at the end of the notebook, 3 expected ($far)"
  ra_uploaded "$name" endpre "$far" "$name (the far plots, when the end of the notebook is shown)"
  RA_VIS="$far"
}

# ra_quit NAME: :qa! in the terminal of the editor (the server goes with it), and the recording finishes
ra_quit() {
  local name="$1"
  k Escape
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 \
    || fail_later "reattach $name: the recording did not finish within 30 s of :qa!"
  stop_session
  [ -z "${JNV_RA_KEEP:-}" ] || cp -R "$WORK/rec_$name" "$JNV_RA_KEEP/" 2>/dev/null
}

# ra_uploaded NAME SINCE IDS WHAT: checks.py remote: exactly these ids were transmitted since the mark
ra_uploaded() {
  local name="$1" since="$2" ids="$3" what="$4"
  local from=(--since "$since")
  [ "$since" = start ] && from=()
  if "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_$name" ${from[@]+"${from[@]}"} --uploaded-ids "$ids" > "$WORK/up_$name.out" 2>&1; then
    echo "ok $what: exactly the images $ids were transmitted ($(grep -m1 '^remote: uploaded' "$WORK/up_$name.out"))"
  else
    cat "$WORK/up_$name.out" >&2
    fail_later "reattach $what: the transmitted ids are not exactly $ids (checks.py remote --uploaded-ids)"
  fi
}

# ra_order NAME SINCE VIS NEAR WHAT: the transmissions since the mark are the ids of VIS (in any order) first, then
# NEAR, and nothing else
ra_order() {
  local name="$1" since="$2" vis="$3" near="$4" what="$5" got n
  got="$(ra_py txorder "$WORK/rec_$name" "$since")"
  n="$(ra_count "$vis")"
  if ra_same_set "$(printf '%s' "$got" | cut -d, -f1-"$n")" "$vis" \
     && [ "$(printf '%s' "$got" | cut -d, -f"$((n + 1))"-)" = "$near" ]; then
    echo "ok $what: transmitted in the order $got (the $n on the screen first, then $near)"
  else
    fail_later "reattach $what: the transmissions came in the order '$got', the $n on the screen ($vis) first and then '$near' expected"
  fi
}

# ---------------------------------------------------------------- 1 remote_ui ---

# ra_detach_attach NAME: the editor in the pane under relay A detaches; relay NAME runs nvim --remote-ui in the same
# pane; B's screen shows the notebook, placed and resolved; RA_VIS is what it shows
ra_attach() {
  local name="$1"
  rm -rf "$WORK/rec_$name"
  ra_relay "$name" "env $RA_NVIM --remote-ui --server $WORK/sock" "${2:-}"
  tmux send-keys -t "$S" "sh $WORK/launch_$name.sh" Enter
  ra_shown "$name"
}

case_1() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb far 0 || return 0
  ra_start A "$WORK/nb_far.ipynb" 1 || return 0
  local a_vis="$RA_VIS" n
  n="$(ra_count "$a_vis")"
  echo "ok remote_ui: relay A shows $n plots, the ids $a_vis"
  [ "$n" = 3 ] || { fail_later "reattach remote_ui: $n plots on A's screen, 3 expected (the fixture)"; return 0; }
  ra_uploaded A start "$a_vis" "remote_ui A (the open)"
  vk_mark A detach || return 0
  tmux send-keys -t "$S" ":detach" Enter
  jnv_wait_file_eq "$WORK/rec_A/done" done 30 || { fail_later "reattach remote_ui: relay A did not end within 30 s of :detach"; return 0; }
  ra_attach B || return 0
  local b_vis="$RA_VIS"
  echo "ok remote_ui: relay B shows ids $b_vis"
  ra_uploaded B start "$b_vis" "remote_ui B (the attach)"
  [ "$(ra_events UIEnter)" -ge 2 ] || fail_later "reattach remote_ui: the editor logged no second UIEnter"
  # B: the box of every plot on its screen is placed and resolves (ra_shown), and nothing of the far ones is there
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_A" --since detach --image-bytes-max 0 > "$WORK/after_A.out" 2>&1 \
    && echo "ok remote_ui: A received no image byte after the detach ($(grep -m1 '^remote: image bytes' "$WORK/after_A.out"))" \
    || { cat "$WORK/after_A.out" >&2; fail_later "reattach remote_ui: relay A received image bytes after the :detach"; }
  local far
  ra_end B
  far="$RA_VIS"
  [ "$(ra_minus "$b_vis" "$far")" = "$far" ] || fail_later "reattach remote_ui: the far plots ($far) include one that was on B's first screen ($b_vis)"
  ra_quit B
}

# ---------------------------------------------------------------- 2 remote_ui_near ---

case_2() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb near 1 || return 0
  ra_start A "$WORK/nb_near.ipynb" 1 || return 0
  local a_vis="$RA_VIS" a_all
  [ "$(ra_count "$a_vis")" = 3 ] || { fail_later "reattach remote_ui_near: $(ra_count "$a_vis") plots on A's screen, 3 expected (the fixture)"; return 0; }
  sleep 1
  a_all="$(ra_py txorder "$WORK/rec_A" start)"
  echo "ok remote_ui_near: A was sent $a_all, three on its screen ($a_vis)"
  [ "$(ra_count "$a_all")" = 4 ] || fail_later "reattach remote_ui_near: A was sent $(ra_count "$a_all") images at the open, the 3 on the screen and the near one (4) expected: $a_all"
  # the open is a UIEnter too: the same order
  ra_order A start "$a_vis" "$(ra_minus "$a_vis" "$a_all")" "remote_ui_near A (the open)"
  tmux send-keys -t "$S" ":detach" Enter
  jnv_wait_file_eq "$WORK/rec_A/done" done 30 || { fail_later "reattach remote_ui_near: relay A did not end within 30 s of :detach"; return 0; }
  ra_attach B || return 0
  sleep 1
  local b_vis="$RA_VIS" b_all near
  b_all="$(ra_py txorder "$WORK/rec_B" start)"
  near="$(ra_minus "$b_vis" "$b_all")"
  [ "$(ra_count "$near")" = 1 ] || { fail_later "reattach remote_ui_near: B was sent '$b_all', the 3 on its screen ($b_vis) and one near image expected"; ra_quit B; return 0; }
  ra_uploaded B start "$b_all" "remote_ui_near B (exactly what it was sent: three on the screen and one near)"
  ra_order B start "$b_vis" "$near" "remote_ui_near B"
  ra_quit B
}

# ---------------------------------------------------------------- 3 font ---

# ra_font NAME NB: a font size change: the terminal's cell becomes 16 x 40 pixels (the pane keeps its pixel area, so
# 130 columns and 57 rows); the plots on the new screen are placed and resolve; RA_VIS is what the screen shows
ra_font() {
  local name="$1"
  vk_mark "$name" before || return 1
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "cell 16 40\n"; close $f' "$WORK/ctl_$name" \
    || { fail_later "reattach $name: could not send the cell to the relay"; return 1; }
  _jnv_poll 30 grep -q "^VimResized " "$WORK/events.log" || { fail_later "reattach $name: the editor saw no VimResized after the font size change"; return 1; }
  # the new box: 480 x 264 pixels in a cell 16 x 40 is 30 x 7 cells; the screen shows it once it is up
  local i
  for i in $(seq 1 60); do
    ra_resolves "$name" "${name}_new" 20 || return 1
    [ -n "$(ra_py visible "$WORK/rec_$name" "$RA_MARK")" ] && break
    sleep 0.5
  done
  RA_VIS="$(ra_py visible "$WORK/rec_$name" "$RA_MARK")"
}

case_3() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb far 0 || return 0
  ra_start F "$WORK/nb_far.ipynb" 0 || return 0
  local old="$RA_VIS" new mc
  [ "$(ra_count "$old")" = 3 ] || { fail_later "reattach font: $(ra_count "$old") plots on the screen, 3 expected (the fixture)"; return 0; }
  ra_uploaded F start "$old" "font F (the open)"
  ra_font F || return 0
  new="$RA_VIS"
  echo "ok font: after cell 16 40 the screen shows the ids $new (before: $old)"
  if ra_same_set "$old" "$new"; then fail_later "reattach font: the plots on the screen are the old images ($new): the box did not change with the cell"; fi
  ra_uploaded F before "$new" "font F (the new cell)"
  ra_state F || return 0
  mc="$(ra_get F 'max(d["max_cols"])')"
  [ "$(ra_get F 'd["cell"]')" = "[16, 40]" ] || fail_later "reattach font: the editor's cell is $(ra_get F 'd["cell"]'), [16, 40] expected"
  local n
  for n in 0 1; do
    "$VKPY" -I -B "$VK/checks.py" place "$WORK/rec_F" "$RA_MARK" --source "$WORK/img_p$((n + 1)).png" --max-cols "$mc" --nth "$n" \
      || fail_later "reattach font: plot p$((n + 1)) is not placed as the rule of the fit gives it at the cell 16 x 40 (checks.py place)"
  done
  # the far plots are sent when they are shown, at the new cell
  ra_end F || return 0
  ra_state F || return 0
  mc="$(ra_get F 'max(d["max_cols"])')"
  "$VKPY" -I -B "$VK/checks.py" place "$WORK/rec_F" "$RA_MARK" --source "$WORK/img_f3.png" --max-cols "$mc" --nth -1 \
    || fail_later "reattach font: plot f3 is not placed as the rule of the fit gives it at the cell 16 x 40 (checks.py place)"
  ra_quit F
}

# ---------------------------------------------------------------- 4 font_near ---

case_4() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb near 1 || return 0
  ra_start N "$WORK/nb_near.ipynb" 0 || return 0
  local old="$RA_VIS" new near
  sleep 1
  ra_font N || return 0
  new="$RA_VIS"
  sleep 1
  near="$(ra_minus "$new" "$(ra_py txorder "$WORK/rec_N" before)")"
  echo "ok font_near: after cell 16 40 the screen shows $new, then the near image $near was sent"
  [ "$(ra_count "$near")" = 1 ] || { fail_later "reattach font_near: $(ra_count "$near") images were sent besides the ones on the screen ($new), one near image expected ($near)"; ra_quit N; return 0; }
  ra_uploaded N before "$new,$near" "font_near N (the plots on the screen and the near one)"
  ra_order N before "$new" "$near" "font_near N"
  ra_quit N
}

# ---------------------------------------------------------------- 5 same_cell ---

case_5() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb far 0 || return 0
  ra_start R "$WORK/nb_far.ipynb" 0 || return 0
  [ "$(ra_count "$RA_VIS")" = 3 ] || { fail_later "reattach same_cell: $(ra_count "$RA_VIS") plots on the screen, 3 expected (the fixture)"; return 0; }
  sleep 1
  # a new grid and the same cell: the pane keeps 13 x 33 pixels a cell, 140 columns
  vk_mark R grid0 || return 0
  local r0 f0
  r0="$(ra_events VimResized)"
  perl -e 'alarm 10; open(my $f, ">", $ARGV[0]) or exit 1; print $f "resize 140 60\n"; close $f' "$WORK/ctl_R" \
    || { fail_later "reattach same_cell: could not send the resize to the relay"; return 0; }
  _jnv_poll 30 _ra_events_ge VimResized "$((r0 + 1))" || { fail_later "reattach same_cell: the editor saw no VimResized after the resize"; return 0; }
  sleep 2
  ra_state R || return 0
  [ "$(ra_get R 'd["cell"]')" = "[13, 33]" ] || fail_later "reattach same_cell: the editor's cell is $(ra_get R 'd["cell"]') after the resize, [13, 33] expected (the cell did not change)"
  vk_mark R grid1 || return 0
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_R" --since grid0 --until grid1 --image-bytes-max 0 > "$WORK/same_resized.out" 2>&1 \
    && echo "ok same_cell: VimResized with the same cell transmitted nothing ($(grep -m1 '^remote: image bytes' "$WORK/same_resized.out"))" \
    || { cat "$WORK/same_resized.out" >&2; fail_later "reattach same_cell: a VimResized with the same cell transmitted image bytes"; }
  # the focus report (CSI I) a terminal sends when its window gets the focus: the editor's FocusGained
  f0="$(ra_events FocusGained)"
  tmux send-keys -t "$S" -H 1b 5b 49
  _jnv_poll 30 _ra_events_ge FocusGained "$((f0 + 1))" || { fail_later "reattach same_cell: the editor saw no FocusGained after the focus report"; return 0; }
  sleep 2
  vk_mark R focus1 || return 0
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_R" --since grid1 --until focus1 --image-bytes-max 0 > "$WORK/same_focus.out" 2>&1 \
    && echo "ok same_cell: FocusGained with the same cell transmitted nothing ($(grep -m1 '^remote: image bytes' "$WORK/same_focus.out"))" \
    || { cat "$WORK/same_focus.out" >&2; fail_later "reattach same_cell: a FocusGained with the same cell transmitted image bytes"; }
  # and the screen is as it was: the plots still resolve
  ra_resolves R same_end 20 || fail_later "reattach same_cell: the placeholders do not resolve after the resize and the focus"
  ra_quit R
}

# ---------------------------------------------------------------- 6 remote_ui_direct ---

case_6() {
  VK_RAN=$((VK_RAN + 1))
  ra_nb far 0 || return 0
  ra_start A "$WORK/nb_far.ipynb" 1 || return 0
  local a_vis="$RA_VIS"
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_A" --medium s > "$WORK/medium_A.out" 2>&1 \
    && echo "ok remote_ui_direct: A is sent by shared memory" \
    || { cat "$WORK/medium_A.out" >&2; fail_later "reattach remote_ui_direct: A (a local terminal) was not sent by shared memory"; }
  tmux send-keys -t "$S" ":detach" Enter
  jnv_wait_file_eq "$WORK/rec_A/done" done 30 || { fail_later "reattach remote_ui_direct: relay A did not end within 30 s of :detach"; return 0; }
  ra_attach B "--no-shm --no-file" || return 0
  local b_vis="$RA_VIS"
  ra_uploaded B start "$b_vis" "remote_ui_direct B (the attach)"
  "$VKPY" -I -B "$VK/checks.py" remote "$WORK/rec_B" --queries s,t,d --medium d --resolve "$RA_MARK" > "$WORK/medium_B.out" 2>&1 \
    && echo "ok remote_ui_direct: B was asked the three questions, refused two, and is sent direct" \
    || { cat "$WORK/medium_B.out" >&2; fail_later "reattach remote_ui_direct: B (no shared memory, no files) was not asked the questions and sent direct"; }
  ra_quit B
}

# ra_case_numbers NAME...: the cases named on the command line, by number
ra_case_numbers() {
  local a
  RA_ARGS=()
  for a in "$@"; do
    case "$a" in
      remote_ui) a=1 ;; remote_ui_near) a=2 ;; font) a=3 ;; font_near) a=4 ;; same_cell) a=5 ;; remote_ui_direct) a=6 ;;
    esac
    RA_ARGS+=("$a")
  done
}

# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
ra_case_numbers "$@"
run_cases ${RA_ARGS[@]+"${RA_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
finish "reattach screen"
