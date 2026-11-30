"""The numbers of tests/screen/remote/upload_pace_screen.sh: a notebook with one picture of random pixels (its
direct upload is as large as its canvas), and what a recording says about the key echo during an upload.

usage (the harness python, under -I):
  upload_pace.py nb OUT.ipynb PNG W H SEED [PAD]    the notebook (a code cell whose output is the picture, after a cell of PAD
                                                    lines when PAD is given: the picture is far from the window until the
                                                    cursor goes to the end) and the PNG
  upload_pace.py anchor CTL MARK OUT.json                         a mark in the relay's recording, with the time Python read around it
  upload_pace.py echo REC KEYS OUT.json --anchor A.json --mark MARK [--phase first|second] [--min-keys N] [--no-window]
  upload_pace.py judge NAME BASE.json UP.json --slack-ms MS      B2: the p95 of the echo with an upload at most the
                                                                 p95 without one plus MS (exit 0 holds, 1 fails, 3 over
                                                                 the limit on a host above the load rule: no measurement)
  upload_pace.py above NAME UP.json --ms MS                      the p95 of the echo is above MS (the tree before the
                                                                 change: the echo waits for the upload)
  upload_pace.py b3 NAME UP.json --rate-kbps R --delay-ms D     B3: the upload took at most 1.5 x (bytes / rate) + 4 x D

KEYS is what the editor wrote (the screen test's __up_dump): one line "key NS" for each typed key, NS the editor's clock
(libuv's: CLOCK_MONOTONIC_RAW on macOS, CLOCK_MONOTONIC on Linux), then "cpu ..." lines it keeps for itself. The clock
of the recording counts from the start of the relay: a mark asked of the relay when it is idle ("anchor": the time Python
read before it was asked and when its acknowledgement came, the middle of the two) says what Python's time.monotonic()
was at that second of the recording; the editor's clock and Python's differ by a constant that is read at the analysis.
The keys of a phase type a letter of their own each, U+0100 + n (--phase first) or U+0140 + n (second), two bytes no
base64 payload holds; a key's echo is the first time its letter is in the terminal's stream (a redraw that writes a
line again does not make it two), and its latency is the time the terminal read that byte less the time the editor
took the key. The upload is the span of the stream from its first chunk (ESC _ G a=t,f=32 ... m=1) to the last (ESC _ G
m=0, no payload of a close: the chunk that ends a transmission), as the terminal read it; the keys that count are
those the editor took inside it.

OUT.json: { latencies_ms (every key), in_upload_ms (the keys inside the upload), n, n_in, p50_ms, p95_ms (the keys
inside, or every key when the recording holds no upload or --no-window is given), up_bytes, up_first, up_last, up_ms }.
"""
import json
import math
import os
import random
import sys
import time

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
LEADS = {"first": 0xC4, "second": 0xC5}   # the keys of the first phase are U+0100 and on (C4 80 ...), of the second U+0140 and on
FIRST = b"\x1b_Ga=t,f=32"
LAST = b"\x1b_Gm=0,q=2;"


def libuv_clock():
    """The clock the editor's vim.uv.hrtime() reads, as a time.clock_gettime_ns constant."""
    if sys.platform == "darwin":
        return time.CLOCK_MONOTONIC_RAW
    return time.CLOCK_MONOTONIC


def offset_ns():
    """libuv's clock less Python's monotonic, now (a constant for as long as the machine does not sleep)."""
    best = None
    for _ in range(50):
        a = time.monotonic_ns()
        b = time.clock_gettime_ns(libuv_clock())
        c = time.monotonic_ns()
        if best is None or c - a < best[0]:
            best = (c - a, b - (a + c) // 2)
    return best[1]


def cmd_anchor(args):
    ctl, mark, out = args[0], args[1], args[2]
    import signal
    ack = ctl + ".ack"
    try:
        os.unlink(ack)
    except FileNotFoundError:
        pass
    signal.alarm(20)
    t_a = time.monotonic()
    fd = os.open(ctl, os.O_WRONLY)
    os.write(fd, ("mark %s\n" % mark).encode())
    os.close(fd)
    while True:
        try:
            if open(ack).read().strip() == mark:
                break
        except FileNotFoundError:
            pass
        time.sleep(0.0005)
    t_b = time.monotonic()
    signal.alarm(0)
    with open(out, "w") as fh:
        json.dump({"mark": mark, "t_a": t_a, "t_b": t_b}, fh)
    print("anchor: mark %s acknowledged after %.1f ms" % (mark, (t_b - t_a) * 1000))
    return 0


def quantile(values, q):
    values = sorted(values)
    if not values:
        return 0.0
    return values[max(0, min(len(values) - 1, int(math.ceil(q * len(values))) - 1))]


def cmd_nb(args):
    out, png, w, h, seed = args[0], args[1], int(args[2]), int(args[3]), int(args[4])
    pad = int(args[5]) if len(args) > 5 else 0
    import base64
    from PIL import Image
    rnd = random.Random(seed)
    raw = rnd.randbytes(w * h * 3)
    Image.frombytes("RGB", (w, h), raw).save(png, format="PNG")
    with open(png, "rb") as fh:
        b64 = base64.b64encode(fh.read()).decode("ascii")
    cells = [{"cell_type": "code", "id": "c1", "metadata": {}, "source": "plot()", "execution_count": 1,
              "outputs": [{"output_type": "display_data", "metadata": {},
                           "data": {"image/png": b64, "text/plain": "<Figure>"}}]}]
    if pad:
        cells.insert(0, {"cell_type": "code", "id": "c0", "metadata": {}, "source": "\n".join("x%d = %d" % (i, i) for i in range(pad)),
                         "execution_count": None, "outputs": []})
    nb = {"cells": cells,
          "nbformat": 4, "nbformat_minor": 5,
          "metadata": {"kernelspec": {"name": "python3", "display_name": "Python 3", "language": "python"}}}
    with open(out, "w", encoding="ascii") as fh:
        json.dump(nb, fh)
    print("nb: %dx%d random pixels, PNG %d bytes" % (w, h, os.path.getsize(png)))
    return 0


def occurrences(raw, needle):
    out, at = [], 0
    while True:
        at = raw.find(needle, at)
        if at < 0:
            return out
        out.append(at)
        at += len(needle)


def cmd_echo(args):
    from vkitty.recording import Recording
    rec_path, keys_path, out = args[0], args[1], args[2]
    min_keys = int(args[args.index("--min-keys") + 1]) if "--min-keys" in args else 0
    no_window = "--no-window" in args
    anchor = json.load(open(args[args.index("--anchor") + 1]))
    mark = args[args.index("--mark") + 1]
    rec = Recording.load(rec_path)
    raw = rec._data.get("tui", b"")
    spans = [(ev["off"], ev["off"] + ev["n"], ev["t"]) for ev in rec.events
             if ev.get("e") == "data" and ev.get("ch") == "tui"]

    def time_of(off):
        for lo, hi, t in spans:
            if lo <= off < hi:
                return t
        return spans[-1][2]

    off = offset_ns()
    t_mark = None
    for ev in rec.events:
        if ev.get("e") == "mark" and ev.get("name") == mark:
            t_mark = ev["t"]
    if t_mark is None:
        print("echo: no mark %s in the recording" % mark)
        return 1
    # the recording's seconds to Python's monotonic seconds
    to_py = (anchor["t_a"] + anchor["t_b"]) / 2.0 - t_mark
    keys = []
    for line in open(keys_path):
        p = line.split()
        if p and p[0] == "key":
            keys.append((int(p[1]) - off) / 1e9 - to_py)
    phase = args[args.index("--phase") + 1] if "--phase" in args else "first"
    # a key's echo is the first time its letter (one of its own: U+0100 + n, or U+0140 + n) is in the stream
    echoes = []
    for i in range(len(keys)):
        at = raw.find(bytes([LEADS[phase], 0x80 + i]))
        if at < 0:
            break
        echoes.append(time_of(at))
    firsts = [] if no_window else occurrences(raw, FIRST)
    lasts = [] if no_window else occurrences(raw, LAST)
    up_first = time_of(firsts[0]) if firsts else None
    up_last = time_of(lasts[-1]) if lasts else None
    up_bytes = (lasts[-1] + len(LAST) - firsts[0]) if firsts and lasts and lasts[-1] > firsts[0] else 0
    n = min(len(keys), len(echoes))
    if os.environ.get("UP_DEBUG"):
        print("debug: first key %.3f, first echo %.3f, upload %s .. %s, offset %d ns" % (keys[0] if keys else -1, echoes[0] if echoes else -1, up_first, up_last, off))
    lat = [(echoes[i] - keys[i]) * 1000.0 for i in range(n)]
    inside = [lat[i] for i in range(n) if up_first is not None and up_first <= keys[i] <= up_last]
    use = inside if up_first is not None else lat
    res = {"latencies_ms": lat, "in_upload_ms": inside, "n": n, "n_in": len(inside), "keys": len(keys),
           "echoes": len(echoes), "p50_ms": quantile(use, 0.5), "p95_ms": quantile(use, 0.95),
           "up_bytes": up_bytes, "up_first": up_first, "up_last": up_last,
           "up_ms": (up_last - up_first) * 1000.0 if up_first is not None else None}
    with open(out, "w") as fh:
        json.dump(res, fh)
    print("echo: %d keys, %d echoes, %d inside the upload (%s bytes, %s ms); p50 %.0f ms, p95 %.0f ms"
          % (len(keys), len(echoes), len(inside), up_bytes, "%.0f" % res["up_ms"] if res["up_ms"] else "none",
             res["p50_ms"], res["p95_ms"]))
    if n < min_keys or (up_first is not None and len(inside) < min_keys):
        print("echo: fewer than %d keys counted (%d keys, %d echoes, %d inside the upload)" % (min_keys, n, len(echoes), len(inside)))
        # (typing one key every few ms takes a host above the load rule much longer: no measurement)
        load, cores = load_state()
        if load > cores:
            print("echo: UNDECIDED load %.2f (limit %d): not a measurement, measure again" % (load, cores))
            return 3
        return 1
    return 0


def load_state():
    """The load rule of tests/lib/cells/perfclock.lua: a time over its limit is a measurement only when the machine's
    1-minute load is at most its cores (the numbers of the proposal are for a host on which the editor has a core).
    JNV_PC_LOAD sets the load a run reads, as for perfclock.lua. Returns (load, cores)."""
    load = float(os.environ["JNV_PC_LOAD"]) if os.environ.get("JNV_PC_LOAD") else os.getloadavg()[0]
    return load, os.cpu_count() or 1


def verdict(name, ok, what):
    """0 holds, 1 fails (measured within the load rule), 3 over its limit on a host above the load rule: no measurement"""
    if ok:
        print("%s -> ok" % what)
        return 0
    load, cores = load_state()
    if load > cores:
        print("%s -> UNDECIDED load %.2f (limit %d): not a measurement, measure again" % (what, load, cores))
        return 3
    print("%s -> FAIL" % what)
    return 1


def cmd_judge(args):
    name, base, up = args[0], json.load(open(args[1])), json.load(open(args[2]))
    slack = float(args[args.index("--slack-ms") + 1])
    ok = up["p95_ms"] <= base["p95_ms"] + slack
    return verdict(name, ok, "B2 %s: the echo p95 %.0f ms with the upload (%d keys inside it, p50 %.0f ms), %.0f ms without (p50 %.0f ms): at most %.0f ms expected"
                   % (name, up["p95_ms"], up["n_in"], up["p50_ms"], base["p95_ms"], base["p50_ms"], base["p95_ms"] + slack))


def cmd_above(args):
    name, up = args[0], json.load(open(args[1]))
    ms = float(args[args.index("--ms") + 1])
    ok = up["p95_ms"] > ms
    print("pre %s: the echo p95 %.0f ms (above %.0f ms expected) -> %s" % (name, up["p95_ms"], ms, "ok" if ok else "FAIL"))
    return 0 if ok else 1


def machine_factor():
    """tests/lib/suite/machine_factor.py (the run's machine factor and the runner rule), loaded by its path."""
    import importlib.util
    spec = importlib.util.spec_from_file_location("jnv_machine_factor", os.path.join(HERE, "..", "suite", "machine_factor.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def cmd_b3(args):
    name, up = args[0], json.load(open(args[1]))
    rate = float(args[args.index("--rate-kbps") + 1]) * 1024.0
    delay = float(args[args.index("--delay-ms") + 1])
    if not up["up_bytes"]:
        print("B3 %s: no upload in the recording" % name)
        return 1
    # The bound is a time on the M3 Max it was set on, and the pacer waits on timers (each segment's answer): held at the
    # run's machine factor (the larger of the CPU and the timers against that Mac, tests/lib/suite/machine_factor.py),
    # and on a GitHub runner a time within 3 times that is reported, not failed. The macOS runner, whose jobs run
    # clamped (a 5 ms sleep takes 20 there), read 859 to 5283 ms against the 496 ms as written; this Mac at utility QoS
    # 431 to 6668 ms.
    mf = machine_factor()
    written = 1.5 * up["up_bytes"] / rate * 1000.0 + 4 * delay
    limit = mf.limit(written)
    what = ("B3 %s: %d bytes took %.0f ms from the first chunk to the last (at most %.0f ms%s = 1.5 x bytes / rate + 4 x "
            "%.0f ms; the link alone %.0f ms)" % (name, up["up_bytes"], up["up_ms"], limit, mf.note(), delay,
                                                  up["up_bytes"] / rate * 1000.0))
    if up["up_ms"] > limit and mf.report("B3 %s: the upload of %d bytes" % (name, up["up_bytes"]), up["up_ms"], limit,
                                         unit=" ms"):
        print("%s -> reported" % what)
        return 0
    return verdict(name, up["up_ms"] <= limit, what)


def main(argv):
    if len(argv) < 2 or argv[1] not in ("nb", "anchor", "echo", "judge", "above", "b3"):
        sys.stderr.write(__doc__)
        return 2
    return {"nb": cmd_nb, "anchor": cmd_anchor, "echo": cmd_echo, "judge": cmd_judge, "above": cmd_above, "b3": cmd_b3}[argv[1]](argv[2:])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
