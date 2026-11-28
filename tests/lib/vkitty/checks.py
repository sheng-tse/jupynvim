#!/usr/bin/env python3
"""Checks for the real-notebook screen tests of tests/screen/vkitty/vkitty_screen.sh.

    checks.py grid   REC MARK CAP [--cursor X,Y]
    checks.py cuts   REC
    checks.py case3  --writer yes|no CUTS SPLICES DROPS BODY WARNS
    checks.py toprow CAP
    checks.py tiles  REC MARK PNG [--no-images] [--expect-rows A:B] [--expect-cols A:B]
    checks.py fit    REC MARK
    checks.py stats  REC
    checks.py place  REC MARK --source PNG [--meta W,H] [--scale S] --max-cols N [--nth K]
                     [--cap-cols C] [--cap-rows R] [--ssim-min X]
    checks.py anim   REC --from MARK --to MARK [--apc-bytes-max N] [--changes-min N]
                     [--changes-max N] [--first-change-max-ms MS] [--ids-min N]
                     [--shown-at MARK --ids A,B,... --clock K [--tol T]]
    checks.py uploads REC [MARK] [--medium s|t|d] [--max-wire N] [--once] [--count N]
                     [--transmissions N] [--images N] [--placements N] [--deletes-min N]
                     [--deletes-max N]
                     [--key-absent KEY]... [--key-present KEY]... [--paths-under DIR]
                     [--file-medium] [--left-tmpdir DIR] [--send-within-ms MS]
                     [--dsr-after-each] [--commands-min N] [--commands-max N] [--since MARK]

REC is a recording folder (relay.py --rec), MARK a mark it holds (a name used more than once
means its last occurrence), CAP a tmux capture-pane -p -e -N dump, PNG the picture the test
transmitted.

grid     the emulator's screen at MARK against the capture, cell by cell (text, width and the style
         keys grid_tmux.compare checks) and the cursor. Each difference is a FAIL line.
cuts     prints one line, cuts=N splices=M tmux_drops=D body_other=B warnings=W, from the snapshot
         at the end of the recording, then the first five warnings as `warning: TEXT` lines. Each
         count names a way a second writer's bytes mix with the first writer's:
           cuts        escape sequences and strings (CSI, ESC, OSC, DCS, APC) that an ESC, CAN or
                       SUB cut off before their end
           splices     escape sequences that arrived inside an unfinished UTF-8 character (behind
                       tmux the character survives, so the screen is the same)
           tmux_drops  passthrough DCSs that tmux drops (too long, not tmux, or open past its timer)
           body_other  tokens other than APC inside passthrough bodies, which tmux hands to the
                       outer terminal, outside its own grid
           warnings    the emulator's warnings (a count only)
         Always exit 0; the test asserts the values.
case3    the rule of the plot_full screen case (tests/screen/vkitty/vkitty_screen.sh case 3), from
         the counts `cuts` printed. Prints one line, fail=yes|no grid=run|skip tiles=run|skip.
         --writer yes (the tree has one in-order writer): fail=yes when any of CUTS, SPLICES, DROPS
         or BODY is not 0, and the grid and tile checks run. --writer no (a second writer may land
         inside the editor's output): fail=no; the grid check is skipped when BODY is above 0
         (foreign tokens came out of passthrough bodies, drawn by the outer terminal outside tmux's
         grid); the tile check is skipped when CUTS + DROPS + BODY + WARNS is above 0 (splices alone
         never skip: behind tmux the character survives).
toprow   prints the row index (the diacritic that names the image row) of the first placeholder
         cell on the top screen row that carries one, or -1 when there is none.
tiles    the emulator's render against the picture, one placeholder run at a time: the run's cells
         show the picture's rows and columns the run names (the picture is the image's own size,
         624 x 528 px, one pixel per pixel). A difference above 1 in any channel of any pixel fails.
         The visible image rows are printed as A:B, both ends inclusive, and the image columns the
         placeholder runs cover as A:B too; --expect-rows A:B and --expect-cols A:B assert them (a
         placeholder grid one column short shows the right pixels in every cell it has, so only
         the columns tell). With --no-images the render draws no image, so the check must fail.
fit      the picture of a placement that is not the box's size: the 48 x 16 cell box (624 x 528 px)
         holds the image fitted and centred, as Ghostty's renderPlacement does. The letterbox bands,
         two pixels from the image edge excluded, must be the cell background exactly. The image
         region must reach SSIM 0.97 against the transmitted RGBA composited over that background
         and resized with PIL's bilinear filter.
stats    the per-image transmissions and wire bytes, the totals (cuts=N splices=M among them), and
         the APC and transmit bytes of each mark interval. It fails only when the per-image wire
         bytes break the rule for the stream: with no a=q query in it they add up to the total
         transmit_wire_bytes exactly; with queries they add up to at most the total, since a
         query's payload counts in the total and in no image.

place    the nth image on the screen at MARK (placement boxes in top-down order: the runs of one
         image id with one box origin; one picture shown twice is two) against the rule of the
         image pipeline (D4): its intended size is the --meta width and height (one of them
         given: the other follows the source's aspect) else the --source picture's pixels, times
         --scale; scaled down, never up, to --max-cols columns (and --cap-cols, --cap-rows when
         the options of the editor give them) and 297 cells; the box is ceil(disp_w / cell_w)
         columns by ceil(disp_h / cell_h) rows (the cell is the recording's, 13 x 33 by default),
         and the box must be on the screen whole. The terminal's stored image is the canvas,
         cols*cell_w by rows*cell_h pixels. The region the picture covers (disp_w by disp_h at the
         top left of the box) must reach SSIM 0.97 against the source composited over the cell
         background and resized with Pillow's bilinear filter, and the padding of the canvas (the
         rest of the box, two pixels from the picture excluded) must be the cell background
         exactly.
anim     what a stretch of the recording between two marks shows of an animation: the APC bytes
         the terminal received, how often the placeholder cells settled on another image id (a
         frame change; a recolour that reaches the screen in two writes is one), how many ids they
         went through, and how long after the first mark the first change came. Each option is a
         bound on one of them. --shown-at MARK checks the frame on screen at that mark against the
         clock the editor reported (--clock K, the 1-based frame of its clock, --ids the image ids
         of the frames in order, --tol frames of difference, 1 by default).
uploads  what the terminal was sent, from the transmit commands in the recording (every a=t, a=T
         and a=f command with its keys and payload size) and the snapshot's counts: --medium every
         transmit uses that medium (s shared memory, t a temporary file, d direct); --max-wire
         every transmit that is not direct has a payload of at most N bytes; --once every image id
         was transmitted once; --count N the number of images transmitted; --deletes-min and
         --deletes-max the number of a=d commands; --key-absent and --key-present name a key
         (S, O, o, ...) that no transmit, or every transmit, carries; --transmissions N the number
         of transmissions (every medium); --images N the images the terminal still holds in its
         storage at the end (or at MARK); --placements N the pictures shown on the screen then;
         --paths-under DIR every t=t payload is the base64 of one path under DIR whose name
         starts tty-graphics-protocol-jnv; --file-medium the editor asked the two questions
         (shared memory, then a file) before it sent a picture, the terminal refused the first
         and read the second and every file after it; --left-tmpdir DIR no
         tty-graphics-protocol-jnv file is in DIR now and no shared-memory object the recording
         names can be opened; --send-within-ms MS the first transmit came within MS ms after the
         first question; --dsr-after-each every direct transmission is followed by a status
         request (ESC [ 5 n) before the next one starts; --commands-min and --commands-max bound
         the number of transmit commands that open a transmission (the chunks of a direct one are
         not counted); --since MARK restricts the commands these look at to those after MARK, and
         a MARK argument ends the stream they look at.

Exit status: 0 the check passes, 1 the check fails, 2 a usage or input error.
"""
import argparse
import base64
import os
import re
import sys
import traceback

sys.dont_write_bytecode = True   # a run of the harness writes no bytecode into the repository tree

_LIB = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _LIB not in sys.path:
    sys.path.insert(0, _LIB)

from vkitty import grid_tmux  # noqa: E402
from vkitty import style as _style  # noqa: E402
from vkitty import unicode_place  # noqa: E402
from vkitty.recording import Recording  # noqa: E402

BOX_COLS = 48                # the placement box of jupynvim's images (init.lua image_cols)
BOX_ROWS = 16                # (image_rows)
CELL_W = 13
CELL_H = 33
BOX_W = BOX_COLS * CELL_W    # 624
BOX_H = BOX_ROWS * CELL_H    # 528
TILE_TOLERANCE = 1           # max abs difference per channel that a tile may show
SSIM_MIN = 0.97
EDGE_GAP = 2                 # pixels next to the image edge that the band check leaves out
TOPROW_COLS = 512            # the width a capture line is read with (wider than any screen)
MAX_LINES = 10               # difference lines printed before the rest are counted


class UsageError(Exception):
    pass


def _pair(text, sep, what):
    match = re.match(r"^(-?\d+)%s(-?\d+)$" % re.escape(sep), text or "")
    if match is None:
        raise UsageError("%s takes two numbers separated by %r" % (what, sep))
    return int(match.group(1)), int(match.group(2))


def _read_capture(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def _snapshot(rec, mark):
    if mark is None:
        return rec.snapshot()
    return rec.snapshot(at=mark)


def _warnings(snap):
    for line in snap.warnings:
        print("warning: %s" % line)


def _fail(lines):
    for line in lines:
        print("FAIL %s" % line)
    return 1


def _single_image(snap, what):
    """The one image id the placeholder runs name; a usage of the wrong shape fails the check."""
    if not snap.virtual:
        raise AssertionError("%s: no placeholder run on the screen" % what)
    ids = sorted({v["image_id"] for v in snap.virtual})
    if len(ids) != 1:
        raise AssertionError("%s: %d image ids among the placeholder runs, one expected (%r)"
                             % (what, len(ids), ids))
    return ids[0]


# ------------------------------------------------------------------ grid ---

def cmd_grid(args):
    rec = Recording.load(args.rec)
    emu = _snapshot(rec, args.mark)
    cap = grid_tmux.parse_capture(_read_capture(args.cap), emu.cols, emu.rows)
    cursor = _pair(args.cursor, ",", "--cursor") if args.cursor else None
    notes = []
    diffs = grid_tmux.compare(emu, cap, cursor=cursor, notes=notes)
    if cursor is None:
        notes.append("note: no --cursor given, the cursor is not compared")
    for line in notes:
        print(line)
    _warnings(emu)
    if diffs:
        for line in diffs[:MAX_LINES]:
            print("FAIL grid %s: %s" % (args.mark, line))
        if len(diffs) > MAX_LINES:
            print("FAIL grid %s: %d more differences" % (args.mark, len(diffs) - MAX_LINES))
        print("FAIL grid %s: %d difference(s)" % (args.mark, len(diffs)))
        return 1
    print("ok grid %s: the emulator and tmux agree on %dx%d (cursor %s)"
          % (args.mark, emu.cols, emu.rows, "compared" if cursor else "not compared"))
    return 0


# ------------------------------------------------------------------ cuts ---

def cmd_cuts(args):
    rec = Recording.load(args.rec)
    snap = rec.snapshot()
    stats = snap.stats
    tmux = stats["tmux"]
    print("cuts=%d splices=%d tmux_drops=%d body_other=%d warnings=%d"
          % (stats["cuts"], stats["splices"], tmux["discards"] + tmux["timer_drops"],
             tmux["body_other"], len(snap.warnings)))
    for text in snap.warnings[:5]:
        print("warning: %s" % text)
    return 0


# ----------------------------------------------------------------- case3 ---

def case3_rule(writer, cuts, splices, drops, body, warns):
    """(fail, grid runs, tiles run) for the plot_full screen case; see the module docstring."""
    if writer == "yes":
        return (cuts or splices or drops or body) != 0, True, True
    return False, body == 0, cuts + drops + body + warns == 0


def cmd_case3(args):
    fail, grid, tiles = case3_rule(args.writer, args.cuts, args.splices, args.drops, args.body,
                                   args.warns)
    print("fail=%s grid=%s tiles=%s" % ("yes" if fail else "no", "run" if grid else "skip",
                                        "run" if tiles else "skip"))
    return 0


# ---------------------------------------------------------------- toprow ---

def cmd_toprow(args):
    snap = grid_tmux.parse_capture(_read_capture(args.cap), TOPROW_COLS, 1)
    value = -1
    for text, _sid, _width in snap.cells[0]:
        if not text.startswith(unicode_place.PLACEHOLDER_CHAR):
            continue
        for ch in text[1:]:
            index = unicode_place.DIAC_INDEX.get(ord(ch))
            if index is not None:
                value = index
                break
        if value != -1:
            break
    print(value)
    return 0


# ----------------------------------------------------------------- tiles ---

def cmd_tiles(args):
    import numpy as np
    from PIL import Image
    from vkitty import render
    rec = Recording.load(args.rec)
    snap = _snapshot(rec, args.mark)
    failures = []
    for miss in snap.missing:
        failures.append("missing placeholder run at x=%d y=%d: %s"
                        % (miss["x"], miss["y"], miss["reason"]))
    if not snap.virtual:
        failures.append("tiles %s: no placeholder run on the screen" % args.mark)
    if failures:
        return _fail(failures)
    try:
        image_id = _single_image(snap, "tiles %s" % args.mark)
    except AssertionError as exc:
        return _fail([str(exc)])
    image = snap.images.get(image_id)
    # the box is the stored image's own size (the canvas of a placement is the box: a picture is
    # shown at its natural size, so its box is its size in cells), not a fixed size; the picture the
    # test transmitted must be that size, and the tiles are compared with it cell by cell
    if image is None:
        return _fail(["tiles %s: image %d is not stored" % (args.mark, image_id)])
    BOX_W, BOX_H = image.width, image.height
    pic = Image.open(args.png)
    if pic.size != (BOX_W, BOX_H):
        return _fail(["tiles %s: the picture %s is %dx%d px, %dx%d expected"
                      % (args.mark, args.png, pic.size[0], pic.size[1], BOX_W, BOX_H)])
    rgba = np.asarray(pic.convert("RGBA"))
    if int(rgba[..., 3].min()) < 255:
        return _fail(["tiles %s: the picture %s is not opaque" % (args.mark, args.png)])
    expect_all = rgba[..., :3].astype(np.int16)
    warn = []
    pixels = render.render(snap, images=not args.no_images, warn=warn).astype(np.int16)
    for line in warn:
        print("warning: %s" % line)
    rows = sorted({v["row"] for v in snap.virtual})
    lo, hi = rows[0], rows[-1]
    clo = min(v["col"] for v in snap.virtual)
    chi = max(v["col"] + v["w"] - 1 for v in snap.virtual)
    print("visible image rows %d:%d (inclusive), columns %d:%d, %d tiles"
          % (lo, hi, clo, chi, len(snap.virtual)))
    if args.expect_rows is not None and (lo, hi) != args.expect_rows:
        return _fail(["tiles %s: visible image rows %d:%d, %d:%d expected"
                      % (args.mark, lo, hi, args.expect_rows[0], args.expect_rows[1])])
    if args.expect_cols is not None and (clo, chi) != args.expect_cols:
        return _fail(["tiles %s: visible image columns %d:%d, %d:%d expected"
                      % (args.mark, clo, chi, args.expect_cols[0], args.expect_cols[1])])
    worst = 0
    bad = []
    for v in snap.virtual:
        row, col, width = v["row"], v["col"], v["w"]
        expect = expect_all[row * snap.cell_h:(row + 1) * snap.cell_h,
                            col * snap.cell_w:(col + width) * snap.cell_w]
        top = snap.pad + v["y"] * snap.cell_h
        left = snap.pad + v["x"] * snap.cell_w
        got = pixels[top:top + snap.cell_h, left:left + width * snap.cell_w]
        if got.shape != expect.shape:
            bad.append("tile at x=%d y=%d lies outside the render" % (v["x"], v["y"]))
            continue
        diff = int(np.abs(got - expect).max())
        worst = max(worst, diff)
        if diff > TILE_TOLERANCE:
            bad.append("tile x=%d y=%d (image row %d, cols %d to %d): max diff %d"
                       % (v["x"], v["y"], row, col, col + width - 1, diff))
    print("max abs diff %d over %d tiles" % (worst, len(snap.virtual)))
    if bad:
        lines = ["tiles %s: %s" % (args.mark, line) for line in bad[:MAX_LINES]]
        lines.append("tiles %s: %d of %d tiles differ from the picture"
                     % (args.mark, len(bad), len(snap.virtual)))
        return _fail(lines)
    print("ok tiles %s: %d tiles match the picture (tolerance %d)"
          % (args.mark, len(snap.virtual), TILE_TOLERANCE))
    return 0


# ------------------------------------------------------------------- fit ---

def _bg_rgb(value):
    """A cell background (style_to_dict's form) as RGB; no value is the theme's background."""
    from vkitty import render
    if value is None:
        value = render.DEFAULT_THEME["bg"]
    return render._colour(value, render.DEFAULT_THEME)


def cmd_fit(args):
    import numpy as np
    from PIL import Image
    from vkitty import render, ssim
    rec = Recording.load(args.rec)
    snap = _snapshot(rec, args.mark)
    failures = []
    for miss in snap.missing:
        failures.append("missing placeholder run at x=%d y=%d: %s"
                        % (miss["x"], miss["y"], miss["reason"]))
    if failures:
        return _fail(failures)
    try:
        image_id = _single_image(snap, "fit %s" % args.mark)
    except AssertionError as exc:
        return _fail([str(exc)])
    image = snap.images.get(image_id)
    if image is None:
        return _fail(["fit %s: image %d is not stored" % (args.mark, image_id)])
    x0 = min(v["x"] - v["col"] for v in snap.virtual)
    y0 = min(v["y"] - v["row"] for v in snap.virtual)
    if any(v["x"] - v["col"] != x0 or v["y"] - v["row"] != y0 for v in snap.virtual):
        return _fail(["fit %s: the placeholder runs do not share one box" % args.mark])
    # The placement's own box: an image shows at its natural size (the library draws it 1:1 at the
    # top left of a canvas of cols x rows cells), so the box is what the placeholder runs cover.
    covered = sum(v["w"] for v in snap.virtual)
    box_rows = max(v["row"] for v in snap.virtual) + 1
    box_cols = covered // box_rows
    if covered != box_cols * box_rows:
        return _fail(["fit %s: the box is not fully on screen (%d cells in %d rows)"
                      % (args.mark, covered, box_rows)])
    BOX_W, BOX_H = box_cols * CELL_W, box_rows * CELL_H
    box_cells = [(x0 + dx, y0 + dy) for dy in range(box_rows) for dx in range(box_cols)]
    backgrounds = set()
    for x, y in box_cells:
        _text, sid, _width = snap.cells[y][x]
        style = _style.style_to_dict(snap.styles[sid])
        if style.get("inv"):
            return _fail(["fit %s: inverse placeholder cells are not modelled here" % args.mark])
        backgrounds.add(_bg_rgb(style.get("bg")))
    if len(backgrounds) != 1:
        return _fail(["fit %s: the placeholder cells have %d backgrounds, one expected"
                      % (args.mark, len(backgrounds))])
    bg = backgrounds.pop()
    w, h = image.width, image.height
    scale = min(BOX_W / w, BOX_H / h)
    dw = int(scale * w + 0.5)
    dh = int(scale * h + 0.5)
    ox = (BOX_W - dw) // 2
    oy = (BOX_H - dh) // 2
    pixels = render.render(snap).astype(np.int16)
    top = snap.pad + y0 * snap.cell_h
    left = snap.pad + x0 * snap.cell_w
    box = pixels[top:top + BOX_H, left:left + BOX_W]
    band = np.ones((BOX_H, BOX_W), dtype=bool)
    band[max(0, oy - EDGE_GAP):oy + dh + EDGE_GAP, max(0, ox - EDGE_GAP):ox + dw + EDGE_GAP] = False
    outside = box[band]
    bad_band = int(np.any(outside != np.array(bg, dtype=np.int16), axis=1).sum())
    print("image %dx%d shown at %dx%d, offset %d,%d in the %dx%d px box, background %s"
          % (w, h, dw, dh, ox, oy, BOX_W, BOX_H, "#%02x%02x%02x" % bg))
    if bad_band:
        return _fail(["fit %s: %d letterbox pixels differ from the cell background"
                      % (args.mark, bad_band)])
    rgba = np.frombuffer(image.rgba, dtype=np.uint8).reshape(h, w, 4).astype(np.float64)
    alpha = rgba[..., 3:4] / 255.0
    composed = rgba[..., :3] * alpha + np.array(bg, dtype=np.float64) * (1.0 - alpha)
    composed = np.clip(np.rint(composed), 0, 255).astype(np.uint8)
    resample = getattr(Image, "Resampling", Image).BILINEAR
    want = np.asarray(Image.fromarray(composed).resize((dw, dh), resample))
    got = box[oy:oy + dh, ox:ox + dw].astype(np.uint8)
    score = ssim.ssim(got, want)
    print("ssim %.4f of the image region (minimum %.2f)" % (score, SSIM_MIN))
    if score < SSIM_MIN:
        return _fail(["fit %s: SSIM %.4f below %.2f" % (args.mark, score, SSIM_MIN)])
    print("ok fit %s: the image is fitted and centred, the bands are the cell background"
          % args.mark)
    return 0


# ----------------------------------------------------------------- place ---

PLACE_MAX_CELLS = 297


def fit_rule(px_w, px_h, meta_w, meta_h, max_cols, cap_cols, cap_rows, cell_w, cell_h, scale):
    """The size the image pipeline shows an image at (D4, core/native/src/image/fit.rs and
    Image.fit): (disp_w, disp_h, cols, rows). Written out again here from the rule, so that a test
    reads the library's answer against its own."""
    def rnd(x):
        return max(1, int(x + 0.5))
    if meta_w and meta_h:
        iw, ih = meta_w, meta_h
    elif meta_w:
        iw, ih = meta_w, rnd(meta_w * px_h / px_w)
    elif meta_h:
        iw, ih = rnd(meta_h * px_w / px_h), meta_h
    else:
        iw, ih = px_w, px_h
    iw, ih = iw * scale, ih * scale
    cols_cap = min(max(max_cols, 1), PLACE_MAX_CELLS)
    if cap_cols:
        cols_cap = min(cols_cap, cap_cols)
    rows_cap = PLACE_MAX_CELLS
    if cap_rows:
        rows_cap = min(rows_cap, cap_rows)
    s = min(cols_cap * cell_w / iw, rows_cap * cell_h / ih, 1.0)
    if s >= 1.0:
        dw, dh = rnd(iw), rnd(ih)
    else:
        dw, dh = rnd(iw * s), rnd(ih * s)
    return dw, dh, -(-dw // cell_w), -(-dh // cell_h)


def _placements(snap):
    """The placements on the screen, top down: one per image id among the placeholder runs. Each
    is (image id, runs, x0, y0, cols, rows) with the box's top left cell on the screen, and
    cols and rows of the box as the runs name them."""
    # one placement is the runs of one image id with one box origin: the same picture twice on the
    # screen (two outputs of equal bytes share an image) is two placements
    by_box = {}
    for v in snap.virtual:
        by_box.setdefault((v["image_id"], v["x"] - v["col"], v["y"] - v["row"]), []).append(v)
    out = []
    for (image_id, x0, y0), runs in by_box.items():
        cols = max(v["col"] + v["w"] for v in runs)
        rows = max(v["row"] for v in runs) + 1
        out.append((image_id, runs, x0, y0, cols, rows))
    out.sort(key=lambda p: (p[3], p[2]))
    return out


def cmd_place(args):
    import numpy as np
    from PIL import Image
    from vkitty import render, ssim
    rec = Recording.load(args.rec)
    snap = _snapshot(rec, args.mark)
    failures = []
    for miss in snap.missing:
        failures.append("missing placeholder run at x=%d y=%d: %s"
                        % (miss["x"], miss["y"], miss["reason"]))
    if failures:
        return _fail(failures)
    where = "place %s #%d" % (args.mark, args.nth)
    placements = _placements(snap)
    if not -len(placements) <= args.nth < len(placements):
        return _fail(["%s: %d images on the screen, the one numbered %d is asked for"
                      % (where, len(placements), args.nth)])
    image_id, runs, x0, y0, cols, rows = placements[args.nth]
    cw, ch = snap.cell_w, snap.cell_h
    src = Image.open(args.source)
    src.load()
    px_w, px_h = src.size
    meta_w, meta_h = args.meta
    dw, dh, want_cols, want_rows = fit_rule(px_w, px_h, meta_w, meta_h, args.max_cols,
                                            args.cap_cols, args.cap_rows, cw, ch, args.scale)
    print("%s: source %dx%d, intended %s, scale %g, max %d columns: shown at %dx%d px, %dx%d cells"
          " expected; the placement has %dx%d cells (cell %dx%d)"
          % (where, px_w, px_h, "%sx%s" % (meta_w or "-", meta_h or "-"), args.scale, args.max_cols,
             dw, dh, want_cols, want_rows, cols, rows, cw, ch))
    if (cols, rows) != (want_cols, want_rows):
        return _fail(["%s: the placement is %dx%d cells, the rule gives %dx%d"
                      % (where, cols, rows, want_cols, want_rows)])
    covered = sum(v["w"] for v in runs)
    if covered != cols * rows:
        return _fail(["%s: the box is not whole on the screen (%d of %d cells)"
                      % (where, covered, cols * rows)])
    image = snap.images.get(image_id)
    if image is None:
        return _fail(["%s: image %d is not stored" % (where, image_id)])
    if (image.width, image.height) != (cols * cw, rows * ch):
        return _fail(["%s: the stored image is %dx%d px, the canvas of the box is %dx%d"
                      % (where, image.width, image.height, cols * cw, rows * ch)])
    box_cells = [(x0 + dx, y0 + dy) for dy in range(rows) for dx in range(cols)]
    backgrounds = set()
    for x, y in box_cells:
        _text, sid, _width = snap.cells[y][x]
        style = _style.style_to_dict(snap.styles[sid])
        if style.get("inv"):
            return _fail(["%s: inverse placeholder cells are not modelled here" % where])
        backgrounds.add(_bg_rgb(style.get("bg")))
    if len(backgrounds) != 1:
        return _fail(["%s: the placeholder cells have %d backgrounds, one expected"
                      % (where, len(backgrounds))])
    bg = backgrounds.pop()
    pixels = render.render(snap).astype(np.int16)
    top = snap.pad + y0 * ch
    left = snap.pad + x0 * cw
    box = pixels[top:top + rows * ch, left:left + cols * cw]
    band = np.ones(box.shape[:2], dtype=bool)
    band[:dh + EDGE_GAP, :dw + EDGE_GAP] = False
    outside = box[band]
    bad_band = int(np.any(outside != np.array(bg, dtype=np.int16), axis=1).sum())
    if bad_band:
        return _fail(["%s: %d padding pixels differ from the cell background #%02x%02x%02x"
                      % (where, bad_band, bg[0], bg[1], bg[2])])
    rgba = np.asarray(src.convert("RGBA")).astype(np.float64)
    alpha = rgba[..., 3:4] / 255.0
    composed = rgba[..., :3] * alpha + np.array(bg, dtype=np.float64) * (1.0 - alpha)
    composed = np.clip(np.rint(composed), 0, 255).astype(np.uint8)
    resample = getattr(Image, "Resampling", Image).BILINEAR
    want = np.asarray(Image.fromarray(composed).resize((dw, dh), resample))
    got = box[:dh, :dw].astype(np.uint8)
    score = ssim.ssim(got, want)
    print("%s: SSIM %.4f of the %dx%d picture region against the bilinear resize of the source "
          "(minimum %.2f), padding is the cell background" % (where, score, dw, dh, args.ssim_min))
    if score < args.ssim_min:
        return _fail(["%s: SSIM %.4f below %.2f" % (where, score, args.ssim_min)])
    print("ok %s: %dx%d cells, stored %dx%d px, picture region and padding as the rule says"
          % (where, cols, rows, image.width, image.height))
    return 0


# ------------------------------------------------------------------ anim ---

def _ids_on_screen(term):
    """The image ids of the placeholder runs on the active screen, in order of first sight."""
    seen = []
    for vp in unicode_place.iterate(term.active, term.styles.styles):
        if vp.image_id not in seen:
            seen.append(vp.image_id)
    return seen


def cmd_anim(args):
    rec = Recording.load(args.rec)
    for name in (args.from_mark, args.to_mark):
        if name not in rec.marks:
            raise UsageError("the recording has no mark %r" % name)
    start_t = rec.events[rec.marks[args.from_mark]].get("t")
    end_t = rec.events[rec.marks[args.to_mark]].get("t")
    base_apc = None
    last = None
    last_single = None
    changes = []          # the arrival time of each change of the ids on the screen
    seen_ids = set()
    end_apc = None
    for term, ev, phase in rec.walk(args.from_mark, args.to_mark):
        if phase == "start":
            base_apc = term.stats["apc_bytes"]
            last = _ids_on_screen(term)
            last_single = last if len(last) == 1 else None
            seen_ids.update(last)
            continue
        if phase == "end":
            end_apc = term.stats["apc_bytes"]
            continue
        if ev.get("e") != "data" or ev.get("ch") != "tui":
            continue
        if term.sync:
            continue        # inside a synchronized update the screen is half drawn
        now = _ids_on_screen(term)
        if now != last:
            # (a recolour reaches the screen in more than one write: the rows are in two colours
            # for a moment, which is no frame of its own; a change is the screen settling on a
            # picture other than the last)
            if len(now) == 1 and now != last_single:
                changes.append(ev["t"])
                last_single = now
            seen_ids.update(now)
            last = now
    apc = (end_apc or 0) - (base_apc or 0)
    first_ms = None if not changes else (changes[0] - start_t) * 1000.0
    span = end_t - start_t
    print("anim %s..%s: %.1f s, apc_bytes=%d changes=%d ids=%d first_change_ms=%s"
          % (args.from_mark, args.to_mark, span, apc, len(changes), len(seen_ids),
             "none" if first_ms is None else "%.0f" % first_ms))
    bad = []
    if args.apc_bytes_max is not None and apc > args.apc_bytes_max:
        bad.append("the terminal received %d APC bytes, at most %d expected"
                   % (apc, args.apc_bytes_max))
    if args.changes_min is not None and len(changes) < args.changes_min:
        bad.append("%d frame changes, at least %d expected" % (len(changes), args.changes_min))
    if args.changes_max is not None and len(changes) > args.changes_max:
        bad.append("%d frame changes, at most %d expected" % (len(changes), args.changes_max))
    if args.ids_min is not None and len(seen_ids) < args.ids_min:
        bad.append("%d image ids shown, at least %d expected" % (len(seen_ids), args.ids_min))
    if args.first_change_max_ms is not None and (
            first_ms is None or first_ms > args.first_change_max_ms):
        bad.append("the first frame change came %s ms after the mark, within %d ms expected"
                   % ("never" if first_ms is None else "%.0f" % first_ms, args.first_change_max_ms))
    if args.shown_at is not None:
        ids = [int(x) for x in args.ids.split(",")]
        snap = rec.snapshot(at=args.shown_at)
        on = [p[0] for p in _placements(snap)]
        shown = [i for i in on if i in ids]
        if len(shown) != 1:
            bad.append("at %s the cells show %d of the animation's ids (%r on screen)"
                       % (args.shown_at, len(shown), on))
        else:
            idx = ids.index(shown[0]) + 1
            n = len(ids)
            diff = min((idx - args.clock) % n, (args.clock - idx) % n)
            print("anim %s: frame %d shown, the editor's clock says %d of %d (difference %d, "
                  "tolerance %d)" % (args.shown_at, idx, args.clock, n, diff, args.tol))
            if diff > args.tol:
                bad.append("at %s frame %d is shown, the clock is at %d of %d"
                           % (args.shown_at, idx, args.clock, n))
    if bad:
        return _fail(["anim %s..%s: %s" % (args.from_mark, args.to_mark, line) for line in bad])
    print("ok anim %s..%s" % (args.from_mark, args.to_mark))
    return 0


# --------------------------------------------------------------- uploads ---

_APC_RE = re.compile(rb"_G([^;\x1b]*)(?:;([A-Za-z0-9+/=]*))?(?:\x1b\x1b\\|\x1b\\)")


def transmit_commands(rec, since=0, with_offsets=False, upto=None):
    """Every a=t, a=T and a=f command of the editor's stream in the recording, as (keys text,
    payload size) and with_offsets also the offset of the command and its payload. A command
    inside a DCS tmux passthrough has its ESC doubled; both forms end the same way. Chunks of one
    direct transmission are separate commands (m=1); a command from offset `since` on, and before
    offset `upto` when that is given."""
    raw = rec._data.get("tui", b"")
    out = []
    for m in _APC_RE.finditer(raw, since, len(raw) if upto is None else upto):
        keys = m.group(1).decode("ascii", "replace")
        parts = keys.split(",")
        if not any(p in ("a=t", "a=T", "a=f") for p in parts) and not (
                any(p.startswith("m=") for p in parts)
                and not any(p.startswith("a=") for p in parts)):
            continue
        if with_offsets:
            out.append((keys, len(m.group(2) or b""), m.start(), m.group(2) or b""))
        else:
            out.append((keys, len(m.group(2) or b"")))
    return out




def _tui_offset_at(rec, mark):
    """The number of bytes of the editor's stream the recording holds before the mark."""
    end = rec.marks[mark]
    return sum(ev["n"] for ev in rec.events[:end]
               if ev.get("e") == "data" and ev.get("ch") == "tui")


def _time_at_offset(rec, offset):
    """The arrival time of the byte at offset in the editor's stream."""
    pos = 0
    for ev in rec.events:
        if ev.get("e") == "data" and ev.get("ch") == "tui":
            if offset < pos + ev["n"]:
                return ev["t"]
            pos += ev["n"]
    return None


def _non_direct(keys):
    """A transmit command that names a medium other than the direct one."""
    return bool(re.search(r"(^|,)t=", keys)) and not re.search(r"(^|,)t=d", keys)


def cmd_uploads(args):
    rec = Recording.load(args.rec)
    snap = _snapshot(rec, args.mark)
    stats = snap.stats
    since = _tui_offset_at(rec, args.since) if args.since else 0
    # (the stream up to the snapshot)
    upto = _tui_offset_at(rec, args.mark) if args.mark else None
    cmds = transmit_commands(rec, since, upto=upto)
    firsts = [c for c in cmds if any(p.startswith("a=") for p in c[0].split(","))]
    by_image = stats["by_image"]
    media = stats["media"]
    print("uploads: %d images transmitted, %d transmit commands (%d chunks), media %r, deletes %d, "
          "largest payload of a non-direct transmit %s"
          % (len(by_image), len(firsts), len(cmds) - len(firsts), media, stats["deletes"],
             max([n for k, n in firsts if _non_direct(k)], default=0)))
    bad = []
    if args.medium is not None:
        want = {"s": "s", "t": "t", "d": "d"}[args.medium]
        others = {k: v for k, v in media.items() if k != want and v}
        if others or not media.get(want):
            bad.append("medium %s asked for, the transmissions used %r" % (want, media))
        for keys, _n in firsts:
            parts = keys.split(",")
            if want == "d":
                if any(p in ("t=s", "t=t", "t=f") for p in parts):
                    bad.append("a transmit that is not direct: %s" % keys)
            else:
                if "t=%s" % want not in parts:
                    bad.append("a transmit that is not t=%s: %s" % (want, keys))
    if args.max_wire is not None:
        for keys, n in firsts:
            if _non_direct(keys) and n > args.max_wire:
                bad.append("a transmit's payload is %d bytes, at most %d expected: %s"
                           % (n, args.max_wire, keys))
    if args.once:
        for key, entry in sorted(by_image.items(), key=lambda kv: int(kv[0])):
            if entry["transmissions"] != 1:
                bad.append("image %s was transmitted %d times, once expected"
                           % (key, entry["transmissions"]))
    if args.count is not None and len(by_image) != args.count:
        bad.append("%d images transmitted, %d expected" % (len(by_image), args.count))
    if args.transmissions is not None and sum(media.values()) != args.transmissions:
        bad.append("%d transmissions, %d expected (%r)"
                   % (sum(media.values()), args.transmissions, media))
    if args.images is not None and len(snap.images) != args.images:
        bad.append("the terminal holds %d images, %d expected" % (len(snap.images), args.images))
    if args.placements is not None and len(_placements(snap)) != args.placements:
        bad.append("%d pictures are shown on the screen, %d expected"
                   % (len(_placements(snap)), args.placements))
    if args.paths_under:
        want_dir = args.paths_under.rstrip("/") + "/tty-graphics-protocol-jnv"
        n_paths = 0
        for keys, n, _off, payload in transmit_commands(rec, since, with_offsets=True, upto=upto):
            parts = keys.split(",")
            if "t=t" in parts and any(p in ("a=t", "a=T") for p in parts):
                n_paths += 1
                path = base64.b64decode(payload).decode("utf-8", "replace") if payload else ""
                if not path.startswith(want_dir):
                    bad.append("a t=t payload names %r, a path under %s expected"
                               % (path[:160], want_dir))
                if len(payload) >= 200:
                    bad.append("a t=t payload of %d bytes, under 200 expected" % len(payload))
        if n_paths == 0:
            bad.append("no t=t transmit to read a path from")
    if args.file_medium:
        raw = rec._data.get("tui", b"")
        # the questions before the first picture is sent (an animation's fence asks later, with a
        # query of its own)
        queries = []
        for m in _APC_RE.finditer(raw):
            k = m.group(1).decode("ascii", "replace")
            if re.search(r"(^|,)a=[tTf](,|$)", k):
                break
            if re.search(r"(^|,)a=q(,|$)", k):
                queries.append(k)
        qmed = sorted(re.search(r"(^|,)t=(\w)", k).group(2) for k in queries
                      if re.search(r"(^|,)t=", k))
        if qmed != ["s", "t"]:
            bad.append("the questions asked were %r, the shared-memory one and the file one "
                       "expected" % qmed)
        by_medium = {}
        for e in rec.events:
            if e.get("e") == "blob":
                by_medium.setdefault(e["medium"], []).append(e["err"])
        if by_medium.get("s") != ["EINVAL: invalid data"]:
            bad.append("the shared-memory question was not refused alone: %r" % by_medium.get("s"))
        if not by_medium.get("t") or any(err is not None for err in by_medium["t"]):
            bad.append("a file the terminal was sent was not read: %r" % by_medium.get("t"))
    if args.left_tmpdir:
        import glob
        left = glob.glob(os.path.join(args.left_tmpdir, "tty-graphics-protocol-jnv*"))
        if left:
            bad.append("files are left in %s: %r" % (args.left_tmpdir, left[:5]))
        raw = rec._data.get("tui", b"")
        try:
            import _posixshmem
        except ImportError:
            _posixshmem = None
        names = set()
        for m in _APC_RE.finditer(raw):
            k = m.group(1).decode("ascii", "replace")
            if re.search(r"(^|,)t=s(,|$)", k) and m.group(2):
                try:
                    names.add(base64.b64decode(m.group(2)).decode("utf-8", "replace"))
                except ValueError:
                    pass
        for name in sorted(names):
            if _posixshmem is None:
                break
            try:
                fd = _posixshmem.shm_open(name, os.O_RDONLY, 0)
                os.close(fd)
                bad.append("the shared-memory object %s is left" % name)
            except OSError:
                pass
        print("uploads: nothing left in %s, %d shared-memory names asked about"
              % (args.left_tmpdir, len(names)))
    if args.send_within_ms is not None:
        first_q = first_t = None
        for keys, _n, off, _p in transmit_commands(rec, since, with_offsets=True, upto=upto):
            parts = keys.split(",")
            if first_t is None and any(p in ("a=t", "a=T") for p in parts):
                first_t = off
        raw = rec._data.get("tui", b"")
        for m in _APC_RE.finditer(raw, since, len(raw) if upto is None else upto):
            if re.search(r"(^|,)a=q(,|$)", m.group(1).decode("ascii", "replace")):
                first_q = m.start()
                break
        tq = None if first_q is None else _time_at_offset(rec, first_q)
        tt = None if first_t is None else _time_at_offset(rec, first_t)
        if tq is None or tt is None:
            bad.append("no question and transmit to time (question %r, transmit %r)" % (tq, tt))
        else:
            gap = (tt - tq) * 1000.0
            print("uploads: the first transmit came %.0f ms after the first question" % gap)
            if gap > args.send_within_ms:
                bad.append("the first transmit came %.0f ms after the first question, within %d ms "
                           "expected" % (gap, args.send_within_ms))
    if args.dsr_after_each:
        raw = rec._data.get("tui", b"")
        starts = []     # offset where each direct transmission starts
        ends = []       # offset just after its last chunk
        open_ = False
        stop = len(raw) if upto is None else upto
        for m in _APC_RE.finditer(raw, since, stop):
            parts = m.group(1).decode("ascii", "replace").split(",")
            more = "m=1" in parts
            if any(p in ("a=t", "a=T") for p in parts):
                if any(p.startswith("t=") and p != "t=d" for p in parts):
                    open_ = False
                    continue       # shared memory or a file: not a direct transmission
                starts.append(m.start())
                open_ = more
                if not more:
                    ends.append(m.end())
            elif open_ and any(p.startswith("m=") for p in parts):
                open_ = more
                if not more:
                    ends.append(m.end())
        dsrs = [d.start() + since for d in re.finditer(rb"\x1b\[5n", raw[since:stop])]
        n_ok = 0
        for k, end in enumerate(ends):
            nxt = starts[k + 1] if k + 1 < len(starts) else stop
            if any(end <= d < nxt for d in dsrs):
                n_ok += 1
            else:
                bad.append("the direct transmission ending at byte %d has no status request before "
                           "the next one" % end)
        print("uploads: %d of %d direct transmissions are followed by a status request"
              % (n_ok, len(ends)))
        if not ends:
            bad.append("no direct transmission to look at")
    if args.commands_min is not None and len(firsts) < args.commands_min:
        bad.append("%d transmit commands%s, at least %d expected"
                   % (len(firsts), " after the mark" if since else "", args.commands_min))
    if args.commands_max is not None and len(firsts) > args.commands_max:
        bad.append("%d transmit commands%s, at most %d expected"
                   % (len(firsts), " after the mark" if since else "", args.commands_max))
    if args.deletes_min is not None and stats["deletes"] < args.deletes_min:
        bad.append("%d delete commands, at least %d expected"
                   % (stats["deletes"], args.deletes_min))
    if args.deletes_max is not None and stats["deletes"] > args.deletes_max:
        bad.append("%d delete commands, at most %d expected" % (stats["deletes"], args.deletes_max))
    for key in args.key_absent or []:
        for keys, _n in firsts:
            if any(p.split("=")[0] == key for p in keys.split(",")):
                bad.append("a transmit carries the key %s: %s" % (key, keys))
    for key in args.key_present or []:
        for keys, _n in firsts:
            if not any(p.split("=")[0] == key for p in keys.split(",")):
                bad.append("a transmit lacks the key %s: %s" % (key, keys))
    if bad:
        return _fail(["uploads: %s" % line for line in bad[:MAX_LINES]])
    print("ok uploads")
    return 0


# ----------------------------------------------------------------- stats ---

def cmd_stats(args):
    rec = Recording.load(args.rec)
    end = rec.snapshot()
    stats = end.stats
    by_image = stats["by_image"]
    print("images transmitted: %d" % len(by_image))
    for key in sorted(by_image, key=int):
        entry = by_image[key]
        print("image %s: transmissions=%d wire_bytes=%d medium=%s"
              % (key, entry["transmissions"], entry["wire_bytes"], entry["medium"]))
    print("totals: transmit_wire_bytes=%d apc=%d apc_bytes=%d cuts=%d splices=%d deletes=%d "
          "tui_bytes=%d gfx_bytes=%d" % (stats["transmit_wire_bytes"], stats["apc"],
                                         stats["apc_bytes"], stats["cuts"], stats["splices"],
                                         stats["deletes"], stats["tui_bytes"], stats["gfx_bytes"]))
    for name in sorted(rec.marks, key=rec.marks.get):
        since = rec.snapshot(at=name).stats["since_prev_mark"]
        print("interval ending at %s: apc_bytes=%d transmit_wire_bytes=%d"
              % (name, since["apc_bytes"], since["transmit_wire_bytes"]))
    per_image = sum(entry["wire_bytes"] for entry in by_image.values())
    total = stats["transmit_wire_bytes"]
    queries = stats["queries"]
    if queries == 0:
        print("rule: no a=q query in the stream, so the per-image wire bytes must equal the total")
        if per_image != total:
            print("FAIL stats: per-image wire bytes add up to %d, the total is %d"
                  % (per_image, total))
            return 1
        print("ok stats: per-image wire bytes add up to the total (%d)" % total)
        return 0
    print("rule: %d a=q queries in the stream, so the per-image wire bytes must not exceed the "
          "total"
          % queries)
    if per_image > total:
        print("FAIL stats: per-image wire bytes add up to %d, above the total %d"
              % (per_image, total))
        return 1
    print("ok stats: per-image wire bytes (%d) do not exceed the total (%d)" % (per_image, total))
    return 0


# ------------------------------------------------------------------ main ---

def _parser():
    parser = argparse.ArgumentParser(prog="checks.py", description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="cmd")
    p = sub.add_parser("grid", help="the emulator's screen at a mark against a tmux capture")
    p.add_argument("rec")
    p.add_argument("mark")
    p.add_argument("cap")
    p.add_argument("--cursor", default=None, help="X,Y from tmux display-message")
    p = sub.add_parser("cuts",
                       help="how a second writer's bytes mixed with the first (one line of counts)")
    p.add_argument("rec")
    p = sub.add_parser("case3", help="what the plot_full screen case fails and skips, by counts")
    p.add_argument("--writer", required=True, choices=("yes", "no"),
                   help="yes when the tree has one in-order writer")
    for name in ("cuts", "splices", "drops", "body", "warns"):
        p.add_argument(name, type=int)
    p = sub.add_parser("toprow", help="the image row of the first placeholder on the top row")
    p.add_argument("cap")
    p = sub.add_parser("tiles", help="the placeholder tiles against a picture")
    p.add_argument("rec")
    p.add_argument("mark")
    p.add_argument("png")
    p.add_argument("--no-images", action="store_true", help="render without the images")
    p.add_argument("--expect-rows", default=None, help="A:B, the visible image rows (inclusive)")
    p.add_argument("--expect-cols", default=None, help="A:B, the image columns covered (inclusive)")
    p = sub.add_parser("fit", help="a picture fitted in the placement box")
    p.add_argument("rec")
    p.add_argument("mark")
    p = sub.add_parser("stats", help="the graphics counts of a recording")
    p.add_argument("rec")
    p = sub.add_parser("place", help="an image's box, stored canvas and pixels against the D4 rule")
    p.add_argument("rec")
    p.add_argument("mark")
    p.add_argument("--source", required=True, help="the picture the output holds, as PNG")
    p.add_argument("--meta", default="0,0", help="W,H the output's metadata gives (0 for none)")
    p.add_argument("--scale", type=float, default=1.0)
    p.add_argument("--max-cols", type=int, required=True, help="the columns the rows have")
    p.add_argument("--cap-cols", type=int, default=0, help="image_cols")
    p.add_argument("--cap-rows", type=int, default=0, help="image_rows")
    p.add_argument("--nth", type=int, default=0, help="which image, top down (0 first)")
    p.add_argument("--ssim-min", type=float, default=SSIM_MIN)
    p = sub.add_parser("anim", help="APC bytes and frame changes between two marks")
    p.add_argument("rec")
    p.add_argument("--from", dest="from_mark", required=True)
    p.add_argument("--to", dest="to_mark", required=True)
    p.add_argument("--apc-bytes-max", type=int, default=None)
    p.add_argument("--changes-min", type=int, default=None)
    p.add_argument("--changes-max", type=int, default=None)
    p.add_argument("--ids-min", type=int, default=None)
    p.add_argument("--first-change-max-ms", type=int, default=None)
    p.add_argument("--shown-at", default=None)
    p.add_argument("--ids", default=None)
    p.add_argument("--clock", type=int, default=None)
    p.add_argument("--tol", type=int, default=1)
    p = sub.add_parser("uploads", help="what the editor transmitted: media, sizes, counts, deletes")
    p.add_argument("rec")
    p.add_argument("mark", nargs="?", default=None)
    p.add_argument("--medium", choices=("s", "t", "d"), default=None)
    p.add_argument("--max-wire", type=int, default=None)
    p.add_argument("--once", action="store_true")
    p.add_argument("--count", type=int, default=None)
    p.add_argument("--deletes-min", type=int, default=None)
    p.add_argument("--deletes-max", type=int, default=None)
    p.add_argument("--key-absent", action="append", default=None)
    p.add_argument("--key-present", action="append", default=None)
    p.add_argument("--transmissions", type=int, default=None)
    p.add_argument("--images", type=int, default=None)
    p.add_argument("--placements", type=int, default=None)
    p.add_argument("--paths-under", default=None)
    p.add_argument("--file-medium", action="store_true")
    p.add_argument("--left-tmpdir", default=None)
    p.add_argument("--send-within-ms", type=int, default=None)
    p.add_argument("--dsr-after-each", action="store_true")
    p.add_argument("--commands-min", type=int, default=None)
    p.add_argument("--commands-max", type=int, default=None)
    p.add_argument("--since", default=None, help="only the commands after this mark")
    return parser


_COMMANDS = {
    "grid": cmd_grid,
    "cuts": cmd_cuts,
    "case3": cmd_case3,
    "toprow": cmd_toprow,
    "tiles": cmd_tiles,
    "fit": cmd_fit,
    "stats": cmd_stats,
    "place": cmd_place,
    "anim": cmd_anim,
    "uploads": cmd_uploads,
}


def main(argv):
    parser = _parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit:
        return 2
    if args.cmd not in _COMMANDS:
        parser.print_usage(sys.stderr)
        return 2
    try:
        if args.cmd == "tiles" and args.expect_rows is not None:
            args.expect_rows = _pair(args.expect_rows, ":", "--expect-rows")
        if args.cmd == "tiles" and args.expect_cols is not None:
            args.expect_cols = _pair(args.expect_cols, ":", "--expect-cols")
        if args.cmd == "place":
            args.meta = _pair(args.meta, ",", "--meta")
        if args.cmd == "anim" and args.shown_at is not None and (
                args.ids is None or args.clock is None):
            raise UsageError("--shown-at needs --ids and --clock")
        return _COMMANDS[args.cmd](args)
    except (UsageError, KeyError, OSError, ValueError) as exc:
        message = exc.args[0] if isinstance(exc, KeyError) and exc.args else exc
        print("checks.py: %s" % message, file=sys.stderr)
        return 2
    except Exception:
        print("checks.py: internal error", file=sys.stderr)
        traceback.print_exc()
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
