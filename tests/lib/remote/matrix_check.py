#!/usr/bin/env python3
"""The checks of tests/container/remote/remote_matrix.sh that tests/lib/vkitty/checks.py does not have. Run with the
harness python (numpy, Pillow; tests/lib/vkitty/python.sh finds it), with -I. Each command prints what it found, then
`ok <command>` and exits 0, or prints `<command>: <what is wrong>` on stderr and exits 1.

    matrix_check.py queries REC s,t,d               the first graphics commands the editor wrote (after the deletes it
                                                    starts with) are the questions, in that order, with nothing but an
                                                    XTVERSION request among them: not that they are one write, which
                                                    ssh and mosh cut where they like (checks.py remote --queries asks
                                                    for one write: a terminal on this machine reads it as one)
    matrix_check.py answers REC                     the terminal's answers to the questions s, t, d the editor asked
                                                    over ssh: the first two are errors, the third is OK
    matrix_check.py rpc IN OUT PNG...               the RPC an editor and its remote backend spoke (the two files
                                                    tests/lib/remote/ssh_tee.py wrote): no Kitty graphics escape, no
                                                    kitty_ method that writes, places or clears an image (the editor
                                                    does tell the backend `kitty_attach {remote = true}`: not to write
                                                    to a terminal it cannot reach), no decoded pixels, and each
                                                    picture's encoded bytes at most once
    matrix_check.py composite REC_A MARK_A REC_B MARK_B [--full 0.97] [--band 0.93]
                                                    the screen of one recording at a mark drawn by the harness's
                                                    renderer against the other's: the structural similarity of the whole
                                                    picture and of each band of one cell row
    matrix_check.py rows CAPTURE ROWS_JSON [text]   the rows of a capture-pane (a file) that hold the cells of a picture
                                                    (placeholders, or half blocks with `text`) against the rows the
                                                    editor's lines give (__rows of tests/lib/remote/matrix_init.lua)
    matrix_check.py events LOG BOOL MIN MAX         events.log of the editor: the decision `graphics BOOL` came MIN to
                                                    MAX ms after the first question
"""
import base64
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

PH = "\U0010eeee"
HALF = "▀"


class Bad(Exception):
    pass


# ------------------------------------------------------------------ queries ---

def cmd_queries(argv):
    from vkitty import checks
    from vkitty.recording import Recording
    rec = Recording.load(argv[0])
    want = argv[1].split(",")
    items = checks._scan(rec._data.get("tui", b""))
    gfx = [i for i in items if i.kind == "gfx"]
    first = checks._after_deletes(gfx)[:len(want)]
    got = [(i.role, i.medium) for i in first]
    if got != [("query", m) for m in want]:
        raise Bad("the first graphics commands are %s, the questions %s in that order expected"
                  % (got, ["t=" + m for m in want]))
    start, end = first[0].start, first[-1].end
    among = [i for i in items if start <= i.start < end and i.kind != "xtv" and not any(i is q for q in first)]
    if among:
        raise Bad("%s among the questions, where only an XTVERSION request may be"
                  % " and ".join(sorted({i.kind for i in among})))
    print("queries: t=%s in order, nothing but an XTVERSION request among them" % ",".join(want))
    print("ok queries")


# ------------------------------------------------------------------ answers ---

APC = re.compile(rb"\x1b_G([^;\x1b]*)(?:;([^\x1b]*))?\x1b\\")


def cmd_answers(argv):
    path = argv[0]
    answers = []
    with open(os.path.join(path, "events.jsonl"), encoding="ascii") as fh:
        for line in fh:
            ev = json.loads(line)
            if ev.get("e") == "resp":
                answers.append(base64.b64decode(ev["b64"]))
    got = []
    for blob in answers:
        for m in APC.finditer(blob):
            got.append((m.group(1).decode("ascii", "replace"), (m.group(2) or b"").decode("ascii", "replace")))
    queries = [g for g in got if "i=" in g[0]]
    if len(queries) < 3:
        raise Bad("the terminal gave %d answers to graphics commands (%r), the three questions expected" % (len(queries), got))
    first = queries[:3]
    for name, (keys, msg), want_ok in zip("std", first, (False, False, True)):
        ok = msg == "OK"
        print("answers: the question t=%s was answered %r" % (name, msg))
        if ok != want_ok:
            raise Bad("the question t=%s was answered %r (%s expected)" % (name, msg, "OK" if want_ok else "an error"))
    print("ok answers")


# ---------------------------------------------------------------------- rpc ---

class Cut(Exception):
    pass


def _take(buf, pos, n):
    if pos + n > len(buf):
        raise Cut()
    return pos + n


def unpack(buf, pos=0):
    """One msgpack object of buf at pos: (value, next position). Raises Cut when the buffer ends inside it."""
    if pos >= len(buf):
        raise Cut()
    b = buf[pos]
    pos += 1
    if b <= 0x7f:
        return b, pos
    if b >= 0xe0:
        return b - 256, pos
    if 0x80 <= b <= 0x8f:
        return _map(buf, pos, b & 0x0f)
    if 0x90 <= b <= 0x9f:
        return _arr(buf, pos, b & 0x0f)
    if 0xa0 <= b <= 0xbf:
        n = b & 0x1f
        return _str(buf, pos, n)
    if b == 0xc0:
        return None, pos
    if b == 0xc2:
        return False, pos
    if b == 0xc3:
        return True, pos
    ints = {0xcc: (1, False), 0xcd: (2, False), 0xce: (4, False), 0xcf: (8, False),
            0xd0: (1, True), 0xd1: (2, True), 0xd2: (4, True), 0xd3: (8, True)}
    if b in ints:
        n, signed = ints[b]
        end = _take(buf, pos, n)
        return int.from_bytes(buf[pos:end], "big", signed=signed), end
    if b == 0xca:
        return None, _take(buf, pos, 4)
    if b == 0xcb:
        return None, _take(buf, pos, 8)
    lens = {0xc4: 1, 0xc5: 2, 0xc6: 4, 0xd9: 1, 0xda: 2, 0xdb: 4}
    if b in lens:
        end = _take(buf, pos, lens[b])
        n = int.from_bytes(buf[pos:end], "big")
        if b >= 0xd9:
            return _str(buf, end, n)
        end2 = _take(buf, end, n)
        return bytes(buf[end:end2]), end2
    if b in (0xc7, 0xc8, 0xc9):
        w = {0xc7: 1, 0xc8: 2, 0xc9: 4}[b]
        end = _take(buf, pos, w)
        n = int.from_bytes(buf[pos:end], "big")
        return None, _take(buf, end, 1 + n)
    if 0xd4 <= b <= 0xd8:
        return None, _take(buf, pos, 1 + (1 << (b - 0xd4)))
    if b in (0xdc, 0xdd):
        w = 2 if b == 0xdc else 4
        end = _take(buf, pos, w)
        return _arr(buf, end, int.from_bytes(buf[pos:end], "big"))
    if b in (0xde, 0xdf):
        w = 2 if b == 0xde else 4
        end = _take(buf, pos, w)
        return _map(buf, end, int.from_bytes(buf[pos:end], "big"))
    raise Bad("the RPC stream holds a byte that starts no msgpack object (0x%02x)" % b)


def _str(buf, pos, n):
    end = _take(buf, pos, n)
    return bytes(buf[pos:end]).decode("utf-8", "replace"), end


def _arr(buf, pos, n):
    out = []
    for _ in range(n):
        v, pos = unpack(buf, pos)
        out.append(v)
    return out, pos


def _map(buf, pos, n):
    out = {}
    for _ in range(n):
        k, pos = unpack(buf, pos)
        v, pos = unpack(buf, pos)
        try:
            out[k] = v
        except TypeError:
            out[repr(k)] = v
    return out, pos


def messages(data):
    """The top-level objects of an RPC stream (the last one may be cut: the editor was stopped)."""
    pos, out = 0, []
    while pos < len(data):
        try:
            v, pos = unpack(data, pos)
        except Cut:
            break
        out.append(v)
    return out, pos


def call_of(msg):
    """The (method, params) of a request ([0, id, method, params]) or notification ([2, method, params]), else None."""
    if isinstance(msg, list) and msg:
        if msg[0] == 0 and len(msg) >= 4 and isinstance(msg[2], str):
            return msg[2], msg[3]
        if msg[0] == 2 and len(msg) >= 3 and isinstance(msg[1], str):
            return msg[1], msg[2]
    return None


# The one kitty_ call an editor makes of a backend on another host: it tells the backend not to write to a terminal it
# cannot reach (lua/jupynvim/notebook/image.lua attach_remote). It carries no image.
def is_remote_attach(method, params):
    return method == "kitty_attach" and params == [{"remote": True}]


def is_kitty_image_call(method, params):
    """A kitty_ method that writes, transmits, places or clears an image, which a backend on another host is never asked."""
    if not (method.startswith("kitty_") or method.startswith("kitty.")):
        return False
    return not is_remote_attach(method, params)


def cmd_rpc(argv):
    from PIL import Image
    path_in, path_out, pics = argv[0], argv[1], argv[2:]
    data = {"in": open(path_in, "rb").read(), "out": open(path_out, "rb").read()}
    print("rpc: the editor sent %d bytes, the backend sent %d bytes" % (len(data["in"]), len(data["out"])))
    if not data["in"] or not data["out"]:
        raise Bad("one direction of the RPC is empty (in %d bytes, out %d bytes): nothing was recorded" %
                  (len(data["in"]), len(data["out"])))
    bad = []
    methods = {"in": [], "out": []}
    for way in ("in", "out"):
        msgs, used = messages(data[way])
        if used < len(data[way]) - 65536:
            bad.append("the %s stream does not parse as msgpack past byte %d of %d" % (way, used, len(data[way])))
        calls = [c for c in (call_of(x) for x in msgs) if c]
        methods[way] = [m for m, _p in calls]
        esc = data[way].count(b"\x1b_G")
        print("rpc: %s: %d messages, %d methods, %d Kitty graphics escapes" % (way, len(msgs), len(methods[way]), esc))
        if esc:
            bad.append("the %s stream holds %d Kitty graphics escapes (ESC _ G)" % (way, esc))
        told = sum(1 for m, p in calls if is_remote_attach(m, p))
        if told:
            print("rpc: %s: %d kitty_attach {remote = true} (the backend is told not to write to a terminal: no image)" % (way, told))
        kitty = sorted({m for m, p in calls if is_kitty_image_call(m, p)})
        if kitty:
            bad.append("the %s stream calls %s (a kitty_ method that writes, places or clears an image)" % (way, ", ".join(kitty)))
    both = data["in"] + data["out"]
    if not pics:
        bad.append("no picture was named to look for")
    for png in pics:
        raw = open(png, "rb").read()
        b64 = base64.b64encode(raw)
        n_out = data["out"].count(b64) + data["out"].count(raw)
        n_in = data["in"].count(b64) + data["in"].count(raw)
        print("rpc: %s: %d bytes encoded, crossed %d times from the backend, %d from the editor"
              % (os.path.basename(png), len(raw), n_out, n_in))
        if n_out + n_in > 1:
            bad.append("%s crossed the link %d times (at most once expected)" % (os.path.basename(png), n_out + n_in))
        # decoded pixels never cross: slices of the decoded picture are not in the stream
        px = Image.open(png).convert("RGBA").tobytes()
        found = 0
        for start in range(0, max(1, len(px) - 1024), max(1, len(px) // 16)):
            window = px[start:start + 1024]
            if len(set(window)) >= 12 and window in both:
                found += 1
        if found:
            bad.append("%s: decoded pixels (%d slices of 1 KB) crossed the link" % (os.path.basename(png), found))
    if bad:
        raise Bad("; ".join(bad))
    print("ok rpc")


# ---------------------------------------------------------------- composite ---

def cmd_composite(argv):
    full_min, band_min = 0.97, 0.93
    args = []
    it = iter(argv)
    for a in it:
        if a == "--full":
            full_min = float(next(it))
        elif a == "--band":
            band_min = float(next(it))
        else:
            args.append(a)
    rec_a, mark_a, rec_b, mark_b = args
    from vkitty import render, ssim
    from vkitty.recording import Recording
    shots = []
    for path, mark in ((rec_a, mark_a), (rec_b, mark_b)):
        snap = Recording.load(path).snapshot(at=mark)
        shots.append((render.render(snap), snap))
    (a, snap_a), (b, snap_b) = shots
    if a.shape != b.shape:
        raise Bad("the two composites differ in size: %r and %r" % (a.shape, b.shape))
    smap = ssim.ssim_map(a, b)
    full = float(smap.mean())
    # the picture is the screen's cells at their pixel size with a border of `pad` pixels; a band is one row of cells
    # (33 pixels with the recorder's default cell), and SSIM's map is the picture less a 5 px border (the map row y is
    # the picture's row y + 5)
    n_rows, band_h, pad = snap_a.rows, snap_a.cell_h, snap_a.pad
    worst, worst_row, bad_rows = 1.0, 0, []
    for r in range(n_rows):
        lo = max(0, pad + r * band_h - ssim.RADIUS)
        hi = min(smap.shape[0], pad + (r + 1) * band_h - ssim.RADIUS)
        if hi <= lo:
            continue
        v = float(smap[lo:hi].mean())
        if v < worst:
            worst, worst_row = v, r
        if v < band_min:
            bad_rows.append((r, v))
    print("composite: %dx%d pixels, structural similarity %.4f over the whole screen (at least %.2f expected); "
          "%d bands of %d px, the lowest %.4f at band %d (at least %.2f expected)"
          % (a.shape[1], a.shape[0], full, full_min, n_rows, band_h, worst, worst_row, band_min))
    problems = []
    if full < full_min:
        problems.append("the whole screen scores %.4f, at least %.2f expected" % (full, full_min))
    if bad_rows:
        problems.append("%d bands score under %.2f (band %d: %.4f)" % (len(bad_rows), band_min, bad_rows[0][0], bad_rows[0][1]))
    if problems:
        raise Bad("; ".join(problems))
    print("ok composite")


# --------------------------------------------------------------------- rows ---

def cmd_rows(argv):
    cap_path, json_path = argv[0], argv[1]
    mark = HALF if len(argv) > 2 and argv[2] == "text" else PH
    cap = open(cap_path, encoding="utf-8").read().split("\n")
    d = json.load(open(json_path))
    have = {n + 1 for n, line in enumerate(cap) if mark in line}
    top, bottom = d["win_row"], d["win_row"] + d["win_height"] - 1
    want, above, below = set(), 0, 0
    for b in d["blocks"]:
        if b["rows"]:
            want |= {r for r in b["rows"] if top <= r <= bottom}
        elif b["above"]:
            above += 1
        else:
            below += 1
    print("rows: the window is rows %d to %d; %d block%s, %d above it, %d below it; the lines give %d rows of %s and "
          "capture-pane has %d"
          % (top, bottom, len(d["blocks"]), "" if len(d["blocks"]) == 1 else "s", above, below, len(want),
             "half blocks" if mark == HALF else "placeholders", len(have)))
    if want != have:
        raise Bad("the lines give the rows %s and capture-pane has %s: missing %s, extra %s"
                  % (sorted(want), sorted(have), sorted(want - have), sorted(have - want)))
    if not want:
        raise Bad("no row of a picture at all (a window that shows no picture proves nothing)")
    print("ok rows")


# ------------------------------------------------------------------- events ---

def cmd_events(argv):
    log, want, lo, hi = argv[0], argv[1], float(argv[2]), float(argv[3])
    question, decided = None, []
    for line in open(log, encoding="utf-8"):
        f = line.split()
        if f and f[0] == "question" and question is None:
            question = int(f[1])
        elif len(f) == 4 and f[0] == "graphics":
            decided.append((f[1], f[2], int(f[3])))
    print("events: question at %s, decisions %s" % (question, decided))
    if question is None:
        raise Bad("the editor never asked the terminal a question")
    first = next((d for d in decided if d[0] == want), None)
    if first is None:
        raise Bad("no decision `graphics %s` (decisions: %s)" % (want, decided))
    gap = first[2] - question
    print("events: graphics %s (medium %s) %d ms after the first question (%d to %d ms expected)" % (want, first[1], gap, lo, hi))
    if not lo <= gap <= hi:
        raise Bad("graphics %s came %d ms after the first question, %d to %d ms expected" % (want, gap, lo, hi))
    print("ok events")


COMMANDS = {"queries": cmd_queries, "answers": cmd_answers, "rpc": cmd_rpc, "composite": cmd_composite, "rows": cmd_rows, "events": cmd_events}


def main(argv):
    if len(argv) < 2 or argv[0] not in COMMANDS:
        sys.stderr.write(__doc__)
        return 2
    try:
        COMMANDS[argv[0]](argv[1:])
    except Bad as exc:
        sys.stderr.write("%s: %s\n" % (argv[0], exc))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
