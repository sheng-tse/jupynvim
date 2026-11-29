#!/usr/bin/env bash
# The image pipeline on the pixel harness and on a real tmux screen: a real nvim with the real library and
# backend in a pane of a private tmux server (160 x 50), under the relay of tests/lib/vkitty that records what
# the editor writes and answers as Ghostty would, and a headless render of the recording checked by
# tests/lib/vkitty/checks.py (place, anim, uploads, tiles). Cell 13 x 33 pixels, image_scale = 1 unless a case
# says otherwise.
#
# Cases are named by number as screen_lib.sh's run_cases selects them, or by name:
#   1  formats          a stored PNG, JPEG (EXIF 6), GIF, WebP, BMP and SVG, each placed at the size and box the
#                       rule of D4 gives, region SSIM >= 0.97 against Pillow's resize
#   2  kernel_formats   the same six types sent by a real kernel (matplotlib PNG and SVG, display(raw=True) of
#                       a Pillow JPEG, GIF, WebP and BMP), each placed
#   3  aspect           wide.png and tall.png keep their aspect in a box of their own (IP-12)
#   4  local            the plot goes by shared memory (t=s), every transmit under 200 bytes
#   5  remote           a terminal that reads neither shared memory nor a file (--no-shm --no-file, as over
#                       ssh): t=d,o=z, one image, no object and no file left
#   6  anim             anim.gif: 16 uploads, then no APC byte over 10 s of play with at least 50 frame
#                       changes; off screen for 10 s: no byte and no change; back: the frame of the clock
#   7  anim131          case 6 on the ghostty-1.3.1 profile
#   8  lazy             40 plots: after the open only the ones in view and near are sent; the end sends the last ones
#                       and, under a memory budget for six, frees the first ones
#   9  narrow           a 2400 x 1800 PNG of about 4 MB in 33 text columns is stored 429 pixels wide and goes by
#                       a short escape (IP-02)
#   10 leak7            after clear output, delete cell, :b other and :bwipeout the pictures on the screen and the
#                       images the terminal holds follow each step, and no placeholder is left (IP-15)
#   11 two_and_wrapped  two PNG outputs in one cell both placed; a base64 wrapped every 76 characters placed
#   12 tmux_grid        a plain tmux pane (no terminal behind it, the cell tmux reports is 16 x 32): the
#                       placeholder grids in capture-pane are ceil(w/16) x ceil(h/32) (IP-13)
#   13 refg_slow        20 plots over a 60 KB/s link to a terminal that reads direct uploads only: CTRL-Z, fg:
#                       only the images in view and near are sent again, each followed by its DSR; the rest
#                       when they are scrolled to (G3-109)
#   14 local011         case 4 on Neovim 0.11.5 (no answers to the questions: the object's unlink confirms, and
#                       nothing the terminal says is typed into the notebook, which stays unmodified)
#   15 cells_leftover   a terminal that reports the grid plus leftover pixels (--leftover 9,30): the cell is
#                       13 x 33 at 50 rows, after a resize to 12 rows, and in a fresh 12-row session that read
#                       the first one's cells.json (G4-004)
#   16 scale2           image_scale = 2: the transmitted pixels are the box's cells times 13 x 33 (a PNG and a
#                       PNG whose metadata says half its size, a retina plot)
#   17 anim_big         a 150-frame 640 x 480 GIF: 150 uploads once, no APC byte over 10 s of play, no frame
#                       evicted in the terminal (G4-003)
#   18 noxtv            a terminal that answers DSR but not XTVERSION: the first frame change within 2 s of the
#                       open and :qa within 500 ms; a terminal with no graphics that answers nothing about pictures
#                       (text mode after 1500 ms): the question once (three a=q, at most one XTVERSION request) and no
#                       graphics command after it, :qa within 500 ms (G3-107, G3-113)
#   19 scheme           an SVG that follows the colour scheme under a dark then a light colorscheme: one
#                       re-upload; a PNG output in the same notebook keeps its picture through both switches
#   20 local_file       a terminal that reads no shared memory (--no-shm) takes plot.png, wide.png and anim.gif
#                       by temporary files (t=t, no S or O key, under 200 wire bytes), on ghostty-1.4.0,
#                       ghostty-1.3.1 and kitty; nothing is left after 15 s and after :qa
#   21 local_file011    case 20's plot on Neovim 0.11.5: the file's removal confirms the medium within 1500 ms of
#                       the question, and the notebook stays unmodified
#   23 cold_rows        the first paint of a cold open holds the image rows (D32): a session with the default
#                       image_scale = "auto" opens 40 plots and quits (the cell and the scale it learns go to
#                       cells.json); a second, cold, opens them again, and in its recording the row of cell 2's
#                       first source line in the first frame that shows the notebook is the row 1 s later; a third
#                       with image_scale = 1 and no session before it (no cells.json: the cell read at once from
#                       the editor's terminal) the same; and both again with a markdown cell first (a title, a
#                       paragraph and a list, as most notebooks start), drawn in the first frame as it stays
#
# The cases that run on Neovim 0.11.5 (14 and 21) put it first on PATH themselves: JNV_NVIM_0115 names its folder,
# else an env/nvim-0.11.5/nvim-macos-arm64/bin that a parent of the tree holds; with neither the case prints one
# SKIP line. Every case needs tmux and a python with numpy and Pillow for the harness
# (tests/lib/vkitty/requirements.txt); case 2 needs the kernel's python with matplotlib. Each case ends with its
# own nvim and tmux session stopped. IC_KEEP=DIR keeps the recordings of cases 8 and 13 in DIR for a look afterwards.
#
#   bash tests/screen/outputs/image_screen.sh [case numbers or names...]
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/screen/vk_screen.sh"
IMG="$ROOT/tests/fixtures/images"
ICDIR="$ROOT/tests/lib/outputs"

# the editor's init for these cases: the plugin, the sync and the state dump the cases read back. OPTS is Lua
# table fields for setup(), AFTER Lua run after it.
ic_init() {
  local opts="${1:-}" after="${2:-}"
  cat > "$WORK/img_init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false, image_scale = 1$opts })
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
-- what the library holds, for a case to read back: the counters of Image.stats(), the columns each output was
-- given, and each animation's frame ids, the frame it shows and the frame its clock is at
function _G.__state(name)
  local I = require("jupynvim.notebook.image")
  local function try(f, ...)
    local ok, v = pcall(f, ...)
    if ok then return v end
  end
  local out = { stats = try(I.stats) or vim.empty_dict(), max_cols = {}, anims = {}, swap_ticks = I._swap_ticks,
                modified = vim.bo.modified, lines = vim.api.nvim_buf_line_count(0),
                swaps_offscreen = I._swaps_offscreen, medium = try(I.medium), renderer = try(I.renderer) }
  local R = I._registry or { entries = {}, imgs = {} }
  for _, e in pairs(R.entries) do out.max_cols[#out.max_cols + 1] = e.max_cols or -1 end
  for _, img in pairs(R.imgs) do
    local a = img.anim
    if a then
      local frames = {}
      for i = 1, a.n do frames[i] = true end
      local clock = try(I._clock_frame, { frames = frames, delays = a.delays, t0 = a.t0, loops = a.loops }, I._now_ms())
      out.anims[#out.anims + 1] = { ids = a.ids, shown = a.shown, n = a.n, clock = clock }
    end
  end
  local f = io.open("$WORK/state_" .. name .. ".tmp", "w")
  f:write(vim.json.encode(out))
  f:close()
  os.rename("$WORK/state_" .. name .. ".tmp", "$WORK/state_" .. name .. ".json")
end
-- the state, then a mark in the relay's recording in the same call, so that the clock the state reports and the
-- frame the recording shows at the mark are of one moment
function _G.__state_mark(name, ctl, mark)
  _G.__state(name)
  local f = io.open(ctl, "w")
  f:write("mark " .. mark .. "\n")
  f:close()
end
-- the cell whose source holds the marker at the top of the window
function _G.__goto(marker)
  vim.fn.cursor(1, 1)
  vim.fn.search(marker, "w")
  vim.cmd("normal! zt")
end
$after
LUA
  VK_INIT="$WORK/img_init.lua"
}

# ic_keep NAME: IC_KEEP=DIR keeps the recording of NAME in DIR, for a look after the run
ic_keep() { [ -z "${IC_KEEP:-}" ] || cp -R "$WORK/rec_$1" "$IC_KEEP/" 2>/dev/null; }

# ic_state NAME: the library's state, written to $WORK/state_NAME.json
ic_state() {
  rm -f "$WORK/state_$1.json"
  tmux send-keys -t "$S" ":lua __state('$1')" Enter
  jnv_wait_file_eq "$WORK/state_$1.json" "$(cat "$WORK/state_$1.json" 2>/dev/null)" 1 >/dev/null 2>&1
  _jnv_poll 20 test -s "$WORK/state_$1.json" || { fail_later "image $1: the state of the library was not written"; return 1; }
}
# ic_get NAME 'EXPR': a value of the state (python, d is the state; nothing when it is not there)
ic_get() {
  "$VKPY" -I -B -c 'import json, sys
d = json.load(open(sys.argv[1]))
print(eval(sys.argv[2]))' "$WORK/state_$1.json" "$2" 2>/dev/null
}

# ic_nb PATH SPEC...: a stored notebook. Each SPEC is one code cell with outputs, joined by +: KIND=FILE with
# KIND one of png jpeg gif webp bmp svg, and options after @: meta=W,H (the output's metadata for the type),
# wrap (base64 broken every 76 characters in one string), lines (as a list of lines of 76). A SPEC text=N is a
# cell of N lines of text and no output. The cell's source is "# imgN" (N from 1), then a line of text so that
# the cell shows something besides its output.
ic_nb() {
  "$VKPY" -I -B - "$@" <<'PY' || { fail_later "image: cannot write the notebook $1"; return 1; }
import base64
import json
import sys

path, specs = sys.argv[1], sys.argv[2:]
MIME = {"png": "image/png", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "bmp": "image/bmp", "svg": "image/svg+xml"}
cells = []
for n, spec in enumerate(specs, 1):
    outputs = []
    if spec.startswith("text="):
        cells.append({"cell_type": "code", "id": "c%d" % n, "metadata": {}, "execution_count": None, "outputs": [],
                      "source": "# img%d\n" % n + "\n".join("filler = %d" % i for i in range(int(spec[5:])))})
        continue
    for part in spec.split("+"):
        head, *opts = part.split("@")
        kind, file = head.split("=", 1)
        mime = MIME[kind]
        raw = open(file, "rb").read()
        meta = {}
        if kind == "svg":
            data = raw.decode("utf-8")
        else:
            b64 = base64.b64encode(raw).decode("ascii")
            data = b64
            for o in opts:
                if o == "wrap":
                    data = "".join(b64[i:i + 76] + "\n" for i in range(0, len(b64), 76))
                elif o == "lines":
                    data = [b64[i:i + 76] + "\n" for i in range(0, len(b64), 76)]
        for o in opts:
            if o.startswith("meta="):
                w, h = o[5:].split(",")
                meta = {mime: {"width": int(w), "height": int(h)}}
        outputs.append({"output_type": "display_data", "metadata": meta,
                        "data": {mime: data, "text/plain": "<image %d>" % n}})
    cells.append({"cell_type": "code", "id": "c%d" % n, "metadata": {}, "source": "# img%d\nshow()" % n,
                  "execution_count": n, "outputs": outputs})
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PY
}

# ic_pic NAME: the picture the case makes, into $WORK (python, Pillow)
#   photo_up.png   photo.jpg turned upright by its EXIF orientation (the reference of the JPEG)
#   still.gif      a one-frame GIF
#   still_gif.png  that GIF as the harness decodes it (the reference of the GIF)
#   still_webp.png still.webp decoded (the reference of the WebP)
ic_pics() {
  "$VKPY" -I -B - "$IMG" "$WORK" <<'PY' || { fail_later "image: cannot make the pictures"; return 1; }
import sys
from PIL import Image, ImageOps

img, work = sys.argv[1], sys.argv[2]
ImageOps.exif_transpose(Image.open(img + "/photo.jpg")).convert("RGBA").save(work + "/photo_up.png")
base = Image.open(img + "/plot.png").convert("RGB").resize((200, 150))
base.quantize(64).save(work + "/still.gif")
Image.open(work + "/still.gif").convert("RGBA").save(work + "/still_gif.png")
Image.open(img + "/still.webp").convert("RGBA").save(work + "/still_webp.png")
Image.open(img + "/bmp24.bmp").convert("RGBA").save(work + "/bmp_ref.png")
PY
}

# the picture of the cell at the top of the window is on the screen: a placeholder in the rows just below the
# bottom edge of that cell's frame (its source may be a few lines or a dozen)
_ic_top_image() {
  tmux capture-pane -t "=$S:" -p | "$VKPY" -I -B -c 'import sys
rows = sys.stdin.read().split("\n")
edge = next((i for i, r in enumerate(rows) if "\u2570\u2500" in r), None)
sys.exit(0 if edge is not None and any("\U0010eeee" in r for r in rows[edge + 1:edge + 4]) else 1)'
}

# ic_wait_up NAME K SECS: the library holds K images in the terminal (the pictures of more than one cell come in
# any order: a snapshot taken before all are up shows a different top picture). Not up in time fails the case and
# the case goes on, so that its other checks say what they find.
ic_wait_up() {
  local i n
  for i in $(seq 1 "$3"); do
    ic_state "$1" || return 1
    n="$(ic_get "$1" 'd["stats"]["images"]')"
    if [ "$n" -ge "$2" ] 2>/dev/null; then return 0; fi
    sleep 1
  done
  fail_later "image $1: $n of $2 images are up after $3 s"
  return 1
}

# ic_open NAME NB WAIT_TEXT [SECS]: the notebook shown, its heading text up, and a placeholder on the screen
ic_open() {
  local name="$1" nb="$2" text="$3" secs="${4:-30}"
  vk_launch "$name" "$nb" 0
  vk_wait_text "$text" 25 || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "image $name: the notebook did not show '$text' within 25 s"
    return 1
  }
  vk_wait_placeholders "$secs" || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "image $name: no placeholder appeared within $secs s"
    return 1
  }
  _jnv_poll "$secs" _ic_top_image || {
    tmux capture-pane -t "=$S:" -p >&2
    fail_later "image $name: the first cell's picture did not appear within $secs s"
    return 1
  }
  nv_sync
}

# ic_goto NAME MARKER MARK: bring the cell whose source holds MARKER to the top of the window, wait for its
# picture, and take the snapshot MARK
ic_goto() {
  local name="$1" marker="$2" mark="$3"
  tmux send-keys -t "$S" ":lua __goto('$marker')" Enter
  nv_sync || return 1
  sleep 1
  _jnv_poll 40 _ic_top_image || { fail_later "image $name: the picture of the cell at $marker did not appear within 40 s"; return 1; }
  nv_sync || return 1
  vk_snap "$name" "$mark"
}

# ic_place NAME MARK SOURCE [ARGS...]: checks.py place at the snapshot
ic_place() {
  local name="$1" mark="$2" src="$3"
  shift 3
  "$VKPY" -I -B "$VK/checks.py" place "$WORK/rec_$name" "$mark" --source "$src" "$@" \
    || fail_later "image $name $mark: the placement is not what the rule of the fit gives (checks.py place)"
}

# ic_timed NAME WHAT CMD...: a check whose verdict is a duration (nvim gone within 500 ms of :qa!, the GIF's first
# change within 2 s of the open, the first transmit within 1500 ms) can fail on noise that is not the code's when other
# sections of the suite run at once. The runner gives a section's first run JNV_SECTION_QUIET (tests/lib/suite/
# sections.sh): there a check over its limit is not judged but deferred ("  deferred NAME  -- WHAT", kept in
# $WORK/deferred), and ic_finish, when nothing else failed, writes one line to that file and ends 0, so the suite runs
# this screen test (this block of it) again alone, where the same limit decides. With no JNV_SECTION_QUIET (JNV_JOBS=1,
# --section NAME, the second run) it fails as before. JNV_IMAGE_FORCE_OVER=1 makes every such check read as over its
# limit (tests/spec/suite/image_beside_spec.sh only; the suite never sets it).
IC_OVER=0
[ "${JNV_IMAGE_FORCE_OVER:-}" != 1 ] || IC_OVER=1
ic_timed() {
  local name="$1" what="$2" rc
  shift 2
  "$@"; rc=$?
  if [ "$IC_OVER" = 1 ]; then rc=1; what="$what (JNV_IMAGE_FORCE_OVER=1)"; fi
  [ "$rc" = 0 ] && return 0
  if [ -n "${JNV_SECTION_QUIET:-}" ]; then
    echo "  deferred $name  -- $what"
    printf '%s\n' "$name" >> "$WORK/deferred"
  else
    fail_later "$what"
  fi
  return 0
}
# ic_finish TITLE: finish, except that a run beside other sections (JNV_SECTION_QUIET) in which no check failed and some
# timed ones were deferred writes "N timing check(s) over their limit beside other sections: A; B" to that file and
# ends 0 (a failure ends the run as it always did, and a first run that fails is never run again)
ic_finish() {
  local out rc n
  if [ -z "${JNV_SECTION_QUIET:-}" ] || [ ! -s "$WORK/deferred" ]; then finish "$1"; fi
  out="$(finish "$1")"; rc=$?
  printf '%s\n' "$out"
  if [ "$rc" = 0 ]; then
    n="$(grep -c '' "$WORK/deferred")"
    printf '%d timing check(s) over their limit beside other sections: %s\n' "$n" "$(paste -sd';' "$WORK/deferred" | sed 's/;/; /g')" > "$JNV_SECTION_QUIET"
    printf '\n%d TIMING CHECK(S) DEFERRED: the suite runs this again alone\n' "$n"
  fi
  exit "$rc"
}

# ic_uploads NAME [MARK] ARGS...: checks.py uploads (with --send-within-ms the check is a duration: ic_timed)
ic_uploads() {
  local name="$1"
  shift
  case " $* " in
    *" --send-within-ms "*)
      ic_timed "$name: the first transmit within its limit (--send-within-ms)" \
        "image $name: what the editor transmitted is not what the case expects (checks.py uploads)" \
        "$VKPY" -I -B "$VK/checks.py" uploads "$WORK/rec_$name" "$@" ;;
    *)
      "$VKPY" -I -B "$VK/checks.py" uploads "$WORK/rec_$name" "$@" \
        || fail_later "image $name: what the editor transmitted is not what the case expects (checks.py uploads)" ;;
  esac
}

# ic_one_writer NAME: one writer in the recording when the editor writes in order (Neovim 0.12 and later)
ic_one_writer() {
  if [ "$(vk_writer_in_use)" = yes ]; then
    vk_one_writer "$1"
  else
    vk_interleave "$1" || return 0
    echo "note $1: this Neovim has no nvim_ui_send, the interleaving counts above are not asserted"
  fi
}

# ic_clean NAME: nothing was typed into the notebook since it was opened: its buffer is not modified (an answer
# of the terminal that the editor cannot take, Neovim 0.11, is typed as keys: `;O`, `K`, a stray cell)
ic_clean() {
  local m
  m="$(ic_get "$1" 'd.get("modified", "none")')"
  if [ "$m" = "False" ]; then echo "ok $1: the notebook is as it was opened, nothing was typed into it"
  else fail_later "image $1: the notebook buffer is modified after the open ($m: the terminal's answers were typed into it?), $(ic_get "$1" 'd.get("lines")') lines"; fi
}

# ic_max_cols NAME: the columns the outputs were given, from the state; a width the pane gives (not the 297 of an
# unconstrained request, not a fragment). A state without it fails the case and the case goes on with the pane's
# width, so that its other checks say what they find.
ic_max_cols() {
  local mc
  mc="$(ic_get "$1" 'max(d["max_cols"])' 2>/dev/null)"
  case "$mc" in
    ''|*[!0-9]*)
      # (the case goes on with the width of the pane, so that its other checks say what they find)
      fail_later "image $1: the library gave no column count for the outputs ($mc)"
      echo "${VK_COLS:-160}"
      return 0 ;;
  esac
  if [ "$mc" -lt 20 ] || [ "$mc" -gt "${VK_COLS:-160}" ]; then
    fail_later "image $1: the outputs were given $mc columns in a ${VK_COLS:-160}-column pane"
  fi
  echo "$mc"
}

# ic_nvim_0115_dir: the folder of a Neovim 0.11.5 (JNV_NVIM_0115 names it; else the isolated copy of a folder
# env/ that a parent of the tree holds), or nothing
ic_nvim_0115_dir() {
  local p d
  if [ -n "${JNV_NVIM_0115:-}" ]; then
    [ -x "$JNV_NVIM_0115/nvim" ] && printf '%s' "$JNV_NVIM_0115"
    return 0
  fi
  p="$ROOT"
  while [ "$p" != "/" ] && [ -n "$p" ]; do
    d="$p/env/nvim-0.11.5/nvim-macos-arm64/bin"
    if [ -x "$d/nvim" ]; then printf '%s' "$d"; return 0; fi
    p="$(dirname "$p")"
  done
  return 0
}

# vk_media_check NAME MARK WANT: the recording of NAME at MARK for a stored plot shown to a terminal
# that WANT (file or direct) takes it from: the counts of the media, the one transmit, the wire bytes
# against its path, the stored image, the two questions and what the terminal did with each, and,
# once nvim has quit, that no object of the library is left. Prints ok lines; a failed check is a
# FAIL line and exit 1.
vk_media_check() {
  "$VKPY" -I -B - "$WORK/rec_$1" "$2" "$3" "$TMPDIR" "$ROOT/tests/lib" <<'PY'
import base64
import glob
import os
import re
import sys

rec_dir, mark, want, tmpdir, lib = sys.argv[1:6]
sys.path.insert(0, lib)
from vkitty.recording import Recording

bad = []


def check(cond, what):
    print(("ok " if cond else "FAIL ") + "media " + what)
    if not cond:
        bad.append(what)


rec = Recording.load(rec_dir)
snap = rec.snapshot(at=mark)
media = snap.stats["media"]
# the plot is 640 x 480 pixels: the box is 50 x 15 cells of 13 x 33
box = (50 * 13, 15 * 33)
if want == "file":
    check(media == {"d": 0, "f": 0, "t": 1, "s": 0}, "the plot came by one temporary file (t 1, s 0, d 0): %r" % media)
else:
    check(media == {"d": 1, "f": 0, "t": 0, "s": 0}, "the plot came direct (d 1, t 0, s 0): %r" % media)
check([(v.width, v.height) for v in snap.images.values()] == [box], "the stored image is the box, cols*13 x rows*33 = %dx%d: %r"
      % (box[0], box[1], [(v.width, v.height) for v in snap.images.values()]))
check(len(snap.draws) >= 1 and not snap.missing, "its placeholder cells are drawn (%d draws, missing %r)" % (len(snap.draws), snap.missing))

# the escapes the editor wrote, from the recorded stream (a hop through the multiplexer doubles the ESC of an APC)
raw = open(os.path.join(rec_dir, "tui.bin"), "rb").read()
apcs = [(m.group(1).decode("ascii", "replace"), m.group(2)) for m in
        re.finditer(rb"_G([^;\x1b]*)(?:;([A-Za-z0-9+/=]*))?(?:\x1b\x1b\\|\x1b\\)", raw)]
queries = [(k, p) for k, p in apcs if re.search(r"(^|,)a=q(,|$)", k)]
sends = [(k, p) for k, p in apcs if re.search(r"(^|,)a=t(,|$)", k)]
qmed = sorted(re.search(r"(^|,)t=(\w)", k).group(2) for k, _p in queries)
check(qmed == ["d", "s", "t"], "three questions, shared memory, a file and direct (t=s, t=t, t=d): %r" % qmed)
check(len(sends) >= 1, "the editor sent the plot (%d transmit commands)" % len(sends))
first_keys = sends[0][0] if sends else ""
payload = sends[0][1] if sends else b""
if want == "file":
    check(len(sends) == 1, "one transmit command, no chunks: %d" % len(sends))
    check("t=t" in first_keys.split(",") and not re.search(r"(^|,)[SO]=", first_keys), "it holds t=t and no S or O key: %s" % first_keys)
    path = base64.b64decode(payload).decode("utf-8", "replace") if payload else ""
    want_dir = tmpdir.rstrip("/") + "/tty-graphics-protocol-jnv"
    check(path.startswith(want_dir), "its path is under $TMPDIR and named for the terminal: %r (wanted %s...)" % (path[:160], want_dir))
    check(len(payload) == 4 * ((len(path) + 2) // 3) and len(payload) < 200, "its wire bytes are the base64 of that path and under 200: %d" % len(payload))
    by = snap.stats["by_image"]
    check(len(by) == 1 and all(e["wire_bytes"] == len(payload) and e["transmissions"] == 1 for e in by.values()),
          "the terminal counted those wire bytes and one transmission: %r" % by)
else:
    check("o=z" in first_keys.split(",") and "t=t" not in first_keys.split(",") and "t=s" not in first_keys.split(","),
          "the transmit is direct (o=z, no t): %s" % first_keys)
# what the terminal did with each of the three loads: the shared-memory question was refused (its
# object stays), the file question was read, and so was the plot's file
blobs = [e for e in rec.events if e.get("e") == "blob"]
by_medium = {}
for e in blobs:
    by_medium.setdefault(e["medium"], []).append(e["err"])
check(by_medium.get("s") == ["EINVAL: invalid data"], "the shared-memory question was refused: %r" % by_medium.get("s"))
if want == "file":
    check(by_medium.get("t") == [None, None], "the file question and the plot's file were both read: %r" % by_medium.get("t"))
else:
    check(by_medium.get("t") == ["EINVAL: invalid data"], "the file question was refused too: %r" % by_medium.get("t"))

# after nvim quit nothing of the library is left: no file under $TMPDIR, no shared-memory object
left = glob.glob(os.path.join(tmpdir, "tty-graphics-protocol-jnv*"))
check(not left, "no tty-graphics-protocol-jnv file is left in $TMPDIR: %r" % left)
try:
    import _posixshmem
except ImportError:
    _posixshmem = None
names = [base64.b64decode(p).decode("utf-8", "replace") for k, p in queries + sends if re.search(r"(^|,)t=s(,|$)", k) and p]
gone = True
for n in names:
    try:
        fd = _posixshmem.shm_open(n, os.O_RDONLY, 0)
        os.close(fd)
        gone = False
        print("FAIL media the shared-memory object %s is left" % n)
    except OSError:
        pass
check(gone and len(names) >= 1, "no shared-memory object of the editor is left (%d names asked about)" % len(names))
sys.exit(1 if bad else 0)
PY
}

# ---------------------------------------------------------------- 1 formats ---

case_1() {
  VK_RAN=$((VK_RAN + 1))
  local name=fmt mc
  ic_pics || return 0
  ic_nb "$WORK/nb_fmt.ipynb" \
    "png=$IMG/plot.png" "jpeg=$IMG/photo.jpg" "gif=$WORK/still.gif" "webp=$IMG/still.webp" \
    "bmp=$IMG/bmp24.bmp" "svg=$IMG/shapes.svg" || return 0
  ic_init
  ic_open $name "$WORK/nb_fmt.ipynb" "img1" || return 0
  ic_wait_up $name 3 30
  vk_snap $name png || return 0
  ic_state $name || return 0
  ic_clean $name
  mc="$(ic_max_cols $name)" || return 0
  local i marker mark src
  i=0
  for spec in "png|$IMG/plot.png|0,0" "jpeg|$WORK/photo_up.png|0,0" "gif|$WORK/still_gif.png|0,0" \
              "webp|$WORK/still_webp.png|0,0" "bmp|$WORK/bmp_ref.png|0,0" "svg|$IMG/ref_shapes_draw_100x60.png|0,0"; do
    i=$((i + 1))
    IFS='|' read -r mark src meta <<EOF_SPEC
$spec
EOF_SPEC
    if [ "$i" -gt 1 ]; then ic_goto $name "# img$i" "$mark" || return 0; fi
    ic_place $name "$mark" "$src" --meta "$meta" --max-cols "$mc"
  done
  vk_quit $name
  ic_one_writer $name
  vk_grid $name png
}

# ---------------------------------------------------------------- 3 aspect ---

case_3() {
  VK_RAN=$((VK_RAN + 1))
  local name=asp mc
  ic_nb "$WORK/nb_asp.ipynb" "png=$IMG/wide.png" "png=$IMG/tall.png" || return 0
  ic_init
  ic_open $name "$WORK/nb_asp.ipynb" "img1" || return 0
  ic_wait_up $name 2 30
  vk_snap $name wide || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  ic_place $name wide "$IMG/wide.png" --max-cols "$mc"
  ic_goto $name "# img2" tall || return 0
  ic_place $name tall "$IMG/tall.png" --max-cols "$mc"
  vk_quit $name
  ic_one_writer $name
}

# ----------------------------------------------------------------- 4 local ---

# ic_local NAME: plot.png to a terminal that reads shared memory: one transmit by t=s, short
ic_local() {
  local name="$1" mc
  ic_nb "$WORK/nb_$name.ipynb" "png=$IMG/plot.png" || return 0
  ic_init
  ic_open "$name" "$WORK/nb_$name.ipynb" "img1" || return 0
  vk_snap "$name" open || return 0
  ic_state "$name" || return 0
  ic_clean "$name"
  mc="$(ic_max_cols "$name")" || return 0
  vk_quit "$name"
  ic_place "$name" open "$IMG/plot.png" --max-cols "$mc"
  ic_uploads "$name" --medium s --max-wire 199 --once --count 1 --key-absent o
  ic_one_writer "$name"
}

case_4() {
  VK_RAN=$((VK_RAN + 1))
  ic_local loc
}

# ---------------------------------------------------------------- 5 remote ---

case_5() {
  VK_RAN=$((VK_RAN + 1))
  local name=rem mc
  [ "${#TMPDIR}" -le 100 ] || { fail_later "image $name: TMPDIR is ${#TMPDIR} bytes"; return 0; }
  ic_nb "$WORK/nb_$name.ipynb" "png=$IMG/plot.png" || return 0
  ic_init
  VK_RELAY_ARGS="--no-shm --no-file"
  ic_open $name "$WORK/nb_$name.ipynb" "img1" || return 0
  vk_snap $name open || return 0
  ic_state $name || return 0
  ic_clean $name
  mc="$(ic_max_cols $name)" || return 0
  vk_quit $name
  VK_RELAY_ARGS=""
  ic_place $name open "$IMG/plot.png" --max-cols "$mc"
  ic_uploads $name --medium d --once --count 1 --key-present o --key-absent S --key-absent O
  vk_media_check $name open direct || fail_later "image $name: the media checks above failed"
  ic_one_writer $name
}

# ------------------------------------------------------- 2 kernel_formats ---

# ic_kernel_nb PATH: six code cells; each sends one type through display(..., raw=True) from a real kernel, and
# the cells of matplotlib write the picture they sent to $WORK/kref_N.png for the reference
ic_kernel_nb() {
  "$VKPY" -I -B - "$1" "$WORK" "$IMG" <<'PY' || { fail_later "image: cannot write the kernel notebook $1"; return 1; }
import json
import sys

path, work, img = sys.argv[1:4]
head = "import base64, io\nfrom IPython.display import display\n"
cells = [
    "# img1\n" + head + "import matplotlib\nmatplotlib.use('agg')\nimport matplotlib.pyplot as plt\n"
    "fig, ax = plt.subplots(figsize=(6.4, 4.8), dpi=100)\nax.plot([1, 3, 2, 4, 2.5, 5], marker='o')\n"
    "ax.set_title('kernel png')\nbuf = io.BytesIO()\nfig.savefig(buf, format='png', dpi=100)\n"
    "open(%r, 'wb').write(buf.getvalue())\n"
    "display({'image/png': base64.b64encode(buf.getvalue()).decode()}, raw=True)" % (work + "/kref_1.png"),
    "# img2\n" + head + "import matplotlib\nmatplotlib.use('agg')\nimport matplotlib.pyplot as plt\n"
    "fig, ax = plt.subplots(figsize=(4, 3), dpi=96)\nax.bar([0, 1, 2], [3, 5, 2], color=['#dc2828', '#285adc', '#1ea03c'])\n"
    "ax.axis('off')\nfig.savefig(%r, dpi=96)\nbuf = io.StringIO()\nfig.savefig(buf, format='svg')\n"
    "display({'image/svg+xml': buf.getvalue()}, raw=True)" % (work + "/kref_2.png"),
    "# img3\n" + head + "display({'image/jpeg': base64.b64encode(open(%r, 'rb').read()).decode()}, raw=True)" % (img + "/photo.jpg"),
    "# img4\n" + head + "display({'image/gif': base64.b64encode(open(%r, 'rb').read()).decode()}, raw=True)" % (work + "/still.gif"),
    "# img5\n" + head + "display({'image/webp': base64.b64encode(open(%r, 'rb').read()).decode()}, raw=True)" % (img + "/still.webp"),
    "# img6\n" + head + "display({'image/bmp': base64.b64encode(open(%r, 'rb').read()).decode()}, raw=True)" % (img + "/bmp24.bmp"),
]
nb = {"cells": [{"cell_type": "code", "id": "k%d" % (i + 1), "metadata": {}, "source": src,
                 "execution_count": None, "outputs": []} for i, src in enumerate(cells)],
      "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PY
}

case_2() {
  VK_RAN=$((VK_RAN + 1))
  local name=kfm mc i mark src
  ic_pics || return 0
  ic_kernel_nb "$WORK/nb_kfm.ipynb" || return 0
  ic_init
  vk_launch $name "$WORK/nb_kfm.ipynb" 0
  vk_wait_text "# img1" 25 || { fail_later "image $name: the notebook did not show its first cell within 25 s"; return 0; }
  nv_sync || return 0
  vk_wait_text "kernel 'python3' started" 30 || true
  k ":JupynvimRunAll" Enter
  # every cell of the kernel ran: the six kernel pictures exist on disk once the kernel is done
  if ! _jnv_poll 90 test -s "$WORK/kref_2.png"; then
    k ":JupynvimRunAll" Enter
    _jnv_poll 90 test -s "$WORK/kref_2.png" || { fail_later "image $name: the kernel never ran the cells (180 s)"; return 0; }
  fi
  vk_wait_placeholders 60 || { fail_later "image $name: the kernel's pictures never appeared"; return 0; }
  nv_sync || return 0
  sleep 2
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  i=0
  for spec in "kpng|$WORK/kref_1.png" "ksvg|$WORK/kref_2.png" "kjpeg|$WORK/photo_up.png" "kgif|$WORK/still_gif.png" \
              "kwebp|$WORK/still_webp.png" "kbmp|$WORK/bmp_ref.png"; do
    i=$((i + 1))
    IFS='|' read -r mark src <<EOF_SPEC
$spec
EOF_SPEC
    ic_goto $name "# img$i" "$mark" || return 0
    ic_place $name "$mark" "$src" --max-cols "$mc"
  done
  vk_quit $name
  ic_one_writer $name
}

# ----------------------------------------------------------------- 6 anim ---

# ic_anim_flow NAME NB FRAMES CHANGES: the notebook's first cell holds the GIF, the second 120 lines of text. The
# uploads, then ten seconds of play, then ten seconds of the GIF off screen, then back.
ic_anim_flow() {
  local name="$1" nb="$2" frames="$3" changes="$4" i n
  shift 4
  ic_init
  ic_open "$name" "$nb" "img1" 40 || return 1
  # the animation is up (all its frames are uploaded) before the clock starts to count
  for i in $(seq 1 90); do
    ic_state "$name" || return 1
    n="$(ic_get "$name" 'len(d["anims"])')"
    [ "$n" -ge 1 ] 2>/dev/null && break
    sleep 1
  done
  if [ "$n" -ge 1 ] 2>/dev/null; then
    [ "$(ic_get "$name" 'd["anims"][0]["n"]')" = "$frames" ] \
      || fail_later "image $name: the animation has $(ic_get "$name" 'd["anims"][0]["n"]') frames, $frames expected"
  else
    # (the case goes on and measures the bytes: what is sent says more than the missing state)
    fail_later "image $name: no animation is up after 90 s"
  fi
  sleep 3
  vk_mark "$name" play0 || return 1
  sleep 10
  vk_mark "$name" play1 || return 1
  k ":$" Enter
  nv_sync || return 1
  sleep 2
  ic_state "$name" || return 1
  cp "$WORK/state_$name.json" "$WORK/state_${name}_off0.json"
  vk_mark "$name" off0 || return 1
  sleep 10
  vk_mark "$name" off1 || return 1
  ic_state "$name" || return 1
  cp "$WORK/state_$name.json" "$WORK/state_${name}_off1.json"
  k ":1" Enter
  nv_sync || return 1
  sleep 1
  # the editor takes the mark itself, in the same call that reads its clock, so that the two agree to the frame;
  # three looks at 0.4 s, 0.7 s and 1 s after it came back (the first can fall a frame late on a busy machine: the
  # frame is on screen when the terminal has read the redraw)
  local k
  for k in 1 2 3; do
    rm -f "$WORK/ctl_$name.ack" "$WORK/state_${name}_back$k.json"
    tmux send-keys -t "$S" ":lua __state_mark('${name}_back$k', '$WORK/ctl_$name', 'back$k')" Enter
    jnv_wait_file_eq "$WORK/ctl_$name.ack" "back$k" 40 || { fail_later "image $name: the relay did not acknowledge the mark back$k"; return 1; }
    sleep 0.3
  done
  vk_mark "$name" end || return 1
  vk_quit "$name"
  "$VKPY" -I -B "$VK/checks.py" anim "$WORK/rec_$name" --from play0 --to play1 --apc-bytes-max 0 --changes-min "$changes" --ids-min "$frames" \
    || fail_later "image $name: the GIF in view sent bytes or did not play (checks.py anim play0..play1)"
  "$VKPY" -I -B "$VK/checks.py" anim "$WORK/rec_$name" --from off0 --to off1 --apc-bytes-max 0 --changes-max 0 \
    || fail_later "image $name: the GIF off screen sent bytes or changed (checks.py anim off0..off1)"
  local t0 t1
  t0="$(ic_get "${name}_off0" 'd.get("swap_ticks", "none")')"; t1="$(ic_get "${name}_off1" 'd.get("swap_ticks", "none")')"
  case "$t0$t1" in
    *none*) fail_later "image $name: the library counts no swap ticks" ;;
    *) if [ "$t0" = "$t1" ]; then echo "ok $name: no swap tick off screen in 10 s ($t0 ticks before, $t1 after)"
       else fail_later "image $name: $((t1 - t0)) swap ticks in 10 s with the GIF off screen"; fi ;;
  esac
  local ids clock ok=0 seen=0
  for k in 1 2 3; do
    ids="$(ic_get "${name}_back$k" '",".join(str(i) for i in d["anims"][0]["ids"])' 2>/dev/null)"
    clock="$(ic_get "${name}_back$k" 'd["anims"][0]["clock"]' 2>/dev/null)"
    [ -n "$ids" ] && [ -n "$clock" ] || continue
    seen=$((seen + 1))
    if "$VKPY" -I -B "$VK/checks.py" anim "$WORK/rec_$name" --from off1 --to back$k --shown-at back$k --ids "$ids" --clock "$clock" --tol 1; then
      ok=1
      break
    fi
  done
  if [ "$seen" -eq 0 ]; then fail_later "image $name: the editor reported no animation when it was back in view"
  elif [ "$ok" -ne 1 ]; then fail_later "image $name: back in view the GIF is not at the frame of its clock in any of three looks (checks.py anim --shown-at)"; fi
  ic_uploads "$name" end --medium s --count "$frames" --once "$@"
  ic_one_writer "$name"
}

# the notebook of the animation cases: the GIF, then a cell of text so that G takes the GIF off screen
ic_anim_nb() {
  "$VKPY" -I -B - "$1" "$2" <<'PY' || { fail_later "image: cannot write the notebook $1"; return 1; }
import base64
import json
import sys

path, gif = sys.argv[1:3]
b64 = base64.b64encode(open(gif, "rb").read()).decode("ascii")
cells = [{"cell_type": "code", "id": "c1", "metadata": {}, "source": "# img1\nplay()", "execution_count": 1,
          "outputs": [{"output_type": "display_data", "metadata": {},
                       "data": {"image/gif": b64, "text/plain": "<gif>"}}]},
         {"cell_type": "code", "id": "c2", "metadata": {}, "source": "\n".join("filler = %d" % i for i in range(120)),
          "execution_count": None, "outputs": []}]
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PY
}

case_6() {
  VK_RAN=$((VK_RAN + 1))
  ic_anim_nb "$WORK/nb_anim.ipynb" "$IMG/anim.gif" || return 0
  ic_anim_flow anim "$WORK/nb_anim.ipynb" 16 50
}

case_7() {
  VK_RAN=$((VK_RAN + 1))
  ic_anim_nb "$WORK/nb_anim131.ipynb" "$IMG/anim.gif" || return 0
  VK_RELAY_ARGS="--profile ghostty-1.3.1"
  ic_anim_flow anim131 "$WORK/nb_anim131.ipynb" 16 50
  VK_RELAY_ARGS=""
}

# ------------------------------------------------------------- 8 lazy ---

# ic_numbered_nb PATH N: N cells, each with its own 640 x 480 plot (the number of the cell drawn on a copy of plot.png,
# so that no two are equal and each is a transmission of its own)
ic_numbered_nb() {
  "$VKPY" -I -B - "$1" "$2" "$IMG/plot.png" "$WORK/lazy_last.png" <<'PY' || { fail_later "image: cannot write the notebook $1"; return 1; }
import base64
import io
import json
import sys

from PIL import Image, ImageDraw, ImageFont

path, n, plot, last = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
base = Image.open(plot).convert("RGB")
try:
    font = ImageFont.load_default(size=96)
except TypeError:
    font = ImageFont.load_default()
cells = []
for i in range(1, n + 1):
    im = base.copy()
    ImageDraw.Draw(im).text((250, 190), "%d" % i, fill=(200, 30, 30), font=font)
    buf = io.BytesIO()
    im.save(buf, "PNG")
    if i == n:
        im.save(last, "PNG")
    out = {"output_type": "display_data", "metadata": {},
           "data": {"image/png": base64.b64encode(buf.getvalue()).decode("ascii"), "text/plain": "<%d>" % i}}
    cells.append({"cell_type": "code", "id": "c%d" % i, "metadata": {}, "source": "# img%d\nplot(%d)" % (i, i),
                  "execution_count": i, "outputs": [out]})
nb = {"cells": cells, "nbformat": 4, "nbformat_minor": 5,
      "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
with open(path, "w", encoding="ascii") as fh:
    json.dump(nb, fh)
PY
}

# ic_images NAME MARK: the images the terminal model holds at the mark of the recording (read once the editor
# has quit)
ic_images() {
  "$VKPY" -I -B -c 'import sys
sys.path.insert(0, sys.argv[1])
from vkitty.recording import Recording
print(len(Recording.load(sys.argv[2]).snapshot(at=sys.argv[3]).images))' "$ROOT/tests/lib" "$WORK/rec_$1" "$2"
}

# ic_up_count NAME: the images the library says it holds in the terminal now (from the state)
ic_up_count() { ic_get "$1" 'd["stats"]["images"]'; }

case_8() {
  VK_RAN=$((VK_RAN + 1))
  local name n0 n1 mc
  ic_numbered_nb "$WORK/nb_lazy.ipynb" 40 || return 0
  # no budget of ours: the terminal's own 320,000,000 bytes hold the 40 plots at 1.29 MB each
  name=lazy
  ic_init
  ic_open $name "$WORK/nb_lazy.ipynb" "img1" 40 || return 0
  sleep 3
  vk_mark $name open || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  k ":$" Enter
  nv_sync || return 0
  sleep 3
  vk_snap $name last || return 0
  vk_quit $name
  ic_keep $name
  n0="$(ic_images $name open)"
  n1="$(ic_images $name last)"
  echo "note lazy: $n0 of 40 images in the terminal after the open, $n1 after the end"
  if [ "$n0" -ge 1 ] 2>/dev/null && [ "$n0" -le 15 ]; then echo "ok lazy: only the images in view and near were sent ($n0 of 40)"
  else fail_later "image lazy: $n0 of 40 images were sent at the open, from 1 to 15 expected (the ones in view and near)"; fi
  if [ "$n1" -gt "$n0" ] 2>/dev/null && [ "$n1" -le 30 ]; then echo "ok lazy: the end sent the images there, not the 16 or more between ($n0 then $n1 of 40)"
  else fail_later "image lazy: $n1 images after the end, more than $n0 and at most 30 expected"; fi
  ic_place $name last "$WORK/lazy_last.png" --max-cols "$mc" --nth -1
  ic_uploads $name --medium s --max-wire 199 --once --deletes-max 1 --count "$n1"
  # a budget for six images (0.8 of 10 MB = 8.4 MB, 1.29 MB each): the ones far from the view are freed
  name=lazyb
  ic_init ", image_memory_mb = 10"
  # from the top, as lazy began: lazy ended on the last cell (:$), and the cursor store both sessions share
  # (cursors.json under XDG_STATE_HOME) would open the notebook there again, where img1 never shows
  rm -f "$WORK/state/nvim/jupynvim/cursors.json"
  ic_open $name "$WORK/nb_lazy.ipynb" "img1" 40 || return 0
  sleep 3
  k ":$" Enter
  nv_sync || return 0
  sleep 3
  vk_snap $name last || return 0
  vk_quit $name
  n1="$(ic_images $name last)"
  if [ "$n1" -ge 1 ] 2>/dev/null && [ "$n1" -le 6 ]; then echo "ok lazy budget: $n1 images held under a budget of six"
  else fail_later "image lazyb: $n1 images held under a budget for six"; fi
  ic_uploads $name --deletes-min 1
  "$VKPY" -I -B - "$WORK/rec_$name" last "$ROOT/tests/lib" <<'PY' || fail_later "image lazyb: the terminal holds more than the budget (checks above)"
import sys
sys.path.insert(0, sys.argv[3])
from vkitty.recording import Recording
snap = Recording.load(sys.argv[1]).snapshot(at=sys.argv[2])
n = len(snap.images)
held = sum(v.width * v.height * 4 for v in snap.images.values())
print("lazyb: %d images, %d bytes in the terminal at the end (budget 0.8 of 10 MB = %d)" % (n, held, int(0.8 * 10 * 1024 * 1024)))
sys.exit(0 if held <= 0.8 * 10 * 1024 * 1024 else 1)
PY
}

# ------------------------------------------------------------- 9 narrow ---

case_9() {
  VK_RAN=$((VK_RAN + 1))
  local name=nar mc big="$WORK/big_2400x1800.png"
  "$VKPY" -I -B - "$big" <<'PY' || { fail_later "image: cannot make the big PNG"; return 0; }
import os
import random
import sys

import numpy as np
from PIL import Image, ImageDraw

rng = np.random.default_rng(7)
w, h = 2400, 1800
yy, xx = np.mgrid[0:h, 0:w]
base = np.stack([60 + 120 * xx / w, 70 + 100 * yy / h, 160 - 90 * xx / w], axis=-1)
im = Image.fromarray(base.astype(np.uint8))
d = ImageDraw.Draw(im)
d.ellipse((300, 250, 1500, 1350), fill=(200, 60, 50))
d.rectangle((1400, 900, 2250, 1650), fill=(40, 160, 90))
d.line((0, 0, w, h), fill=(255, 255, 255), width=14)
arr = np.asarray(im).astype(np.int16)
noise = rng.integers(-20, 21, size=(h, w, 1)).astype(np.int16)    # one value for the three channels
Image.fromarray(np.clip(arr + noise, 0, 255).astype(np.uint8)).save(sys.argv[1], "PNG", compress_level=6)
print("big png: %d bytes" % os.path.getsize(sys.argv[1]))
PY
  ic_nb "$WORK/nb_nar.ipynb" "png=$big" || return 0
  # 42 columns, 33 of them the room the output rows have beside their frame
  VK_COLS=42
  ic_init
  ic_open $name "$WORK/nb_nar.ipynb" "img1" 40 || return 0
  vk_snap $name open || return 0
  ic_state $name || return 0
  mc="$(ic_get $name 'max(d["max_cols"])')"
  [ "$mc" = 33 ] || fail_later "image $name: the outputs were given $mc columns, 33 expected in a 42-column pane"
  vk_quit $name
  VK_COLS=160
  ic_place $name open "$big" --max-cols "$mc"
  ic_uploads $name --medium s --max-wire 199 --once --count 1
  ic_one_writer $name
}

# ------------------------------------------------- 11 two_and_wrapped ---

case_11() {
  VK_RAN=$((VK_RAN + 1))
  local name=two mc
  ic_nb "$WORK/nb_two.ipynb" "png=$IMG/plot.png+png=$IMG/wide.png" "png=$IMG/plot.png@wrap" "png=$IMG/tall.png@lines" || return 0
  ic_init
  ic_open $name "$WORK/nb_two.ipynb" "img1" 40 || return 0
  ic_wait_up $name 2 30
  vk_snap $name two || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  ic_place $name two "$IMG/plot.png" --max-cols "$mc" --nth 0
  ic_place $name two "$IMG/wide.png" --max-cols "$mc" --nth 1
  ic_goto $name "# img2" wrapped || return 0
  ic_place $name wrapped "$IMG/plot.png" --max-cols "$mc"
  ic_goto $name "# img3" lines || return 0
  ic_place $name lines "$IMG/tall.png" --max-cols "$mc"
  vk_quit $name
  ic_one_writer $name
}

# --------------------------------------------------------- 12 tmux_grid ---

case_12() {
  VK_RAN=$((VK_RAN + 1))
  local name=grid i dims mark marker grid_want
  ic_nb "$WORK/nb_grid.ipynb" "png=$IMG/plot.png" "png=$IMG/wide.png" "png=$IMG/tall.png" || return 0
  # (no terminal behind the pane answers the questions, and no answer within the timeout means text mode: the case is
  # about the grid of placeholders the cell gives, so the medium is taken by hand, as a terminal that took direct. Nor does
  # one answer the status request that follows each piece of an upload when it is wrapped for it: the raw one, which tmux
  # answers itself, is what goes, as it would after the editor had waited 3 s for the wrapped one)
  ic_init "" 'local I = require("jupynvim.notebook.image"); vim.api.nvim_create_autocmd("UIEnter", { once = true, callback = function() I.set_medium("direct"); I._registry.up.raw = true end })'
  # no relay and no terminal behind the pane: tmux's own cell, 16 x 32 pixels, is what the editor reads
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "cd $WORK && XDG_STATE_HOME=$WORK/state nvim -u $WORK/img_init.lua $WORK/nb_grid.ipynb" Enter
  vk_wait_text "img1" 25 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: the notebook did not show within 25 s"; return 0; }
  nv_sync || return 0
  i=0
  for spec in "plot|# img1|40x15" "wide|# img2|75x10" "tall|# img3|19x38"; do
    i=$((i + 1))
    IFS='|' read -r mark marker grid_want <<EOF_SPEC
$spec
EOF_SPEC
    tmux send-keys -t "$S" ":lua __goto('$marker')" Enter
    nv_sync || return 0
    vk_wait_placeholders 30 || { fail_later "image $name: no placeholder for $mark within 30 s"; return 0; }
    sleep 1.5
    tmux capture-pane -t "=$S:" -p > "$WORK/grid_$mark.txt"
    # (the answer goes through a file, not $(...): bash 3.2, the /bin/bash of macOS, reads the quotes of a here-document
    # inside a command substitution, and the apostrophe of the comment below would leave the whole script unparsed)
    "$VKPY" -I -B - "$WORK/grid_$mark.txt" > "$WORK/grid_$mark.dims" <<'PY'
import sys
# the first picture on the screen: the first run of rows that hold placeholder cells (the next cell's picture
# may start below it, after a gap)
block = []
for line in open(sys.argv[1], encoding="utf-8").read().split("\n"):
    if "\U0010eeee" in line:
        block.append(line)
    elif block:
        break
widths = {sum(1 for ch in line if ch == "\U0010eeee") for line in block}
print("%sx%d" % (widths.pop() if len(widths) == 1 else "mixed", len(block)))
PY
    dims="$(cat "$WORK/grid_$mark.dims")"
    if [ "$dims" = "$grid_want" ]; then echo "ok tmux grid $mark: $dims placeholder cells (ceil(w/16) x ceil(h/32))"
    else fail_later "image $name: the $mark picture shows a $dims grid in capture-pane, $grid_want expected"; fi
  done
  k ":qa!" Enter
  jnv_wait_nvim_exit 15 || fail_later "image $name: nvim did not quit"
  stop_session
}

# ------------------------------------------------------------ 14 local011 ---

# ic_with_011 CMD...: the command with Neovim 0.11.5 first on PATH; SKIP when this run has none
ic_with_011() {
  local d old="$PATH"
  d="$(ic_nvim_0115_dir)"
  if [ -z "$d" ]; then
    echo "SKIP image screen $1: no Neovim 0.11.5 (JNV_NVIM_0115 names its folder)"
    return 0
  fi
  PATH="$d:$PATH"
  echo "note $1: $(nvim --version | head -1)"
  "$@"
  PATH="$old"
}

case_14() {
  VK_RAN=$((VK_RAN + 1))
  ic_with_011 ic_local loc011
}

# ------------------------------------------------------------- 16 scale2 ---

case_16() {
  VK_RAN=$((VK_RAN + 1))
  local name=sc2 mc
  ic_nb "$WORK/nb_sc2.ipynb" "png=$IMG/plot.png" "png=$IMG/plot.png@meta=320,240" || return 0
  ic_init ", image_scale = 2"
  ic_open $name "$WORK/nb_sc2.ipynb" "img1" 40 || return 0
  vk_snap $name plain || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  [ "$(ic_get $name 'd["stats"]["scale"]')" = 2 ] || fail_later "image $name: the library's scale is $(ic_get $name 'd["stats"]["scale"]'), 2 expected"
  ic_place $name plain "$IMG/plot.png" --max-cols "$mc" --scale 2
  ic_goto $name "# img2" retina || return 0
  ic_place $name retina "$IMG/plot.png" --max-cols "$mc" --scale 2 --meta 320,240
  vk_quit $name
  ic_uploads $name --medium s --max-wire 199 --once --count 2
  ic_one_writer $name
}

# ------------------------------------------------------------- 10 leak7 ---

case_10() {
  VK_RAN=$((VK_RAN + 1))
  local name=leak n i
  "$VKPY" -I -B - "$WORK" <<'PY' || { fail_later "image: cannot make the pictures of leak7"; return 0; }
import sys
from PIL import Image, ImageDraw

for i, rgb in enumerate([(200, 40, 40), (40, 160, 70), (40, 80, 200), (210, 170, 30)], 1):
    im = Image.new("RGB", (130, 66), rgb)
    ImageDraw.Draw(im).rectangle((10 * i, 10, 10 * i + 40, 50), fill=(255, 255, 255))
    im.save("%s/leak_%d.png" % (sys.argv[1], i))
PY
  ic_nb "$WORK/nb_leak.ipynb" "png=$WORK/leak_1.png" "png=$WORK/leak_2.png" "png=$WORK/leak_3.png" "png=$WORK/leak_4.png" || return 0
  printf 'the other buffer\n' > "$WORK/other.txt"
  ic_init
  ic_open $name "$WORK/nb_leak.ipynb $WORK/other.txt" "img1" 40 || return 0
  ic_wait_up $name 4 30
  vk_snap $name s0 || return 0
  # the output of the first cell is cleared
  tmux send-keys -t "$S" ":lua __goto('# img1'); require('jupynvim').clear_cell_output(0)" Enter
  nv_sync || return 0
  sleep 2
  vk_snap $name s1 || return 0
  # the second cell is deleted
  tmux send-keys -t "$S" ":lua __goto('# img2'); require('jupynvim').delete_cell(0)" Enter
  nv_sync || return 0
  sleep 2
  vk_snap $name s2 || return 0
  # another buffer takes the window
  tmux send-keys -t "$S" ":b other.txt" Enter
  nv_sync || return 0
  sleep 2
  vk_snap $name s3 || return 0
  if tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xf4\x8e\xbb\xae')"; then
    fail_later "image $name: a placeholder is on the screen after :b other"
  else
    echo "ok $name: no placeholder on the screen after :b other"
  fi
  # the notebook's buffer is wiped
  tmux send-keys -t "$S" ":b nb_leak" Enter
  nv_sync || return 0
  sleep 1
  tmux send-keys -t "$S" ":bwipeout!" Enter
  nv_sync || return 0
  sleep 2
  vk_snap $name s4 || return 0
  if tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xf4\x8e\xbb\xae')"; then
    fail_later "image $name: a placeholder is on the screen after :bwipeout"
  else
    echo "ok $name: no placeholder on the screen after :bwipeout"
  fi
  vk_quit $name
  # the pictures on the screen after each step: four, then three, then two, then none (another buffer, then a
  # wiped one); the terminal holds what the notebook still can show (a deleted cell's picture stays for an undo)
  # and, once the buffer is wiped, nothing
  ic_uploads $name s0 --placements 4 --images 4 --count 4
  ic_uploads $name s1 --placements 3 --images 3
  ic_uploads $name s2 --placements 2 --images 3
  ic_uploads $name s3 --placements 0 --images 3
  ic_uploads $name s4 --placements 0 --images 0 --deletes-min 4
}

# ------------------------------------------------------ 15 cells_leftover ---

case_15() {
  VK_RAN=$((VK_RAN + 1))
  local name=lo mc cells
  "$VKPY" -I -B - "$IMG" "$WORK" <<'PY' || { fail_later "image: cannot make the picture of cells_leftover"; return 0; }
import sys
from PIL import Image

# 160 x 100 pixels: four rows of cells of 33 pixels, three of 35 (the cell a window of 12 rows with 30 leftover
# pixels would give by floor(pixels / rows))
Image.open(sys.argv[1] + "/plot.png").convert("RGB").resize((160, 100)).save(sys.argv[2] + "/leftover.png")
PY
  ic_nb "$WORK/nb_lo.ipynb" "png=$WORK/leftover.png" || return 0
  rm -rf "$WORK/state"
  ic_init
  # a terminal that reports the grid plus 9 pixels across and 30 down, as Ghostty does with its padding
  VK_RELAY_ARGS="--leftover 9,30"
  ic_open $name "$WORK/nb_lo.ipynb" "img1" 40 || return 0
  vk_snap $name r50 || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  cells="$(ic_get $name '"%dx%d" % (d["stats"]["cell_w"], d["stats"]["cell_h"])')"
  [ "$cells" = "13x33" ] && echo "ok $name: the cell is $cells at 50 rows" || fail_later "image $name: the cell is $cells at 50 rows, 13x33 expected"
  # the window loses 38 rows: 12 rows * 33 + 30 pixels / 12 rows = 35.5, and the cell stays 33
  tmux resize-window -t "$S" -x 160 -y 12
  sleep 2
  nv_sync || return 0
  ic_goto $name "# img1" r12 || return 0
  ic_state ${name}_r12 || return 0
  cells="$(ic_get ${name}_r12 '"%dx%d" % (d["stats"]["cell_w"], d["stats"]["cell_h"])')"
  [ "$cells" = "13x33" ] && echo "ok $name: the cell is $cells after the resize to 12 rows" || fail_later "image $name: the cell is $cells after the resize to 12 rows, 13x33 expected"
  vk_quit $name
  ic_place $name r50 "$WORK/leftover.png" --max-cols "$mc"
  ic_place $name r12 "$WORK/leftover.png" --max-cols "$mc"
  # a new session of 12 rows reads what the first one learned
  [ -s "$WORK/state/nvim/jupynvim/cells.json" ] && echo "ok $name: the first session left cells.json" || fail_later "image $name: no cells.json after the first session"
  VK_ROWS=12
  name=lo2
  ic_open $name "$WORK/nb_lo.ipynb" "img1" 40 || return 0
  vk_snap $name fresh || return 0
  ic_state $name || return 0
  cells="$(ic_get $name '"%dx%d" % (d["stats"]["cell_w"], d["stats"]["cell_h"])')"
  [ "$cells" = "13x33" ] && echo "ok $name: the cell is $cells in a fresh 12-row session" || fail_later "image $name: the cell is $cells in a fresh 12-row session, 13x33 expected"
  vk_quit $name
  VK_ROWS=50
  VK_RELAY_ARGS=""
  ic_place $name fresh "$WORK/leftover.png" --max-cols "$mc"
}

# ------------------------------------------------------------ 17 anim_big ---

case_17() {
  VK_RAN=$((VK_RAN + 1))
  local gif="$WORK/big_150.gif"
  "$VKPY" -I -B "$ICDIR/make_gif.py" "$gif" 640 480 150 4 || { fail_later "image: make_gif.py could not make the 150-frame GIF"; return 0; }
  ic_anim_nb "$WORK/nb_big.ipynb" "$gif" || return 0
  ic_anim_flow animbig "$WORK/nb_big.ipynb" 150 100 --images 150
}

# --------------------------------------------------------------- 18 noxtv ---

# ic_quit_within NAME MS: :qa! typed now; nvim is gone within MS milliseconds (the last byte it wrote, to the mark
# taken as the keys were sent)
ic_quit_within() {
  local name="$1" ms="$2"
  vk_mark "$name" quit0 || return 1
  tmux send-keys -t "$S" ":qa!" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 30 || fail_later "image $name: the recording did not finish within 30 s of :qa!"
  stop_session
  ic_timed "$name: nvim quits within $ms ms of :qa!" "image $name: nvim did not quit within $ms ms of :qa!" \
    "$VKPY" -I -B - "$WORK/rec_$name" "$ms" "$ROOT/tests/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[3])
from vkitty.recording import Recording
rec = Recording.load(sys.argv[1])
t_mark = rec.events[rec.marks["quit0"]]["t"]
t_last = max(ev["t"] for ev in rec.events if ev.get("e") == "data" and ev.get("ch") == "tui")
gap = (t_last - t_mark) * 1000.0
print("quit: the last byte of nvim came %.0f ms after :qa! (within %s ms expected)" % (gap, sys.argv[2]))
sys.exit(0 if gap <= float(sys.argv[2]) else 1)
PY
}

ic_has_half_block() { tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xe2\x96\x80')"; }

case_18() {
  VK_RAN=$((VK_RAN + 1))
  local name=nox i n
  ic_anim_nb "$WORK/nb_nox.ipynb" "$IMG/anim.gif" || return 0
  ic_init
  # a Kitty terminal that answers DSR and not XTVERSION: tmux answers both, so the link in front of the relay
  # (tests/lib/stream/tty_relay.py) takes the XTVERSION answers away
  VK_OUTER="$VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --drop-xtversion --"
  VK_RELAY_ARGS="--respond ghostty-noxtv --no-shm --no-file"
  vk_launch $name "$WORK/nb_nox.ipynb" 0
  vk_wait_text "img1" 25 || { fail_later "image $name: the notebook did not show within 25 s"; return 0; }
  vk_wait_placeholders 60 || { fail_later "image $name: no placeholder within 60 s"; return 0; }
  vk_mark $name open0 || return 0
  sleep 12
  vk_mark $name play1 || return 0
  nv_sync || return 0
  ic_state $name || return 0
  n="$(ic_get $name 'len(d["anims"])')"
  [ "$n" -ge 1 ] 2>/dev/null || fail_later "image $name: no animation is up after 12 s"
  ic_quit_within $name 500
  VK_OUTER=""
  VK_RELAY_ARGS=""
  ic_timed "$name: the GIF starts within 2 s of the open" "image $name: the GIF did not start within 2 s of the open (checks.py anim)" \
    "$VKPY" -I -B "$VK/checks.py" anim "$WORK/rec_$name" --from open0 --to play1 --first-change-max-ms 2000 --changes-min 50
  # no answer to XTVERSION was recorded as the terminal's: the model never gave one and the link took tmux's away
  # a terminal with no graphics that answers nothing about pictures (--respond plain, no XTVERSION answer either) and
  # that the environment does not name: the question is asked once (three a=q, at most one XTVERSION request), and
  # when nothing confirms within 1500 ms it is text mode, with no graphics command after the questions ("No answer
  # within the timeout means no graphics: text mode")
  name=plain
  VK_RELAY_ARGS="--respond plain"
  VK_ENV_OPTS="-u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR"
  vk_launch $name "$WORK/nb_nox.ipynb" 0
  vk_wait_text "img1" 25 || { fail_later "image $name: the notebook did not show within 25 s"; return 0; }
  _jnv_poll 40 ic_has_half_block \
    || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: no half block on the screen within 40 s"; return 0; }
  sleep 5
  vk_mark $name play1 || return 0
  if tmux capture-pane -t "=$S:" -p | grep -q "$(printf '\xf4\x8e\xbb\xae')"; then fail_later "image $name: a placeholder cell in text mode"; fi
  ic_quit_within $name 500
  VK_RELAY_ARGS=""
  VK_ENV_OPTS=""
  "$VKPY" -I -B - "$WORK/rec_$name" "$ROOT/tests/lib" <<'PY' || fail_later "image $name: the editor wrote more than the one question in text mode"
import re
import sys
sys.path.insert(0, sys.argv[2])
from vkitty.recording import Recording
rec = Recording.load(sys.argv[1])
raw = rec._data["tui"]
# what the editor wrote before :qa! (the drain at quit asks the terminal once more, as it always did)
idx = rec.marks["quit0"]
cut = sum(ev["n"] for ev in rec.events[:idx] if ev.get("e") == "data" and ev.get("ch") == "tui")
raw = raw[:cut]
xt = len(re.findall(rb"\x1b\[>0?q", raw))
cmds = [m.group(1).decode("ascii", "replace") for m in re.finditer(rb"\x1b_G([^;\x1b]*)", raw)]
kinds = ["q" if re.search(r"(^|,)a=q(,|$)", k) else "other" for k in cmds]
print("text mode: %d graphics commands %s, %d XTVERSION requests in %d bytes" % (len(cmds), kinds, xt, len(raw)))
# the question once: three a=q and at most one XTVERSION request, and no other graphics command at all
sys.exit(0 if kinds == ["q", "q", "q"] and xt <= 1 else 1)
PY
}

# ------------------------------------------------------------- 19 scheme ---

case_19() {
  VK_RAN=$((VK_RAN + 1))
  local name=sch mc
  mkdir -p "$WORK/rtp/colors"
  cat > "$WORK/rtp/colors/jnvdark.lua" <<'LUA'
vim.cmd("hi clear")
vim.o.background = "dark"
vim.g.colors_name = "jnvdark"
vim.api.nvim_set_hl(0, "Normal", { bg = "#222436", fg = "#c8d3f5" })
LUA
  cat > "$WORK/rtp/colors/jnvlight.lua" <<'LUA'
vim.cmd("hi clear")
vim.o.background = "light"
vim.g.colors_name = "jnvlight"
vim.api.nvim_set_hl(0, "Normal", { bg = "#ffffff", fg = "#24292f" })
LUA
  cat > "$WORK/adaptive.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg" width="200" height="120"><style>.t{fill:#24292f}@media (prefers-color-scheme: dark){.t{fill:#e6edf3}}</style><rect class="t" width="200" height="120"/></svg>
SVG
  "$VKPY" -I -B - "$WORK" <<'PY' || { fail_later "image: cannot make the references of scheme"; return 0; }
import sys
from PIL import Image

Image.new("RGB", (200, 120), (0xe6, 0xed, 0xf3)).save(sys.argv[1] + "/scheme_dark.png")
Image.new("RGB", (200, 120), (0x24, 0x29, 0x2f)).save(sys.argv[1] + "/scheme_light.png")
PY
  ic_nb "$WORK/nb_sch.ipynb" "svg=$WORK/adaptive.svg" "png=$IMG/plot.png" || return 0
  ic_init "" "vim.opt.runtimepath:prepend('$WORK/rtp'); vim.cmd('colorscheme jnvdark')"
  ic_open $name "$WORK/nb_sch.ipynb" "img1" 40 || return 0
  ic_wait_up $name 2 30
  vk_snap $name dark || return 0
  ic_state $name || return 0
  mc="$(ic_max_cols $name)" || return 0
  [ "$(ic_get $name 'd["stats"]["scheme"]')" = dark ] || fail_later "image $name: the library's scheme is not dark under jnvdark"
  tmux send-keys -t "$S" ":colorscheme jnvlight" Enter
  nv_sync || return 0
  sleep 3
  vk_snap $name light || return 0
  ic_state ${name}_l || return 0
  [ "$(ic_get ${name}_l 'd["stats"]["scheme"]')" = light ] || fail_later "image $name: the library's scheme is not light under jnvlight"
  tmux send-keys -t "$S" ":colorscheme jnvdark" Enter
  nv_sync || return 0
  sleep 3
  vk_snap $name dark2 || return 0
  vk_quit $name
  ic_place $name dark "$WORK/scheme_dark.png" --max-cols "$mc" --nth 0
  ic_place $name dark "$IMG/plot.png" --max-cols "$mc" --nth 1
  ic_place $name light "$WORK/scheme_light.png" --max-cols "$mc" --nth 0
  ic_place $name light "$IMG/plot.png" --max-cols "$mc" --nth 1
  ic_place $name dark2 "$WORK/scheme_dark.png" --max-cols "$mc" --nth 0
  ic_place $name dark2 "$IMG/plot.png" --max-cols "$mc" --nth 1
  # the SVG is drawn again once for each switch, the PNG never: two transmissions, then one more at each switch
  ic_uploads $name dark --transmissions 2
  ic_uploads $name light --transmissions 3
  ic_uploads $name dark2 --transmissions 4
  # every placeholder cell of the PNG's rows carries its image id as its colour on the screen
  ic_ids_in_capture $name dark
  ic_ids_in_capture $name light
  ic_ids_in_capture $name dark2
}

# ic_ids_in_capture NAME MARK: every placeholder cell of the second picture on the screen at the mark carries the
# image id of that picture as its 38;2;R;G;B in the tmux capture of the same moment
ic_ids_in_capture() {
  "$VKPY" -I -B - "$WORK/rec_$1" "$2" "$WORK/cap_${1}_$2.ansi" "$ROOT/tests/lib" <<'PY' || fail_later "image $1 $2: a placeholder cell of the PNG does not carry its image id in capture-pane"
import re
import sys
sys.path.insert(0, sys.argv[4])
from vkitty.recording import Recording
from vkitty.checks import _placements
rec = Recording.load(sys.argv[1])
snap = rec.snapshot(at=sys.argv[2])
image_id, runs = _placements(snap)[1][:2]
want = "38;2;%d;%d;%d" % ((image_id >> 16) & 255, (image_id >> 8) & 255, image_id & 255)
rows = [v["y"] for v in runs]
cap = open(sys.argv[3], encoding="utf-8").read().split("\n")
bad = 0
n = 0
for y in sorted(set(rows)):
    line = cap[y]
    for m in re.finditer("\x1b\\[([0-9;]*)m|\U0010eeee", line):
        pass
    # the colour in force at each placeholder cell
    fg = None
    pos = 0
    for tok in re.finditer(r"\x1b\[([0-9;]*)m|\U0010eeee", line):
        if tok.group(0) == "\U0010eeee":
            n += 1
            if fg != want:
                bad += 1
        else:
            params = tok.group(1)
            m = re.search(r"38;2;\d+;\d+;\d+", params)
            if m:
                fg = m.group(0)
            elif params in ("", "0") or params.startswith("0;"):
                fg = None
print("capture: %d placeholder cells of image %d, %d without %s" % (n, image_id, bad, want))
sys.exit(0 if n > 0 and bad == 0 else 1)
PY
}

# ---------------------------------------------------------- 20 local_file ---

# ic_file_run NAME PROFILE: plot.png, wide.png and anim.gif to a terminal that reads no shared memory
ic_file_run() {
  local name="$1" profile="$2" mc left
  [ "${#TMPDIR}" -le 100 ] || { fail_later "image $name: TMPDIR is ${#TMPDIR} bytes, over the 100 the file medium's budget is measured with"; return 1; }
  echo "note $name: TMPDIR is ${#TMPDIR} bytes, profile $profile"
  # (the GIF is the fourth cell, a screenful of text below the pictures, so that the first two are on a still screen)
  ic_nb "$WORK/nb_$name.ipynb" "png=$IMG/plot.png" "png=$IMG/wide.png" "text=70" "gif=$IMG/anim.gif" || return 1
  ic_init
  VK_RELAY_ARGS="--no-shm --profile $profile"
  ic_open $name "$WORK/nb_$name.ipynb" "img1" 40 || return 1
  vk_snap $name plot || return 1
  ic_state $name || return 1
  ic_clean $name
  mc="$(ic_max_cols $name)" || return 1
  ic_goto $name "# img2" wide || return 1
  tmux send-keys -t "$S" ":lua __goto('# img4')" Enter
  nv_sync || return 1
  local i n=0
  for i in $(seq 1 60); do
    ic_state $name || return 1
    n="$(ic_get $name 'len(d["anims"])')"
    [ "$n" -ge 1 ] 2>/dev/null && break
    sleep 1
  done
  [ "$n" -ge 1 ] 2>/dev/null || { fail_later "image $name: the GIF is not up after 60 s"; return 1; }
  # 15 s after the last upload nothing of the library is left in $TMPDIR (the terminal removed each file it read)
  sleep 15
  vk_mark $name gif || return 1
  left="$(ls "$TMPDIR" 2>/dev/null | grep -c '^tty-graphics-protocol-jnv')"
  if [ "$left" = 0 ]; then echo "ok $name: no tty-graphics-protocol-jnv file in \$TMPDIR 15 s after the last upload"
  else fail_later "image $name: $left files in \$TMPDIR 15 s after the last upload"; fi
  vk_quit $name
  VK_RELAY_ARGS=""
  ic_place $name plot "$IMG/plot.png" --max-cols "$mc"
  ic_place $name wide "$IMG/wide.png" --max-cols "$mc"
  ic_uploads $name --medium t --once --count 18 --transmissions 18 --max-wire 199 --key-absent S --key-absent O \
    --paths-under "$TMPDIR" --file-medium --left-tmpdir "$TMPDIR"
  ic_one_writer $name
}

case_20() {
  VK_RAN=$((VK_RAN + 1))
  ic_file_run lf1 ghostty-1.4.0
  ic_file_run lf2 ghostty-1.3.1
  ic_file_run lf3 kitty
}

# the plot of case 20 on Neovim 0.11.5, which hands over no answers: the file's removal confirms the medium
ic_file011() {
  local name=lf011 mc
  [ "${#TMPDIR}" -le 100 ] || { fail_later "image $name: TMPDIR is ${#TMPDIR} bytes"; return 1; }
  ic_nb "$WORK/nb_$name.ipynb" "png=$IMG/plot.png" || return 1
  ic_init
  VK_RELAY_ARGS="--no-shm"
  ic_open $name "$WORK/nb_$name.ipynb" "img1" 40 || return 1
  vk_snap $name plot || return 1
  ic_state $name || return 1
  ic_clean $name
  mc="$(ic_max_cols $name)" || return 1
  vk_quit $name
  VK_RELAY_ARGS=""
  ic_place $name plot "$IMG/plot.png" --max-cols "$mc"
  ic_uploads $name --medium t --once --count 1 --transmissions 1 --max-wire 199 --key-absent S --key-absent O \
    --paths-under "$TMPDIR" --file-medium --left-tmpdir "$TMPDIR" --send-within-ms 1500
}

case_21() {
  VK_RAN=$((VK_RAN + 1))
  ic_with_011 ic_file011
}

# ------------------------------------------------------------ 13 refg_slow ---

# ic_shell_launch NAME: an interactive bash under the relay, over a link that carries 60 KB/s to a terminal that reads
# direct uploads only (as over ssh): nvim is a job of that shell, so that CTRL-Z and fg are the shell's
ic_shell_launch() {
  local name="$1" script="$WORK/launch_$1.sh"
  printf '%s\n' "cd $WORK && $VKPY -I $VK/relay.py --rec $WORK/rec_$name --ctl $WORK/ctl_$name --respond ghostty --no-shm --no-file -- $VKPY -I -B $ROOT/tests/lib/stream/tty_relay.py --out-rate 60 -- env PS1='JNVSH> ' bash --norc --noprofile -i" > "$script"
  stop_session
  tmux new-session -d -s "$S" -x 160 -y 50
  tmux send-keys -t "$S" "sh $script" Enter
}

_ic_shell_stopped() { tmux capture-pane -t "=$S:" -p | grep -q "Stopped"; }

case_13() {
  VK_RAN=$((VK_RAN + 1))
  local name=refg i n0 n1 mc
  ic_numbered_nb "$WORK/nb_refg.ipynb" 20 || return 0
  ic_init
  ic_shell_launch $name
  vk_wait_text "JNVSH>" 20 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: the shell did not start"; return 0; }
  tmux send-keys -t "$S" "XDG_STATE_HOME=$WORK/state nvim -u $WORK/img_init.lua $WORK/nb_refg.ipynb" Enter
  vk_wait_text "img1" 30 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: the notebook did not show"; return 0; }
  vk_wait_placeholders 90 || { fail_later "image $name: no placeholder within 90 s over the slow link"; return 0; }
  nv_sync || return 0
  # the pictures in view and near arrive at 60 KB/s: wait until the count stops growing
  n0=-1
  for i in $(seq 1 60); do
    sleep 2
    ic_state $name || return 0
    n1="$(ic_up_count $name)"
    if [ -z "$n1" ]; then fail_later "image $name: the library counts no images"; sleep 40; break; fi
    [ "$n1" = "$n0" ] && [ "$n1" -ge 2 ] && break
    n0="$n1"
  done
  mc="$(ic_max_cols $name)" || return 0
  vk_mark $name susp0 || return 0
  tmux send-keys -t "$S" C-z
  _jnv_poll 20 _ic_shell_stopped || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: nvim did not stop on CTRL-Z"; return 0; }
  sleep 4
  vk_mark $name fg0 || return 0
  tmux send-keys -t "$S" "fg" Enter
  vk_wait_text "img1" 30 || { fail_later "image $name: the notebook did not come back after fg"; return 0; }
  # the same wait: the images nvim sends again arrive at 60 KB/s
  sleep 3
  n1=-1
  local sent=-1
  for i in $(seq 1 60); do
    sleep 2
    tmux send-keys -t "$S" ":lua __state('$name')" Enter
    nv_sync || return 0
    _jnv_poll 10 test -s "$WORK/state_$name.json"
    n1="$(ic_up_count $name)"
    if [ -z "$n1" ]; then sleep 40; break; fi
    [ "$n1" = "$sent" ] && break
    sent="$n1"
  done
  vk_mark $name fg1 || return 0
  # the rest when they come near: the end of the notebook
  tmux send-keys -t "$S" ":$" Enter
  nv_sync || return 0
  sleep 20
  vk_mark $name end0 || return 0
  tmux send-keys -t "$S" ":lua __state('$name')" Enter
  nv_sync || return 0
  ic_state $name || return 0
  tmux send-keys -t "$S" ":qa!" Enter
  vk_wait_text "JNVSH>" 30 || true
  tmux send-keys -t "$S" "exit" Enter
  jnv_wait_file_eq "$WORK/rec_$name/done" done 60 || fail_later "image $name: the recording did not finish"
  stop_session
  ic_keep $name
  # the pictures in view and near arrived at the open: the images the terminal held when nvim stopped
  n0="$(ic_images $name susp0)"
  echo "note refg: $n0 of 20 images in the terminal before the suspend, $(ic_images $name fg1) after fg"
  if [ "$n0" -ge 2 ] 2>/dev/null && [ "$n0" -le 15 ]; then :
  else fail_later "image $name: $n0 of 20 images in the terminal at the open, from 2 to 15 expected"; n0=15; fi
  # nothing in the terminal's way while nvim is suspended
  "$VKPY" -I -B "$VK/checks.py" anim "$WORK/rec_$name" --from susp0 --to fg0 --apc-bytes-max 0 \
    || fail_later "image $name: bytes of graphics came while nvim was suspended"
  # after fg: the pictures in view and near are sent again, each followed by its status request, not all of them
  ic_uploads $name fg1 --since fg0 --dsr-after-each --commands-min 1 --commands-max "$((n0 + 2))" --medium d
  # and the ones at the end came when they were scrolled to
  ic_uploads $name end0 --since fg1 --dsr-after-each --commands-min 1 --commands-max 15 --medium d
  ic_place $name end0 "$WORK/lazy_last.png" --max-cols "$mc" --nth -1
}

# ------------------------------------------------------------ 23 cold_rows ---

# ic_cold_rows NAME: from the recording of NAME, the screen row of cell 2's first source line ("# cell 2") in the
# first frame that shows the notebook's text and in the frame 1 s later, as "FIRST LATER" (-1: not on the screen).
# A frame is what the terminal shows once a burst of the editor's output is in: the first one with the notebook's
# text ends at the first pause of 10 ms or more after it (one redraw can reach the terminal in several reads)
ic_cold_rows() {
  "$VKPY" -I -B - "$ROOT/tests/lib" "$WORK/rec_$1" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from vkitty.recording import Recording

rec = Recording.load(sys.argv[2])
term = rec._terminal()


def row_of(text):
    for i, r in enumerate(term.active.grid):
        if text in "".join(r.text):
            return i
    return -1


first = None
t_text = t_last = None
for ev in rec.events:
    kind = ev.get("e")
    if kind == "resize":
        term.resize(ev["cols"], ev["rows"])
        continue
    if kind != "data":
        continue
    if t_text is not None and first is None and ev["t"] - t_last >= 0.010 and not term.sync:
        first = row_of("# cell 2")
    if t_text is not None and ev["t"] > t_text + 1.0:
        break
    term.feed(rec._chunk(ev), ev["ch"], ev["t"])
    if ev["ch"] != "tui":
        continue
    t_last = ev["t"]
    if t_text is None and not term.sync and row_of("# cell 1") >= 0:
        t_text = ev["t"]
if t_text is not None and first is None:
    first = row_of("# cell 2")
later = row_of("# cell 2")
print("%s %s" % (-1 if first is None else first, later))
PY
}

# ic_cold_session NAME NB: a cold session of NB: its text, then its pictures and a settled screen, then :qa
ic_cold_session() {
  local name="$1" nb="$2"
  vk_launch "$name" "$nb" 0
  vk_wait_text "# cell 1" 25 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: the notebook did not show within 25 s"; return 1; }
  vk_wait_placeholders 30 || { tmux capture-pane -t "=$S:" -p >&2; fail_later "image $name: no placeholder within 30 s"; return 1; }
  sleep 2
  nv_sync || return 1
  vk_quit "$name"
}

# ic_cold_check NAME: cell 2 is where the first frame put it
ic_cold_check() {
  local rows first later
  rows="$(ic_cold_rows "$1")" || { fail_later "image $1: the recording could not be read"; return 0; }
  first="${rows% *}"; later="${rows#* }"
  if [ "$first" -ge 0 ] 2>/dev/null && [ "$first" = "$later" ]; then
    echo "ok $1: cell 2 starts on screen row $first in the first frame that shows the notebook and 1 s later"
  else
    fail_later "image $1: cell 2 starts on screen row $first in the first frame that shows the notebook and on row $later 1 s later (the rows above it changed after the first paint)"
  fi
}

case_23() {
  VK_RAN=$((VK_RAN + 1))
  "$VKPY" -I -B "$ICDIR/image_measure.py" nb-open "$WORK/nb_cold.ipynb" "$IMG" 40 plots a \
    || { fail_later "image cold_rows: cannot write the notebook of 40 plots"; return 0; }
  # the same plots after a markdown cell: the first frame draws it rendered, as it stays (a notebook opens in command
  # mode), not as the edit box of a cell being edited, which put every row below it one lower until the next render
  "$VKPY" -I -B -c '
import json, sys
nb = json.load(open(sys.argv[1]))
nb["cells"].insert(0, {"cell_type": "markdown", "id": "md0", "metadata": {},
  "source": ["# An analysis\n", "\n", "Some words of introduction to the plots below.\n", "\n", "- one\n", "- two"]})
json.dump(nb, open(sys.argv[2], "w"), indent=1)
' "$WORK/nb_cold.ipynb" "$WORK/nb_md.ipynb" || { fail_later "image cold_rows: cannot write the notebook with a markdown cell first"; return 0; }
  rm -rf "$WORK/state"
  # A: the default scale; it learns the terminal's cell (and, on macOS, the display's scale) into cells.json
  ic_init ', image_scale = "auto"'
  ic_cold_session cold_a "$WORK/nb_cold.ipynb" || return 0
  if grep -q '"w"' "$WORK/state/nvim/jupynvim/cells.json" 2>/dev/null; then
    echo "ok cold_a: the session left the terminal's cell in cells.json$(grep -q '"scale"' "$WORK/state/nvim/jupynvim/cells.json" && echo ', and the scale')"
  else
    fail_later "image cold_a: no cell in cells.json after the first session"
  fi
  # B: cold, the same scale
  ic_cold_session cold_b "$WORK/nb_cold.ipynb" || return 0
  ic_cold_check cold_b
  # B with a markdown cell first (60 rows: at the remembered scale the first plot, the markdown cell and the
  # first cell's top border leave cell 2 under the 50th row)
  VK_ROWS=60 ic_cold_session md_b "$WORK/nb_md.ipynb" || return 0
  ic_cold_check md_b
  # C: cold with image_scale = 1 and no session before it (no cells.json, nothing of the library's first open): the
  # terminal's cell is read at once from the editor's own terminal
  rm -rf "$WORK/state"
  ic_init
  ic_cold_session cold_c "$WORK/nb_cold.ipynb" || return 0
  ic_cold_check cold_c
  if grep -q '"w"' "$WORK/state/nvim/jupynvim/cells.json" 2>/dev/null; then
    echo "ok cold_c: it started with no cells.json and left the terminal's cell in it"
  else
    fail_later "image cold_c: no cell in cells.json after a session that started with none"
  fi
  # C with a markdown cell first
  rm -rf "$WORK/state"
  ic_init
  ic_cold_session md_c "$WORK/nb_md.ipynb" || return 0
  ic_cold_check md_c
  ic_keep cold_b
}

# ic_case_numbers NAME...: the cases named on the command line, by number, in IC_ARGS (run_cases takes numbers)
ic_case_numbers() {
  local a
  IC_ARGS=()
  for a in "$@"; do
    case "$a" in
      formats) a=1 ;; kernel_formats) a=2 ;; aspect) a=3 ;; local) a=4 ;; remote) a=5 ;; anim) a=6 ;;
      anim131) a=7 ;; lazy) a=8 ;; narrow) a=9 ;; leak7) a=10 ;; two_and_wrapped) a=11 ;; tmux_grid) a=12 ;;
      refg_slow) a=13 ;; local011) a=14 ;; cells_leftover) a=15 ;; scale2) a=16 ;; anim_big) a=17 ;;
      noxtv) a=18 ;; scheme) a=19 ;; local_file) a=20 ;; local_file011) a=21 ;; cold_rows) a=23 ;;
    esac
    IC_ARGS+=("$a")
  done
}

# (run_cases at the start of a line: tests/spec/suite/sections_spec.sh checks that every screen test split into blocks
# calls it there)
ic_case_numbers "$@"
run_cases ${IC_ARGS[@]+"${IC_ARGS[@]}"}
[ "$VK_RAN" -gt 0 ] || [ -n "${JNV_SHARD:-}" ] || fail_later "no case selected"
ic_finish "image screen"
