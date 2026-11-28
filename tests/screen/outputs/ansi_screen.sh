#!/usr/bin/env bash
# ANSI colors in outputs and the kernel's real language, on a real screen: nvim in a
# tmux pane (100x24 unless a case says otherwise), the real backend and kernels, #42.
#
#   bash tests/screen/outputs/ansi_screen.sh [case ...]       cases by name: 0 1 1b 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 osc4
#   ANSI_SCREEN_BEFORE=1 bash tests/screen/outputs/ansi_screen.sh 0   (a tree without the feature: S0's before state;
#                                                       case 13 has one too)
#   ANSI_ARTIFACTS=DIR bash tests/screen/outputs/ansi_screen.sh       (keeps the pictures and captures of every case)
#
# The setup is the one the reference renders (tests/fixtures/ansi/ansi_today.png and
# ansi_proposed.png) come from: termguicolors, the highlight groups of a Tokyo Night Storm
# look with a transparent background (tests/fixtures/ansi/user_look.json, written by
# make_user_look.sh), Normal's background #222436, the default statusline with its ruler,
# a treesitter highlighter on the notebook (the code's colors), and nvim on a terminal that
# answers OSC 4 with TokyoNight Moon's 16 colors (tests/lib/outputs/osc4_pty.py with
# tests/fixtures/ansi/tokyonight_moon.palette, between the pane and nvim), unless a case says
# otherwise. Every case but S0 sets output_color to #dce1f9, a
# hard output text color, so a case reads "the output color" the same on every colorscheme.
#
# Reads of the screen go through capture-pane -e: the capture is parsed into cells as the
# harness (tests/lib/vkitty) reads one, so "red is 38;2;255;117;127" is asked of the cell's
# style. Pictures are the harness's own renderer at 2x (cell 13x33, padding 4, Ghostty
# 1.4.0), compared with the reference renders by SSIM (T1: at least 0.97 over the picture and
# 0.93 in each 33 px row band).
#
#   osc4   the OSC 4 wrapper itself: Ghostty's answer, tmux 3.5a's index-less answer, a
#          question split across two writes, a color being set and a question for color 300
#          pass through, the log
#   0      S0 (AN-01) the demo notebook run: no ^[ and no ESC in the output; the picture
#          differs from the before render in the output row (ANSI_SCREEN_BEFORE=1: the
#          capture shows the escapes as ^[[31m... and the picture meets T1 against it)
#   1      S1 (AN-02) the demo's output in the terminal's colors, the footers Python
#   1b     S1b the same with termguicolors off: palette indices
#   2      S2 (AN-04) every form of SGR in a stream
#   3      S3 (AN-04) a traceback keeps IPython's colors
#   4      S4 saved colored outputs show their colors with no cell run, and nothing is
#          written when the library becomes ready (the changedtick after the open is the
#          same as with the library off)
#   5      S5 (AN-05) cursor movement, line erase, hyperlinks, charset and mode sequences
#          are removed, a carriage return overwrites
#   6      S6 a terminal that does not answer OSC 4: terminal_color_1, else VS Code's red
#   7      S7 tmux 3.5a's answer (no color number) for two colors, VS Code's for the rest
#   8      S8 (AN-06) the footer says Julia, R and Raw
#   9      S9 the undo file survives the library being on or off: a run's rows come from the
#          library, the reopened view's from the Lua builder, and u works (a second, saved
#          flow reads the Lua builder on both sides)
#   10     S10 a window of colored rows redraws within the budget
#   11     S11 exactly 16 OSC 4 questions, all after VimEnter, none without termguicolors
#   12     S12 a progress bar rewritten with \r keeps its color on every frame
#   13     S13 (AN-01) #42's own content: a saved IJulia DataFrame (the kernel's real text) shows
#          its bold and grey cells, no ^[ on the screen, the footer says Julia (no Julia needed)
#   14     S14 (AN-05) a cell that clears its own progress row leaves no row, run on the kernel,
#          saved, and with the library off
#   15     S15 backspaces and other control bytes show as nothing: 7-Zip's counter and pip's
#          spinner (real captures), a shell line on IPython's pty, a bell, run on the kernel,
#          saved, and with the library off
#   16     S16 a change of JupynvimAnsi<n> reaches the screen with nothing but the change: a
#          :hi by hand, a ColorScheme autocommand that runs after the plugin's; a 'background'
#          set to the value it has redefines nothing
set -u
source "$(dirname "$0")/../../lib/screen/screen_lib.sh"
source "$ROOT/tests/lib/vkitty/python.sh"
VKPY="$(jnv_vkitty_python)" || {
  echo "FAIL ansi screen: no python for the harness (numpy, Pillow with raqm and fontTools; tests/lib/vkitty/requirements.txt)"
  exit 1
}
FX="$ROOT/tests/fixtures/ansi"
PAL="$FX/tokyonight_moon.palette"
WRAP="$ROOT/tests/lib/outputs/osc4_pty.py"
BEFORE="${ANSI_SCREEN_BEFORE:-0}"
ART="${ANSI_ARTIFACTS:-}"
[ -z "$ART" ] || mkdir -p "$ART"
COLS=100
ROWS=24
OUTCOLOR="#dce1f9"

# ── the picture and style helpers (Python, on the harness python) ────────────
cat > "$WORK/capq.py" <<'PY'
"""capq.py CMD ...: questions about a tmux capture (capture-pane -p -e -N) and its picture."""
import argparse
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.environ["ANSI_ROOT"], "tests", "lib"))
from vkitty import style as _style  # noqa: E402
from vkitty.grid_tmux import parse_capture  # noqa: E402

BG = (0x22, 0x24, 0x36)
T1_FULL, T1_BAND = 0.97, 0.93


def snap_of(path, cols, rows):
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return parse_capture(fh.read(), cols, rows)


def row_chars(snap, y):
    """[(x, codepoint)] of row y: every codepoint with the cell it belongs to."""
    out = []
    for x, cell in enumerate(snap.cells[y]):
        if cell[2] == 0:
            continue
        for ch in cell[0]:
            out.append((x, ch))
    return out


def find_word(snap, word, nth=0, after=None, inside=None):
    """(y, [x of each non-blank character of word]) of the nth place word is found, rows in order
    (a negative nth counts from the last place).
    after: only rows below the first row that holds this text. inside: word must lie within the
    first place this longer phrase is found (word is looked up in the phrase)."""
    start_y = 0
    if after is not None:
        for y in range(snap.rows):
            if after in "".join(c for _, c in row_chars(snap, y)):
                start_y = y + 1
                break
        else:
            return None
    target = inside if inside is not None else word
    places = []
    for y in range(start_y, snap.rows):
        chars = row_chars(snap, y)
        text = "".join(c for _, c in chars)
        pos = text.find(target)
        while pos >= 0:
            places.append((y, chars, pos))
            pos = text.find(target, pos + 1)
    if not places or not -len(places) <= nth < len(places):
        return None
    y, chars, pos = places[nth]
    if inside is not None:
        off = target.find(word)
        if off < 0:
            return None
        pos += off
    return y, [chars[i][0] for i in range(pos, pos + len(word)) if chars[i][1] != " "]


def style_of(snap, y, x):
    return _style.style_to_dict(snap.styles[snap.cells[y][x][1]])


def _hex_rgb(v):
    return tuple(int(v[i:i + 2], 16) for i in (1, 3, 5))


def _color_val(v):
    if v == "none":
        return None
    if v.startswith("#"):
        return v.lower()
    return int(v)


def _one(d, key, op, val):
    got = d.get(key)
    if key in ("b", "d", "i", "r", "s", "o"):
        got = 1 if got else 0
        return got == int(val) if op == "=" else got != int(val)
    if key == "u":
        got = got if got is not None else "none"
        alts = val.split("|")
        return (got in alts) if op == "=" else (got not in alts)
    if op == "~":
        if not isinstance(got, str) or not got.startswith("#"):
            return False
        a, b = _hex_rgb(got), _hex_rgb(val)
        return all(abs(p - q) <= 1 for p, q in zip(a, b))
    want = _color_val(val)
    return got == want if op == "=" else got != want


def parse_spec(spec):
    for op in ("!=", "~", "="):
        if op in spec:
            key, val = spec.split(op, 1)
            return key, op, val
    raise SystemExit("bad spec %r" % spec)


def cmd_check(a):
    snap = snap_of(a.cap, a.cols, a.rows)
    found = find_word(snap, a.word, a.nth, a.after, a.inside)
    if found is None:
        print("FAIL %s: %r not on the screen" % (a.label, a.inside or a.word))
        return 1
    y, xs = found
    if not xs:
        print("FAIL %s: %r has no character to check" % (a.label, a.word))
        return 1
    specs = [parse_spec(s) for s in a.specs]
    bad, seen = False, []
    for x in xs:
        d = style_of(snap, y, x)
        if d not in seen:
            seen.append(d)
        for key, op, val in specs:
            if not _one(d, key, op, val):
                bad = True
    if bad:
        print("FAIL %s: %r (row %d) wants %s, has %s" % (a.label, a.word, y, " ".join(a.specs), seen))
        return 1
    print("ok %s" % a.label)
    return 0


def cmd_styles(a):
    snap = snap_of(a.cap, a.cols, a.rows)
    found = find_word(snap, a.word, a.nth, a.after, a.inside)
    if found is None:
        print("none")
        return 1
    y, xs = found
    seen = []
    for x in xs:
        d = style_of(snap, y, x)
        if d not in seen:
            seen.append(d)
    print(seen)
    return 0


def cmd_output_fg(a):
    """The distinct foreground colors of the output under a cell, one `COLOR COUNT` per line, most
    used first. The cell is the one whose bottom border is the first row holding a.after (its
    footer); its output is the rows below that footer, up to the first row that is a `~` filler
    row, holds the next cell's top border or is the statusline or the command line (the last two
    rows: laststatus 2). Only cells right of the footer's corner are counted, so the selection bar
    and the gutter left of the cell's frame are not part of the output."""
    snap = snap_of(a.cap, a.cols, a.rows)
    foot = None
    for y in range(snap.rows):
        if a.after in "".join(c for _, c in row_chars(snap, y)):
            foot = y
            break
    if foot is None:
        print("FAIL no row holds %r" % a.after)
        return 1
    corner = [x for x, c in row_chars(snap, foot) if c == "╰"]
    if not corner:
        print("FAIL the footer row %d has no bottom-left corner" % foot)
        return 1
    count = {}
    for y in range(foot + 1, snap.rows - 2):
        text = "".join(c for _, c in row_chars(snap, y))
        if text.startswith("~") or "╭" in text:
            break
        for x, cell in enumerate(snap.cells[y]):
            if x <= corner[0] or cell[2] == 0 or not cell[0].strip():
                continue
            fg = style_of(snap, y, x).get("fg")
            count[fg] = count.get(fg, 0) + 1
    for fg, n in sorted(count.items(), key=lambda kv: -kv[1]):
        print("%s %d" % (fg, n))
    return 0


def cmd_row(a):
    """The text of the row where a.word is found (trailing blanks cut)."""
    snap = snap_of(a.cap, a.cols, a.rows)
    found = find_word(snap, a.word, a.nth, a.after, a.inside)
    if found is None:
        return 1
    print("".join(c for _, c in row_chars(snap, found[0])).rstrip())
    return 0


def cmd_where(a):
    """ROW COL of the first cell of a.word."""
    snap = snap_of(a.cap, a.cols, a.rows)
    found = find_word(snap, a.word, a.nth, a.after, a.inside)
    if found is None:
        return 1
    print(found[0], found[1][0])
    return 0


def render_snap(snap):
    from vkitty.render import render
    snap.cursor = (0, 0, False, "block")      # the reference renders show no cursor
    return render(snap)


def cmd_composite(a):
    from vkitty.render import save_png
    save_png(render_snap(snap_of(a.cap, a.cols, a.rows)), a.out)
    return 0


def band_masks(shape, rows):
    """Masks over the SSIM map, one per 33 px cell row (as tests/spec/vkitty/vkitty_spec.py reads them)."""
    import numpy as np
    h, w = shape[0], shape[1]
    mh, mw = h - 10, w - 10
    masks = []
    for k in range(rows):
        start = 0 if k == 0 else 4 + 33 * k
        end = h if k == rows - 1 else 4 + 33 * (k + 1)
        lo, hi = max(0, start - 5), min(mh, end - 5)
        mask = np.zeros((mh, mw), dtype=bool)
        mask[lo:hi, :] = True
        masks.append(mask)
    return masks


def scores(png, ref, rows):
    import numpy as np
    from PIL import Image
    from vkitty.ssim import ssim
    a = np.asarray(Image.open(png).convert("RGB"))
    b = np.asarray(Image.open(ref).convert("RGB"))
    if a.shape != b.shape:
        return None, None, "the picture is %s, the reference %s" % (a.shape, b.shape)
    return ssim(a, b), [ssim(a, b, mask=m) for m in band_masks(a.shape, rows)], ""


def cmd_t1(a):
    full, bands, why = scores(a.png, a.ref, a.rows)
    if full is None:
        print("FAIL %s: %s" % (a.label, why))
        return 1
    worst = min(range(len(bands)), key=lambda k: bands[k])
    line = "SSIM %.4f, worst row band %d %.4f" % (full, worst, bands[worst])
    if a.band is not None:
        b = bands[a.band]
        if b < T1_BAND:
            print("ok %s: row band %d scores %.4f, below %.2f (%s)" % (a.label, a.band, b, T1_BAND, line))
            return 0
        print("FAIL %s: row band %d scores %.4f, it should differ from the reference (%s)"
              % (a.label, a.band, b, line))
        return 1
    low = [k for k in range(len(bands)) if bands[k] < T1_BAND]
    if full >= T1_FULL and not low:
        print("ok %s: %s" % (a.label, line))
        return 0
    print("FAIL %s: %s; needs %.2f and %.2f in every band (low bands: %s)" % (a.label, line, T1_FULL, T1_BAND, low))
    return 1


def cmd_majority(a):
    """The most common color of the glyph box (row, col, n cells) that is not the canvas."""
    import numpy as np
    from PIL import Image
    img = np.asarray(Image.open(a.png).convert("RGB"))
    x0, y0 = 4 + a.col * 13, 4 + a.row * 33
    box = img[y0:y0 + 33, x0:x0 + 13 * a.n].reshape(-1, 3)
    box = box[~np.all(box == np.array(BG), axis=1)]
    if len(box) == 0:
        print("none")
        return 1
    colors, counts = np.unique(box, axis=0, return_counts=True)
    c = colors[int(np.argmax(counts))]
    print("#%02x%02x%02x %d" % (c[0], c[1], c[2], int(counts.max())))
    return 0


def cmd_bar(a):
    """Each capture file: the row below the first footer ('Python', or a.after) whose cells hold the
    bar character; every one of them must be drawn in a.fg."""
    shown, bad = 0, []
    sizes = set()
    for path in a.caps:
        snap = snap_of(path, a.cols, a.rows)
        start = 0
        for y in range(snap.rows):
            if a.after in "".join(c for _, c in row_chars(snap, y)):
                start = y + 1
                break
        else:
            continue
        for y in range(start, snap.rows):
            chars = row_chars(snap, y)
            xs = [x for x, c in chars if c == a.char]
            if not xs:
                continue
            shown += 1
            sizes.add(len(xs))
            fgs = {style_of(snap, y, x).get("fg") for x in xs}
            if fgs != {a.fg}:
                bad.append("%s: %d cells, fg %s" % (os.path.basename(path), len(xs), sorted(map(str, fgs))))
            break
    if shown < a.min_shown:
        print("FAIL %s: the bar was on the screen in %d of %d captures, %d needed"
              % (a.label, shown, len(a.caps), a.min_shown))
        return 1
    if len(sizes) < 3:
        print("FAIL %s: the bar never grew (lengths seen: %s)" % (a.label, sorted(sizes)))
        return 1
    if bad:
        print("FAIL %s: %d of %d captures with the bar do not draw it in %s: %s"
              % (a.label, len(bad), shown, a.fg, "; ".join(bad[:4])))
        return 1
    print("ok %s: the bar is on the screen in %d of %d captures (%d lengths), every one in %s"
          % (a.label, shown, len(a.caps), len(sizes), a.fg))
    return 0


def main(argv):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)

    def cap_args(s, word=True):
        s.add_argument("cap")
        s.add_argument("cols", type=int)
        s.add_argument("rows", type=int)
        if word:
            s.add_argument("word")
            s.add_argument("--nth", type=int, default=0)
            s.add_argument("--after", default=None)
            s.add_argument("--inside", default=None)

    s = sub.add_parser("check")
    s.add_argument("label")
    cap_args(s)
    s.add_argument("specs", nargs="*")
    s.set_defaults(f=cmd_check)
    s = sub.add_parser("styles")
    cap_args(s)
    s.set_defaults(f=cmd_styles)
    s = sub.add_parser("row")
    cap_args(s)
    s.set_defaults(f=cmd_row)
    s = sub.add_parser("where")
    cap_args(s)
    s.set_defaults(f=cmd_where)
    s = sub.add_parser("output_fg")
    cap_args(s, word=False)
    s.add_argument("--after", required=True)
    s.set_defaults(f=cmd_output_fg)
    s = sub.add_parser("composite")
    cap_args(s, word=False)
    s.add_argument("out")
    s.set_defaults(f=cmd_composite)
    s = sub.add_parser("t1")
    s.add_argument("label")
    s.add_argument("png")
    s.add_argument("ref")
    s.add_argument("rows", type=int)
    s.add_argument("--band", type=int, default=None)
    s.set_defaults(f=cmd_t1)
    s = sub.add_parser("bar")
    s.add_argument("label")
    s.add_argument("cols", type=int)
    s.add_argument("rows", type=int)
    s.add_argument("--char", default="#")
    s.add_argument("--fg", required=True)
    s.add_argument("--after", default="Python")
    s.add_argument("--min-shown", type=int, default=15)
    s.add_argument("caps", nargs="+")
    s.set_defaults(f=cmd_bar)
    s = sub.add_parser("majority")
    s.add_argument("png")
    s.add_argument("row", type=int)
    s.add_argument("col", type=int)
    s.add_argument("n", type=int)
    s.set_defaults(f=cmd_majority)
    a = p.parse_args(argv)
    return a.f(a)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PY
capq() { ANSI_ROOT="$ROOT" "$VKPY" -I "$WORK/capq.py" "$@"; }

# ── notebooks ───────────────────────────────────────────────────────────────
# mknb OUT [--kernel NAME LANG] [--raw] CELL...: a notebook of code cells with these sources (no
# outputs). --raw makes the last cell a raw cell.
mknb() {
  python3 -I - "$@" <<'PY'
import json, sys
out, args = sys.argv[1], sys.argv[2:]
ks, raw = ("python3", "python"), False
while args and args[0].startswith("--"):
    if args[0] == "--kernel":
        ks = (args[1], args[2]); args = args[3:]
    elif args[0] == "--raw":
        raw = True; args = args[1:]
cells = []
for i, src in enumerate(args):
    kind = "raw" if raw and i == len(args) - 1 else "code"
    c = {"cell_type": kind, "id": "c%d" % (i + 1), "metadata": {}, "source": src}
    if kind == "code":
        c.update(execution_count=None, outputs=[])
    cells.append(c)
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": ks[0], "display_name": ks[0], "language": ks[1]}}},
          open(out, "w"))
PY
}

# ── nvim in the pane ────────────────────────────────────────────────────────
# a_init: the init.lua of the nvim under test, from these variables
#   A_TGC=1            termguicolors
#   A_OUTCOLOR=...     output_color ("" leaves it unset)
#   A_TCOL1=#rrggbb    vim.g.terminal_color_1
#   A_HOLD=1           the notebook's own start of its kernel is held (a case starts it)
a_init() {
  local tgc=true oc=""
  [ "${A_TGC:-1}" = 1 ] || tgc=false
  [ -z "${A_OUTCOLOR-$OUTCOLOR}" ] || oc=", output_color = \"${A_OUTCOLOR-$OUTCOLOR}\""
  cat > "$WORK/init.lua" <<LUA
vim.opt.runtimepath:prepend("$ROOT")
vim.o.swapfile = false
vim.o.termguicolors = $tgc
vim.o.laststatus = 2
vim.o.ruler = true
-- Neovim's default statusline with the file's tail: the buffer is named by its full path,
-- which the reference renders (a relative name) do not show
vim.o.statusline = "%<%t %h%w%m%r %=%-14.(%l,%c%V%) %P"
vim.opt.shortmess:append("I")
-- the look of the reference renders
local look = vim.json.decode(table.concat(vim.fn.readfile("$FX/user_look.json"), "\n"), { luanil = { object = true, array = true } })
vim.cmd("hi clear")
for name, attrs in pairs(look) do
  if name:sub(1, 1) ~= "_" then vim.api.nvim_set_hl(0, name, attrs) end
end
vim.g.colors_name = "tokyonight-storm"
vim.api.nvim_set_hl(0, "Normal", { fg = "#c0caf5", bg = "#222436" })
-- the code's colors in the reference renders are treesitter's: a highlighter on the notebook,
-- started on its FileType the way a user's config starts one (jupynvim then scopes the parser
-- to the code cells and turns the regex syntax off)
vim.api.nvim_create_autocmd("FileType", { callback = function(ev)
  if vim.api.nvim_buf_get_name(ev.buf):match("%.ipynb\$") then pcall(vim.treesitter.start, ev.buf) end
end })
$([ -z "${A_TCOL1:-}" ] || echo "vim.g.terminal_color_1 = \"$A_TCOL1\"")
function _G.__rec(s)
  local f = io.open("$WORK/rec", "a"); f:write(tostring(s) .. "\n"); f:close()
end
function _G.__sync(n) local f = io.open("$WORK/sync.tmp", "w"); f:write(tostring(n)); f:close(); os.rename("$WORK/sync.tmp", "$WORK/sync") end
-- the question marker: written to the terminal at VimEnter, ahead of anything the plugin asks
-- (the wrapper logs it as a question for color 250)
vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function()
  local q = "\27]4;250;?\7"
  if not pcall(vim.api.nvim_ui_send, q) then io.stdout:write(q); io.stdout:flush() end -- Neovim 0.11 has no nvim_ui_send
end })
$([ "${A_HOLD:-0}" != 1 ] || echo 'local jv = require("jupynvim"); local orig_start = jv.start_kernel; jv.start_kernel = function(buf, name) if _G.__hold then return end return orig_start(buf, name) end; _G.__hold = true')
require("jupynvim").setup({ core_path = "$BIN", auto_venv = false$oc })
-- the file \$WORK/kernel_ready appears once the notebook's kernel has started
local timer = vim.uv.new_timer()
timer:start(50, 50, vim.schedule_wrap(function()
  local ok, N = pcall(require, "jupynvim.notebook")
  local nb = ok and N.get(vim.api.nvim_get_current_buf()) or nil
  if nb and nb.kernel_started then
    local f = io.open("$WORK/kernel_ready", "w"); f:write("1"); f:close()
    timer:stop()
  end
end))
LUA
}

# a_launch NOTEBOOK [NAME]: nvim on a copy of NOTEBOOK, named NAME (nb.ipynb), in a pane (an
# empty NOTEBOOK opens the file as it is). Through the OSC 4 wrapper
# with the palette A_PAL (default: the TokyoNight Moon file) unless A_WRAP=0; A_WRAPARGS
# adds wrapper options (--no-index); A_NVENV is put before nvim (JUPYNVIM_NATIVE=off).
# A_ROWS is the pane's height.
a_launch() {
  local nb="$1" name="${2:-nb.ipynb}" pal="${A_PAL:-$PAL}" wrap=""
  stop_session
  [ -z "$nb" ] || cp "$nb" "$WORK/$name"
  rm -f "$WORK/rec" "$WORK/kernel_ready" "$WORK/osc4.log" "$WORK/rc"
  a_init
  [ "${A_WRAP:-1}" = 0 ] || wrap="python3 -I $WRAP --palette $pal --log $WORK/osc4.log ${A_WRAPARGS:-} --"
  tmux new-session -d -s "$S" -x "$COLS" -y "${A_ROWS:-$ROWS}"
  tmux set-option -t "$S" status off
  tmux send-keys -t "$S" "cd -P $WORK && XDG_STATE_HOME=$WORK/state ${A_NVENV:-} $wrap nvim -u $WORK/init.lua $name; echo \$? > $WORK/rc" Enter
}

# a_fresh: a case's start: no undo history from an earlier case, a new pane
a_fresh() { rm -rf "$WORK/state"; }

# the screen
snap() { tmux capture-pane -t "=$S:" -p -e -N > "$WORK/$1.cap"; tmux capture-pane -t "=$S:" -p > "$WORK/$1.txt"; }
text() { tmux capture-pane -t "=$S:" -p; }
_has_text() { tmux capture-pane -t "=$S:" -p | grep -qF -- "$1"; }
# wait_text TEXT [SECS]: TEXT is on the screen
wait_text() { _jnv_poll "${2:-30}" _has_text "$1"; }
# wait_style SECS WORD SPEC...: the word on the screen has these styles (quietly; 0 or 1)
_style_now() { snap poll; capq check poll "$WORK/poll.cap" "$COLS" "${A_ROWS:-$ROWS}" "$@" > /dev/null; }
wait_style() { local secs="$1"; shift; _jnv_poll "$secs" _style_now "$@"; }
# the kernel of the notebook has started
wait_kernel() { jnv_wait_file_eq "$WORK/kernel_ready" 1 "${1:-60}"; }

# chk LABEL WORD SPEC... [-- options]: the word's cells in the last snap have the styles. Options
# go to capq (--after TEXT, --inside PHRASE, --nth N). A failure counts.
chk() {
  local label="$1" word="$2" opts=() specs=()
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --after|--inside|--nth) opts+=("$1" "$2"); shift 2 ;;
      *) specs+=("$1"); shift ;;
    esac
  done
  local out
  out="$(capq check "$label" "$WORK/${SNAPNAME:-cap}.cap" "$COLS" "${A_ROWS:-$ROWS}" "$word" "${opts[@]+"${opts[@]}"}" "${specs[@]+"${specs[@]}"}")" || FAILS=$((FAILS + 1))
  printf '%s\n' "$out"
}

# rowtext PHRASE [capq options]: the row of the last snap where PHRASE is, from PHRASE's first character
# (the selection bar and the gutter left of it dropped)
rowtext() {
  local phrase="$1" row; shift
  row="$(capq row "$WORK/${SNAPNAME:-cap}.cap" "$COLS" "${A_ROWS:-$ROWS}" "$phrase" "$@")" || return 1
  case "$row" in *"$phrase"*) printf '%s\n' "$phrase${row#*"$phrase"}" ;; esac
}

# the nvim state: __rec then read the file
rec() { rm -f "$WORK/rec"; k ":lua __rec($1)" Enter; nv_sync; cat "$WORK/rec" 2>/dev/null; }

# a_wait_exit: nvim (through the wrapper) has ended and the shell wrote its status
a_wait_exit() { jnv_wait_lines "$WORK/rc" 1 "${1:-15}"; }

# a_begin TITLE / a_end CASE: a case's heading, and after it the screen it ended on when a check of
# it failed (the pictures and captures are kept with ANSI_ARTIFACTS); the pane is stopped
FAILS_AT=0
nfails() {
  local late=0
  [ -s "$WORK/fails" ] && late="$(grep -c '' "$WORK/fails")"
  echo $((FAILS + late))
}
a_begin() { FAILS_AT="$(nfails)"; echo "-- $1"; }
a_end() {
  local name="$1" now
  now="$(nfails)"
  if [ "$now" -gt "$FAILS_AT" ]; then
    snap "end_$name" 2>/dev/null
    echo "-- the screen of $name at its end:"
    sed -e 's/[[:space:]]*$//' "$WORK/end_$name.txt" 2>/dev/null
  fi
  if [ -n "$ART" ]; then
    snap "end_$name" 2>/dev/null
    cp "$WORK/end_$name.cap" "$WORK/end_$name.txt" "$ART/" 2>/dev/null
    for f in "$WORK"/*.png; do [ -e "$f" ] && cp "$f" "$ART/"; done
  fi
  stop_session
}

# ── the OSC 4 wrapper itself ────────────────────────────────────────────────
# A child writes questions (whole, split across two writes, for a color the palette lacks), sets
# a color and asks for color 300 (both pass through unanswered), and prints what it is answered
# into a file. Ghostty's form carries the color number, tmux 3.5a's
# does not and comes only for colors the palette sets.
case_osc4() {
  a_begin "osc4: the wrapper"
  cat > "$WORK/child.py" <<'PY'
import os, sys, termios, time, tty
out = sys.argv[1]
tty.setraw(0)
w = lambda b: (os.write(1, b), time.sleep(0.05))
w(b"before ")
w(b"\x1b]4;1;?\x07")
w(b"\x1b]4;2;?\x1b\\")
w(b"\x1b]4")          # a question cut in two
w(b";9;?\x07")
w(b"\x1b]4;7;?\x07")
w(b"\x1b]4;8;rgb:00/00/00\x07")   # a color being set is not a question: passed on
w(b"\x1b]4;300;?\x07")   # there is no color 300: passed on, not answered, not logged
w(b"\x1b]10;?\x07 after")
time.sleep(1.0)
import select
got = b""
while select.select([0], [], [], 0.3)[0]:
    got += os.read(0, 4096)
open(out, "wb").write(got)
PY
  printf '%s\n' '1 #ff757f' '2 #c3e88d' '9 #112233' > "$WORK/p129.palette"
  local mode want
  for mode in ghostty tmux; do
    stop_session
    rm -f "$WORK/child.out" "$WORK/child.log" "$WORK/child.rc"
    local flag=""
    [ "$mode" = ghostty ] || flag="--no-index"
    tmux new-session -d -s "$S" -x 80 -y 10
    tmux send-keys -t "$S" "python3 -I $WRAP --palette $WORK/p129.palette --log $WORK/child.log $flag -- python3 -I $WORK/child.py $WORK/child.out > $WORK/child.screen; echo \$? > $WORK/child.rc" Enter
    if ! jnv_wait_lines "$WORK/child.rc" 1 20; then
      fail_later "osc4 $mode: the wrapped child did not finish in 20 s"
      continue
    fi
    if [ "$mode" = ghostty ]; then
      want=$'\e]4;1;rgb:ffff/7575/7f7f\e\\\e]4;2;rgb:c3c3/e8e8/8d8d\e\\\e]4;9;rgb:1111/2222/3333\e\\'
    else
      want=$'\e]4;rgb:ffff/7575/7f7f\a\e]4;rgb:c3c3/e8e8/8d8d\a\e]4;rgb:1111/2222/3333\a'
    fi
    holds "osc4 $mode: the child is answered for the colors the palette sets, in order, none for 7" \
      '[ "$(cat "$WORK/child.out")" = "$want" ]'
    holds "osc4 $mode: the log has one line per question (1 2 9 7), each with its time" \
      '[ "$(awk "{print \$2}" "$WORK/child.log" | tr "\n" " ")" = "1 2 9 7 " ] && awk "{ if (\$1 + 0 < 0) exit 1 }" "$WORK/child.log"'
    holds "osc4 $mode: the questions never reach the terminal, the rest does (a color being set, a question for color 300, the other OSC)" \
      '[ "$(cat -v "$WORK/child.screen")" = "before ^[]4;8;rgb:00/00/00^G^[]4;300;?^G^[]10;?^G after" ]'
    holds "osc4 $mode: the exit status is the child's" '[ "$(cat "$WORK/child.rc")" = 0 ]'
  done
  a_end osc4
}

# ── S0 (AN-01) the before state, and nothing raw after ──────────────────────
# a_demo: the demo notebook (ansi_demo.ipynb) open, its kernel started, both cells run, the cursor
# on cell 2 (9,1) with the first cell's top border in view and a clean command line, as the
# reference renders show it. A_OUTCOLOR is set by the caller.
a_demo() {
  a_fresh
  a_launch "$FX/ansi_demo.ipynb" ansi_demo.ipynb
  if ! wait_text "class Status" 40; then fail_later "the demo notebook did not open"; return 1; fi
  if ! wait_kernel 60; then fail_later "the demo notebook's kernel did not start"; return 1; fi
  k ":JupynvimRunAll" Enter
  if ! wait_text "[2] " 40; then fail_later "the demo's two cells did not run"; return 1; fi
  # the output of cell 1 (the escapes, or the colored text) is in before the screen is read
  if ! wait_text "bold green" 20 || ! _jnv_poll 20 _footer_done; then
    fail_later "the demo's outputs did not arrive"; return 1
  fi
  k Escape
  k g g
  k 9 G
  k C-y
  k ":" ; k Escape
  sleep 0.5
  return 0
}
_footer_done() { tmux capture-pane -t "=$S:" -p | grep -qE '\[1\] .? ?[0-9.]+s'; }

# T1 of the demo screen against a reference picture: composite NAME REF [--band ROW]
# The picture is NAME.png in $WORK (kept with ANSI_ARTIFACTS).
composite() {
  local name="$1" ref="$2"; shift 2
  local out
  capq composite "$WORK/$name.cap" "$COLS" "${A_ROWS:-$ROWS}" "$WORK/$name.png" \
    || { fail_later "$name: the picture could not be rendered"; return 1; }
  out="$(capq t1 "$name vs $(basename "$ref")" "$WORK/$name.png" "$ref" "${A_ROWS:-$ROWS}" "$@")" || FAILS=$((FAILS + 1))
  printf '%s\n' "$out"
}

case_0() {
  a_begin "S0 (AN-01) the demo notebook, both cells run"
  A_OUTCOLOR="" a_demo || { a_end 0; return; }
  snap s0
  text | sed -e 's/[[:space:]]*$//'
  local orow ts
  orow="$(capq where "$WORK/s0.cap" "$COLS" "$ROWS" "bold green" --after "Python" | awk '{print $1}')"
  # The reference renders show the code with treesitter's syntax colors, which need the python
  # treesitter parser (tests/lib/suite/test_env.sh seeds it from the user's parsers or
  # JUPYNVIM_TEST_TS_SITE) and a highlighter on the notebook (the init starts one). With either
  # missing the picture cannot be judged, which fails the case by name: never a silent skip.
  ts="$(rec 'tostring(select(2, pcall(vim.treesitter.language.add, "python")) == true)')"
  if [ "$ts" != true ]; then
    fail_later "S0: the python treesitter parser is missing in this test environment, so the picture cannot be compared with the reference renders (their code has syntax colors); put it in the site dir JUPYNVIM_TEST_TS_SITE names"
  else
    local hl
    hl="$(rec '(vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] and "on" or "off") .. "/syntax=" .. vim.bo.syntax')"
    holds "S0 a treesitter highlighter colors the notebook's code, Vim's regex syntax is off ($hl)" '[ "$hl" = "on/syntax=" ]'
    [ "${hl%%/*}" = on ] || ts=false
  fi
  if [ "$BEFORE" = 1 ]; then
    holds "S0 before: the capture shows the escapes as ^[[31mred^[[0m and ^[[1;32mbold green^[[0m" \
      'grep -qF "^[[31mred^[[0m and ^[[1;32mbold green^[[0m" "$WORK/s0.txt"'
    [ "$ts" != true ] || composite s0 "$FX/ansi_today.png"
  else
    holds "S0: no ^[ in the output region" '! sed -n "$((orow + 1)),$((orow + 1))p" "$WORK/s0.txt" | grep -qF "^["'
    holds "S0: no ^[ anywhere on the screen" '! grep -qF "^[" "$WORK/s0.txt"'
    holds "S0: no ESC in the capture beyond its own color codes" \
      '! sed -e "s/\x1b\[[0-9;:]*m//g" "$WORK/s0.cap" | grep -q "$(printf "\033")"'
    holds "S0: the output row reads red and bold green" '[ "$(SNAPNAME=s0 rowtext "red and bold green")" = "red and bold green" ]'
    if [ -z "$orow" ]; then
      fail_later "S0: the output row is not on the screen"
    elif [ "$ts" = true ]; then
      composite s0 "$FX/ansi_today.png" --band "$orow"
    fi
  fi
  a_end 0
}


# a_run NCELLS CELL...: a python notebook of these cells open in the pane, its kernel started, every
# cell run (NCELLS of them: the footers show their numbers), the command line clean.
a_run() {
  local n="$1"; shift
  mknb "$WORK/in.ipynb" "$@"
  a_fresh
  a_launch "$WORK/in.ipynb"
  if ! wait_text "─╯" 40; then fail_later "the notebook did not open"; return 1; fi
  if ! wait_kernel 60; then fail_later "the notebook's kernel did not start"; return 1; fi
  k ":JupynvimRunAll" Enter
  if ! _jnv_poll 40 _cells_run "$n"; then fail_later "the $n cells did not all run"; return 1; fi
  sleep 1
  k ":" ; k Escape
  sleep 0.3
  return 0
}
_cells_run() { [ "$(tmux capture-pane -t "=$S:" -p | grep -cE '\[[0-9]+\] ')" -ge "$1" ]; }

# ── S1 (AN-02) the demo's output in the terminal's colors ───────────────────
case_1() {
  a_begin "S1 (AN-02) red and bold green in ANSI 1 and 2 of the terminal"
  A_OUTCOLOR="$OUTCOLOR" a_demo || { a_end 1; return; }
  snap cap
  chk "S1 red is ANSI 1 of the terminal, 38;2;255;117;127" red fg=#ff757f b=0 --inside "red and bold green"
  chk "S1 ' and ' is the output color (D17), 38;2;220;225;249" and fg=$OUTCOLOR b=0 --inside "red and bold green"
  chk "S1 bold green is bold and ANSI 2, 38;2;195;232;141" "bold green" fg=#c3e88d b=1 --inside "red and bold green"
  holds "S1 the output row reads red and bold green, no ^[" \
    '[ "$(rowtext "red and bold green")" = "red and bold green" ] && ! grep -qF "^[" "$WORK/cap.txt"'
  holds "S1 both footers end with Python ─╯" '[ "$(grep -cE "\[[12]\].*Python ─╯" "$WORK/cap.txt")" = 2 ]'
  # the pictures: the glyph boxes of red and bold green hold the reference's colors
  capq composite "$WORK/cap.cap" "$COLS" "$ROWS" "$WORK/s1.png" || fail_later "S1: the picture could not be rendered"
  local r c got want
  read -r r c < <(capq where "$WORK/cap.cap" "$COLS" "$ROWS" "red and bold green")
  if [ -n "${r:-}" ]; then
    got="$(capq majority "$WORK/s1.png" "$r" "$c" 3 | awk '{print $1}')"
    want="$(capq majority "$FX/ansi_proposed.png" 9 9 3 | awk '{print $1}')"
    holds "S1 pixels: the most common glyph color of red is the reference's $want (got $got)" '[ "$got" = "$want" ] && [ "$got" = "#ff757f" ]'
    got="$(capq majority "$WORK/s1.png" "$r" "$((c + 8))" 10 | awk '{print $1}')"
    want="$(capq majority "$FX/ansi_proposed.png" 9 17 10 | awk '{print $1}')"
    holds "S1 pixels: the most common glyph color of bold green is the reference's $want (got $got)" '[ "$got" = "$want" ] && [ "$got" = "#c3e88d" ]'
    got="$(capq majority "$WORK/s1.png" "$r" "$((c + 4))" 3 | awk '{print $1}')"
    want="$(capq majority "$FX/ansi_proposed.png" 9 13 3 | awk '{print $1}')"
    holds "S1 pixels: ' and ' is the output color $OUTCOLOR (got $got; the reference's $want is its builder's artifact, D17)" '[ "$got" = "$OUTCOLOR" ]'
  else
    fail_later "S1: the output row is not on the screen"
  fi
  a_end 1
}

# S1b the same with 'termguicolors' off: the palette indices, not colors
case_1b() {
  a_begin "S1b (AN-02) the same with termguicolors off: palette indices"
  A_TGC=0 A_OUTCOLOR="$OUTCOLOR" a_demo || { a_end 1b; return; }
  snap cap
  chk "S1b red is palette color 1" red fg=1 b=0 --inside "red and bold green"
  chk "S1b bold green is bold in palette color 2" "bold green" fg=2 b=1 --inside "red and bold green"
  holds "S1b the output row reads red and bold green, no ^[" \
    '[ "$(rowtext "red and bold green")" = "red and bold green" ] && ! grep -qF "^[" "$WORK/cap.txt"'
  a_end 1b
}

# ── S2 (AN-04) every form of SGR in a stream ────────────────────────────────
S2_CODE='print("\x1b[38;5;196m256\x1b[0m \x1b[38;2;10;200;30mtrue\x1b[0m \x1b[4munder\x1b[24m \x1b[4:3mcurl\x1b[4:0m \x1b[3mital\x1b[23m \x1b[9mstrike\x1b[29m \x1b[7mrev\x1b[27m \x1b[2mdim\x1b[22m \x1b[44mbg\x1b[49m")'
# a_probe_tui: can this nvim's UI draw a strikethrough and a curly underline in this terminal? A
# group with both is echoed on the command line, and the screen says whether they came out. A
# Neovim 0.11's TUI under TERM=tmux-256color with the terminfo of this host (no smxx, no Smulx)
# draws neither, whatever the plugin asks of the highlight group. Sets PROBE_STRIKE, PROBE_CURL (1/0).
a_probe_tui() {
  k ":lua vim.api.nvim_set_hl(0, 'JnvProbe', { fg = '#123456', strikethrough = true, undercurl = true }); vim.api.nvim_echo({ { 'probetext', 'JnvProbe' } }, false, {})" Enter
  wait_text probetext 20 || fail_later "the probe's text did not show on the command line"
  snap probe
  PROBE_STRIKE=0; PROBE_CURL=0
  capq check probe "$WORK/probe.cap" "$COLS" "${A_ROWS:-$ROWS}" probetext s=1 > /dev/null && PROBE_STRIKE=1
  capq check probe "$WORK/probe.cap" "$COLS" "${A_ROWS:-$ROWS}" probetext u=curly > /dev/null && PROBE_CURL=1
  k ":" ; k Escape
}
# a_group_has WORD ATTR: the highlight groups the plugin puts on WORD's cells in the output include
# one with this attribute (strikethrough, undercurl), asked of the live nvim (one line: it is typed)
a_group_has() {
  local word="$1" attr="$2"
  rec "(function() local A = require('jupynvim.notebook.ansi'); local buf = vim.api.nvim_get_current_buf(); for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do local c = l:find('$word', 1, true); if c and not l:find('print', 1, true) then local list = A._marks_for(buf, i - 1, i - 1)[i - 1] or {}; for _, sp in ipairs(list) do if sp[1] <= c - 1 and c - 1 < sp[2] then for _, g in ipairs(sp[3]) do if vim.api.nvim_get_hl(0, { name = g, link = false }).$attr then return 'yes' end end end end end end; return 'no' end)()"
}
case_2() {
  a_begin "S2 (AN-04) 256 colors, truecolor, underline, curly, italic, strike, reverse, dim and a background"
  a_run 1 "$S2_CODE" || { a_end 2; return; }
  snap cap
  holds "S2 the output row reads the words with no ^[" \
    '[ "$(rowtext "256 true under" --after Python)" = "256 true under curl ital strike rev dim bg" ] && ! grep -qF "^[" "$WORK/cap.txt"'
  chk "S2 256 color 196 is 38;2;255;0;0" 256 fg=#ff0000 --after Python
  chk "S2 truecolor 38;2;10;200;30" true fg=#0ac81e --after Python
  chk "S2 under is underlined (4)" under u=single --after Python
  chk "S2 ital is italic (3)" ital i=1 --after Python
  chk "S2 rev is reversed (7)" rev r=1 --after Python
  chk "S2 dim is the output color halfway to the canvas" dim 'fg~#7f8398' --after Python
  chk "S2 bg has ANSI 4's background, 48;2;130;170;255" bg bg=#82aaff --after Python
  chk "S2 ital is not underlined: under ends where its underline ends" ital u=none --after Python
  a_probe_tui
  # strike (9) and curl (4:3) reach the screen when this nvim's UI draws them; the highlight
  # groups on the words carry them either way
  holds "S2 the groups on strike carry strikethrough" '[ "$(a_group_has strike strikethrough)" = yes ]'
  holds "S2 the groups on curl carry undercurl" '[ "$(a_group_has curl undercurl)" = yes ]'
  if [ "$PROBE_STRIKE" = 1 ]; then
    chk "S2 strike is struck through (9)" strike s=1 --after Python
  else
    echo "ok S2 (named) strike (9) is not drawn on this screen: this Neovim's UI draws no strikethrough in this pane (the probe shows none); checked as a highlight attribute above"
  fi
  if [ "$PROBE_CURL" = 1 ]; then
    chk "S2 curl is curly underlined (4:3)" curl u=curly --after Python
  else
    echo "ok S2 (named) curl (4:3) is not drawn curly on this screen: this Neovim's UI draws no curly underline in this pane (the probe shows none); checked as a highlight attribute above"
  fi
  a_end 2
}

# ── S3 (AN-04) a traceback keeps IPython's colors ───────────────────────────
case_3() {
  a_begin "S3 (AN-04) 1/0: the traceback in color, no ^["
  a_run 1 '1/0' || { a_end 3; return; }
  snap cap
  holds "S3 no ^[ on the screen" '! grep -qF "^[" "$WORK/cap.txt"'
  local n last colors
  # only the output's own rows and cells: not the selection bar, the gutter, the ~ rows or the
  # statusline (each of those has a color of its own, which a colorless traceback would borrow)
  if ! colors="$(capq output_fg "$WORK/cap.cap" "$COLS" "$ROWS" --after Python)"; then
    fail_later "S3 the output rows under the cell were not found: $colors"
    colors=""
  fi
  n="$(printf '%s\n' "$colors" | grep -c .)"
  holds "S3 the traceback rows use at least three foreground colors ($n: $(printf '%s\n' "$colors" | awk 'NF { printf "%s%s %s cells", sep, $1, $2; sep = ", " }'))" '[ "$n" -ge 3 ]'
  last="$(awk '/Python ─╯/ { f = 1; next } f && /^~/ { exit } f && NF' "$WORK/cap.txt" | sed -e 's/^[▌ ]*//' | grep . | tail -n 1)"
  holds "S3 the last row is ZeroDivisionError: division by zero ($last)" '[ "$last" = "ZeroDivisionError: division by zero" ]'
  chk "S3 ZeroDivisionError in the last row has a color of its own" ZeroDivisionError 'fg!=none' "fg!=$OUTCOLOR" --inside "ZeroDivisionError: division by zero" --nth -1
  a_end 3
}

# ── S4 saved outputs, no kernel run ─────────────────────────────────────────
# mk_saved OUT: a notebook with a colored stream and a colored result saved in it, never run
mk_saved() {
  python3 -I - "$1" <<'PYNB'
import json, sys
cells = [
  {"cell_type": "code", "id": "s1", "metadata": {}, "source": 'print("saved")', "execution_count": 1,
   "outputs": [{"output_type": "stream", "name": "stdout", "text": "\x1b[31mred\x1b[0m stream\n"}]},
  {"cell_type": "code", "id": "s2", "metadata": {}, "source": "1 + 1", "execution_count": 2,
   "outputs": [{"output_type": "execute_result", "execution_count": 2, "metadata": {},
                "data": {"text/plain": "\x1b[1;32mgreen result\x1b[0m"}}]},
]
json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}},
          open(sys.argv[1], "w"))
PYNB
}
case_4() {
  a_begin "S4 saved colored outputs show their colors with no cell run, and the rows stay as written"
  mk_saved "$WORK/saved.ipynb"
  a_fresh
  a_launch "$WORK/saved.ipynb"
  if ! wait_text "red stream" 40; then fail_later "S4: the saved output did not show"; a_end 4; return; fi
  if wait_style 3 red fg=#ff757f --inside "red stream"; then
    echo "ok S4 the colors show within 3 s of the text"
  else
    fail_later "S4 the colors did not show within 3 s of the text"
  fi
  snap cap
  chk "S4 red of the saved stream is ANSI 1 of the terminal" red fg=#ff757f --inside "red stream"
  chk "S4 the saved result is bold ANSI 2" "green result" fg=#c3e88d b=1
  holds "S4 the notebook is unmodified" '[ "$(rec vim.bo.modified)" = "false" ]'
  # The library is loaded after the first paint and its readiness draws the notebook again with
  # the same rows: nothing is written. The buffer's changedtick after the open is the same as
  # with the library off, where no such moment comes.
  sleep 2
  local t_on t_off
  t_on="$(rec 'vim.api.nvim_buf_get_changedtick(0)')"
  A_NVENV="JUPYNVIM_NATIVE=off" a_launch ""
  if ! wait_text "red stream" 40; then fail_later "S4: the notebook did not open with the library off"; a_end 4; return; fi
  sleep 4
  t_off="$(rec 'vim.api.nvim_buf_get_changedtick(0)')"
  holds "S4 the changedtick after the open is the same with the library on ($t_on) and off ($t_off): no rows written when it is ready" \
    '[ -n "$t_on" ] && [ "$t_on" = "$t_off" ]'
  a_end 4
}

# ── S5 (AN-05) the sequences that are not colors are removed ────────────────
case_5() {
  a_begin "S5 (AN-05) erase, cursor, hyperlink, charset and mode sequences removed; a carriage return overwrites"
  a_run 2 'print("\x1b[2K\x1b[1Gdone \x1b]8;;https://x.y\x07link\x1b]8;;\x07 \x1b(Bend\x1b[?25h\x1b[3A\x1b[2J")' \
          'for i in range(3): print(i, end="\r")' || { a_end 5; return; }
  snap cap
  local one
  one="$(awk '/Python ─╯/ && !n { n = 1; next } n && /╭/ { exit } n && NF' "$WORK/cap.txt" | sed -e 's/^[▌ ]*//' | grep .)"
  holds "S5 the first output is the one row done link end, nothing of the sequences ($one)" '[ "$one" = "done link end" ]'
  local two
  two="$(awk '/Python ─╯/ { n++; next } n == 2 && /^~/ { exit } n == 2 && NF' "$WORK/cap.txt" | sed -e 's/^[▌ ]*//' | grep . | head -n 1)"
  holds "S5 the carriage returns leave 2 ($two)" '[ "$two" = "2" ]'
  a_end 5
}

# ── S6 a terminal that does not answer OSC 4 ────────────────────────────────
_osc4_done() { [ "$(rec 'require("jupynvim.notebook.ansi").info().query')" = "done" ]; }
S6_CODE='print("\x1b[31mred\x1b[0m \x1b[1;32mbold green\x1b[0m \x1b[34mblue\x1b[0m")'
case_6() {
  a_begin "S6 no answer to OSC 4: terminal_color_1, else VS Code's colors"
  A_WRAP=0 A_TCOL1="#f7768e" a_run 1 "$S6_CODE" || { a_end 6; return; }
  # every question waits out its 200 ms
  _jnv_poll 30 _osc4_done || fail_later "S6: the sequence of 16 questions did not end"
  nv_sync
  snap cap
  chk "S6 red is terminal_color_1, 38;2;247;118;142" red fg=#f7768e --inside "red bold green"
  chk "S6 blue is VS Code's blue (no answer, no terminal_color_4)" blue fg=#2472c8 --after Python
  A_WRAP=0 a_run 1 "$S6_CODE" || { a_end 6; return; }
  _jnv_poll 30 _osc4_done || fail_later "S6: the sequence of 16 questions did not end"
  nv_sync
  snap cap
  chk "S6 without terminal_color_1 red is VS Code's red, 38;2;205;49;49" red fg=#cd3131 --inside "red bold green"
  chk "S6 bold green is VS Code's green" "bold green" fg=#0dbc79 b=1 --inside "red bold green"
  a_end 6
}

# ── S7 tmux 3.5a's answer ───────────────────────────────────────────────────
case_7() {
  a_begin "S7 tmux-style answers (no color number) for colors 1 and 2 only"
  printf '%s\n' '1 #ff757f' '2 #c3e88d' > "$WORK/p12.palette"
  A_WRAPARGS=--no-index A_PAL="$WORK/p12.palette" a_run 1 "$S6_CODE" || { a_end 7; return; }
  if wait_style 20 red fg=#ff757f --inside "red bold green"; then
    echo "ok S7 red comes from the answer for color 1"
  else
    fail_later "S7 red did not become the answer for color 1 (#ff757f) within 20 s"
  fi
  snap cap
  chk "S7 red is #ff757f" red fg=#ff757f --inside "red bold green"
  chk "S7 bold green is #c3e88d" "bold green" fg=#c3e88d b=1 --inside "red bold green"
  chk "S7 blue has no answer: VS Code's #2472c8" blue fg=#2472c8 --after Python
  a_end 7
}

# ── S8 (AN-06) the footer names the kernel's language ───────────────────────
# a_fake_kernels CASE: the kernelspecs jnvfake-julia and jnvfake-r in the run's own Jupyter path
# (tests/fixtures/kernels/fakelang.py: an ipykernel that says it is Julia or R); a failure names CASE
a_fake_kernels() {
  local case="$1"
  [ -n "${JUPYTER_PATH:-}" ] && [ -n "${JNV_KERNEL_PYTHON:-}" ] \
    || { fail_later "$case: no JUPYTER_PATH or kernel python (this test runs in the test environment)"; return 1; }
  python3 -I - "$JUPYTER_PATH" "$JNV_KERNEL_PYTHON" "$ROOT/tests/fixtures/kernels/fakelang.py" <<'PYK' \
    || { fail_later "$case: the fake kernelspecs could not be written"; return 1; }
import json, os, sys
jp, py, fake = sys.argv[1:4]
for name, lang, disp in (("jnvfake-julia", "julia", "Fake Julia"), ("jnvfake-r", "R", "Fake R")):
    d = os.path.join(jp, "kernels", name)
    os.makedirs(d, exist_ok=True)
    json.dump({"argv": [py, fake, "-f", "{connection_file}", "--lang", lang], "display_name": disp,
               "language": lang, "metadata": {"jupynvim": {"ports": "reserved"}}},
              open(os.path.join(d, "kernel.json"), "w"))
PYK
}
# footers_say LABEL N: N code-cell footers end with LABEL and none says Python
_footers() { grep -cE "\[[0-9 ]\].*$1 ─╯" "$WORK/foot.txt"; }
footers_say() {
  local want_n="$2" got_n
  tmux capture-pane -t "=$S:" -p > "$WORK/foot.txt"
  got_n="$(_footers "$1")"
  holds "$3" '[ "$got_n" = "$want_n" ] && ! grep -q "Python" "$WORK/foot.txt"'
}
_footers_are() { tmux capture-pane -t "=$S:" -p > "$WORK/foot.txt"; [ "$(_footers "$1")" = "$2" ]; }
case_8() {
  a_begin "S8 (AN-06) the footer says Julia, then R, and Raw for a raw cell"
  a_fake_kernels S8 || { a_end 8; return; }
  mknb "$WORK/in.ipynb" --kernel jnvfake-julia julia --raw '\e[31mjulia red' 'error:boom' 'a raw cell'
  a_fresh
  A_HOLD=1 a_launch "$WORK/in.ipynb"
  if ! wait_text "─╯" 40; then fail_later "S8: the notebook did not open"; a_end 8; return; fi
  sleep 1
  holds "S8 the kernel has not started yet (its start is held)" \
    '[ ! -e "$WORK/kernel_ready" ]'
  footers_say Julia 2 "S8 before the kernel runs both code footers say Julia, none Python"
  k ":lua _G.__hold = false; require('jupynvim').start_kernel(0)" Enter
  if ! wait_kernel 60; then fail_later "S8: the Julia kernel did not start"; a_end 8; return; fi
  footers_say Julia 2 "S8 after start_kernel(0) both code footers say Julia"
  k g g
  k ":JupynvimRunCell" Enter
  if wait_style 40 "julia red" fg=#ff757f --after Julia; then echo "ok S8 the red output of the Julia kernel arrived"; else
    fail_later "S8 the output of \\e[31mjulia red did not arrive red (#ff757f) in 40 s"
  fi
  snap cap
  chk "S8 julia red is ANSI 1 of the terminal" "julia red" fg=#ff757f --after Julia
  # the second kernel: R (a kernel's first run, so the run is not the second of one kernel)
  k ":lua require('jupynvim').start_kernel(0, 'jnvfake-r')" Enter
  if _jnv_poll 60 _footers_are R 2; then echo "ok S8 after switching to jnvfake-r both code footers say R"; else
    fail_later "S8 the footers did not say R in 60 s after start_kernel(0, 'jnvfake-r')"
  fi
  sleep 1
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 2)" Enter
  k ":JupynvimRunCell" Enter
  if ! wait_text "ERROR: boom" 40; then fail_later "S8: the error of error:boom did not show in 40 s"; fi
  snap cap
  chk "S8 ERROR: is ANSI 9 of the terminal (#ff757f)" "ERROR:" fg=#ff757f --inside "ERROR: boom"
  chk "S8 the message after it is the output color" boom fg=$OUTCOLOR --inside "ERROR: boom"
  holds "S8 no ^[ on the screen" '! grep -qF "^[" "$WORK/cap.txt"'
  # a raw cell entered for editing
  k ":lua require('jupynvim.notebook.cellmode').goto_cell(0, 3)" Enter
  k Enter
  if wait_text "Raw ─╯" 15; then echo "ok S8 a raw cell being edited says Raw"; else
    fail_later "S8 the raw cell being edited does not say Raw"
  fi
  k Escape
  a_end 8
}

# ── S9 the undo file across the library ─────────────────────────────────────
# Rows are byte-identical with and without the library (D3), or rundo refuses the undo file. Only a
# cell run after the library is up puts the library's rows in the buffer: a saved notebook opened
# from nothing shows the Lua builder's rows and nothing rewrites them later (S4).
#
# S9_NO_UNDO: seq_last of this notebook with no undo file, measured; a file that is read is above it.
# a_undo_check LABEL WORD SOURCE: the history is back, and u takes the edit back to SOURCE
a_undo_check() {
  local label="$1" word="$2" source="$3" seq line
  if ! wait_text "$word" 40; then fail_later "S9 $label: the notebook did not open"; return 1; fi
  nv_sync
  seq="$(rec 'vim.fn.undotree().seq_last')"
  holds "S9 $label: the undo file was read (seq_last $seq, $S9_NO_UNDO with none)" '[ "${seq:-0}" -gt "$S9_NO_UNDO" ]'
  k g g; k Enter; k u; k Escape; k Escape
  line="$(rec 'vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]')"
  holds "S9 $label: u took the edit back ($line)" '[ "$line" = "$source" ]'
}
# a_edit_save: edit the first cell's source, save and quit
a_edit_save() {
  k Escape; k Escape
  k g g; k Enter; k A; type_text " # edited"; k Escape; k Escape
  save
  holds "S9 the edit is saved" 'grep -q "# edited" "$WORK/nb.ipynb"'
  k ":qa!" Enter
  a_wait_exit 15 || fail_later "S9: nvim did not quit after :qa!"
}
_native_ready() { [ "$(rec 'require("jupynvim.notebook.outtext").native_ready()')" = "true" ]; }
# the first cell's colored output row: which builder it was read from
S9_DOC='(function() local N = require("jupynvim.notebook"); local e = N.paint_entries(N.get(0).cells[1])[1]; local _, a = next(e and e.ansi or {}); local d = a and a[1][3].rec.doc; return d and d.kind or "none" end)()'
S9_CODE='print("\x1b[31mred stream\x1b[0m"); print("spin -\b \bdone\a")'
case_9() {
  a_begin "S9 the undo file is read with the library on and off"
  local doc
  # the control: this notebook with no undo file at all
  mknb "$WORK/in.ipynb" "$S9_CODE"
  a_fresh
  A_NVENV="JUPYNVIM_NATIVE=off" A_HOLD=1 a_launch "$WORK/in.ipynb"
  if ! wait_text "─╯" 40; then fail_later "S9: the notebook did not open"; a_end 9; return; fi
  nv_sync
  S9_NO_UNDO="$(rec 'vim.fn.undotree().seq_last')"
  k ":qa!" Enter
  a_wait_exit 15 || fail_later "S9: nvim did not quit after :qa!"

  # the library's rows into the buffer, its undo file read with the library off
  a_fresh
  a_launch "$WORK/in.ipynb"
  if ! wait_text "─╯" 40; then fail_later "S9: the notebook did not open"; a_end 9; return; fi
  wait_kernel 60 || fail_later "S9: the kernel did not start"
  _jnv_poll 20 _native_ready || fail_later "S9: the library did not become ready"
  k ":JupynvimRunAll" Enter
  _jnv_poll 40 _cells_run 1 || fail_later "S9: the cell did not run"
  wait_text "spin done" 20 || fail_later "S9: the output did not show"
  _jnv_poll 20 _s9_doc || fail_later "S9: the output's record has no library doc"
  doc="$(rec "$S9_DOC")"
  holds "S9 the rows of the run came from the library's doc ($doc)" '[ "$doc" = "JNO1" ] || [ "$doc" = "JNOW" ]'
  a_edit_save
  A_HOLD=1 A_NVENV="JUPYNVIM_NATIVE=off" a_launch ""
  a_undo_check "a run with the library, reopened with JUPYNVIM_NATIVE=off" "spin done" "$S9_CODE"
  k ":qa!" Enter
  a_wait_exit 15 || fail_later "S9: nvim did not quit after :qa!"

  # the Lua builder on both sides: a saved notebook shows its rows, with the library on or off
  mk_saved "$WORK/saved.ipynb"
  a_fresh
  A_HOLD=1 a_launch "$WORK/saved.ipynb"
  if ! wait_text "red stream" 40; then fail_later "S9: the notebook did not open"; a_end 9; return; fi
  nv_sync
  S9_NO_UNDO="$(rec 'vim.fn.undotree().seq_last')"
  a_edit_save
  A_HOLD=1 A_NVENV="JUPYNVIM_NATIVE=off" a_launch ""
  a_undo_check "saved rows (the Lua builder's on both sides), reopened with JUPYNVIM_NATIVE=off" "red stream" 'print("saved")'
  k ":qa!" Enter
  a_wait_exit 15 || fail_later "S9: nvim did not quit after :qa!"
  A_HOLD=1 a_launch ""
  a_undo_check "saved rows (the Lua builder's on both sides), reopened with the library" "red stream" 'print("saved")'
  a_end 9
}
_s9_doc() { case "$(rec "$S9_DOC")" in JNO1|JNOW) return 0 ;; *) return 1 ;; esac; }

# ── S10 B3: a window of colored rows redraws within the budget ──────────────
IFS= read -r -d '' S10_CODE <<'PYC'
for i in range(80):
    print("%02d \x1b[38;5;196m256\x1b[0m \x1b[38;2;10;200;30mtrue\x1b[0m \x1b[4munder\x1b[24m \x1b[3mital\x1b[23m \x1b[9mstrike\x1b[29m \x1b[7mrev\x1b[27m \x1b[2mdim\x1b[22m \x1b[44mbg\x1b[49m \x1b[1;32mbold\x1b[0m" % i)
PYC
case_10() {
  a_begin "S10 (B3) 30 redraws of a 40-row window of colored rows"
  A_ROWS=42 a_run 1 "$S10_CODE" || { a_end 10; return; }
  # the window on rows 41 to 79 of the print: every row of it an output row
  k ":lua vim.fn.winrestview({ topline = 45, lnum = 45 })" Enter
  wait_text "79 256 true" 20 || fail_later "S10: the window did not move to rows 41 to 79"
  snap cap
  holds "S10 rows 41 to 79 of the print fill the window, no footer in it" 'grep -q "▌  *41 256 true" "$WORK/cap.txt" && grep -q "▌  *79 256 true" "$WORK/cap.txt" && ! grep -q "Python ─╯" "$WORK/cap.txt"'
  chk "S10 a row of the window is drawn in color" 256 fg=#ff0000 --inside "50 256 true"
  k ":lua local s = require('jupynvim.notebook.ansi')._stats; for k in pairs(s) do s[k] = 0 end" Enter
  nv_sync
  local i
  for i in $(seq 1 30); do tmux send-keys -t "$S" ":redraw!" Enter; sleep 0.08; done
  nv_sync
  local stats
  stats="$(rec 'vim.json.encode(require("jupynvim.notebook.ansi")._stats)')"
  local verdict
  verdict="$(python3 -I - "$stats" 40 <<'PYS'
import json, sys
s = json.loads(sys.argv[1])
height = int(sys.argv[2])
wins = s.get("wins", 0)
if wins < 30:
    print("FAIL %d redraws of the window were seen, 30 sent (%s)" % (wins, s)); sys.exit(1)
mean_ms = s["ns"] / wins / 1e6
rows = s["rows"] / wins
bad = []
if mean_ms > 3.0:
    bad.append("mean %.3f ms per redraw is over 3 ms" % mean_ms)
if rows > height:
    bad.append("%.1f rows looked at per redraw, the window shows %d" % (rows, height))
print("%s mean %.3f ms per redraw over %d redraws, %.1f rows and %.0f marks per redraw%s"
      % ("FAIL" if bad else "ok", mean_ms, wins, rows, s["marks"] / wins, ("; " + "; ".join(bad)) if bad else ""))
sys.exit(1 if bad else 0)
PYS
)" || FAILS=$((FAILS + 1))
  printf 'S10 %s\n' "$verdict" | sed -e 's/^S10 FAIL/FAIL S10/' -e 's/^S10 ok/ok S10/'
  a_end 10
}

# ── S11 B6: the OSC 4 questions ─────────────────────────────────────────────
# The init writes a marker question (color 250) at VimEnter, ahead of what the plugin asks, so the
# wrapper's log says what came before and after VimEnter without a clock.
case_11() {
  a_begin "S11 (B6) 16 OSC 4 questions after VimEnter, none without termguicolors"
  mk_saved "$WORK/saved.ipynb"
  a_fresh
  a_launch "$WORK/saved.ipynb"
  if ! wait_text "red stream" 40; then fail_later "S11: the notebook did not open"; a_end 11; return; fi
  jnv_wait_lines "$WORK/osc4.log" 17 20 || true
  sleep 2
  local seq marker
  seq="$(awk '{print $2}' "$WORK/osc4.log" | tr '\n' ' ')"
  holds "S11 the log holds the VimEnter marker, then the 16 questions 0 to 15 once each, in order ($seq)" \
    '[ "$seq" = "250 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 " ]'
  A_TGC=0 a_launch "$WORK/saved.ipynb"
  if ! wait_text "red stream" 40; then fail_later "S11: the notebook did not open without termguicolors"; a_end 11; return; fi
  if wait_style 20 red fg=1 --inside "red stream"; then echo "ok S11 without termguicolors red is palette color 1"; else
    fail_later "S11 without termguicolors red is not palette color 1 in 20 s"
  fi
  sleep 4
  seq="$(awk '{print $2}' "$WORK/osc4.log" | tr '\n' ' ')"
  holds "S11 without termguicolors nothing is asked but the marker ($seq)" '[ "$seq" = "250 " ]'
  a_end 11
}

# ── S12 (D23) a progress bar rewritten with \r keeps its color on every frame ─
IFS= read -r -d '' S12_CODE <<'PYC'
import sys, time
for i in range(30):
    sys.stdout.write("\r\x1b[32m" + "#" * (i + 1) + "\x1b[0m " + str(i + 1) + "/30")
    sys.stdout.flush()
    time.sleep(0.1)
print()
PYC
case_12() {
  a_begin "S12 (D23) a progress bar rewritten ten times a second: 40 captures 100 ms apart"
  mknb "$WORK/in.ipynb" "$S12_CODE"
  a_fresh
  a_launch "$WORK/in.ipynb"
  if ! wait_text "─╯" 40; then fail_later "S12: the notebook did not open"; a_end 12; return; fi
  if ! wait_kernel 60; then fail_later "S12: the kernel did not start"; a_end 12; return; fi
  k ":JupynvimRunCell" Enter
  local i
  for i in $(seq -w 1 40); do
    tmux capture-pane -t "=$S:" -p -e -N > "$WORK/frame_$i.cap"
    sleep 0.1
  done
  local out
  out="$(capq bar "S12 the bar" "$COLS" "$ROWS" --fg '#c3e88d' --min-shown 12 "$WORK"/frame_*.cap)" || FAILS=$((FAILS + 1))
  printf '%s\n' "$out"
  a_end 12
}

# ── S13 (AN-01) a DataFrame as IJulia sent it: #42's own example ────────────
# df_notebook OUT: one code cell with a saved execute_result holding only text/plain, the text of
# the corpus entry ijulia_dataframe_result (a real IJulia 1.12 capture, read from the one corpus
# file), in a notebook of the Julia kernelspec; no kernel runs.
df_notebook() {
  python3 -I - "$1" "$FX/corpus.json" <<'PYNB'
import json, sys
out, corpus = sys.argv[1:3]
entry = next(e for e in json.load(open(corpus, encoding="utf-8")) if e["name"] == "ijulia_dataframe_result")
cell = {"cell_type": "code", "id": "d1", "metadata": {}, "source": entry["code"],
        "execution_count": 1,
        "outputs": [{"output_type": "execute_result", "execution_count": 1, "metadata": {},
                     "data": {"text/plain": entry["text"]}}]}
json.dump({"cells": [cell], "nbformat": 4, "nbformat_minor": 5,
           "metadata": {"kernelspec": {"name": "jnvfake-julia", "language": "julia", "display_name": "Fake Julia"},
                        "language_info": {"name": "julia"}}},
          open(out, "w", encoding="utf-8"))
PYNB
}
case_13() {
  a_begin "S13 (AN-01) a saved IJulia DataFrame shows its bold header and grey type cells, no ^[, footer Julia"
  a_fake_kernels S13 || { a_end 13; return; }
  df_notebook "$WORK/df.ipynb" || { fail_later "S13: the notebook could not be written"; a_end 13; return; }
  a_fresh
  A_HOLD=1 a_launch "$WORK/df.ipynb"
  if ! wait_text "3×2 DataFrame" 40; then fail_later "S13: the saved DataFrame did not show"; a_end 13; return; fi
  if [ "$BEFORE" = 1 ]; then
    snap cap
    holds "S13 before: the capture shows the escapes as ^[[1m3×2 DataFrame^[[0m" \
      'grep -qF "^[[1m3×2 DataFrame^[[0m" "$WORK/cap.txt"'
    a_end 13
    return
  fi
  # the text shows at the first paint; the colors come when the library is ready (S4 holds the budget)
  if wait_style 20 "3×2 DataFrame" b=1; then echo "ok S13 the colors showed"; else
    fail_later "S13 the title was not bold 20 s after the text showed"
  fi
  snap cap
  holds "S13: no ^[ anywhere on the screen" '! grep -qF "^[" "$WORK/cap.txt"'
  holds "S13: no ESC in the capture beyond its own color codes" \
    '! sed -e "s/\x1b\[[0-9;:]*m//g" "$WORK/cap.cap" | grep -q "$(printf "\033")"'
  holds "S13: the title row reads 3×2 DataFrame" '[ "$(rowtext "3×2 DataFrame")" = "3×2 DataFrame" ]'
  chk "S13 the title 3×2 DataFrame is bold" "3×2 DataFrame" b=1
  chk "S13 the header cell Row is bold" Row b=1
  chk "S13 the type cell Int64 is ANSI 8 of the terminal" Int64 fg=#444a73
  chk "S13 the type cell String is ANSI 8 of the terminal" String fg=#444a73
  footers_say Julia 1 "S13 the code footer says Julia, none says Python"
  a_end 13
}

# ── S14 (AN-05) a program clears its own row ────────────────────────────────
# out_rows FILE N: the rows of the Nth cell's outputs in a capture: what stands between its footer
# and the next cell's top border (or the end of the buffer), the bar and the gutter dropped, blank
# rows left out.
out_rows() {
  awk -v want="$2" '/─╯/ { n++; next } n == want && (/╭/ || /^~/ || /^nb\.ipynb/) { exit } n == want' "$1" | sed -e 's/^[▌ ]*//' | grep .
}
# The cells are the corpus entries' own (real ipykernel captures), one source for the code and for
# the saved text; a last cell that prints is the control.
clear_cells() {
  python3 -I - "$FX/corpus.json" "$1" <<'PYC'
import json, sys
corpus, want = sys.argv[1:3]
by = {e["name"]: e for e in json.load(open(corpus, encoding="utf-8"))}
names = ["progress_row_cleared", "progress_row_cleared_then_text", "row_cleared_before_carriage_return"]
if want == "codes":
    print(json.dumps([by[n]["code"] for n in names]))
else:
    cells = [{"cell_type": "code", "id": "k%d" % i, "metadata": {}, "source": by[n]["code"], "execution_count": i + 1,
              "outputs": [{"output_type": "stream", "name": "stdout", "text": by[n]["text"]}]}
             for i, n in enumerate(names)]
    cells.append({"cell_type": "code", "id": "k9", "metadata": {}, "source": "print('kept')", "execution_count": 4,
                  "outputs": [{"output_type": "stream", "name": "stdout", "text": "kept\n"}]})
    json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
               "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}},
              open(want, "w", encoding="utf-8"))
PYC
}
# clear_rows WHAT: the four cells' output rows on the last snap hold exactly what the cells left
clear_rows() {
  local what="$1" one two three four
  one="$(out_rows "$WORK/cap.txt" 1)"; two="$(out_rows "$WORK/cap.txt" 2)"
  three="$(out_rows "$WORK/cap.txt" 3)"; four="$(out_rows "$WORK/cap.txt" 4)"
  holds "S14 $what: the loop that ends with \\r ESC[K leaves no row ($one)" '[ -z "$one" ]'
  holds "S14 $what: the loop that ends with \\r ESC[Kdone leaves done ($two)" '[ "$two" = "done" ]'
  holds "S14 $what: text, ESC[2K and \\r leave no row ($three)" '[ -z "$three" ]'
  holds "S14 $what: a cell that prints keeps its row ($four)" '[ "$four" = "kept" ]'
}
case_14() {
  a_begin "S14 (AN-05) a cell that clears its own progress row leaves no row"
  local codes c1 c2 c3
  codes="$(clear_cells codes)" || { fail_later "S14: the corpus could not be read"; a_end 14; return; }
  c1="$(python3 -I -c 'import json, sys; print(json.loads(sys.argv[1])[0])' "$codes")"
  c2="$(python3 -I -c 'import json, sys; print(json.loads(sys.argv[1])[1])' "$codes")"
  c3="$(python3 -I -c 'import json, sys; print(json.loads(sys.argv[1])[2])' "$codes")"
  A_ROWS=40 a_run 4 "$c1" "$c2" "$c3" "print('kept')" || { a_end 14; return; }
  snap cap
  clear_rows "run on the kernel"
  clear_cells "$WORK/cleared.ipynb" || { fail_later "S14: the notebook could not be written"; a_end 14; return; }
  a_fresh
  A_ROWS=40 A_HOLD=1 a_launch "$WORK/cleared.ipynb"
  if ! wait_text "kept" 40; then fail_later "S14: the saved notebook did not show"; a_end 14; return; fi
  _jnv_poll 20 _native_ready || fail_later "S14: the library did not become ready"
  nv_sync
  snap cap
  clear_rows "saved"
  a_fresh
  A_ROWS=40 A_HOLD=1 A_NVENV="JUPYNVIM_NATIVE=off" a_launch "$WORK/cleared.ipynb"
  if ! wait_text "kept" 40; then fail_later "S14: the notebook did not show with the library off"; a_end 14; return; fi
  nv_sync
  snap cap
  clear_rows "saved, the library off"
  a_end 14
}

# ── S15 backspaces and other control bytes ──────────────────────────────────
# bs_cells codes: the cell that writes 7-Zip's real capture in chunks. bs_cells FILE: a notebook
# saved with the corpus's real captures as its outputs.
bs_cells() {
  python3 -I - "$FX/corpus.json" "$1" <<'PYC'
import json, sys
corpus, want = sys.argv[1:3]
by = {e["name"]: e for e in json.load(open(corpus, encoding="utf-8"))}
if want == "code":
    print('import json, sys\n'
          't = next(e["text"] for e in json.load(open(%r, encoding="utf-8")) if e["name"] == "sevenzip_progress")\n'
          'for i in range(0, len(t), 97):\n'
          '    sys.stdout.write(t[i:i + 97]); sys.stdout.flush()' % corpus)
else:
    names = ["sevenzip_progress", "pip_spinner", "bell_in_text", "keras_style_progress"]
    cells = [{"cell_type": "code", "id": "k%d" % i, "metadata": {}, "source": "x = %d" % i, "execution_count": i + 1,
              "outputs": [{"output_type": "stream", "name": "stdout", "text": by[n]["text"]}]}
             for i, n in enumerate(names)]
    json.dump({"cells": cells, "nbformat": 4, "nbformat_minor": 5,
               "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}},
              open(want, "w", encoding="utf-8"))
PYC
}
BS_ZIP_ROWS='7-Zip [64] 17.05 : Copyright (c) 1999-2021 Igor Pavlov : 2017-08-28
p7zip Version 17.05 (locale=utf8,Utf16=on,HugeFiles=on,64 bits,16 CPUs LE)
Scanning the drive:
1 file, 40000000 bytes (39 MiB)
Creating archive: out.7z
Items to compress: 1
Files read from disk: 1
Archive size: 40002239 bytes (39 MiB)
Everything is Ok'
# bs_common WHAT: the rows every view of the capture has, and no control byte drawn as ^H or ^G
bs_common() {
  local what="$1" zip
  zip="$(out_rows "$WORK/cap.txt" 1)"
  holds "S15 $what: 7-Zip's counter leaves the rows a terminal shows, none of its 2,020 backspaces" '[ "$zip" = "$BS_ZIP_ROWS" ]'
  holds "S15 $what: no ^H or ^G on the screen" '! grep -qE "\^[HG@?]" "$WORK/cap.txt"'
}
case_15() {
  a_begin "S15 backspaces and other control bytes show as nothing"
  local code two three
  code="$(bs_cells code)" || { fail_later "S15: the corpus could not be read"; a_end 15; return; }
  A_ROWS=60 a_run 4 "$code" '!printf "build ... -\b \bdone\n"' 'print("ding\a dong")' "print('kept')" || { a_end 15; return; }
  wait_text "kept" 20 || fail_later "S15: the last cell's row did not show"
  snap cap
  bs_common "run on the kernel"
  two="$(out_rows "$WORK/cap.txt" 2)"; three="$(out_rows "$WORK/cap.txt" 3)"
  holds "S15 a spinner on IPython's pty: build ... done ($two)" '[ "$two" = "build ... done" ]'
  holds "S15 a bell shows as nothing ($three)" '[ "$three" = "ding dong" ]'
  bs_cells "$WORK/bs.ipynb" || { fail_later "S15: the notebook could not be written"; a_end 15; return; }
  local mode
  for mode in on off; do
    a_fresh
    if [ "$mode" = off ]; then
      A_ROWS=60 A_HOLD=1 A_NVENV="JUPYNVIM_NATIVE=off" a_launch "$WORK/bs.ipynb"
    else
      A_ROWS=60 A_HOLD=1 a_launch "$WORK/bs.ipynb"
    fi
    if ! wait_text "3/3 [===>]" 40; then fail_later "S15: the saved notebook did not show (library $mode)"; a_end 15; return; fi
    [ "$mode" = off ] || _jnv_poll 20 _native_ready || fail_later "S15: the library did not become ready"
    nv_sync
    snap cap
    bs_common "saved, the library $mode"
    two="$(out_rows "$WORK/cap.txt" 2 | sed -n 2p)"; three="$(out_rows "$WORK/cap.txt" 3)"
    holds "S15 saved, the library $mode: pip's spinner leaves done ($two)" '[ "$two" = "  Preparing metadata (pyproject.toml) ... done" ] || [ "$two" = "Preparing metadata (pyproject.toml) ... done" ]'
    holds "S15 saved, the library $mode: a bell and a bell alone show as nothing ($three)" '[ "$three" = "ding dong" ]'
    holds "S15 saved, the library $mode: keras' frames leave the last one" '[ "$(out_rows "$WORK/cap.txt" 4)" = "3/3 [===>] - 3s - loss: 0.6" ]'
  done
  a_end 15
}

# ── S16 a change of the 16 colors reaches the screen ────────────────────────
S16_CODE='print("\x1b[31mred\x1b[0m \x1b[2;31mfaint\x1b[0m \x1b[41mback\x1b[0m")'
case_16() {
  a_begin "S16 JupynvimAnsi<n> changed by hand reaches the screen, with no redraw asked for"
  local rows="red faint back" r0 r1
  a_run 1 "$S16_CODE" || { a_end 16; return; }
  wait_style 20 red fg=#ff757f --inside "$rows" || fail_later "S16: red did not become the terminal's color"
  snap cap
  chk "S16 before: the terminal's red" red fg=#ff757f --inside "$rows"
  chk "S16 before: the terminal's red as a background" back bg=#ff757f --inside "$rows"
  k ":hi JupynvimAnsi1 guifg=#ff5555" Enter
  wait_style 10 red fg=#ff5555 --inside "$rows" || fail_later "S16: red did not follow the :hi"
  snap cap
  chk "S16 the README's :hi: the red output changed" red fg=#ff5555 --inside "$rows"
  chk "S16 ...the dimmed red too, halfway to the canvas" faint 'fg~#913d46' --inside "$rows"
  chk "S16 ...and the red background" back bg=#ff5555 --inside "$rows"
  # a colorscheme clears the group: the terminal's red is back. The second :colorscheme changes
  # no palette, so nothing but the compare can bring the autocommand's color to the outputs; the
  # autocommand comes after setup(), so it runs after the plugin's own ColorScheme handler
  k ":colorscheme default" Enter
  wait_style 10 red fg=#ff757f --inside "$rows" || fail_later "S16: red did not go back to the terminal's after :colorscheme"
  k ":lua vim.api.nvim_create_autocmd('ColorScheme', { callback = function() vim.cmd('hi JupynvimAnsi1 guifg=#00ff88') end })" Enter
  k ":colorscheme default" Enter
  wait_style 10 red fg=#00ff88 --inside "$rows" || fail_later "S16: red did not follow the ColorScheme autocommand"
  snap cap
  chk "S16 a ColorScheme autocommand after the plugin's: the output has its color" red fg=#00ff88 --inside "$rows"
  chk "S16 ...and the background" back bg=#00ff88 --inside "$rows"
  # the real OptionSet, after VimEnter: what Neovim's OSC 11 handler does on every answer
  r0="$(rec 'require("jupynvim.notebook.ansi")._stats.redefines')"
  k ":let &background = &background" Enter
  nv_sync
  r1="$(rec 'require("jupynvim.notebook.ansi")._stats.redefines')"
  holds "S16 'background' set to the value it has redefines nothing ($r0 then $r1)" '[ "$r0" = "$r1" ]'
  k ":set background=light" Enter
  nv_sync
  r1="$(rec 'require("jupynvim.notebook.ansi")._stats.redefines')"
  holds "S16 'background' changed redefines ($r0 then $r1)" '[ "$r1" -gt "$r0" ]'
  a_end 16
}

run_cases "$@"
finish "ansi screen"
