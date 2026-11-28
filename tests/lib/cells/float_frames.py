"""Replay a recording of a notebook (tests/lib/vkitty/relay.py) frame by frame and check the right border.

usage: python3 -I tests/lib/cells/float_frames.py REC_DIR WIDTH [--views FILE]
       python3 -I tests/lib/cells/float_frames.py --selftest

The page the recording holds has rows that end in the letter Z in the window's last text cell
(a line of exactly WIDTH cells ends `...Z`), among rows whose border is a float. A frame is the
screen where Neovim ends an update: Neovim puts each update of the screen between `CSI ? 2026 h`
and `CSI ? 2026 l` when the terminal says it synchronizes (the terminals this plugin supports do),
and such a terminal shows the screen once, when the update ends. The program's output reaches the
recorder in pieces (the relay reads 1024 bytes at a time) and a loaded host pauses between two
reads, so the screen between two pieces of one update has rows of the old screen beside rows of the
new one, which no one sees; no time decides a frame here. Each frame is read as text: a row that
starts with the id of such a line (r001, r002, ...) must end in Z, never in the border.

Prints one line, `frames N rows M bad K`, then each bad frame and row (up to ten); exit status 1
when any row was bad, no row was read at all, or no update ended in the recording (it then says
`no synchronized update in the recording`). With `--views FILE` it writes the rows of line ids of
each frame to FILE, one frame a line, as `ROW:ID` (ROW from 1) in order, separated by blanks: what a
test compares with the rows Neovim says it drew. `--selftest` replays six streams of its own through
the same reader and prints `selftest ok 6`, or one `selftest FAIL <member>: <what>` line for each
member that read otherwise (exit status 1).
"""
import os
import re
import sys

sys.dont_write_bytecode = True
_LIB = os.path.dirname(os.path.abspath(__file__))
if _LIB not in sys.path:
    sys.path.insert(0, _LIB)
    sys.path.insert(0, os.path.join(_LIB, ".."))

from vkitty.media import RecordedMedia  # noqa: E402
from vkitty.recording import Recording  # noqa: E402
from vkitty import vt as _vt  # noqa: E402
from vkitty.vt import Terminal  # noqa: E402


ESU = b"\x1b[?2026l"          # the end of a synchronized update
CARRY = len(ESU) - 1          # the bytes of one piece that a sequence split over two pieces can start in


def row_text(row):
    """The row as a string, a wide character once, a blank cell as a blank."""
    out = []
    for text, wide in zip(row.text, row.wide):
        if wide == _vt._WIDE_TAIL:
            continue
        out.append(text if text else " ")
    return "".join(out)


def _read_frame(term, width, gutter, number, shown):
    """The rows of the screen that start with a line's id, and how many of them do not end in Z."""
    rows_seen = bad = 0
    for y, row in enumerate(term.active.grid):
        text = row_text(row)
        m = re.search(r"\br\d{3}\b", text[:gutter + 8])
        if not m:
            continue
        rows_seen += 1
        last = text[gutter + width - 1:gutter + width]
        if last != "Z":
            bad += 1
            if len(shown) < 10:
                shown.append("frame %d row %d: last cell %r in %r" % (number, y + 1, last, text.rstrip()))
    return rows_seen, bad


def _view(term, gutter):
    """The rows of the screen that start with a line's id, as `ROW:ID` (ROW from 1) in order."""
    out = []
    for y, row in enumerate(term.active.grid):
        m = re.search(r"\br\d{3}\b", row_text(row)[:gutter + 8])
        if m:
            out.append("%d:%s" % (y + 1, m.group(0)))
    return " ".join(out)


def frames_of(pieces, term, width, gutter=7, views=None):
    """Feed `pieces`, the program's output in order as (bytes, channel, time), to `term` and read a frame where
    each update ends: the piece is fed up to every end of `CSI ? 2026 l` in it, the screen read there, and the rest
    fed after. A sequence split over two pieces is found by the last CARRY bytes of the piece before. A piece of
    another channel than "tui" is fed and ends no frame; (b"", "resize", (cols, rows)) is a resize of the terminal.
    `views`, a list, gets each frame's rows of line ids (_view). Returns (frames, rows read, bad rows, up to ten
    descriptions of the bad ones)."""
    frames = rows_seen = bad = 0
    shown = []
    carry = b""
    for data, channel, t in pieces:
        if channel == "resize":
            term.resize(t[0], t[1])
            continue
        if channel != "tui":
            term.feed(data, channel, t)
            continue
        buf = carry + data
        fed = len(carry)
        at = buf.find(ESU)
        while at >= 0:
            end = at + len(ESU)
            if end > fed:
                term.feed(buf[fed:end], channel, t)
                fed = end
                frames += 1
                n, b = _read_frame(term, width, gutter, frames, shown)
                rows_seen += n
                bad += b
                if views is not None:
                    views.append(_view(term, gutter))
            at = buf.find(ESU, end)
        if fed < len(buf):
            term.feed(buf[fed:], channel, t)
        carry = buf[-CARRY:]
    return frames, rows_seen, bad, shown


def _pieces_of(rec):
    for ev in rec.events:
        kind = ev.get("e")
        if kind == "data":
            yield rec._chunk(ev), ev["ch"], ev["t"]
        elif kind == "resize":
            yield b"", "resize", (ev["cols"], ev["rows"])


def main(argv):
    if len(argv) == 2 and argv[1] == "--selftest":
        return selftest()
    rec = Recording.load(argv[1])
    width = int(argv[2])
    views = [] if len(argv) == 5 and argv[3] == "--views" else None
    meta = rec.meta
    term = Terminal(meta["cols"], meta["rows"], cell=tuple(meta.get("cell", (13, 33))), pad=meta.get("pad", 4),
                    profile=meta.get("profile"), hop=meta.get("hop", "none"))
    term.media = RecordedMedia(rec.blobs, warnings=term.warnings)
    frames, rows_seen, bad, shown = frames_of(_pieces_of(rec), term, width, views=views)
    if views is not None:
        with open(argv[4], "w", encoding="utf-8") as f:
            f.write("".join(v + "\n" for v in views))
    print("frames %d rows %d bad %d" % (frames, rows_seen, bad))
    for line in shown:
        print(line)
    if not frames:
        print("no synchronized update in the recording")
    return 1 if bad or not rows_seen or not frames else 0


# ── the reader's own test ────────────────────────────────────────────────────────────
# A terminal of 80 x 6 and rows of 20 cells after a gutter of 7: `r001 = ` and filler up to the last cell, which is Z
# or, where a float is over it (or the old screen is), the border. The pieces are stamped 10 ms apart, as a loaded
# host's relay would deliver them.
_W, _G = 20, 7
_ESC = b"\x1b"
_BEGIN, _HOME = b"\x1b[?2026h", b"\x1b[1;1H"


def _row(n, last):
    return (" " * _G + ("r%03d = " % n).ljust(_W - 1, "x") + last).encode()


def _run(pieces, prime=b""):
    """`pieces` are bytes of the program's output (stamped 10 ms apart) or whole (bytes, channel, time) tuples."""
    term = Terminal(80, 6)
    if prime:
        term.feed(prime, "tui", 0.0)
    stamped = [p if isinstance(p, tuple) else (p, "tui", 0.01 * (i + 1)) for i, p in enumerate(pieces)]
    frames, rows_seen, bad, _ = frames_of(stamped, term, _W, _G)
    return frames, rows_seen, bad


def selftest():
    z, border = _row(1, "Z"), _row(1, "│")
    members = []
    # S1: one update in three pieces, the first cut inside a row that held the border in its last cell, the second
    # inside the closing sequence: one frame, the finished row
    s1 = [_BEGIN + _HOME + z[:15], z[15:] + ESU[:CARRY - 1], ESU[CARRY - 1:]]
    members.append(("S1", "one update in three pieces", _run(s1, _HOME + border), (1, 1, 0)))
    # S2: two updates in one piece, the first leaves a row that ends in the border, the second writes its Z: two frames,
    # one bad row
    s2 = [_BEGIN + _HOME + border + ESU + _BEGIN + _HOME + z + ESU]
    members.append(("S2", "two updates in one piece", _run(s2), (2, 2, 1)))
    # S3: the bytes of S1 with no opening and no closing sequence: no frame
    s3 = [_HOME + z[:15], z[15:]]
    members.append(("S3", "no update", _run(s3, _HOME + border), (0, 0, 0)))
    # S4: an update, bytes outside any update that leave a row half written, an update that completes it: two frames
    s4 = [_BEGIN + _HOME + z + ESU, _HOME + b"\x1b[K" + z[:15], _BEGIN + _HOME + z + ESU]
    members.append(("S4", "bytes between two updates", _run(s4), (2, 2, 0)))
    # S5: a resize between two updates (the recording's {"e": "resize"} event, which main turns into a piece of channel
    # "resize"): the terminal grows from 6 to 8 rows, and the second update writes a bad row on the new last row. The grid
    # the reader reads has the new row (3 rows in the second frame, 5 in all); a reader that ignores the resize writes it
    # over the old last row (2 rows, 4 in all)
    at = lambda row, n, last: ("\x1b[%d;1H" % row).encode() + _row(n, last)
    s5 = [_BEGIN + at(1, 1, "Z") + at(6, 2, "Z") + ESU, (b"", "resize", (80, 8)), _BEGIN + at(8, 3, "\u2502") + ESU]
    members.append(("S5", "a resize between two updates", _run(s5), (2, 5, 1)))
    # S6: the end of an update in the bytes of another channel (the backend's graphics, "gfx") is no frame
    s6 = [(_BEGIN + _HOME + border + ESU, "gfx", 0.01)]
    members.append(("S6", "the end of an update on another channel", _run(s6), (0, 0, 0)))
    fails = []
    for name, what, got, want in members:
        if got != want:
            fails.append("selftest FAIL %s: %s read frames %d rows %d bad %d, want frames %d rows %d bad %d" % (
                name, what, got[0], got[1], got[2], want[0], want[1], want[2]))
    if fails:
        print("\n".join(fails))
        return 1
    print("selftest ok %d" % len(members))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
