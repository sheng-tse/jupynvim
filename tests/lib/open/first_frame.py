#!/usr/bin/env python3
"""The frames of a recorded open, one by one, and whether each shows the framed notebook.

    first_frame.py check REC --code TEXT --raw TEXT [--mark NAME] [--until NAME] [--dump]
                         [--dump-all] [--all-framed] [--no-stand-in NAME]
    first_frame.py screen --code TEXT --raw TEXT < CAPTURE
    first_frame.py selftest

REC is a recording folder of tests/lib/vkitty/relay.py (the bytes Neovim wrote to its terminal
and the marks the test took). Run it with the harness python (jnv_vkitty_python in
tests/lib/vkitty/python.sh), which has the packages the emulator needs.

A frame is the screen the terminal shows once a synchronized update (DECSET 2026) has ended,
at the very byte that ends it, and the screen at the end of each data event that came outside
an update. A chunk is cut after each end sequence, so two updates in one chunk are two frames;
an end sequence cut in two by the chunk boundary is fed byte by byte until the flag is off, the
way tests/lib/vkitty/recording.py feeds the data that ends an update (_feed_to_update_end). Equal consecutive frames
count once. With --mark only the frames from that mark on are looked at (the last mark of that
name), and their times are in milliseconds after it; with --until the frames from that mark on
are left out too (one recording can hold two opens). --dump prints the rows of each unframed
frame, --dump-all the rows of every frame.

A frame fails when it is a notebook frame that is not framed:
  - the row that holds TEXT given as --code has no top-left corner glyph (the box's top border)
    in the nearest non-blank row above it, or
  - a row holds the text given as --raw (the markdown as it is typed, which a rendered notebook
    never shows).
A frame with neither text is not a notebook frame (the shell, the editor before the open, a
screen the notebook has left) and is shown, not judged, except under the two rules below.

Two more rules, each switched on by its option, judge the frames that are not notebook frames
(the rows of the read's stand-in: what Neovim paints after a read of the notebook and before the
open has filled the buffer, the file's lines as blank rows, or one empty row after a read again):
  - --all-framed: from the mark up to the last notebook frame, every frame is a notebook frame
    (a framed one, by the rule above). A frame that is not one fails ("not a notebook frame
    between notebook frames"): a notebook read again goes from its old frame straight to its new
    one. The frames after the last notebook frame (the editor quitting) are shown, not judged.
  - --no-stand-in NAME: a frame that is not a notebook frame fails when the window of the
    notebook's buffer shows no text, which is the read's stand-in. Two shapes, one intent:
      * a row other than the last holds NAME (the notebook's file name, which its window's status
        line shows) and the three rows directly above that row are blank (nothing but spaces, or
        a line number with nothing after it). The last row is the command line, which holds NAME
        while the command that reads it is typed, and is never a status line. The `~` of the rows
        past the end of a buffer is not blank: a buffer of one empty line (a session's notebook
        buffer with no cells) shows them and is not a read's stand-in.
      * eight or more consecutive rows hold nothing but a line number, each one more than the row
        above: a window with the number column on, where no status line is drawn yet and no row
        names the file (LazyVim before its statusline is up).
    The frames of the editor before the open (the empty window, the typed command line, the
    LazyVim dashboard, a command line popup, the start-up, the exit) show neither.

Preconditions, each a failure of its own: the recording holds a synchronized update (without
one a frame is not defined), and a frame shows the --code text (the notebook came up at all).

It prints one line per frame, with its time and its verdict, then the first framed frame's time
(the first frame that shows the --code text, all of which are framed when this ends OK) and
ends with FIRST FRAME OK, or with the number of failures.

`selftest` runs the rules on made-up frames (what each fails, what it leaves alone), without a recording.

`screen` reads a tmux capture on stdin and exits 0 when it is a framed notebook (the --code text
on it, framed, no --raw text): what a test waits for before it counts the settling time.
"""
import argparse
import os
import re
import sys

sys.dont_write_bytecode = True   # a run of the harness writes no bytecode into the repository tree

_LIB = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_LIB = os.path.join(_LIB, "lib")
if _LIB not in sys.path:
    sys.path.insert(0, _LIB)

from vkitty.media import RecordedMedia  # noqa: E402
from vkitty.recording import Recording  # noqa: E402
from vkitty.vt import Terminal, _WIDE_TAIL  # noqa: E402

SYNC_ON = b"\x1b[?2026h"
SYNC_OFF = b"\x1b[?2026l"
CORNER = "╭"   # the top-left corner of a cell's box: render.lua's box_chars().tl


def screen_lines(term):
    """The screen's rows as text: a blank cell is a space, the tail of a wide character is
    left out."""
    rows = []
    for row in term.active.grid:
        cells = []
        for text, wide in zip(row.text, row.wide):
            if wide == _WIDE_TAIL:
                continue
            cells.append(text if text else " ")
        rows.append("".join(cells))
    return rows


def frames(rec):
    """([(t, lines)], updates): every frame of the recording in order (the time of the data
    event that ended it and the screen's rows), and how many synchronized updates ended. The
    terminal is built the way Recording._run builds it."""
    meta = rec.meta
    term = Terminal(meta["cols"], meta["rows"], cell=tuple(meta.get("cell", (13, 33))),
                    pad=meta.get("pad", 4), profile=meta.get("profile"),
                    hop=meta.get("hop", "none"))
    term.media = RecordedMedia(rec.blobs, warnings=term.warnings)
    out = []
    state = {"updates": 0}

    def emit(t):
        out.append((t, screen_lines(term)))

    for ev in rec.events:
        kind = ev.get("e")
        if kind == "data":
            chunk = rec._chunk(ev)
            ch, t = ev["ch"], ev["t"]
            pos = 0
            while pos < len(chunk):
                if term.sync:
                    # inside an update: up to the end sequence when this chunk holds it whole,
                    # else byte by byte for as long as an end sequence cut by the boundary
                    # could still complete, then the rest at once
                    j = chunk.find(SYNC_OFF, pos)
                    if j >= 0:
                        end = j + len(SYNC_OFF)
                        term.feed(chunk[pos:end], ch, t)
                        pos = end
                        if not term.sync:
                            state["updates"] += 1
                            emit(t)
                        continue
                    head = min(len(SYNC_OFF) - 1, len(chunk) - pos)
                    fed = 0
                    while fed < head:
                        term.feed(chunk[pos + fed:pos + fed + 1], ch, t)
                        fed += 1
                        if not term.sync:
                            break
                    pos += fed
                    if not term.sync:
                        state["updates"] += 1
                        emit(t)
                        continue
                    if pos < len(chunk):
                        term.feed(chunk[pos:], ch, t)
                    pos = len(chunk)
                    if not term.sync:
                        # the flag went off inside a sequence this scan did not recognise:
                        # the frame is the screen at the end of the chunk
                        state["updates"] += 1
                        emit(t)
                else:
                    j = chunk.find(SYNC_ON, pos)
                    if j >= 0:
                        end = j + len(SYNC_ON)
                        term.feed(chunk[pos:end], ch, t)
                        pos = end
                        continue
                    term.feed(chunk[pos:], ch, t)
                    pos = len(chunk)
                    if not term.sync:
                        emit(t)
        elif kind == "resize":
            term.resize(ev["cols"], ev["rows"])
        elif kind == "reattach":
            term.reattach()
    return out, state["updates"]


def _number(line):
    """The line number a row holds when it holds nothing else (the number column of a window,
    with the sign column left of it), else None."""
    m = re.fullmatch(r"[\s|>+\-]*(\d+)\s*", line)
    return int(m.group(1)) if m else None


def _blank(line):
    """A row of a window with no text on it: spaces, or a line number with nothing after it.
    The `~` of a row past the end of a buffer is not blank: a buffer of one empty line (a new
    file, a session's buffer with no cells) shows them, and it is not a read's stand-in."""
    return not line.strip() or _number(line) is not None


STAND_IN_NUMBERS = 8   # rows of bare line numbers, counting up, that make a window's stand-in


def stand_in(lines, name):
    """Why a frame that is not a notebook frame shows the read's stand-in, or None. Two shapes,
    one intent (the window of the notebook's buffer before the open has filled it: blank rows):
      - a row other than the last holds NAME and the three rows directly above it are blank (the
        window's status line, under rows with no text);
      - at least STAND_IN_NUMBERS consecutive rows hold nothing but a line number, each one more
        than the row above (a window with the number column on, where no status line is drawn
        yet and no row names the file, as with LazyVim before its statusline is up)."""
    for i in range(3, len(lines) - 1):
        if name in lines[i] and all(_blank(lines[j]) for j in (i - 1, i - 2, i - 3)):
            return ("the read's stand-in: blank rows above a status line naming %s (row %d: %r)"
                    % (name, i, lines[i].strip()[:60]))
    run, prev = 0, None
    for i, line in enumerate(lines):
        n = _number(line)
        run = run + 1 if (n is not None and prev is not None and n == prev + 1) else (1 if n is not None else 0)
        prev = n
        if run >= STAND_IN_NUMBERS:
            return ("the read's stand-in: %d rows of bare line numbers up to row %d, the window of "
                    "%s with no text" % (run, i, name))
    return None


def judge(lines, code, raw):
    """(ok, text) for one frame: ok is None when it is not a notebook frame."""
    code_rows = [i for i, line in enumerate(lines) if code in line]
    raw_rows = [i for i, line in enumerate(lines) if raw in line]
    if not code_rows and not raw_rows:
        return None, "not a notebook frame"
    why = []
    if code_rows:
        j = code_rows[0] - 1
        while j >= 0 and not lines[j].strip():
            j -= 1
        if j < 0 or CORNER not in lines[j]:
            above = lines[j].strip()[:40] if j >= 0 else "(the top of the screen)"
            why.append("no top-left corner above the code (the row above: %r)" % above)
    if raw_rows:
        why.append("row %d holds the markdown as typed: %r" % (raw_rows[0], lines[raw_rows[0]].strip()[:40]))
    return (not why), "; ".join(why) if why else "framed"


def classify(seen, code, raw, all_framed=False, no_stand_in=None):
    """[(ok, text, problem)] for each frame of `seen` (rows of text per frame, in order): ok and
    text as judge() gives them; problem is why the frame fails, or None. A frame that is not a
    notebook frame fails under all_framed when it comes before the last notebook frame, and under
    no_stand_in (a file name) when it shows the read's stand-in; a notebook frame that is not
    framed always fails."""
    # the last frame that shows the notebook (its code text or its markdown as typed): the
    # frames after it are the editor quitting
    last_nb = -1
    for i, lines in enumerate(seen):
        if judge(lines, code, raw)[0] is not None:
            last_nb = i
    out = []
    for i, lines in enumerate(seen):
        ok, text = judge(lines, code, raw)
        problem = None
        if ok is None:
            if all_framed and i < last_nb:
                problem = "not a notebook frame between notebook frames"
            elif no_stand_in:
                problem = stand_in(lines, no_stand_in)
        elif not ok:
            problem = text
        out.append((ok, text, problem))
    return out


def check(args):
    rec = Recording.load(args.rec)
    t_mark = 0.0
    t_until = None
    for name in (args.mark, args.until):
        if name and name not in rec.marks:
            print("FAIL the recording has no mark %r" % name)
            return 1
    if args.mark:
        t_mark = rec.events[rec.marks[args.mark]].get("t", 0.0)
    if args.until:
        t_until = rec.events[rec.marks[args.until]].get("t", 0.0)
    out, updates = frames(rec)
    fails = 0
    if updates == 0:
        print("FAIL the recording holds no synchronized update, so a frame is not defined")
        fails += 1
    seen = []
    last = None
    for t, lines in out:
        if t < t_mark or (t_until is not None and t >= t_until):
            continue
        if lines == last:
            continue
        last = lines
        seen.append((t, lines))
    verdicts = classify([lines for _, lines in seen], args.code, args.raw, args.all_framed, args.no_stand_in)
    first_framed = None
    for n, ((t, lines), (ok, text, problem)) in enumerate(zip(seen, verdicts), start=1):
        ms = (t - t_mark) * 1000.0
        if ok is None and problem is None:
            print("frame %2d  %8.1f ms  -      %s" % (n, ms, text))
        elif ok:
            if first_framed is None and any(args.code in line for line in lines):
                first_framed = ms
            print("frame %2d  %8.1f ms  framed" % (n, ms))
        else:
            fails += 1
            print("frame %2d  %8.1f ms  %s  %s" % (n, ms, "UNFRAMED" if ok is False else ("GAP" if problem.startswith("not a notebook") else "STAND-IN"), problem))
        if args.dump_all or (problem and args.dump):
            for i, line in enumerate(lines):
                print("    %2d|%s" % (i, line.rstrip()))
    if first_framed is None:
        print("FAIL no frame shows the code text %r" % args.code)
        fails += 1
    else:
        print("first framed frame: %.1f ms after %s" % (first_framed, args.mark or "the start"))
    if fails:
        print("%d FAILED" % fails)
        return 1
    print("FIRST FRAME OK")
    return 0


def screen(args):
    """Exit 0 when the screen on stdin (a tmux capture) is a framed notebook: it shows the code
    text and the frame above it, and no row holds the markdown as typed."""
    lines = sys.stdin.read().split("\n")
    ok, _ = judge(lines, args.code, args.raw)
    return 0 if ok and any(args.code in line for line in lines) else 1


def selftest():
    """The rules of classify() on made-up frames: what each rule fails and what it leaves alone
    (the frames of the editor before the open, a framed notebook, a window of one empty line).
    Exit 0 when every case holds."""
    name = "first_frame.ipynb"
    path = "/var/folders/xx/tmp/nb/" + name
    code, raw = "import math", "# first paint"
    cmd = ":e " + path

    def screen(top, status, cmdline="", rows=50):
        body = list(top) + [""] * (rows - 2 - len(top))
        return body[:rows - 2] + [status, cmdline]

    status = path + "      1,0-1       Top"
    cases = []   # (what, frames, all_framed, no_stand_in, expected problems as booleans)
    framed = screen(["", "     ╭────── #1 ─╮", "   1 │ import math    │", "     ╰────────────╯"], status)
    unframed = screen(["", "   1 │ import math    │"], status)
    stand_blank = screen([], status)                                   # blank rows above the status line
    stand_tilde = screen([""] + ["~"] * 47, status)                    # an empty buffer: one line, then ~
    typed_cmd = screen(["~"] * 48, "[No Name]       0,0-1       All", cmd)   # NAME on the command line only
    stand_nums = screen(["%4d" % n for n in range(1, 48)], "")         # absolute numbers, no status line
    stand_rel = screen(["   1"] + ["%4d" % n for n in range(1, 47)], "")  # relative numbers
    some_nums = screen(["%4d" % n for n in range(1, 6)], "")           # five numbers: not a window of blanks
    dash = screen(["", "      LazyVim", "      Find File      f", "      Recent Files   r"], "")
    popup = screen(["", "   ╭──────── Cmdline ────────╮", "   │  e " + path + "  │", "   ╰─────────────────────────╯"], "")
    split = screen([""] * 22, status)                                  # X2: the new window above the old one
    split = split[:22] + [status] + ["~"] * 24 + ["[No Name]    0,0-1    All", cmd]
    quit_ = screen(["~"] * 48, "", ":qa!")
    cases += [
        ("a framed notebook passes every rule", [framed], True, name, [False]),
        ("a notebook frame with no box fails whatever the rules", [unframed], False, None, [True]),
        ("blank rows above a status line naming the file are a stand-in", [stand_blank], False, name, [True]),
        ("one empty line and ~ rows above it is no stand-in", [stand_tilde], False, name, [False]),
        ("the file's name only on the command line is no stand-in", [typed_cmd], False, name, [False]),
        ("the command line holding the name over blank rows (no status line) is no stand-in",
         [screen([], "", cmd)], False, name, [False]),
        ("a column of absolute line numbers is a stand-in", [stand_nums], False, name, [True]),
        ("a column of relative line numbers is a stand-in", [stand_rel], False, name, [True]),
        ("five line numbers are not", [some_nums], False, name, [False]),
        ("a dashboard and a command line popup are not", [dash, popup], False, name, [False, False]),
        ("the new window of a split above the old one is a stand-in", [split], False, name, [True]),
        ("the editor quitting is not, and is not judged by all_framed", [framed, quit_], True, name, [False, False]),
        ("a frame between two notebook frames fails all_framed", [framed, quit_, framed, quit_], True, None,
         [False, True, False, False]),
        ("the stand-in between the old and the new notebook fails both rules", [framed, stand_blank, framed], True, name,
         [False, True, False]),
        ("the rules are off unless asked for", [framed, stand_blank, framed], False, None, [False, False, False]),
    ]
    bad = 0
    for what, seen, all_framed, ns, want in cases:
        got = [p is not None for _, _, p in classify(seen, code, raw, all_framed, ns)]
        if got != want:
            bad += 1
            print("FAIL selftest: %s: expected %s, got %s" % (what, want, got))
    if bad:
        print("%d of %d SELFTEST CASES FAILED" % (bad, len(cases)))
        return 1
    print("ok the first-frame rules (%d cases)" % len(cases))
    return 0


def main(argv):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("rec")
    c.add_argument("--code", required=True)
    c.add_argument("--raw", required=True)
    c.add_argument("--mark", default=None)
    c.add_argument("--until", default=None)
    c.add_argument("--dump", action="store_true", help="print the rows of each frame that fails")
    c.add_argument("--dump-all", action="store_true", help="print the rows of every frame")
    c.add_argument("--all-framed", action="store_true",
                   help="every frame from the mark to the last notebook frame is a notebook frame")
    c.add_argument("--no-stand-in", metavar="NAME", default=None,
                   help="no frame shows blank rows above a status line naming NAME")
    sub.add_parser("selftest")
    sc = sub.add_parser("screen")
    sc.add_argument("--code", required=True)
    sc.add_argument("--raw", required=True)
    args = p.parse_args(argv)
    if args.cmd == "check":
        return check(args)
    if args.cmd == "screen":
        return screen(args)
    if args.cmd == "selftest":
        return selftest()
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
