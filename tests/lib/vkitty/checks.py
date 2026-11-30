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
    checks.py remote REC [--since MARK] [--until MARK] [--queries s,t,d|none]
                     [--medium s|t|d|none] [--no-graphics-after-queries] [--resolve MARK]
                     [--image-bytes-max N] [--uploaded-ids A,B] [--order-first A,B]
                     [--pace-after-each [--segment-max N]] [--no-gfx-between-chunks]
                     [--wrapped all|none [--stream FILE]]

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
                       outer terminal, outside its own grid (a status request, CSI 5 n, is none:
                       the editor wraps the one that follows each segment of a large upload)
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
         starts tty-graphics-protocol-jnv; --file-medium the editor asked the three questions
         (shared memory, a file, direct) before it sent a picture, the terminal refused the first
         and read the second and every file after it; --left-tmpdir DIR no
         tty-graphics-protocol-jnv file is in DIR now and no shared-memory object the recording
         names can be opened; --send-within-ms MS the first transmit came within MS ms after the
         first question; --dsr-after-each every direct transmission is followed by a status
         request (ESC [ 5 n) before the next one starts; --commands-min and --commands-max bound
         the number of transmit commands that open a transmission (the chunks of a direct one are
         not counted); --since MARK restricts the commands these look at to those after MARK, and
         a MARK argument ends the stream they look at.

remote   what the editor sent its terminal, for the remote matrix (local, tmux, ssh, mosh). It reads
         the editor's stream (the tui channel of REC) as tmux would: the commands inside a DCS tmux;
         body are read too and called wrapped, a raw APC is not. --since and --until cut the
         stream at marks (each a mark of REC; a mark used more than once means its last
         occurrence); the first prints one line describing what is left, and every check below runs
         on it. A check that needs something to look at (a transmission, a placeholder, a graphics
         command) fails when there is none.
           --queries LIST      the first graphics commands are the medium questions: a=q with these
                               t= (s shared memory, t file, d direct, f a persistent file) in this
                               order, all in one write (one read of the relay), with nothing but an
                               XTVERSION request among them. Deletes before the first question
                               (the editor clears the terminal's images when it starts) are
                               allowed. none: there is no graphics command at all.
           --link              with --queries: the stream came through a link that passes it on in
                               pieces of its own (tests/lib/stream/tty_relay.py --out-rate, ssh,
                               mosh), so the recording's writes are the link's: the questions are
                               to be together, with nothing among them, not in one write.
           --medium M          every transmission (a=t, a=T, a=f) uses the medium s, t or d, and
                               there is one; none: there is none.
           --no-graphics-after-queries
                               no a=t, a=T, a=f, a=p, a=d or chunk after the questions (the first
                               commands --queries lists, else the questions the stream begins
                               with); a later question (an animation's fence) is allowed.
           --resolve MARK      every placeholder cell on the screen at MARK names an image the
                               terminal holds and a placement that draws it (the replay's missing
                               list is empty, and there is a placeholder); and every a=p U=1 in the
                               selection names an image transmitted before it to this terminal
                               (a reattach forgets what was transmitted before it).
           --image-bytes-max N the payload bytes of every transmission command and chunk add up to
                               at most N (0: nothing is transmitted).
           --uploaded-ids A,B  the images transmitted (a=t, a=T) are exactly these ids, each once;
                               an empty list or none means no image.
           --order-first A,B   the first transmissions are these ids, in this order.
           --pace-after-each   prints each direct transmission's segments (its chunks between two
                               status requests, ESC [ 5 n raw or wrapped) with their sizes in bytes
                               (from the first byte of a segment's first chunk to the last byte of
                               its last chunk), and fails when a transmission is not followed by a
                               status request before the next transmission or the end of the
                               selection; there must be a direct transmission. --segment-max N
                               also fails a segment of more than N bytes.
           --no-gfx-between-chunks
                               no graphics command with an action (a question, a transmission, a
                               placement, a delete, a frame) between the first and the last chunk
                               of a chunked transmission; status requests, XTVERSION and text are
                               not graphics commands.
           --wrapped all|none  every graphics command of the stream is inside a DCS tmux (all), or
                               none is (none); there must be one. --stream FILE reads a raw pane
                               stream (tmux pipe-pane -O of the editor's pane) instead of REC.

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
        if qmed != ["d", "s", "t"]:
            bad.append("the questions asked were %r, the shared-memory one, the file one and "
                       "the direct one expected" % qmed)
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


# ---------------------------------------------------------------- remote ---
# What the editor wrote to its terminal, read the way the remote matrix needs it: the medium
# questions, the media, the chunks and their pace, the placeholders against the images the terminal
# holds, the wrapping of a tmux pane's stream. The stream is tokenized as tmux does (the commands in
# a DCS tmux; body are read, and carry via_tmux), whatever hop the recording had.

class _Item:
    """One token of the stream that a remote check looks at: a graphics command (kind "gfx"), an
    XTVERSION request ("xtv"), a status request, CSI 5 n ("dsr"), or anything else ("other").
    start and end are the offsets of its bytes (a command in a passthrough body has the span of its
    DCS). A graphics command has its action, keys, payload size, role (query, tx, chunk, put,
    delete or other), medium, image id and more (m=1); during is the image whose chunked
    transmission it interrupts, for a command with an action that comes while one is open."""
    __slots__ = ("kind", "start", "end", "via_tmux", "action", "keys", "size", "role", "medium",
                 "image", "more", "during")

    def __init__(self, kind, tok):
        self.kind = kind
        self.start = tok.start
        self.end = tok.end
        self.via_tmux = tok.via_tmux
        self.action = self.keys = self.role = self.medium = self.image = self.during = None
        self.size = 0
        self.more = False


def _keys_of(payload):
    """The keys of a graphics command (the bytes after the G) and the size of its payload."""
    ctrl, _sep, data = payload.partition(b";")
    keys = {}
    for part in ctrl.split(b","):
        name, _eq, value = part.partition(b"=")
        if name:
            keys[name.decode("ascii", "replace")] = value.decode("ascii", "replace")
    return keys, len(data)


# The ids of the editor's fence after it sets its tmux hooks (image.lua, "tmux's redraw after the
# editor sets a hook"): a=q requests that are no medium question.
FENCE_IDS = range(0x4d4e00, 0x4d5000)


def _classify(item, keys, size, open_image):
    """The role of a graphics command: query (a=q), fence (an a=q of the editor's fence, ids
    FENCE_IDS), tx (the first command of a transmission: a=t, a=T or a=f, or no action, which is
    a=t), chunk (the rest of a chunked transmission), put (a=p), delete (a=d) or other.
    open_image is the image of the chunked transmission that is open, or None."""
    action = keys.get("a")
    if action is None and (open_image is not None
                           or ("m" in keys and "i" not in keys and "I" not in keys)):
        item.role = "chunk"
    elif action == "q":
        qid = keys.get("i", "")
        item.role = "fence" if qid.isdigit() and int(qid) in FENCE_IDS else "query"
    elif action in (None, "t", "T", "f"):
        item.role = "tx"
        action = action or "t"
    elif action == "p":
        item.role = "put"
    elif action == "d":
        item.role = "delete"
    else:
        item.role = "other"
    item.action = action
    item.keys = keys
    item.size = size
    item.medium = keys.get("t", "d")
    item.image = int(keys["i"]) if keys.get("i", "").isdigit() else None
    item.more = keys.get("m") == "1"


def _scan(raw):
    """The items of a stream, in order."""
    from vkitty import tokens
    toks = []
    tk = tokens.Tokenizer(toks.append, tmux_passthrough=True)
    tk.feed(raw, 0)
    tk.finish()
    items = []
    open_image = None
    is_open = False
    for tok in toks:
        if tok.kind == tokens.APC and tok.payload[:1] == b"G":
            item = _Item("gfx", tok)
            keys, size = _keys_of(tok.payload[1:])
            _classify(item, keys, size, open_image if is_open else None)
            if is_open and item.role != "chunk":
                item.during = open_image
            if item.role in ("tx", "chunk"):
                if item.role == "tx":
                    open_image = item.image
                is_open = item.more
        elif tok.kind == tokens.CSI and tok.payload[1:] == (b">", 0x71) \
                and tok.payload[0] in (b"", b"0"):
            item = _Item("xtv", tok)
        elif tok.kind == tokens.CSI and tok.payload[1:] == (b"", 0x6E) and tok.payload[0] == b"5":
            item = _Item("dsr", tok)
        else:
            item = _Item("other", tok)
        items.append(item)
    return items


def _tui_offset_at_event(rec, index):
    """The number of bytes of the editor's stream before the event with this index."""
    return sum(ev["n"] for ev in rec.events[:index]
               if ev.get("e") == "data" and ev.get("ch") == "tui")


def _mark_offset(rec, mark, option):
    if mark not in rec.marks:
        raise UsageError("%s: the recording has no mark %r" % (option, mark))
    return _tui_offset_at(rec, mark)


def _describe(item):
    text = "a=%s" % item.action
    if item.image is not None:
        text += " i=%d" % item.image
    if item.role in ("tx", "query", "fence"):
        text += " t=%s" % item.medium
    return text


def _after_deletes(gfx):
    """The graphics commands from the first one that is not a delete or a fence: the editor clears
    the terminal's images when it starts, long before it asks anything, and inside tmux it writes
    the fence of its hooks' redraw before it asks."""
    start = 0
    while start < len(gfx) and gfx[start].role in ("delete", "fence"):
        start += 1
    return gfx[start:]


def _remote_queries(want, rec, items, gfx, link=False):
    """The first graphics commands (after the deletes the editor starts with) are the questions of
    `want` (media in order), in one write, with nothing but an XTVERSION request among them; an
    empty `want` says there is no graphics command at all. With `link` the stream came through a
    link that passes it on in pieces of its own (tests/lib/stream/tty_relay.py --out-rate, ssh,
    mosh): the recording's writes are the link's, so the questions are asked to be together, not in
    one write. Returns (failures, notes)."""
    if not want:
        if gfx:
            return ["queries: no graphics command expected, the stream has %d (the first is %s)"
                    % (len(gfx), _describe(gfx[0]))], []
        return [], ["queries: no graphics command, as expected"]
    gfx = _after_deletes(gfx)
    first = gfx[:len(want)]
    bad = []
    if len(first) < len(want):
        bad.append("queries: %d graphics commands, %d questions expected" % (len(gfx), len(want)))
    for n, (item, medium) in enumerate(zip(first, want), 1):
        if item.role != "query":
            bad.append("queries: graphics command %d is %s, a question (a=q t=%s) expected: the "
                       "questions come first" % (n, _describe(item), medium))
        elif item.medium != medium:
            bad.append("queries: question %d asks t=%s, t=%s expected (the order is %s)"
                       % (n, item.medium, medium, ",".join(want)))
    if bad:
        return bad, []
    start, end = first[0].start, first[-1].end
    writes = [(ev["off"], ev["off"] + ev["n"]) for ev in rec.events
              if ev.get("e") == "data" and ev.get("ch") == "tui"]
    owner = next((w for w in writes if w[0] <= start < w[1]), None)
    if not link and (owner is None or end > owner[1]):
        bad.append("queries: the questions are not in one write (bytes %d to %d, and the write "
                   "ends at %s)" % (start, end, "nothing" if owner is None else owner[1]))
    names = {"gfx": "a graphics command", "dsr": "a status request", "other": "other bytes"}
    among = [i for i in items if start <= i.start < end and i.kind != "xtv"
             and not any(i is q for q in first)]
    if among:
        bad.append("queries: %s among the questions, where only an XTVERSION request may be"
                   % " and ".join(sorted({names[i.kind] for i in among})))
    return bad, ([] if bad else ["queries: t=%s in order, %s" % (
        ",".join(want), "together (the writes are the link's)" if link else "in one write")])


def _remote_after_queries(want, gfx, since):
    """No transmission, chunk, placement or delete after the questions: the first len(want)
    graphics commands (after the deletes the editor starts with), or the run of questions the
    stream begins with when none are listed."""
    asked = _after_deletes(gfx)
    if want:
        count = len(want)
    else:
        count = 0
        while count < len(asked) and asked[count].role == "query":
            count += 1
    end = asked[count - 1].end if 0 < count <= len(asked) else since
    late = [i for i in gfx if i.start >= end and i.role in ("tx", "chunk", "put", "delete")]
    bad = ["graphics: %s after the questions, at byte %d" % (_describe(i), i.start)
           for i in late[:MAX_LINES]]
    return bad, ([] if bad else ["graphics: nothing but questions after the first %d" % count])


def _remote_medium(medium, gfx):
    """Every transmission uses the medium, and there is one; none: there is no transmission."""
    sent = [i for i in gfx if i.role == "tx"]
    if medium == "none":
        if sent:
            return ["medium: no transmission expected, the stream has %d (the first is %s)"
                    % (len(sent), _describe(sent[0]))], []
        return [], ["medium: no transmission, as expected"]
    if not sent:
        return ["medium %s expected, and there is no transmission" % medium], []
    bad = ["medium %s expected, a transmission uses t=%s: %s at byte %d"
           % (medium, i.medium, _describe(i), i.start) for i in sent if i.medium != medium]
    return bad[:MAX_LINES], ([] if bad else ["medium: %d transmissions, all t=%s"
                                              % (len(sent), medium)])


def _remote_resolve(rec, mark, gfx, since, until):
    """Every placeholder cell at the mark names an image the terminal holds and a placement that
    draws it; every a=p U=1 of the stream names an image transmitted to this terminal (since the
    start, or the last reattach)."""
    snap = rec.snapshot(at=mark)
    bad, notes = [], []
    if not snap.virtual:
        bad.append("resolve: no placeholder cell at %s" % mark)
    else:
        for miss in snap.missing[:MAX_LINES]:
            bad.append("resolve: the placeholder at column %d row %d names image %d, which the "
                       "terminal does not draw (%s)"
                       % (miss["x"], miss["y"], miss["image_id"], miss["reason"]))
        runs = len(snap.virtual)
        notes.append("resolve %s: %d placeholder run%s, images %s%s"
                     % (mark, runs, "" if runs == 1 else "s",
                        sorted({v["image_id"] for v in snap.virtual}),
                        "" if snap.missing else ", all drawn"))
    reattach = [_tui_offset_at_event(rec, n) for n, ev in enumerate(rec.events)
                if ev.get("e") == "reattach"]
    sent = set()
    puts = 0
    for item in gfx:
        while reattach and item.start >= reattach[0]:
            reattach.pop(0)
            sent.clear()
        if item.role == "tx" and item.action in ("t", "T") and item.image is not None:
            sent.add(item.image)
        elif item.role == "put" and item.keys.get("U") == "1" and since <= item.start < until:
            puts += 1
            if item.image is None:
                bad.append("resolve: a virtual placement at byte %d names no image id" % item.start)
            elif item.image not in sent:
                bad.append("resolve: a virtual placement at byte %d names image %d, which was not "
                           "transmitted to this terminal" % (item.start, item.image))
    notes.append("resolve: %d virtual placements, each of a transmitted image" % puts)
    return bad, notes


def _id_list(text, option):
    """The image ids of --uploaded-ids and --order-first: numbers separated by commas; "" and none
    are no id."""
    if text in ("", "none"):
        return []
    if not all(re.fullmatch(r"\d+", part) for part in text.split(",")):
        raise UsageError("%s takes image ids, numbers separated by commas, not %r" % (option, text))
    return [int(part) for part in text.split(",")]


def _remote_ids(gfx, uploaded, first):
    """The images transmitted (a=t, a=T), in order: exactly the ids of `uploaded`, each once; and
    the first transmissions are the ids of `first`, in order."""
    ids = [i.image for i in gfx
           if i.role == "tx" and i.action in ("t", "T") and i.image is not None]
    bad = []
    if uploaded is not None:
        for image in sorted(set(uploaded) - set(ids)):
            bad.append("uploaded: image %d was not transmitted" % image)
        for image in sorted(set(ids) - set(uploaded)):
            bad.append("uploaded: image %d was transmitted, and is not in the list" % image)
        for image in sorted(set(ids) & set(uploaded)):
            if ids.count(image) != 1:
                bad.append("uploaded: image %d was transmitted %d times, once expected"
                           % (image, ids.count(image)))
    if first is not None and ids[:len(first)] != first:
        bad.append("uploaded: the first transmissions are %s, %s expected in this order"
                   % (ids[:len(first)], first))
    return bad, ["uploaded: transmitted ids %s" % ids]


def _remote_pace(gfx_and_requests, segment_max):
    """The direct transmissions as segments, the chunks between two status requests, and the
    status request each needs before the next transmission (or the end of the selection)."""
    transmissions = []
    cur = None          # the direct transmission that has chunks to come
    first = last = None  # the bytes of the segment that is open
    waiting = None      # the transmission that ended and has no status request yet
    bad = []
    for item in gfx_and_requests:
        if item.kind == "dsr":
            if first is not None:
                cur["segments"].append(last - first)
                first = None
            waiting = None
            continue
        if waiting is not None and item.role == "tx":
            bad.append("pace: the transmission of image %s is not followed by a status request "
                       "before the next transmission (at byte %d)" % (waiting["image"], item.start))
            waiting = None
        if item.role == "tx" and item.medium == "d" and item.action in ("t", "T"):
            if first is not None:
                cur["segments"].append(last - first)
            cur = {"image": item.image, "segments": []}
            transmissions.append(cur)
            first = item.start
        elif item.role == "chunk" and cur is not None:
            if first is None:
                first = item.start
        else:
            continue
        last = item.end
        if not item.more:
            cur["segments"].append(last - first)
            first = None
            waiting = cur
            cur = None
    if waiting is not None:
        bad.append("pace: the transmission of image %s is not followed by a status request "
                   "before the end" % waiting["image"])
    if not transmissions:
        bad.append("pace: no direct transmission to look at")
    notes = []
    for tr in transmissions:
        sizes = tr["segments"]
        notes.append("pace: image %s: %d segment%s, sizes %s (bytes)"
                     % (tr["image"], len(sizes), "" if len(sizes) == 1 else "s",
                        " ".join(str(n) for n in sizes)))
        for n in sizes if segment_max is not None else ():
            if n > segment_max:
                bad.append("pace: a segment of image %s is %d bytes, at most %d expected"
                           % (tr["image"], n, segment_max))
    return bad, notes


def _remote_chunks(gfx):
    """No graphics command with an action between the first and the last chunk of a transmission."""
    bad = ["chunks: %s at byte %d comes between the chunks of image %s"
           % (_describe(i), i.start, i.during) for i in gfx if i.during is not None]
    return bad[:MAX_LINES], ([] if bad else ["chunks: no graphics command between chunks"])


def _remote_wrapped(mode, cmds):
    """Every graphics command is inside a DCS tmux (all), or none is (none)."""
    if not cmds:
        return ["wrapped: no graphics command in the stream"], []
    wrapped = [c for c in cmds if c.via_tmux]
    raw = [c for c in cmds if not c.via_tmux]
    if mode == "all" and raw:
        return ["wrapped: %d of %d graphics commands are raw (not in a DCS tmux), the first %s "
                "at byte %d" % (len(raw), len(cmds), _describe(raw[0]), raw[0].start)], []
    if mode == "none" and wrapped:
        return ["wrapped: %d of %d graphics commands are wrapped in a DCS tmux, none expected; "
                "the first %s at byte %d" % (len(wrapped), len(cmds), _describe(wrapped[0]),
                                             wrapped[0].start)], []
    return [], ["wrapped: %d graphics commands, %s" % (len(cmds),
                                                       "all in a DCS tmux" if mode == "all"
                                                       else "none in a DCS tmux")]


def _remote_args(args):
    """The options of `remote` that argparse cannot check: the lists, the bounds and the options
    that need another."""
    if args.queries is not None:
        if args.queries == "none":
            args.queries = []
        else:
            args.queries = args.queries.split(",")
            if any(q not in ("s", "t", "f", "d") for q in args.queries):
                raise UsageError("--queries takes the media of the questions, s, t, f or d, "
                                 "separated by commas in the order asked, or none")
    if args.uploaded_ids is not None:
        args.uploaded_ids = _id_list(args.uploaded_ids, "--uploaded-ids")
    if args.order_first is not None:
        args.order_first = _id_list(args.order_first, "--order-first")
        if not args.order_first:
            raise UsageError("--order-first takes at least one image id")
    for name in ("image_bytes_max", "segment_max"):
        value = getattr(args, name)
        if value is not None and value < 0:
            raise UsageError("--%s takes a number of bytes, 0 or more" % name.replace("_", "-"))
    if args.segment_max is not None and not args.pace_after_each:
        raise UsageError("--segment-max bounds the segments --pace-after-each reports")
    if args.stream is not None and args.wrapped is None:
        raise UsageError("--stream names the pane stream that --wrapped looks at")
    if args.link and args.queries is None:
        raise UsageError("--link is an option of --queries (whose writes are then a link's)")


def cmd_remote(args):
    rec = Recording.load(args.rec)
    raw = rec._data.get("tui", b"")
    since = _mark_offset(rec, args.since, "--since") if args.since else 0
    until = _mark_offset(rec, args.until, "--until") if args.until else len(raw)
    if until < since:
        raise UsageError("--until %s comes before --since %s" % (args.until, args.since))
    items = _scan(raw)
    sel = [i for i in items if since <= i.start < until]
    gfx = [i for i in sel if i.kind == "gfx"]
    counts = {}
    for item in gfx:
        counts[item.role] = counts.get(item.role, 0) + 1
    print("remote: %d graphics commands (%s), %d status requests, bytes %d to %d"
          % (len(gfx), ", ".join("%d %s" % (n, role) for role, n in sorted(counts.items()))
             or "none", sum(1 for i in sel if i.kind == "dsr"), since, until))
    results = []
    if args.queries is not None:
        results.append(_remote_queries(args.queries, rec, items, gfx, args.link))
    if args.no_graphics_after_queries:
        results.append(_remote_after_queries(args.queries, gfx, since))
    if args.medium is not None:
        results.append(_remote_medium(args.medium, gfx))
    if args.resolve is not None:
        results.append(_remote_resolve(rec, args.resolve, [i for i in items if i.kind == "gfx"],
                                       since, until))
    if args.image_bytes_max is not None:
        total = sum(i.size for i in gfx if i.role in ("tx", "chunk"))
        results.append((["image bytes: %d, at most %d expected" % (total, args.image_bytes_max)]
                        if total > args.image_bytes_max else [], ["image bytes: %d" % total]))
    if args.uploaded_ids is not None or args.order_first is not None:
        results.append(_remote_ids(gfx, args.uploaded_ids, args.order_first))
    if args.pace_after_each:
        results.append(_remote_pace([i for i in sel if i.kind in ("gfx", "dsr")],
                                    args.segment_max))
    if args.no_gfx_between_chunks:
        results.append(_remote_chunks(gfx))
    if args.wrapped is not None:
        if args.stream is not None:
            with open(args.stream, "rb") as fh:
                cmds = [i for i in _scan(fh.read()) if i.kind == "gfx"]
        else:
            cmds = gfx
        results.append(_remote_wrapped(args.wrapped, cmds))
    bad = []
    for failures, notes in results:
        for line in notes:
            print("remote: %s" % line)
        bad += failures
    if bad:
        return _fail(["remote: %s" % line for line in bad[:MAX_LINES]])
    print("ok remote")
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
    p = sub.add_parser("remote", help="what the editor sent its terminal: questions, media, pace, "
                       "wrapping")
    p.add_argument("rec")
    p.add_argument("--since", default=None, help="only what is written after this mark")
    p.add_argument("--until", default=None, help="only what is written before this mark")
    p.add_argument("--queries", default=None,
                   help="s,t,d (or none): the first graphics commands are these questions")
    p.add_argument("--medium", choices=("s", "t", "d", "none"), default=None)
    p.add_argument("--link", action="store_true",
                   help="the stream came through a link that cuts it: "
                        "--queries asks for no one write")
    p.add_argument("--no-graphics-after-queries", action="store_true")
    p.add_argument("--resolve", default=None, metavar="MARK")
    p.add_argument("--image-bytes-max", type=int, default=None)
    p.add_argument("--uploaded-ids", default=None, help="A,B: exactly these ids, each once")
    p.add_argument("--order-first", default=None, help="A,B: the first transmissions, in order")
    p.add_argument("--pace-after-each", action="store_true")
    p.add_argument("--segment-max", type=int, default=None)
    p.add_argument("--no-gfx-between-chunks", action="store_true")
    p.add_argument("--wrapped", choices=("all", "none"), default=None)
    p.add_argument("--stream", default=None, help="a raw pane stream for --wrapped")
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
    "remote": cmd_remote,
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
        if args.cmd == "remote":
            _remote_args(args)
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
