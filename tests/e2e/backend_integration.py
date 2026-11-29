#!/usr/bin/env python3
"""
Backend integration tests: drive jupynvim-core directly via length-prefixed
msgpack-rpc on stdin/stdout. Verifies wire protocol, kernel lifecycle,
notebook ops, output streaming, save round-trip, restore_session (a
lossless snapshot rebuilt into a session that saves the same bytes, and
keeps the file's own form for every value the editor did not change),
the backend_info first frame, exit codes that name a handled signal, and
that a backend's end stops the kernels and language servers it started
(including a kernel whose session was closed while it was starting), and
that the calls of one session are taken in the order they arrive.
"""
import base64
import glob
import importlib.util
import json
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import msgpack

CORE = Path(__file__).resolve().parent.parent.parent / "core/target/release/jupynvim-core"
PASS, FAIL = 0, 0
RESULTS = []


def report(name, ok, detail=""):
    global PASS, FAIL
    PASS += int(ok)
    FAIL += int(not ok)
    RESULTS.append((name, ok, detail))
    sym = "[PASS]" if ok else "[FAIL]"
    print(f"  {sym} {name}{(' -- ' + detail) if detail and not ok else ''}")


# ── timed cases (D11 of the fast-open plan) ─────────────────────────────
# A timing limit is judged by tests/lib/vkitty/perfclock.py: a try within the
# limit passes whatever the host did, a try the host did not disturb beyond it
# fails, and when every try beyond it was disturbed (the processes waited for
# a CPU) the case is UNDECIDED: it passes with a note, unless
# JNV_FASTOPEN_DECIDE=1 wants a decided result. Structural checks beside it
# (the order of messages) always decide.
UNDECIDED = []
_PERF = None


def _perfclock():
    global _PERF
    if _PERF is None:
        path = Path(__file__).resolve().parent.parent / "lib" / "vkitty" / "perfclock.py"
        spec = importlib.util.spec_from_file_location("jnv_perfclock", path)
        _PERF = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(_PERF)
    return _PERF


def report_timed(name, verdict, tries, limit):
    """Reports a timed case: `verdict` and `tries` ([(seconds, clean)]) as perfclock.retry gives them."""
    perf = _perfclock()
    ms = lambda v: f"{v * 1000:.0f} ms"
    detail = ", ".join(ms(v) + ("" if clean else " (busy host)") for v, clean in tries) + f"; limit {ms(limit)}"
    if verdict.state == perf.PASS:
        report(name, True)
    elif verdict.state == perf.FAIL:
        report(name, False, detail + " (every clean try was beyond the limit)")
    elif os.environ.get("JNV_FASTOPEN_DECIDE") == "1":
        report(name, False, detail + " (undecided: the host left no clean try, and JNV_FASTOPEN_DECIDE=1 wants a decided result)")
    else:
        UNDECIDED.append(name)
        report(f"{name} (UNDECIDED: the host left no clean try: {detail})", True)


class Client:
    def __init__(self, env=None):
        self.p = subprocess.Popen(
            [str(CORE)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
            env=env,
        )
        self.events = []
        # every message with the time it was read (time.monotonic()); unlike
        # `events`, which a case may clear, this is never cleared
        self.seen = []
        self.next_id = 1
        self.unpacker = msgpack.Unpacker(raw=False)
        self._stop = False
        threading.Thread(target=self._read_loop, daemon=True).start()

    def _read_loop(self):
        while not self._stop:
            hdr = b""
            try:
                while len(hdr) < 4:
                    chunk = os.read(self.p.stdout.fileno(), 4 - len(hdr))
                    if not chunk:
                        return
                    hdr += chunk
                (n,) = struct.unpack(">I", hdr)
                payload = b""
                while len(payload) < n:
                    chunk = os.read(self.p.stdout.fileno(), n - len(payload))
                    if not chunk:
                        return
                    payload += chunk
                msg = msgpack.unpackb(payload, raw=False)
                self.seen.append((time.monotonic(), msg))
                self.events.append(msg)
            except OSError:
                return

    def _send(self, method, params, msgid=None, notify=False):
        if notify:
            payload = msgpack.packb([2, method, [params]])
        else:
            payload = msgpack.packb([0, msgid, method, [params]])
        hdr = struct.pack(">I", len(payload))
        self.p.stdin.write(hdr + payload)
        self.p.stdin.flush()

    def start(self, method, params):
        """Send a request without waiting; wait_reply takes its answer."""
        msgid = self.next_id
        self.next_id += 1
        self._send(method, params, msgid)
        return msgid

    def call(self, method, params, timeout=10):
        return self.wait_reply(self.start(method, params), timeout)

    def call_timed(self, method, params, timeout=10):
        """Like call, but also the seconds from the send to the read of the
        reply: (err, result, seconds)."""
        msgid = self.next_id
        self.next_id += 1
        t0 = time.monotonic()
        self._send(method, params, msgid)
        while time.monotonic() - t0 < timeout:
            for t, ev in list(self.seen):
                if isinstance(ev, list) and ev[0] == 1 and ev[1] == msgid:
                    return ev[2], ev[3], t - t0
            time.sleep(0.002)
        return "timeout", None, timeout

    # the same as start
    request = start

    def wait_reply(self, msgid, timeout=20):
        """The answer to request `msgid`: (err, result), or ("timeout", None).
        Read from `events`, and from `seen` too, which a case never clears; a
        subclass with a reader of its own may fill `events` alone (stream
        batches' TimedClient), or give `seen` another meaning (connection
        files' Core), so `seen` is read only when it is this class's list."""
        t0 = time.monotonic()
        while time.monotonic() - t0 < timeout:
            pool = list(self.events)
            seen = getattr(self, "seen", None)
            if isinstance(seen, list):
                pool += [ev for _, ev in list(seen)]
            for ev in pool:
                if isinstance(ev, list) and ev[0] == 1 and ev[1] == msgid:
                    return ev[2], ev[3]
            time.sleep(0.005)
        return "timeout", None

    def notes(self, method, sid=None):
        """The notifications `method` read so far (for session `sid`), as
        (index in `seen`, params)."""
        out = []
        for i, (_, ev) in enumerate(list(self.seen)):
            if isinstance(ev, list) and ev[0] == 2 and ev[1] == method:
                params = ev[2][0] if ev[2] else {}
                if sid is None or params.get("session_id") == sid:
                    out.append((i, params))
        return out

    def wait_note(self, method, sid=None, timeout=30, where=None):
        """The first notification `method` for `sid` that `where` accepts, as
        (index in `seen`, params); None when none comes in `timeout` s."""
        t0 = time.monotonic()
        while time.monotonic() - t0 < timeout:
            for i, params in self.notes(method, sid):
                if where is None or where(params):
                    return i, params
            time.sleep(0.01)
        return None

    def wait_event(self, predicate, timeout=5):
        start = time.time()
        while time.time() - start < timeout:
            for ev in self.events:
                if predicate(ev):
                    return ev
            time.sleep(0.02)
        return None

    def stop(self):
        self._stop = True
        self.p.terminate()
        try:
            self.p.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.p.kill()


def tmp_nb():
    # A new, already created file in $TMPDIR: mkstemp picks the name and
    # creates the file in one step, so no other process can take the name in
    # between (tempfile.mktemp only picks a name).
    fd, p = tempfile.mkstemp(suffix=".ipynb")
    os.close(fd)
    return p


def make_test_nb():
    return {
        "cells": [
            {"cell_type": "markdown", "id": "m1", "metadata": {}, "source": "# Title"},
            {"cell_type": "code", "id": "c1", "metadata": {}, "source": "import numpy as np\nprint('hi')", "execution_count": None, "outputs": []},
            {"cell_type": "code", "id": "c2", "metadata": {}, "source": "x = np.arange(5)\nx ** 2", "execution_count": None, "outputs": []},
            {"cell_type": "code", "id": "c3", "metadata": {}, "source": "1 / 0", "execution_count": None, "outputs": []},
        ],
        "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
        "nbformat": 4, "nbformat_minor": 5,
    }


def t_ping():
    cl = Client()
    err, res = cl.call("ping", {})
    report("ping", err is None and res == "pong", str(err))
    cl.stop()


def t_list_kernels():
    cl = Client()
    err, res = cl.call("list_kernels", {})
    ok = err is None and isinstance(res, list) and any(k.get("name") == "python3" for k in res)
    report("list_kernels finds python3", ok, str(err))
    cl.stop()


def t_open_close():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    err, res = cl.call("open", {"path": nb_path})
    ok = err is None and res and "session_id" in res and len(res["snapshot"]["cells"]) == 4
    report("open returns 4 cells", ok, str(err))
    sid = res["session_id"]
    err, _ = cl.call("close", {"session_id": sid})
    report("close works", err is None, str(err))
    cl.stop()
    os.unlink(nb_path)


def t_kernel_lifecycle():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    err, res2 = cl.call("start_kernel", {"session_id": sid}, timeout=15)
    report("start_kernel returns", err is None, str(err))
    # the frontend gates python-only behavior on the kernel that started
    res2 = res2 or {}
    report("start_kernel reports the kernel's language", res2.get("language") == "python",
           str(res2.get("language")))
    argv = res2.get("argv") or []
    report("start_kernel reports the kernel's argv", bool(argv) and "python" in argv[0].lower(),
           str(argv[:1]))
    err, _ = cl.call("stop_kernel", {"session_id": sid})
    report("stop_kernel returns", err is None, str(err))
    cl.stop()
    os.unlink(nb_path)


def t_run_cell_streams():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.events.clear()
    err, _ = cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    report("execute c1 returns", err is None, str(err))

    def c1_stream(e):
        return (e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                and e[2][0]["event"]["kind"] == "stream")

    # Wait for the stdout stream by name, so a stderr event for the same cell
    # cannot be taken for the print. On failure the detail names what arrived.
    ev = cl.wait_event(lambda e: c1_stream(e) and e[2][0]["event"].get("name") == "stdout", timeout=10)
    got = None if ev is None else ev[2][0]["event"]
    ok = got is not None and got.get("text", "").rstrip() == "hi"
    seen = [(e[2][0]["event"].get("name"), e[2][0]["event"].get("text"))
            for e in list(cl.events) if c1_stream(e)]
    report("c1 stream stdout 'hi'", ok,
           f"stdout event {got!r}; c1 stream events (name, text) {seen!r}")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_run_cell_expression():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event" and e[2][0]["cell_id"]=="c1" and e[2][0]["event"]["kind"]=="execute_reply", timeout=5)
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c2"})
    ev = cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event" and e[2][0]["cell_id"]=="c2" and e[2][0]["event"]["kind"]=="execute_result", timeout=5)
    ok = ev is not None and "text/plain" in ev[2][0]["event"]["data"]
    report("c2 expression result text/plain", ok)
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_run_cell_error():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c3"})
    ev = cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event" and e[2][0]["cell_id"]=="c3" and e[2][0]["event"]["kind"]=="error", timeout=5)
    ok = ev is not None and ev[2][0]["event"]["ename"] == "ZeroDivisionError"
    report("c3 ZeroDivisionError", ok)
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_save_roundtrip():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event" and e[2][0]["cell_id"]=="c1" and e[2][0]["event"]["kind"]=="execute_reply", timeout=5)
    err, _ = cl.call("save", {"session_id": sid})
    report("save returns ok", err is None, str(err))
    saved = json.load(open(nb_path))
    cell_c1 = next(c for c in saved["cells"] if c["id"] == "c1")
    ok = cell_c1["execution_count"] == 1 and any(o["output_type"] == "stream" for o in cell_c1["outputs"])
    report("save preserves c1 stream output", ok)
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_image_output():
    cl = Client()
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"].append({
        "cell_type": "code", "id": "c4", "metadata": {},
        "source": "import matplotlib\nmatplotlib.use('Agg')\nimport matplotlib.pyplot as plt\n%matplotlib inline\nfig, ax = plt.subplots()\nax.plot([1,2,3])\nplt.show()",
        "execution_count": None, "outputs": [],
    })
    json.dump(nb, open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c4"})
    ev = cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event"
                       and e[2][0]["cell_id"]=="c4"
                       and e[2][0]["event"]["kind"]=="display_data"
                       and "image/png" in (e[2][0]["event"].get("data") or {}), timeout=15)
    ok = ev is not None
    if ok:
        # msgpack bin: the PNG bytes themselves, not base64 text
        png = ev[2][0]["event"]["data"]["image/png"]
        ok = isinstance(png, bytes) and len(png) > 100 and png.startswith(b"\x89PNG\r\n\x1a\n")
    report("c4 produces image/png display_data", ok)
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def _png4_b64():
    """A valid 4x4 PNG as base64 (no whitespace)."""
    import zlib

    def chunk(kind, body):
        crc = zlib.crc32(kind + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", crc)

    rows = b"".join(b"\x00" + bytes((17 * (x + y)) % 256 for x in range(4)) for y in range(4))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 0, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))
    return base64.b64encode(png).decode("ascii")


def t_execute_result_event_carries_metadata():
    # What a cell_event tells the editor is what the backend stores in the
    # output: an execute_result keeps the kernel's metadata (Image(width=...),
    # a retina figure, JSON(...)), so the editor's copy equals the snapshot.
    cl = Client()
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"].append({
        "cell_type": "code", "id": "c5", "metadata": {},
        "source": ("import base64\nfrom IPython.display import Image\n"
                   f"Image(data=base64.b64decode('{_png4_b64()}'), width=7)"),
        "execution_count": None, "outputs": [],
    })
    json.dump(nb, open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c5"})
    ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event"
                       and e[2][0]["cell_id"] == "c5"
                       and e[2][0]["event"]["kind"] == "execute_result", timeout=15)
    want = {"image/png": {"width": 7}}
    got = ev[2][0]["event"].get("metadata") if ev is not None else None
    report("c5 execute_result event carries metadata", got == want, f"event metadata {got!r}")
    _, snap = cl.call("snapshot", {"session_id": sid})
    cell = next((c for c in snap["cells"] if c["id"] == "c5"), None)
    outs = [o for o in (cell or {}).get("outputs", []) if o.get("output_type") == "execute_result"]
    stored = outs[0].get("metadata") if outs else None
    report("c5 snapshot output has the same metadata", stored == want, f"stored metadata {stored!r}")
    if ev is not None and outs:
        event = ev[2][0]["event"]
        report("c5 event data and execution_count equal the stored output's",
               event.get("data") == outs[0].get("data")
               and event.get("execution_count") == outs[0].get("execution_count"))
    else:
        report("c5 event data and execution_count equal the stored output's", False, "no event or no output")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def png4():
    """A real 4x4 RGB PNG, built here (zlib and struct), as bytes."""
    import zlib

    def chunk(kind, body):
        crc = zlib.crc32(kind + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", crc)

    rows = b"".join(b"\x00" + bytes(v for x in range(4) for v in (x * 60, y * 60, 128)) for y in range(4))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def image_values(outputs):
    """(png, svg) of the first display_data outputs holding them, in a list of outputs."""
    png = svg = None
    for o in outputs:
        d = o.get("data") or {}
        png = d.get("image/png", png)
        svg = d.get("image/svg+xml", svg)
    return png, svg


def t_image_bin():
    # Raster image data reaches the editor as msgpack bin (the image bytes), SVG
    # stays text; the same from the live event, a snapshot and a fresh open, and
    # the saved file keeps the base64 text.
    import base64

    PNG4 = png4()
    SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><rect width="4" height="4"/></svg>'
    cl = Client()
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"].append({
        "cell_type": "code", "id": "c5", "metadata": {},
        "source": ("from IPython.display import display, Image\n"
                   f"display(Image(data=bytes.fromhex('{PNG4.hex()}')))\n"
                   f"display({{'image/svg+xml': {SVG!r}}}, raw=True)"),
        "execution_count": None, "outputs": [],
    })
    json.dump(nb, open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c5"})

    def shown(mime):
        return lambda e: (e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c5"
                          and e[2][0]["event"]["kind"] == "display_data"
                          and mime in (e[2][0]["event"].get("data") or {}))

    ev_png = cl.wait_event(shown("image/png"), timeout=15)
    ev_svg = cl.wait_event(shown("image/svg+xml"), timeout=15)
    cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c5"
                  and e[2][0]["event"]["kind"] == "execute_reply", timeout=15)
    got = ev_png[2][0]["event"]["data"]["image/png"] if ev_png else None
    report("t_image_bin: the live png is bin equal to the decoded PNG", isinstance(got, bytes) and got == PNG4,
           f"{type(got).__name__} {got[:24]!r}" if got is not None else "no event")
    got = ev_svg[2][0]["event"]["data"]["image/svg+xml"] if ev_svg else None
    report("t_image_bin: the live svg is str", isinstance(got, str) and got == SVG, f"{type(got).__name__} {got!r}")
    txt = ev_png[2][0]["event"]["data"].get("text/plain") if ev_png else None
    report("t_image_bin: text/plain stays str", isinstance(txt, str), repr(txt))

    err, snap = cl.call("snapshot", {"session_id": sid})
    cell = next((c for c in (snap or {}).get("cells", []) if c["id"] == "c5"), None)
    png, svg = image_values(cell["outputs"]) if cell else (None, None)
    report("t_image_bin: snapshot gives png as bin and svg as str",
           isinstance(png, bytes) and png == PNG4 and isinstance(svg, str) and svg == SVG,
           f"{type(png).__name__} {type(svg).__name__} {err}")

    err, _ = cl.call("save", {"session_id": sid})
    saved = json.load(open(nb_path))
    sc = next(c for c in saved["cells"] if c["id"] == "c5")
    spng, ssvg = image_values(sc["outputs"])
    flat = "".join(spng) if isinstance(spng, list) else spng
    report("t_image_bin: the saved file keeps png as base64 text",
           isinstance(flat, str) and base64.b64decode(flat) == PNG4, repr(spng)[:60])
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()

    cl2 = Client()
    err, res = cl2.call("open", {"path": nb_path})
    cell = next((c for c in (res or {}).get("snapshot", {}).get("cells", []) if c["id"] == "c5"), None)
    png, svg = image_values(cell["outputs"]) if cell else (None, None)
    report("t_image_bin: a fresh open gives png as bin and svg as str",
           isinstance(png, bytes) and png == PNG4 and isinstance(svg, str) and svg == SVG,
           f"{type(png).__name__} {type(svg).__name__} {err}")
    # an open that asks for stand-ins: these small images ride in them, png as bin and svg as str
    err, res = cl2.call("open", {"path": nb_path, "stand_ins": True})
    cell = next((c for c in (res or {}).get("snapshot", {}).get("cells", []) if c["id"] == "c5"), None)
    png, svg = image_values(cell["outputs"]) if cell else (None, None)
    pin = png.get("inline") if isinstance(png, dict) else None
    sin = svg.get("inline") if isinstance(svg, dict) else None
    report("t_image_bin: a fresh open with stand-ins carries png as bin and svg as str inline",
           isinstance(pin, bytes) and pin == PNG4 and isinstance(sin, str) and sin == SVG
           and (png.get("w"), png.get("h"), svg.get("w"), svg.get("h")) == (4, 4, 4, 4),
           f"{png!r:.120} {svg!r:.120} {err}")
    cl2.stop()
    os.unlink(nb_path)


def t_image_text_kept():
    # A raster member reaches the editor as bin only when it is the canonical
    # base64 of an image, the one form the editor's Image.b64_of turns back
    # into the same text; every other member goes as the file has it:
    # base64 of bytes that are no image, base64 with its padding cut, text that
    # is no base64, and text that itself starts like image bytes as a list of
    # that one string. The same in an open, an open with stand-ins, a snapshot
    # and output_bytes; the save keeps every member as it was.
    import base64

    png = png4()
    odd = png + b"x" * ((1 - len(png)) % 3)
    unpadded = base64.b64encode(odd).decode().rstrip("=")
    assert len(unpadded) % 4 != 0
    members = [  # (value in the file, what the editor gets)
        ("aGVsbG8=", "aGVsbG8="),
        ("AAEC/w==", "AAEC/w=="),
        (unpadded, unpadded),
        ("this is not base64!!", "this is not base64!!"),
        ("GIF89a, not base64", ["GIF89a, not base64"]),
        (["aGVs\n", "bG8=\n"], ["aGVs\n", "bG8=\n"]),
        (base64.b64encode(png).decode() + "\n", png),
    ]
    nb = make_test_nb()
    for i, (v, _) in enumerate(members):
        nb["cells"].append({"cell_type": "code", "id": f"k{i}", "metadata": {}, "source": f"show({i})",
                            "execution_count": i + 1,
                            "outputs": [{"output_type": "display_data", "metadata": {},
                                         "data": {"image/png": v, "text/plain": f"<{i}>"}}]})
    nb_path = tmp_nb()
    json.dump(nb, open(nb_path, "w"), indent=1)
    before = json.load(open(nb_path))
    cl = Client()

    def pngs(cells):
        by_id = {c["id"]: c for c in cells}
        return [image_values(by_id[f"k{i}"]["outputs"])[0] if f"k{i}" in by_id else None for i in range(len(members))]

    def same(got, want):
        return type(got) is type(want) and got == want

    for how, params in (("an open", {"path": nb_path}), ("an open with stand-ins", {"path": nb_path, "stand_ins": True})):
        err, res = cl.call("open", params)
        sid = (res or {}).get("session_id")
        got = pngs((res or {}).get("snapshot", {}).get("cells", []))
        # a member with a stand-in (a small image, or base64 whose header reads)
        # rides in its inline, which the editor takes as the member
        got = [g.get("inline") if isinstance(g, dict) and "jnv_ref" in g else g for g in got]
        bad = [f"{members[i][0]!r:.30} gave {g!r:.40}" for i, g in enumerate(got) if not same(g, members[i][1])]
        report(f"t_image_text_kept: {how} sends each member as the file has it, the image as bin", err is None and not bad,
               "; ".join(bad) or str(err))
        err, snap = cl.call("snapshot", {"session_id": sid})
        got = pngs((snap or {}).get("cells", []))
        bad = [f"{members[i][0]!r:.30} gave {g!r:.40}" for i, g in enumerate(got) if not same(g, members[i][1])]
        report(f"t_image_text_kept: and so does the snapshot after {how}", err is None and not bad, "; ".join(bad) or str(err))
        err, res = cl.call("output_bytes", {"session_id": sid, "refs": [[f"k{i}", 1, "image/png"] for i in range(len(members))]})
        got = (res or {}).get("items") or []
        bad = [f"{members[i][0]!r:.30} gave {g!r:.40}" for i, g in enumerate(got) if not same(g, members[i][1])]
        report(f"t_image_text_kept: and output_bytes after {how}", err is None and len(got) == len(members) and not bad,
               "; ".join(bad) or str(err))
        err, _ = cl.call("save", {"session_id": sid})
        after = json.load(open(nb_path))
        report(f"t_image_text_kept: a save after {how} keeps every member", err is None and pngs(after["cells"]) == pngs(before["cells"]),
               str(err))
        cl.call("close", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_lazy_open():
    # An open that asks for stand-ins: each image member is a stand-in with its
    # box (as the library's PROBE gives it) and none of its bytes; output_bytes
    # returns the image file's bytes for a PNG and the text for an SVG, nil for
    # a place that holds no image; the backend logs the open's own time.
    import base64

    fix = Path(__file__).resolve().parent.parent / "fixtures" / "images"
    plots = [("plot.png", 640, 480), ("wide.png", 1200, 300), ("tall.png", 300, 1200)]
    pngs = [(fix / n).read_bytes() for n, _, _ in plots]
    svg_text = (fix / "mpl_scatter.svg").read_text(encoding="utf-8")
    assert len(svg_text) > 4096
    nb = make_test_nb()
    for i, png in enumerate(pngs):
        nb["cells"].append({"cell_type": "code", "id": f"p{i}", "metadata": {}, "source": f"plot({i})",
                            "execution_count": i + 1,
                            "outputs": [{"output_type": "display_data", "metadata": {},
                                         "data": {"image/png": base64.b64encode(png).decode() + "\n",
                                                  "text/plain": f"<Figure {i}>"}}]})
    # SVG as Jupyter writes it: a list of lines, after a text output
    nb["cells"].append({"cell_type": "code", "id": "s0", "metadata": {}, "source": "scatter()", "execution_count": 9,
                        "outputs": [{"output_type": "stream", "name": "stdout", "text": "drawn\n"},
                                    {"output_type": "execute_result", "execution_count": 9, "metadata": {},
                                     "data": {"image/svg+xml": svg_text.splitlines(keepends=True),
                                              "text/plain": "<svg>"}}]})
    nb_path = tmp_nb()
    json.dump(nb, open(nb_path, "w"), indent=1)
    logdir = tempfile.mkdtemp(prefix="jnv-lazy-log-")
    cl = Client(env={**os.environ, "JUPYNVIM_LOG_DIR": logdir})
    err, res = cl.call("open", {"path": nb_path, "stand_ins": True})
    cells = {c["id"]: c for c in (res or {}).get("snapshot", {}).get("cells", [])}
    ok, why = err is None and len(cells) == 8, str(err)
    refs, want = [], []
    for i, (name, w, h) in enumerate(plots):
        st = cells.get(f"p{i}", {}).get("outputs", [{}])[0].get("data", {}).get("image/png")
        good = (isinstance(st, dict) and st.get("jnv_ref") == {"cell_id": f"p{i}", "index": 1, "mime": "image/png"}
                and (st.get("format"), st.get("w"), st.get("h"), st.get("bytes")) == (1, w, h, len(pngs[i]))
                and "inline" not in st and isinstance(st.get("sum"), str) and len(st["sum"]) == 16)
        ok, why = ok and good, why if good else f"{name}: {st!r:.200}"
        refs.append(st.get("jnv_ref") if isinstance(st, dict) else None)
        want.append(pngs[i])
    sv = cells.get("s0", {}).get("outputs", [{}, {}])[1].get("data", {}).get("image/svg+xml")
    good = (isinstance(sv, dict) and sv.get("jnv_ref") == {"cell_id": "s0", "index": 2, "mime": "image/svg+xml"}
            and (sv.get("format"), sv.get("w"), sv.get("h"), sv.get("bytes")) == (6, 614, 461, len(svg_text.encode()))
            and "inline" not in sv)
    ok, why = ok and good, why if good else f"svg: {sv!r:.200}"
    report("t_lazy_open: each image is a stand-in with its box and no bytes", ok, why)
    txt = cells.get("p0", {}).get("outputs", [{}])[0].get("data", {}).get("text/plain")
    report("t_lazy_open: text/plain stays str", txt == "<Figure 0>", repr(txt))
    sid = (res or {}).get("session_id")
    refs.append(sv.get("jnv_ref") if isinstance(sv, dict) else None)
    want.append(svg_text)
    refs.append(["s0", 1, "image/svg+xml"])
    want.append(None)
    err, got = cl.call("output_bytes", {"session_id": sid, "refs": refs})
    items = (got or {}).get("items") or []
    report("t_lazy_open: output_bytes returns the PNG files' bytes, the SVG's text and nil",
           err is None and len(items) == len(want)
           and all(isinstance(a, bytes) and a == b for a, b in zip(items[:3], want[:3]))
           and isinstance(items[3], str) and items[3] == svg_text and items[4] is None,
           f"{err} {[type(x).__name__ for x in items]}")
    err, _ = cl.call("output_bytes", {"session_id": "no-such-session", "refs": refs})
    report("t_lazy_open: output_bytes of an unknown session is an error", err is not None and "session" in str(err), str(err))
    log = Path(logdir, "core.log").read_text(encoding="utf-8", errors="replace") if Path(logdir, "core.log").exists() else ""
    line = next((ln for ln in log.splitlines() if f"open {nb_path}: 8 cells, 4 stand-ins in " in ln), None)
    report("t_lazy_open: the backend logs the open's own time", line is not None and line.rstrip().endswith(" ms"),
           log[-400:])
    cl.stop()
    os.unlink(nb_path)
    for f in os.listdir(logdir):
        os.unlink(os.path.join(logdir, f))
    os.rmdir(logdir)


def t_skim_open():
    # The open that asks for stand-ins reads the file once and skims the big image strings out of it (D34):
    # whatever the file holds, what the editor gets is what the whole parse gives. Three PNG plots of 16 KiB
    # or more (one an execute_result, one ending in an escaped newline), an ASCII SVG of 16 KiB or more as one
    # string, a markdown attachment image and a saved Output widget image of 16 KiB or more (metadata.widgets),
    # and a 20 KB text/html: 4 stand-ins. The widget state in the answer holds the PNG; output_bytes sent as
    # soon as the answer is read gives each PNG's bytes and the SVG's text; save_as writes the very file an
    # open without stand-ins on a second backend writes; the fill is logged after the answer.
    import base64
    import struct

    fix = Path(__file__).resolve().parent.parent / "fixtures"
    plot = (fix / "images" / "plot.png").read_bytes()

    def picture(tag):
        # the plot with a tEXt chunk naming `tag` after its header: a picture of its own
        at = 8 + 8 + 13 + 4
        body = b"Comment\0" + tag.encode()
        chunk = struct.pack(">I", len(body)) + b"tEXt" + body + b"\0\0\0\0"
        return plot[:at] + chunk + plot[at:]

    pngs = [picture(f"skim {i}") for i in range(3)]
    texts = [base64.b64encode(p).decode() for p in pngs]
    assert all(len(t) >= 16384 for t in texts)
    svg = ('<svg xmlns="http://www.w3.org/2000/svg" width="320" height="200" viewBox="0 0 320 200">\n'
           + "".join(f'  <rect x="{i % 300}" y="{i % 190}" width="3" height="3" fill="#336699"/>\n' for i in range(400))
           + "</svg>\n")
    assert len(svg) >= 16384 and svg.isascii()
    widget_nb = json.loads((fix / "widgets" / "widgets_gallery_saved.ipynb").read_text(encoding="utf-8"))
    big_png = base64.b64encode(plot).decode()

    def grow(v):
        # the PNG of a saved Output widget, grown to 16 KiB or more
        n = 0
        if isinstance(v, dict):
            for k, x in v.items():
                if k == "image/png" and isinstance(x, str):
                    v[k] = big_png
                    n += 1
                else:
                    n += grow(x)
        elif isinstance(v, list):
            for x in v:
                n += grow(x)
        return n

    metadata = widget_nb["metadata"]
    assert grow(metadata) >= 1
    nb = {
        "cells": [
            {"cell_type": "code", "id": "p0", "metadata": {}, "source": "plot(0)", "execution_count": 1,
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/png": texts[0], "text/plain": "<F0>"}}]},
            {"cell_type": "code", "id": "p1", "metadata": {}, "source": "plot(1)", "execution_count": 2,
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/png": texts[1] + "\n", "text/plain": "<F1>"}}]},
            {"cell_type": "code", "id": "p2", "metadata": {}, "source": "plot(2)", "execution_count": 3,
             "outputs": [{"output_type": "execute_result", "execution_count": 3, "metadata": {},
                          "data": {"image/png": texts[2], "text/plain": "<F2>"}}]},
            {"cell_type": "code", "id": "s0", "metadata": {}, "source": "svg()", "execution_count": 4,
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"image/svg+xml": svg, "text/plain": "<svg>"}}]},
            {"cell_type": "markdown", "id": "m0", "metadata": {}, "source": "![a](attachment:a.png)\n",
             "attachments": {"a.png": {"image/png": big_png}}},
            {"cell_type": "code", "id": "h0", "metadata": {}, "source": "html()", "execution_count": 5,
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"text/html": "<p>" + "x" * 20000 + "</p>", "text/plain": "<html>"}}]},
        ],
        "metadata": metadata, "nbformat": 4, "nbformat_minor": 5,
    }
    nb_path = tmp_nb()
    json.dump(nb, open(nb_path, "w"), indent=1)
    logdir = tempfile.mkdtemp(prefix="jnv-skim-log-")
    cl = Client(env={**os.environ, "JUPYNVIM_LOG_DIR": logdir})
    err, res = cl.call("open", {"path": nb_path, "stand_ins": True})
    sid = (res or {}).get("session_id")
    cells = {c["id"]: c for c in (res or {}).get("snapshot", {}).get("cells", [])}

    def member(cid, mime):
        return cells.get(cid, {}).get("outputs", [{}])[0].get("data", {}).get(mime)

    stand = [member(c, m) for c, m in (("p0", "image/png"), ("p1", "image/png"), ("p2", "image/png"), ("s0", "image/svg+xml"))]
    report("t_skim_open: the open answers 4 stand-ins and the text/html as it is",
           err is None and all(isinstance(x, dict) and "jnv_ref" in x for x in stand)
           and member("h0", "text/html") == "<p>" + "x" * 20000 + "</p>"
           and (stand[0]["w"], stand[0]["h"]) == (640, 480),
           f"{err} {[type(x).__name__ for x in stand]}")

    # the widget state in the answer holds the PNG (bytes or text), and the markdown attachment the PNG as it is
    def holds(v, want_text, want_bytes):
        if isinstance(v, str):
            return v == want_text
        if isinstance(v, bytes):
            return v == want_bytes
        if isinstance(v, dict):
            return any(holds(x, want_text, want_bytes) for x in v.values())
        if isinstance(v, list):
            return any(holds(x, want_text, want_bytes) for x in v)
        return False

    widgets = (res or {}).get("snapshot", {}).get("widgets", [])
    report("t_skim_open: the widget state in the answer holds the PNG", holds(widgets, big_png, plot), f"{len(widgets)} models")
    report("t_skim_open: the answer has no token anywhere", b"jnv-" not in msgpack.packb(res), "")

    # output_bytes at once after the answer: the PNGs' bytes and the SVG's text, whatever the fill is doing
    refs = [s["jnv_ref"] for s in stand]
    err, got = cl.call("output_bytes", {"session_id": sid, "refs": refs})
    items = (got or {}).get("items") or []
    report("t_skim_open: output_bytes at once gives each PNG's bytes and the SVG's text",
           err is None and len(items) == 4 and all(isinstance(items[i], bytes) and items[i] == pngs[i] for i in range(3))
           and isinstance(items[3], str) and items[3] == svg,
           f"{err} {[type(x).__name__ for x in items]}")

    # the fill is logged after the answer
    logfile = Path(logdir, "core.log")
    fill_line = None
    for _ in range(100):
        log = logfile.read_text(encoding="utf-8", errors="replace") if logfile.exists() else ""
        fill_line = next((ln for ln in log.splitlines() if f"fill {nb_path}: 4 strings in " in ln), None)
        if fill_line:
            break
        time.sleep(0.05)
    report("t_skim_open: the backend logs the fill after the open", fill_line is not None and fill_line.rstrip().endswith(" ms"),
           log[-400:])

    # the saved file is the one an open without stand-ins on a second backend saves
    out1, out2 = tmp_nb(), tmp_nb()
    err1, _ = cl.call("save_as", {"session_id": sid, "path": out1})
    cl2 = Client()
    err, res2 = cl2.call("open", {"path": nb_path})
    err2, _ = cl2.call("save_as", {"session_id": (res2 or {}).get("session_id"), "path": out2})
    a, b = Path(out1).read_bytes(), Path(out2).read_bytes()
    report("t_skim_open: save_as equals, byte for byte, that of an open without stand-ins",
           err1 is None and err2 is None and a == b and len(a) > 60000, f"{err1} {err2} {len(a)} {len(b)}")
    cl.stop()
    cl2.stop()
    for f in (nb_path, out1, out2):
        os.unlink(f)
    for f in os.listdir(logdir):
        os.unlink(os.path.join(logdir, f))
    os.rmdir(logdir)


def t_kitty_write():
    # kitty_write { data } in local mode writes the bytes, as they are, to the tty
    # the backend was attached to; it takes bin and str.
    fd, tty = tempfile.mkstemp(prefix="jnv-tty-")
    os.close(fd)
    cl = Client()
    err, _ = cl.call("kitty_attach", {"tty": tty})
    esc = b"\x1b_Gi=9,q=2;QUJD\x1b\\\x1bPtmux;\x1b\x1b_Ga=q\x1b\x1b\\\x1b\\"
    err, res = cl.call("kitty_write", {"data": esc})
    got = open(tty, "rb").read()
    report("kitty_write writes bin to the tty as it is", err is None and got == esc and res.get("bytes") == len(esc),
           f"{err} {got!r}")
    err, res = cl.call("kitty_write", {"data": "\x1b_Gi=9;QUJD\x1b\\"})
    report("kitty_write takes a str", err is None and open(tty, "rb").read().startswith(b"\x1b_Gi=9;QUJD\x1b\\"), str(err))
    err, res = cl.call("kitty_write", {})
    report("kitty_write without data is an error", err is not None and "data" in str(err), str(err))
    cl.stop()
    os.unlink(tty)


def t_insert_delete_move():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]

    err, ins = cl.call("insert_cell", {"session_id": sid, "after_index": 1, "cell_type": "markdown"})
    report("insert_cell returns id", err is None and "cell_id" in (ins or {}), str(err))
    new_id = ins["cell_id"]

    err, snap = cl.call("snapshot", {"session_id": sid})
    ok = err is None and len(snap["cells"]) == 5
    report("snapshot shows 5 cells after insert", ok)

    err, _ = cl.call("delete_cell", {"session_id": sid, "cell_id": new_id})
    report("delete_cell removes inserted", err is None, str(err))

    err, snap = cl.call("snapshot", {"session_id": sid})
    report("snapshot back to 4 after delete", err is None and len(snap["cells"]) == 4)

    err, mv = cl.call("move_cell", {"session_id": sid, "cell_id": "c2", "delta": -1})
    report("move_cell up returns new index", err is None and mv.get("new_index") is not None, str(err))

    cl.stop()
    os.unlink(nb_path)


def t_silent_execute():
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    err, _ = cl.call("execute_silent", {"session_id": sid, "code": "secret_var = 999"})
    report("execute_silent returns", err is None, str(err))
    # Verify the variable was set by running a follow-up that prints it.
    # Only ONE execute here: an earlier version ran the cell before rewriting
    # its source, and that run's "hi" raced the events.clear() below. Whichever
    # stream landed first won, so the assert compared "hi" to "999" and the
    # case failed at random, more often on a loaded machine.
    cl.call("update_cell_source", {"session_id": sid, "cell_id": "c1", "source": "print(secret_var)"})
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    ev = cl.wait_event(lambda e: e[0]==2 and e[1]=="cell_event" and e[2][0]["cell_id"]=="c1" and e[2][0]["event"]["kind"]=="stream", timeout=5)
    ok = ev is not None and ev[2][0]["event"]["text"].rstrip() == "999"
    report("execute_silent state visible to next execute", ok)
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


def t_executes_keep_their_order():
    """The calls of one session are taken in the order they arrive: thirty
    execute frames written in one go reach the kernel in that order, so the
    cells' execution counts rise from the first cell to the last. The backend
    answers each request in its own task, so without the session's run line
    two of them can reach the kernel in either order."""
    n = 30
    nb = {
        "cells": [
            {"cell_type": "code", "id": f"c{i}", "metadata": {}, "source": f"v = {i}",
             "execution_count": None, "outputs": []}
            for i in range(n)
        ],
        "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
        "nbformat": 4,
        "nbformat_minor": 5,
    }
    cl = Client()
    p = tmp_nb()
    json.dump(nb, open(p, "w"))
    _, res = cl.call("open", {"path": p})
    sid = res["session_id"]
    err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
    report("ordered executes: the kernel starts", err is None, str(err))
    ids = []
    buf = b""
    for i in range(n):
        msgid = cl.next_id
        cl.next_id += 1
        ids.append(msgid)
        payload = msgpack.packb([0, msgid, "execute", [{"session_id": sid, "cell_id": f"c{i}"}]])
        buf += struct.pack(">I", len(payload)) + payload
    cl.p.stdin.write(buf)
    cl.p.stdin.flush()
    replies = [cl.wait_reply(m, 10)[0] for m in ids]
    report("ordered executes: every reply is ok", all(e is None for e in replies), str(replies))
    t0 = time.time()
    counts = []
    while time.time() - t0 < 15:
        _, snap = cl.call("snapshot", {"session_id": sid})
        counts = [c.get("execution_count") for c in snap["cells"]]
        if all(isinstance(x, int) for x in counts):
            break
        time.sleep(0.1)
    report("ordered executes: the counts are 1..30 in cell order", counts == list(range(1, n + 1)), str(counts))
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(p)


def t_t14_requests_sent_together_are_all_answered():
    """G1-138: the backend sends a shell request only after the reply to the
    one before it (core/src/kernel/gate.rs). A complete, an inspect and an
    execute sent back to back are each answered, in order, and the cell's
    output arrives; a complete after them is answered too."""
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    cl.call("update_cell_source", {"session_id": sid, "cell_id": "c1", "source": "print('hi')"})
    cl.events.clear()
    ids = [
        cl.request("complete", {"session_id": sid, "code": "pri", "cursor_pos": 3}),
        cl.request("inspect", {"session_id": sid, "code": "print", "cursor_pos": 5}),
        cl.request("execute", {"session_id": sid, "cell_id": "c1"}),
    ]
    replies = [cl.wait_reply(i, 30) for i in ids]
    report("complete, inspect and execute sent together are all answered",
           all(err is None for err, _ in replies), str([err for err, _ in replies]))
    matches = ((replies[0][1] or {}).get("matches")) or []
    report("the complete sent first finds print", "print" in matches, str(matches)[:80])
    ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                       and e[2][0]["event"]["kind"] == "stream", timeout=15)
    report("the execute sent with them gives its output",
           ev is not None and ev[2][0]["event"]["text"].rstrip() == "hi")
    err, res = cl.call("complete", {"session_id": sid, "code": "pri", "cursor_pos": 3}, timeout=15)
    report("a complete after them is answered", err is None and "print" in ((res or {}).get("matches") or []),
           str(err))
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


# ── kernel-cleanup helpers ──────────────────────────────────────────────
def _child_pids(ppid):
    out = subprocess.run(["pgrep", "-P", str(ppid)], capture_output=True, text=True).stdout
    return [int(x) for x in out.split()]


def _proc_cmd(pid):
    return subprocess.run(["ps", "-p", str(pid), "-o", "command="],
                          capture_output=True, text=True).stdout.strip()


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _kernel_pids_of(core_pid):
    # The ipykernel process is a direct child of jupynvim-core.
    return [p for p in _child_pids(core_pid) if "ipykernel" in _proc_cmd(p)]


def _wait_all_dead(pids, timeout=6):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not any(_alive(p) for p in pids):
            return []
        time.sleep(0.1)
    return [p for p in pids if _alive(p)]


def _kernel_cleanup_case(name, terminate):
    """Start a kernel, trigger terminate(client), assert the kernel process dies.

    Reproduces the leak where core exits but orphans its ipykernel (the procs
    that pile up as PPID-1). Without explicit kill on disconnect/signal, the
    kernel survives and this fails.
    """
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    cl.call("start_kernel", {"session_id": sid}, timeout=15)
    time.sleep(0.5)
    kpids = _kernel_pids_of(cl.p.pid)
    if not kpids:
        report(name, False, "no kernel process found to test")
        cl.stop()
        os.unlink(nb_path)
        return
    cl._stop = True
    terminate(cl)
    try:
        cl.p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        cl.p.kill()
    survivors = _wait_all_dead(kpids)
    report(name, not survivors, f"orphaned kernels: {survivors}")
    for p in survivors:  # don't let a failing test leak the kernel itself
        try:
            os.kill(p, 9)
        except OSError:
            pass
    os.unlink(nb_path)


def t_kernel_killed_on_disconnect():
    # Frontend (nvim) exiting closes core's stdin. Core must kill its kernel.
    _kernel_cleanup_case(
        "kernel killed on frontend disconnect (stdin EOF)",
        lambda cl: cl.p.stdin.close(),
    )


def t_kernel_killed_on_sigterm():
    # Core receiving SIGTERM must kill its kernel before exiting.
    _kernel_cleanup_case(
        "kernel killed on SIGTERM",
        lambda cl: cl.p.send_signal(signal.SIGTERM),
    )


def _wait_for_kernel_pids(core_pid, timeout=10):
    deadline = time.time() + timeout
    while time.time() < deadline:
        pids = _kernel_pids_of(core_pid)
        if pids:
            return pids
        time.sleep(0.05)
    return []


def _replied(cl, msgid):
    return any(isinstance(ev, list) and ev[0] == 1 and ev[1] == msgid for ev in cl.events)


def _end_backend(cl, how):
    """End the backend as the frontend or a user does. Returns its exit code,
    or "hung" when it had to be killed."""
    if how == "stdin closed":
        cl.p.stdin.close()
    else:
        cl.p.send_signal(signal.SIGTERM)
    try:
        cl.p.wait(timeout=10)
        return cl.p.returncode
    except subprocess.TimeoutExpired:
        cl.p.kill()
        cl.p.wait()
        return "hung"


def _closed_during_start_case(name, how):
    """Close a session while its kernel is still starting, then end the backend.

    The start answers once its kernel has been stored or stopped. A closed
    session must not keep a kernel, so the kernel is gone by then, and it is
    dead after the backend ends. The start must still be in flight when close
    is sent, otherwise the case does not test the race, and that is checked.
    """
    cl = Client()
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    kpids = []
    try:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        start_id = cl.start("start_kernel", {"session_id": sid})
        kpids = _wait_for_kernel_pids(cl.p.pid)
        if not kpids:
            report(f"{name}: a kernel was spawned", False, "no ipykernel child found")
            return
        in_flight = not _replied(cl, start_id)
        close_id = cl.start("close", {"session_id": sid})
        cl.wait_reply(close_id)
        cl.wait_reply(start_id, timeout=30)
        report(f"{name}: close was sent while the start was in flight", in_flight)
        left = _wait_all_dead(kpids, timeout=3)
        report(f"{name}: its kernel is gone once the start has answered", not left,
               f"still running: {left}")
        ended = _end_backend(cl, how)
        report(f"{name}: backend exits after {how}", ended != "hung", f"exit {ended}")
        left = _wait_all_dead(kpids)
        report(f"{name}: its kernel is dead after the backend ends", not left,
               f"orphaned kernels: {left}")
    finally:
        if cl.p.poll() is None:
            cl.p.kill()
            cl.p.wait()
        for p in kpids:  # don't let a failing test leak the kernel itself
            if _alive(p):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
        os.unlink(nb_path)


def t_kernel_closed_while_starting_is_stopped():
    for how in ("stdin closed", "SIGTERM"):
        _closed_during_start_case(f"kernel of a session closed while starting ({how})", how)


def _wait_for_child(cl, marker, timeout=5):
    """The backend's children whose command line holds `marker`, once any appear."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        pids = [p for p in _child_pids(cl.p.pid) if marker in _proc_cmd(p)]
        if pids:
            return pids
        time.sleep(0.05)
    return []


def _lsp_child_case(name, how, terminal=False):
    """Start a language server child that never reads its stdin, end the
    backend, and require the child to be dead. The child is /bin/sleep, which
    does not read stdin, so only the backend can stop it.

    With `terminal`, a terminal (a PTY child) is open as well. Its reader
    thread holds the server until the terminal's child ends, so the backend's
    end runs no drop that would reach the language server: only the explicit
    stop does. The terminal's child must be gone too, since the PTY hangs up
    when the backend's side closes."""
    cl = Client()
    lpids, tpids = [], []
    try:
        _, res = cl.call("lsp_start", {"cmd": ["/bin/sleep", "60"]})
        if terminal:
            cl.call("proc_spawn", {"cmd": "perl", "args": ["-e", "alarm 30; sleep 30", "jnv-pty-marker"]})
        lpids = _wait_for_child(cl, "sleep 60")
        if terminal:
            tpids = _wait_for_child(cl, "jnv-pty-marker")
        if not lpids or (terminal and not tpids):
            report(f"{name}: a child to check is running", False,
                   f"lsp_start reply {res!r}, terminal children {tpids}")
            return
        ended = _end_backend(cl, how)
        report(f"{name}: backend exits", ended != "hung", f"exit {ended}")
        left = _wait_all_dead(lpids)
        report(f"{name}: its language server child is dead", not left, f"still running: {left}")
        if terminal:
            left = _wait_all_dead(tpids)
            report(f"{name}: its terminal's child is gone", not left, f"still running: {left}")
    finally:
        if cl.p.poll() is None:
            cl.p.kill()
            cl.p.wait()
        for p in lpids + tpids:  # both sleep for 30 to 60 s anyway; stop a leftover now
            if _alive(p):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass


def t_lsp_child_ends_with_the_backend():
    for how in ("stdin closed", "SIGTERM"):
        _lsp_child_case(f"language server child ends with the backend ({how})", how)
    for how in ("stdin closed", "SIGTERM"):
        _lsp_child_case(
            f"language server child ends with the backend (a terminal open, {how})",
            how, terminal=True)


def _starting_at_exit_case(how):
    """End the backend while a kernel is still starting, and require that
    kernel to be dead.

    The kernel is a fake one (jnv-hang) that never binds its sockets, so the
    start is still in flight when the backend ends: the kernel's child belongs
    only to the start's task. Either of two things kills it: the backend's
    teardown, which drops that task (kill_on_drop), or the kernel guard
    process (core/src/kernel/guard.rs), which kills every kernel group still
    registered when the backend's pipe to it ends.
    The fake kernel ignores SIGHUP and SIGPIPE, so nothing that follows the
    backend's end stops it before its 30 s alarm except a kill. With both off
    the test fails, so it does detect a kernel left behind; the teardown's own
    drop is proven by the cargo test of the backend."""
    name = f"a kernel still starting when the backend ends ({how})"
    kdir_root = tempfile.mkdtemp(prefix="jnv-kernels-")
    kdir = os.path.join(kdir_root, "kernels", "jnv-hang")
    os.makedirs(kdir)
    with open(os.path.join(kdir, "kernel.json"), "w") as f:
        json.dump({
            "argv": ["perl", "-e", "$SIG{PIPE}='IGNORE'; $SIG{HUP}='IGNORE'; alarm 30; sleep 30",
                     "jnv-hang-marker", "{connection_file}"],
            "display_name": "hang",
            "language": "python",
        }, f)
    env = dict(os.environ, JUPYTER_PATH=kdir_root + os.pathsep + os.environ.get("JUPYTER_PATH", ""))
    cl = Client(env=env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    hpids = []
    try:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        start_id = cl.start("start_kernel", {"session_id": sid, "kernel_name": "jnv-hang"})
        hpids = _wait_for_child(cl, "jnv-hang-marker")
        if not hpids:
            report(f"{name}: a kernel to check is running", False,
                   f"no child with the marker; open reply {res!r}")
            return
        report(f"{name}: the start is still in flight", not _replied(cl, start_id),
               "the start answered before the backend ended")
        ended = _end_backend(cl, how)
        report(f"{name}: backend exits", ended != "hung", f"exit {ended}")
        left = _wait_all_dead(hpids, timeout=3)
        report(f"{name}: the starting kernel is dead within 3 s", not left,
               f"still running: {left}")
    finally:
        if cl.p.poll() is None:
            cl.p.kill()
            cl.p.wait()
        for p in hpids:  # the fake kernel sleeps 30 s anyway; stop a leftover now
            if _alive(p):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
        shutil.rmtree(kdir_root, ignore_errors=True)
        os.unlink(nb_path)


def t_kernel_starting_at_exit_is_stopped():
    for how in ("stdin closed", "SIGTERM"):
        _starting_at_exit_case(how)


# ── restore_session (the editor's copy of a notebook) ───────────────────
def make_restart_nb():
    """A notebook with the shapes a restore has to keep byte for byte."""
    png = base64.b64encode(b"\x89PNG\r\n\x1a\nrestart-fixture").decode("ascii")
    return {
        "cells": [
            {"cell_type": "markdown", "id": "md1", "metadata": {"tags": ["intro"]},
             "source": "# Title\n\nSome *text* ![dot](data:image/png;base64," + png + ")\nend",
             "attachments": {"a.png": {"image/png": png}}},
            {"cell_type": "code", "id": "c1",
             "metadata": {"execution": {"iopub.execute_input": "2026-01-01T00:00:00.000Z",
                                        "shell.execute_reply": "2026-01-01T00:00:00.250Z"},
                          "tags": []},
             "source": "x = 41\nprint('ran', x)", "execution_count": 3,
             "outputs": [{"output_type": "stream", "name": "stdout", "text": ["ran 41\n"]}]},
            {"cell_type": "code", "id": "c2", "metadata": {}, "source": "y = 2",
             "execution_count": None, "outputs": []},
            {"cell_type": "code", "id": "c3", "metadata": {}, "source": "print('third')",
             "execution_count": 4,
             "outputs": [
                 {"output_type": "execute_result", "execution_count": 4,
                  "data": {"text/plain": ["line 1\n", "line 2"], "image/png": png},
                  "metadata": {"image/png": {"width": 4}}},
                 {"output_type": "display_data", "data": {"text/plain": "d"}, "metadata": {}},
                 {"output_type": "error", "ename": "E", "evalue": "v",
                  "traceback": ["\u001b[31mErr\u001b[0m"]},
             ]},
            {"cell_type": "raw", "id": "r1", "metadata": {"format": "text/plain"},
             "source": "raw text"},
        ],
        "metadata": {
            "kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"},
            "language_info": {"name": "python"},
            "custom": {"b": 2, "a": [1, {"z": 1, "y": "é🙂"}], "f": 0.5},
            "widgets": {"application/vnd.jupyter.widget-state+json":
                        {"state": {}, "version_major": 2, "version_minor": 0}},
        },
        "nbformat": 4,
        "nbformat_minor": 4,
    }


RESTART_IDS = ["md1", "c1", "c2", "c3", "r1"]


def write_nb(path, nb):
    with open(path, "w") as f:
        json.dump(nb, f, sort_keys=True)


RASTER_MIMES = ("image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp")


def editor_form(v, in_data=False):
    """A value the backend sent, as the editor's copy gives it back to a file or
    a restore (Image.file_form of lua/jupynvim/notebook/image.lua): a raster
    member of a map named `data`, at any depth, that came as bytes (msgpack
    bin: the canonical base64 of an image) is the base64 of those bytes again;
    every other value as it came."""
    if isinstance(v, dict):
        out = {}
        for k, x in v.items():
            if in_data and k in RASTER_MIMES and isinstance(x, (bytes, bytearray)):
                out[k] = base64.b64encode(bytes(x)).decode("ascii")
            else:
                out[k] = editor_form(x, k == "data")
        return out
    if isinstance(v, list):
        return [editor_form(x) for x in v]
    return v


def model_from_snapshot(snap, path, origin=None):
    """The model the editor sends (the keys Lua's to_model builds, in the form
    Image.file_form gives it: editor_form). `origin` maps a cell id to the
    place the cell had in the file it was read from, as the editor remembers
    it (file_index, 0-based); a cell it does not list is one the editor made
    and carries none."""
    snap = editor_form(snap)
    cells = [
        {"id": c["id"], "cell_type": c["cell_type"], "source": c["source"],
         "execution_count": c["execution_count"],
         "outputs": c["outputs"] if c["cell_type"] == "code" else [],
         "metadata": c["metadata"], "extra": c.get("extra", {})}
        for c in snap["cells"]
    ]
    if origin is not None:
        for c in cells:
            if c["id"] in origin:
                c["file_index"] = origin[c["id"]]
    return {
        "path": path,
        "nbformat": snap["nbformat"],
        "nbformat_minor": snap["nbformat_minor"],
        "metadata": snap["metadata"],
        "cells": cells,
    }


def first_diff(a, b):
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return f"first difference at byte {i}: {a[max(0, i - 20):i + 20]!r} vs {b[max(0, i - 20):i + 20]!r}"
    return f"lengths {len(a)} and {len(b)}"


def t_snapshot_is_lossless():
    fixture = make_restart_nb()
    cl = Client()
    nb_path = tmp_nb()
    write_nb(nb_path, fixture)
    err, res = cl.call("open", {"path": nb_path})
    if err is not None:
        report("open the restart fixture", False, str(err))
        cl.stop()
        os.unlink(nb_path)
        return
    err, snap = cl.call("snapshot", {"session_id": res["session_id"]})
    report("snapshot returns", err is None, str(err))
    cells = {c["id"]: c for c in (snap or {}).get("cells", [])}
    fx = {c["id"]: c for c in fixture["cells"]}
    report("snapshot holds nbformat 4 and nbformat_minor 4",
           (snap or {}).get("nbformat") == 4 and (snap or {}).get("nbformat_minor") == 4,
           f"{(snap or {}).get('nbformat')}/{(snap or {}).get('nbformat_minor')}")
    report("snapshot cell ids in file order", [c["id"] for c in (snap or {}).get("cells", [])] == RESTART_IDS)
    # The widget state block of the file (empty here) becomes the backend's
    # store at open, and the `widgets` object leaves the metadata with it.
    file_metadata = {k: v for k, v in fixture["metadata"].items() if k != "widgets"}
    report("snapshot metadata equals the file's without its widget state (unicode, nested)",
           (snap or {}).get("metadata") == file_metadata)
    report("snapshot carries no widget model", (snap or {}).get("widgets") == [],
           str((snap or {}).get("widgets")))
    md = cells.get("md1", {})
    report("markdown cell keeps its attachments as extra",
           md.get("extra") == {"attachments": fx["md1"]["attachments"]}, str(md.get("extra"))[:80])
    report("markdown cell keeps its tags and data-URI source",
           md.get("metadata") == {"tags": ["intro"]} and md.get("source") == fx["md1"]["source"])
    report("stream output keeps its text list",
           cells.get("c1", {}).get("outputs") == fx["c1"]["outputs"])
    report("code cell keeps execution_count and execution stamps",
           cells.get("c1", {}).get("execution_count") == 3
           and cells.get("c1", {}).get("metadata") == fx["c1"]["metadata"])
    # (an image the transport sent as bytes, as the editor gives it back)
    report("execute_result, display_data and error outputs come back as written",
           editor_form(cells.get("c3", {}).get("outputs")) == fx["c3"]["outputs"])
    report("raw cell keeps its type, source and metadata",
           cells.get("r1", {}).get("cell_type") == "raw"
           and cells.get("r1", {}).get("source") == "raw text"
           and cells.get("r1", {}).get("metadata") == {"format": "text/plain"})
    report("a cell without extra carries no extra key", "extra" not in cells.get("c1", {}))
    cl.stop()
    os.unlink(nb_path)


def t_restore_session_saves_what_open_saves():
    fixture = make_restart_nb()
    cl = Client()
    src = tmp_nb()
    write_nb(src, fixture)
    R = tmp_nb()  # exists already; save_as overwrites it
    _, res = cl.call("open", {"path": src})
    sid = res["session_id"]
    err, _ = cl.call("save_as", {"session_id": sid, "path": R})
    report("save_as of the opened session returns ok", err is None, str(err))
    _, snap = cl.call("snapshot", {"session_id": sid})
    d = tempfile.mkdtemp()
    A = os.path.join(d, "restored.ipynb")
    a_before = os.path.exists(A)
    err, rr = cl.call("restore_session", model_from_snapshot(snap, A))
    report("restore_session returns a session id and the cell ids",
           err is None and rr is not None and "session_id" in rr and rr.get("ids") == RESTART_IDS,
           f"{err} {rr}")
    report("the restored path does not exist before the save", not a_before and not os.path.exists(A))
    if err is None and rr is not None:
        err, _ = cl.call("save", {"session_id": rr["session_id"]})
        report("save of the restored session returns ok", err is None, str(err))
        with open(R, "rb") as f:
            r_bytes = f.read()
        with open(A, "rb") as f:
            a_bytes = f.read() if os.path.exists(A) else b""
        report("restored save is byte-identical to the open-and-save file",
               a_bytes == r_bytes and len(r_bytes) > 0,
               "" if a_bytes == r_bytes else first_diff(r_bytes, a_bytes))
    cl.stop()
    for p in (src, R, A):
        if os.path.exists(p):
            os.unlink(p)
    os.rmdir(d)


B64_IMAGE = RASTER_MIMES
FORMS = Path(__file__).resolve().parent / "../fixtures/restart/forms.ipynb"


def as_editor_sends(model, _in_data=False):
    """A snapshot model changed the way the editor's copy changes it: keys
    sorted at every level, a float with an integral value under 2^63 in
    magnitude an int, an int above 2^53 in magnitude the int of the double it
    rounds to, and an output's image data one string without whitespace."""
    if isinstance(model, dict):
        is_output = isinstance(model.get("output_type"), str)
        out = {}
        for k in sorted(model):
            v = model[k]
            if _in_data and k in B64_IMAGE:
                joined = "".join(v) if isinstance(v, list) else v
                out[k] = "".join(joined.split())
            else:
                out[k] = as_editor_sends(v, is_output and k == "data")
        return out
    if isinstance(model, list):
        return [as_editor_sends(v) for v in model]
    if isinstance(model, bool) or model is None:
        return model
    if isinstance(model, float):
        if model == int(model) and abs(model) < 2 ** 63:
            return int(model)
        return model
    if isinstance(model, int):
        return int(float(model)) if abs(model) > 2 ** 53 else model
    return model


def tokens(text):
    """JSON with object key order and number tokens kept: objects are lists of
    (key, value) pairs, numbers are ("int" | "float", token)."""
    return json.loads(text, object_pairs_hook=list,
                      parse_float=lambda t: ("float", t), parse_int=lambda t: ("int", t))


def pairs_get(pairs, key):
    return next(v for k, v in pairs if k == key)


def cell_by_id(doc, cid):
    return next(c for c in pairs_get(doc, "cells") if pairs_get(c, "id") == cid)


def restore_log_line(log_dir, path, timeout=5):
    """The last restore_session line of core.log for the file `path`."""
    pattern = re.compile(r"restore_session " + re.escape(path) + r": \d+ cells in [^\n]*")
    deadline = time.time() + timeout
    while True:
        try:
            with open(os.path.join(log_dir, "core.log"), encoding="utf-8") as f:
                found = pattern.findall(f.read())
        except OSError:
            found = []
        if found or time.time() > deadline:
            return found[-1] if found else None
        time.sleep(0.05)


def t_restore_keeps_the_file_form():
    # A restore reads the file at the notebook's path once and writes the
    # file's own form for every value the editor did not change (key order,
    # 1.0 against 1, the line breaks and list form of image data). The
    # fixture holds each of those; R is the backend's own open-and-save of it.
    log_dir = tempfile.mkdtemp(prefix="jnv-ff-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        F, R = os.path.join(log_dir, "forms.ipynb"), os.path.join(log_dir, "R.ipynb")
        shutil.copyfile(FORMS, F)
        err, res = cl.call("open", {"path": F})
        report("open the forms fixture", err is None, str(err))
        err, _ = cl.call("save_as", {"session_id": res["session_id"], "path": R})
        report("save_as of the forms fixture returns ok", err is None, str(err))
        with open(R, "rb") as f:
            r_bytes = f.read()
        r_text = r_bytes.decode("utf-8")
        report("the backend's form of the fixture keeps its odd forms",
               '"w": 2.0' in r_text and "\\n\"" in r_text and r_text.index('"output_type"') < r_text.index('"name"'),
               r_text[:200])

        def restore_at(path, edit=None):
            """Opens `path` as the editor does, sends back the editor's copy
            (after `edit`), saves, and returns the file's bytes."""
            err, o = cl.call("open", {"path": path})
            err, snap = cl.call("snapshot", {"session_id": o["session_id"]})
            model = model_from_snapshot(snap, path)
            if edit:
                edit(model)
            err, rr = cl.call("restore_session", as_editor_sends(model))
            if err is not None:
                return None, str(err)
            err, _ = cl.call("save", {"session_id": rr["session_id"]})
            with open(path, "rb") as f:
                return f.read(), str(err)

        # Part 1: nothing changed, so the file is written back unchanged.
        P = os.path.join(log_dir, "p1.ipynb")
        shutil.copyfile(R, P)
        got, why = restore_at(P)
        report("part 1: a restore at the file's own path saves the file's bytes",
               got == r_bytes, first_diff(r_bytes, got or b"") if got is not None else why)
        line = restore_log_line(log_dir, P)
        report("part 1: the log line says the file form was kept for 6 cells",
               line is not None and re.search(r"; file form: kept for 6 cells in \d+\.\d ms; 0 images not read back$", line) is not None,
               str(line))

        # Part 2: three changes. Only those values change.
        def edit(model):
            by_id = {c["id"]: c for c in model["cells"]}
            by_id["f1"]["outputs"] = [{"name": "stdout", "output_type": "stream", "text": "new\n"}]
            by_id["f1"]["metadata"]["execution"] = {"iopub.execute_input": "2026-02-02T00:00:00.000Z"}
            by_id["f5"]["source"] = "y = 3"

        P2 = os.path.join(log_dir, "p2.ipynb")
        shutil.copyfile(R, P2)
        got, why = restore_at(P2, edit)
        report("part 2: the restore at the file's path saved", got is not None, why)
        if got is not None:
            new, old = tokens(got.decode("utf-8")), tokens(r_text)
            same = lambda key, a, b: pairs_get(a, key) == pairs_get(b, key)
            report("part 2: the notebook metadata is the file's, order and number tokens",
                   same("metadata", new, old) and same("nbformat", new, old) and same("nbformat_minor", new, old))
            for cid in ("f2", "f3", "m1", "f4"):
                report(f"part 2: cell {cid} is the file's, order and number tokens",
                       cell_by_id(new, cid) == cell_by_id(old, cid))
            f1n, f1o = cell_by_id(new, "f1"), cell_by_id(old, "f1")
            meta_n, meta_o = pairs_get(f1n, "metadata"), pairs_get(f1o, "metadata")
            report("part 2: f1's metadata keeps the file's order, then the new key",
                   [k for k, _ in meta_n] == ["tags", "scrolled", "collapsed", "execution"]
                   and meta_n[:3] == meta_o[:3],
                   str(meta_n))
            report("part 2: f1's new output has the file's key order and the editor's text",
                   pairs_get(f1n, "outputs") == [[("output_type", "stream"), ("name", "stdout"), ("text", "new\n")]],
                   str(pairs_get(f1n, "outputs")))
            report("part 2: f1's other fields are the file's",
                   [(k, v) for k, v in f1n if k not in ("metadata", "outputs")]
                   == [(k, v) for k, v in f1o if k not in ("metadata", "outputs")])
            f5n, f5o = cell_by_id(new, "f5"), cell_by_id(old, "f5")
            report("part 2: f5's source is the new one",
                   pairs_get(f5n, "source") == ["y = 3"], str(pairs_get(f5n, "source")))
            report("part 2: f5's other fields are the file's",
                   [(k, v) for k, v in f5n if k != "source"] == [(k, v) for k, v in f5o if k != "source"])
            report("part 2: the first cell's order of keys is the backend's",
                   [k for k, _ in f1n] == [k for k, _ in f1o])

        # Part 3: a file that is not JSON gives the canonical save and a log line.
        P3 = os.path.join(log_dir, "p3.ipynb")
        shutil.copyfile(R, P3)
        err, o = cl.call("open", {"path": P3})
        err, snap = cl.call("snapshot", {"session_id": o["session_id"]})
        model = as_editor_sends(model_from_snapshot(snap, P3))
        with open(P3, "w") as f:
            f.write('{"cells": [')
        err, rr = cl.call("restore_session", model)
        report("part 3: restore_session at an unparsable file succeeds", err is None, str(err))
        cl.call("save", {"session_id": rr["session_id"]})
        with open(P3, "rb") as f:
            p3_bytes = f.read()
        fresh = os.path.join(log_dir, "fresh", "p3.ipynb")
        os.makedirs(os.path.dirname(fresh))
        err, rr2 = cl.call("restore_session", dict(model, path=fresh))
        cl.call("save", {"session_id": rr2["session_id"]})
        with open(fresh, "rb") as f:
            fresh_bytes = f.read()
        report("part 3: the save equals the save at a path with no file (canonical)",
               p3_bytes == fresh_bytes and len(p3_bytes) > 0, first_diff(fresh_bytes, p3_bytes))
        report("part 3: the canonical form sorts the keys and writes 1 for 1.0",
               '"w": 2.0' not in p3_bytes.decode("utf-8") and '"ratio": 1,' in p3_bytes.decode("utf-8"))
        line = restore_log_line(log_dir, P3)
        report("part 3: core.log says the file form was not used",
               line is not None and "file form: not used (" in line, str(line))
        line = restore_log_line(log_dir, fresh)
        report("a restore at a path with no file logs file form: none",
               line is not None and re.search(r"; file form: none in \d+\.\d ms; 0 images not read back$", line) is not None, str(line))

        # A blank file and a file that is not an object.
        for name, body, want in (("blank.ipynb", " \n\t\n", "none"), ("arr.ipynb", "[1, 2]", "not used (")):
            path = os.path.join(log_dir, name)
            with open(path, "w") as f:
                f.write(body)
            err, rr = cl.call("restore_session", dict(model, path=path))
            line = restore_log_line(log_dir, path)
            report(f"a restore at {name} logs file form: {want}",
                   err is None and line is not None and f"; file form: {want}" in line, str(line))
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def forms_without_ids():
    """The forms notebook as an older Jupyter or Colab writes it: no cell ids
    (nbformat 4.0 to 4.4 have none). The text of the fixture otherwise."""
    text = FORMS.read_text(encoding="utf-8")
    text, n = re.subn(r'\n[ \t]*"id": "[^"]*",', "", text)
    assert n == 6, n
    assert text.count('"nbformat_minor": 5') == 1
    return text.replace('"nbformat_minor": 5', '"nbformat_minor": 4')


def t_restore_pairs_cells_by_the_place_they_had_in_the_file():
    # A notebook without cell ids (or one whose cells share an id: the open
    # gives the later ones fresh ids, so the file's repeated id names no single
    # cell) cannot be paired with its file by id. The editor remembers the
    # place each cell had in the file (file_index) through inserts, deletes and
    # moves, and the restore pairs by it, so a cell the user did not touch
    # keeps the file's form wherever it stands now. For each edit: the control
    # is the backend that applied the edit, saved normally; the restore of the
    # editor's copy at a copy of the file, saved, must write the same bytes.
    log_dir = tempfile.mkdtemp(prefix="jnv-pair-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        NI = os.path.join(log_dir, "noids.ipynb")
        with open(NI, "w", encoding="utf-8") as f:
            f.write(forms_without_ids())
        with open(NI, "rb") as f:
            ni_bytes = f.read()
        DUP = os.path.join(log_dir, "dup.ipynb")
        dup_text = FORMS.read_text(encoding="utf-8")
        assert dup_text.count('"id": "f2"') == 1
        with open(DUP, "w", encoding="utf-8") as f:
            f.write(dup_text.replace('"id": "f2"', '"id": "f1"'))

        counter = [0]

        def scenario(label, source, edit, hints=True):
            """Opens `source`, applies edit(cl, sid, ids) in the backend, saves
            that session (the control), then restores the editor's copy of it
            at a copy of `source` and compares the saved bytes."""
            counter[0] += 1
            err, o = cl.call("open", {"path": source})
            sid = o["session_id"]
            err, snap0 = cl.call("snapshot", {"session_id": sid})
            ids = [c["id"] for c in snap0["cells"]]
            unique = len(set(ids)) == len(ids)
            report(f"{label}: the open gave every cell its own id", unique, str(ids))
            if not unique:
                return
            if edit:
                edit(cl, sid, ids)
            err, snap = cl.call("snapshot", {"session_id": sid})
            N = os.path.join(log_dir, f"control{counter[0]}.ipynb")
            err, _ = cl.call("save_as", {"session_id": sid, "path": N})
            report(f"{label}: the backend that applied the edit saved", err is None, str(err))
            with open(N, "rb") as f:
                control = f.read()
            P = os.path.join(log_dir, f"restored{counter[0]}.ipynb")
            shutil.copyfile(source, P)
            if not hints:
                model = model_from_snapshot(snap, P)
            else:
                # what the editor remembers when it reads the file
                model = model_from_snapshot(snap, P, {cid: k for k, cid in enumerate(ids)})
            err, rr = cl.call("restore_session", as_editor_sends(model))
            report(f"{label}: the restore answered", err is None, str(err))
            if err is not None:
                return
            err, _ = cl.call("save", {"session_id": rr["session_id"]})
            with open(P, "rb") as f:
                got = f.read()
            a, b = control.decode("utf-8"), got.decode("utf-8")
            report(f"{label}: the restored file equals the control's save", a == b, first_diff(a, b))
            report(f"{label}: the file kept its odd forms (2.0, the jpeg list)",
                   '"w": 2.0' in b and '"image/jpeg": [' in b, b[:120])
            line = restore_log_line(log_dir, P)
            report(f"{label}: the log line says the form was kept",
                   line is not None and "; file form: kept for " in line, str(line))

        def delete_first(cl, sid, ids):
            cl.call("delete_cell", {"session_id": sid, "cell_id": ids[0]})

        def insert_top(cl, sid, ids):
            cl.call("insert_cell", {"session_id": sid, "cell_type": "code"})

        def move_one(cl, sid, ids):
            cl.call("move_cell", {"session_id": sid, "cell_id": ids[3], "delta": -2})

        def everything(cl, sid, ids):
            # two deletes and an insert shift the rest by one; one cell moves
            # and the last one is edited
            cl.call("delete_cell", {"session_id": sid, "cell_id": ids[0]})
            cl.call("delete_cell", {"session_id": sid, "cell_id": ids[1]})
            cl.call("insert_cell", {"session_id": sid, "cell_type": "code"})
            cl.call("move_cell", {"session_id": sid, "cell_id": ids[4], "delta": -1})
            cl.call("update_cell_source", {"session_id": sid, "cell_id": ids[5], "source": "y = 3"})

        def edit_then_insert(cl, sid, ids):
            # an edited cell (it has an image output) with a new cell just above it
            cl.call("update_cell_source", {"session_id": sid, "cell_id": ids[1], "source": "plot(2)"})
            cl.call("insert_cell", {"session_id": sid, "after_index": 0, "cell_type": "code"})

        scenario("no edit (no ids)", NI, None)
        scenario("the first cell deleted (no ids)", NI, delete_first)
        scenario("a cell inserted at the top (no ids)", NI, insert_top)
        scenario("a cell moved (no ids)", NI, move_one)
        scenario("deletes, an insert, a move and an edit (no ids)", NI, everything)
        scenario("an edited cell with a new cell just above it (no ids)", NI, edit_then_insert)
        # two cells with the same id: the open gave the second a fresh one, so
        # the control and the restore write the same ids
        scenario("a repeated id, no edit", DUP, None)
        scenario("a repeated id, the first of the two deleted", DUP, delete_first)
        # an editor that sends no file_index: cells without ids pair by position
        scenario("no file_index, no edit (no ids)", NI, None, hints=False)

        # An index that names no cell pairs nothing and never changes a value:
        # the bytes are the canonical save.
        err, o = cl.call("open", {"path": NI})
        err, snap = cl.call("snapshot", {"session_id": o["session_id"]})
        P = os.path.join(log_dir, "bogus.ipynb")
        shutil.copyfile(NI, P)
        bogus = model_from_snapshot(snap, P, {c["id"]: 999 for c in snap["cells"]})
        err, rr = cl.call("restore_session", as_editor_sends(bogus))
        cl.call("save", {"session_id": rr["session_id"]})
        fresh = os.path.join(log_dir, "fresh", "bogus.ipynb")
        os.makedirs(os.path.dirname(fresh))
        err, rr2 = cl.call("restore_session", dict(as_editor_sends(bogus), path=fresh))
        cl.call("save", {"session_id": rr2["session_id"]})
        with open(P, "rb") as f:
            got = f.read()
        with open(fresh, "rb") as f:
            canon = f.read()
        # (the notebook's own metadata is not paired with a cell: it keeps the file's form)
        cells_of = lambda b: b[:b.index(b'\n  "metadata"')]
        report("file_index values past the file's cells pair no cell (the canonical cells)",
               cells_of(got) == cells_of(canon) and len(got) > 0 and b'"w": 2.0' not in cells_of(got),
               first_diff(cells_of(canon), cells_of(got)))
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def t_restore_pairs_a_cell_whose_type_changed():
    # A cell whose type the user changed is still the file's cell: its id (in a
    # notebook without ids, the place the editor says it had in the file) names
    # it, and the type change keeps its metadata and extra fields, so the first
    # save after a recovery keeps the file's form of everything the cell kept.
    # For each change the control is the backend that applied it, saved
    # normally; the restore of the editor's copy at a copy of the file, saved,
    # must write the same bytes.
    log_dir = tempfile.mkdtemp(prefix="jnv-type-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        sources = [("with ids", FORMS.read_text(encoding="utf-8")), ("no ids", forms_without_ids())]
        changes = [
            ("the first cell, code to markdown", 0, "markdown", ["tags", "scrolled", "collapsed"]),
            ("the fourth cell, markdown to code", 3, "code", ["slideshow", "editable"]),
        ]
        n = 0
        for sname, text in sources:
            S = os.path.join(log_dir, "source-" + sname.replace(" ", "-") + ".ipynb")
            with open(S, "w", encoding="utf-8") as f:
                f.write(text)
            for cname, k, ct, order in changes:
                n += 1
                label = f"{cname} ({sname})"
                err, o = cl.call("open", {"path": S})
                sid = o["session_id"]
                err, snap0 = cl.call("snapshot", {"session_id": sid})
                ids = [c["id"] for c in snap0["cells"]]
                err, _ = cl.call("set_cell_type", {"session_id": sid, "cell_id": ids[k], "cell_type": ct})
                report(f"{label}: the backend changed the type", err is None, str(err))
                err, snap = cl.call("snapshot", {"session_id": sid})
                N = os.path.join(log_dir, f"control{n}.ipynb")
                err, _ = cl.call("save_as", {"session_id": sid, "path": N})
                report(f"{label}: the backend that applied the change saved", err is None, str(err))
                with open(N, "rb") as f:
                    control = f.read().decode("utf-8")
                P = os.path.join(log_dir, f"restored{n}.ipynb")
                shutil.copyfile(S, P)
                # what the editor remembers: each cell's place in the file it read
                model = model_from_snapshot(snap, P, {cid: i for i, cid in enumerate(ids)})
                err, rr = cl.call("restore_session", as_editor_sends(model))
                report(f"{label}: the restore answered", err is None, str(err))
                if err is not None:
                    continue
                err, _ = cl.call("save", {"session_id": rr["session_id"]})
                with open(P, "rb") as f:
                    got = f.read().decode("utf-8")
                report(f"{label}: the restored file equals the control's save", got == control, first_diff(control, got))
                cell = pairs_get(tokens(got), "cells")[k]
                report(f"{label}: the cell has the new type", pairs_get(cell, "cell_type") == ct, str(pairs_get(cell, "cell_type")))
                keys = [kk for kk, _ in pairs_get(cell, "metadata")]
                report(f"{label}: its metadata keeps the file's key order {order}", keys == order, str(keys))
                line = restore_log_line(log_dir, P)
                report(f"{label}: the log line says the form was kept for all 6 cells",
                       line is not None and "; file form: kept for 6 cells" in line, str(line))
                cl.call("close", {"session_id": sid})
                cl.call("close", {"session_id": rr["session_id"]})
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def t_live_save_keeps_every_cell_of_a_file_with_unusable_ids():
    # Every call between the editor and the backend names a cell by its id, so
    # the open gives every cell an id of its own: a file whose cells repeat an
    # id, hold an empty one or a "new_" placeholder would otherwise have the
    # editor's :w (replace_cells with the ids it holds, then save) write one
    # cell with another's outputs and metadata. The ids the file uses well stay.
    log_dir = tempfile.mkdtemp(prefix="jnv-ids-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        variants = [
            ("a repeated id", '"id": "f2"', '"id": "f1"', 1),
            ("an empty id", '"id": "f1"', '"id": ""', 0),
            ("a new_ id", '"id": "f1"', '"id": "new_cell"', 0),
        ]
        for name, old, new, k in variants:
            text = FORMS.read_text(encoding="utf-8")
            assert text.count(old) == 1, (name, text.count(old))
            text = text.replace(old, new)
            P = os.path.join(log_dir, name.replace(" ", "-") + ".ipynb")
            with open(P, "w", encoding="utf-8") as f:
                f.write(text)
            before = json.loads(text)
            file_ids = [c.get("id") for c in before["cells"]]
            err, o = cl.call("open", {"path": P})
            sid = o["session_id"]
            err, snap = cl.call("snapshot", {"session_id": sid})
            ids = [c["id"] for c in snap["cells"]]
            report(f"{name}: the open gave every cell its own id", len(set(ids)) == len(ids), str(ids))
            report(f"{name}: the ids the file uses well are kept",
                   all(ids[i] == file_ids[i] for i in range(len(ids)) if i != k), f"{ids} against {file_ids}")
            report(f"{name}: the cell with the unusable id got an 8-hex id",
                   re.fullmatch(r"[0-9a-f]{8}", ids[k]) is not None, ids[k])
            # what the editor's :w sends before it saves
            incoming = [{"id": c["id"], "cell_type": c["cell_type"],
                         "source": c["source"] if isinstance(c["source"], str) else "".join(c["source"])}
                        for c in snap["cells"]]
            err, rr = cl.call("replace_cells", {"session_id": sid, "cells": incoming})
            report(f"{name}: replace_cells answered", err is None, str(err))
            if err is not None:
                continue
            report(f"{name}: replace_cells kept every id", rr.get("ids") == ids, f"{rr.get('ids')} against {ids}")
            err, _ = cl.call("save", {"session_id": sid})
            report(f"{name}: the save answered", err is None, str(err))
            with open(P, encoding="utf-8") as f:
                after = json.load(f)
            report(f"{name}: the saved file has every cell with the snapshot's id",
                   [c.get("id") for c in after["cells"]] == ids, str([c.get("id") for c in after["cells"]]))
            for i, (bc, ac) in enumerate(zip(before["cells"], after["cells"])):
                report(f"{name}: cell {i} keeps its own outputs",
                       bc.get("outputs") == ac.get("outputs"), f"{bc.get('outputs')} against {ac.get('outputs')}")
                report(f"{name}: cell {i} keeps its own metadata",
                       bc.get("metadata") == ac.get("metadata"), f"{bc.get('metadata')} against {ac.get('metadata')}")
            cl.call("close", {"session_id": sid})
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def t_restore_reads_only_a_regular_file():
    # The restore reads the file at the notebook's path for its form. A path
    # that has become a pipe (no writer will ever come), a link to a device or
    # a directory must not block the restore or be read: it answers at once and
    # the log says the file form was not used. (No link to /dev/zero here:
    # a backend that read it would never stop.)
    log_dir = tempfile.mkdtemp(prefix="jnv-pipe-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        src = os.path.join(log_dir, "src.ipynb")
        shutil.copyfile(FORMS, src)
        err, o = cl.call("open", {"path": src})
        err, snap = cl.call("snapshot", {"session_id": o["session_id"]})
        model = as_editor_sends(model_from_snapshot(snap, src))
        pipe = os.path.join(log_dir, "pipe.ipynb")
        os.mkfifo(pipe)
        link = os.path.join(log_dir, "null.ipynb")
        os.symlink("/dev/null", link)
        folder = os.path.join(log_dir, "dir.ipynb")
        os.mkdir(folder)
        for name, path in (("a pipe", pipe), ("a link to /dev/null", link), ("a directory", folder)):
            t0 = time.time()
            err, rr = cl.call("restore_session", dict(model, path=path), timeout=5)
            report(f"a restore at {name} answers", err is None and rr is not None,
                   f"{err!r} after {time.time() - t0:.1f} s")
            line = restore_log_line(log_dir, path, timeout=2)
            report(f"a restore at {name} logs file form: not used (not a regular file)",
                   line is not None and "; file form: not used (not a regular file) in " in line, str(line))
        err, pong = cl.call("ping", {}, timeout=3)
        report("the backend still answers", err is None, str(err))
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def t_restored_session_runs():
    cl = Client()
    src = tmp_nb()
    write_nb(src, make_restart_nb())
    _, res = cl.call("open", {"path": src})
    _, snap = cl.call("snapshot", {"session_id": res["session_id"]})
    d = tempfile.mkdtemp()
    A = os.path.join(d, "run.ipynb")
    err, rr = cl.call("restore_session", model_from_snapshot(snap, A))
    if err is not None:
        report("restore_session for a run", False, str(err))
        cl.stop()
        return
    rsid = rr["session_id"]
    err, _ = cl.call("start_kernel", {"session_id": rsid}, timeout=15)
    report("the restored session starts a kernel", err is None, str(err))
    cl.events.clear()
    err, _ = cl.call("execute", {"session_id": rsid, "cell_id": "c1"})
    report("execute of a model cell id on the restored session returns", err is None, str(err))

    def c1_event(kind):
        return lambda e: (e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                          and e[2][0]["event"]["kind"] == kind)

    stream = cl.wait_event(c1_event("stream"), timeout=10)
    report("the stream event names the model cell id and the restored session",
           stream is not None and stream[2][0]["session_id"] == rsid
           and stream[2][0]["event"]["text"].rstrip() == "ran 41",
           "no matching event" if stream is None else str(stream[2][0])[:120])
    cl.wait_event(c1_event("execute_reply"), timeout=10)
    cl.wait_event(lambda e: c1_event("status")(e) and e[2][0]["event"]["state"] == "idle", timeout=10)
    started_ev = cl.wait_event(c1_event("execute_input"), timeout=10)
    started = started_ev[2][0]["event"].get("started") if started_ev else None
    stamped = [e[2][0]["event"] for e in list(cl.events)
               if c1_event("status")(e) or c1_event("execute_reply")(e)]
    ends = [ev["ended"] for ev in stamped if "ended" in ev]
    _, after = cl.call("snapshot", {"session_id": rsid})
    c1 = next(c for c in after["cells"] if c["id"] == "c1")
    stamps = c1["metadata"].get("execution", {})
    report("execute_input carries the start stamp the snapshot holds",
           isinstance(started, str) and started == stamps.get("iopub.execute_input"),
           f"event {started!r} snapshot {stamps.get('iopub.execute_input')!r}")
    report("exactly one end event (status idle or execute_reply) carries the end stamp",
           len(ends) == 1, f"ended on {len(ends)} events")
    report("the end stamp equals the snapshot's",
           len(ends) == 1 and ends[0] == stamps.get("shell.execute_reply"),
           f"event {ends!r} snapshot {stamps.get('shell.execute_reply')!r}")
    cl.call("stop_kernel", {"session_id": rsid})
    cl.stop()
    os.unlink(src)
    os.rmdir(d)


def t_restore_session_errors():
    cl = Client()
    d = tempfile.mkdtemp()
    A = os.path.join(d, "bad.ipynb")
    err, _ = cl.call("restore_session", {"path": A})
    report("restore_session without cells is an error",
           err is not None and "cells" in str(err), str(err))
    err, _ = cl.call("restore_session", {"path": A, "cells": [
        {"cell_type": "code", "id": "x", "source": "", "outputs": ["not an object"], "metadata": {}}]})
    report("an output that is not an object is an error",
           err is not None and "output 0" in str(err), str(err))
    err, _ = cl.call("restore_session", {"cells": []})
    report("restore_session without a path is an error",
           err is not None and "path" in str(err), str(err))
    err, res = cl.call("ping", {})
    report("ping still answers after the failed restores", err is None and res == "pong")
    cl.stop()
    os.rmdir(d)


def t_restore_session_int_patches():
    # The editor's msgpack encoder writes some numbers as others, so its
    # restore carries int_patches and the backend puts each number back before
    # the session is built. msgpack-python encodes integers right, so the model
    # holds a deliberate -1 that the patch must turn into -4294967297.
    cl = Client()
    d = tempfile.mkdtemp()
    A = os.path.join(d, "patched.ipynb")
    model = {
        "path": A, "nbformat": 4, "nbformat_minor": 4,
        "metadata": {"n": -1},
        "cells": [{"cell_type": "code", "id": "c1", "source": "x = 1",
                   "execution_count": None, "outputs": [], "metadata": {}}],
        "int_patches": [[["metadata", "n"], "-4294967297"]],
    }
    err, rr = cl.call("restore_session", model)
    report("restore_session with an int_patches entry returns a session",
           err is None and rr is not None and "session_id" in rr, str(err))
    if err is None and rr is not None:
        err, _ = cl.call("save", {"session_id": rr["session_id"]})
        report("save of the patched session returns ok", err is None, str(err))
        saved = {}
        if os.path.exists(A):
            with open(A) as f:
                saved = json.load(f)
        n = saved.get("metadata", {}).get("n")
        report("the saved metadata holds the number the patch put back",
               n == -4294967297, repr(n))
    bad = dict(model)
    bad["path"] = os.path.join(d, "bad.ipynb")
    bad["int_patches"] = [[["metadata", "nope"], "1"]]
    err, _ = cl.call("restore_session", bad)
    report("a patch whose path does not resolve is an error naming int_patches",
           err is not None and "int_patches" in str(err), str(err))
    err, res = cl.call("ping", {})
    report("ping still answers after the bad patch", err is None and res == "pong")
    cl.stop()
    if os.path.exists(A):
        os.unlink(A)
    os.rmdir(d)


def t_restore_session_logs_its_timing():
    # The restore's log line gives the cell count and the time in fractional
    # milliseconds (one decimal), so a slow restore shows in core.log.
    log_dir = tempfile.mkdtemp(prefix="jnv-log-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        path = os.path.join(log_dir, "timed.ipynb")
        err, res = cl.call("restore_session", {"path": path, "cells": [
            {"cell_type": "code", "id": "t1", "source": "1", "outputs": [], "metadata": {}},
            {"cell_type": "code", "id": "t2", "source": "2", "outputs": [], "metadata": {}}]})
        report("restore_session for the timing log returns a session", err is None and isinstance(res, dict),
               str(err))
        pattern = re.compile(r"restore_session .*timed\.ipynb: 2 cells in (\d+\.\d) ms")
        found, text = None, ""
        deadline = time.time() + 5
        while time.time() < deadline and found is None:
            try:
                with open(os.path.join(log_dir, "core.log"), encoding="utf-8") as f:
                    text = f.read()
            except OSError:
                text = ""
            found = pattern.search(text)
            if found is None:
                time.sleep(0.05)
        report("the restore log line has the cell count and fractional ms", found is not None,
               f"no matching line in core.log: {text[-300:]!r}")
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


# ── backend_info and exit codes ─────────────────────────────────────────
def _is_backend_info(ev):
    return isinstance(ev, list) and len(ev) == 3 and ev[0] == 2 and ev[1] == "backend_info"


def t_backend_info_comes_first():
    # The first frame the backend writes is the backend_info notification:
    # its pid, its version and the path of its core.log, so the frontend can
    # name the process and the log before anything else happens.
    log_dir = tempfile.mkdtemp(prefix="jnv-log-")
    cl = None
    try:
        cl = Client(env=dict(os.environ, JUPYNVIM_LOG_DIR=log_dir))
        cl.wait_event(lambda ev: True, timeout=5)
        first = cl.events[0] if cl.events else None
        is_info = _is_backend_info(first)
        report("the first frame is backend_info", is_info, f"first frame: {first!r}")
        params = first[2][0] if is_info and first[2] else {}
        report("backend_info pid is the backend's pid", params.get("pid") == cl.p.pid,
               f"pid {params.get('pid')!r} vs {cl.p.pid}")
        parts = subprocess.run([str(CORE), "--version"], capture_output=True, text=True).stdout.split()
        want = parts[-1] if parts else None
        report("backend_info version is --version's",
               want is not None and params.get("version") == want,
               f"{params.get('version')!r} vs {want!r}")
        log = params.get("log") or ""
        report("backend_info log is core.log", os.path.basename(log) == "core.log", repr(log))
        report("backend_info log is in JUPYNVIM_LOG_DIR",
               bool(log) and os.path.dirname(os.path.realpath(log)) == os.path.realpath(log_dir),
               f"{log!r} vs {log_dir!r}")
    finally:
        if cl is not None:
            cl.stop()
        shutil.rmtree(log_dir, ignore_errors=True)


def t_exit_codes_name_the_signal():
    # A handled SIGTERM or SIGHUP makes the backend kill its kernel and exit
    # with 128 + signo, so the frontend can name the signal. Closing stdin is
    # a clean end and exits 0.
    cases = [
        ("SIGTERM: backend exits 143", lambda cl: cl.p.send_signal(signal.SIGTERM), 143, True),
        ("SIGHUP: backend exits 129", lambda cl: cl.p.send_signal(signal.SIGHUP), 129, True),
        ("stdin closed: backend exits 0", lambda cl: cl.p.stdin.close(), 0, False),
    ]
    for name, terminate, want, with_kernel in cases:
        cl = Client()
        # backend_info is sent after the signal handlers are installed, so
        # waiting for it means a signal now reaches the handler.
        cl.wait_event(_is_backend_info, timeout=5)
        nb_path = None
        kpids = []
        if with_kernel:
            nb_path = tmp_nb()
            json.dump(make_test_nb(), open(nb_path, "w"))
            _, res = cl.call("open", {"path": nb_path})
            sid = res.get("session_id") if isinstance(res, dict) else None
            cl.call("start_kernel", {"session_id": sid}, timeout=15)
            time.sleep(0.5)
            kpids = _kernel_pids_of(cl.p.pid)
            if not kpids:
                report(f"{name}: a kernel to check is running", False, "no ipykernel child found")
        cl._stop = True
        t0 = time.monotonic()
        terminate(cl)
        try:
            cl.p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            cl.p.kill()
            cl.p.wait()
        exit_ms = (time.monotonic() - t0) * 1000
        rc = cl.p.returncode
        print(f"      {name}: exited in {exit_ms:.0f} ms")
        report(name, rc == want, f"want returncode {want}, got {rc}")
        report(f"{name}: exits within 1000 ms", exit_ms <= 1000,
               f"exited after {exit_ms:.0f} ms (killed at 10 s if it hung)")
        if kpids:
            survivors = _wait_all_dead(kpids)
            report(f"{name}: its kernel is dead", not survivors, f"orphaned kernels: {survivors}")
            for p in survivors:  # don't let a failing test leak the kernel itself
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
        if nb_path:
            os.unlink(nb_path)


def t_exit_while_a_search_walk_is_blocked():
    # Blocking work in flight must not hold the exit: a directory walk
    # (spawn_blocking) stuck on a FIFO named .gitignore can never finish, so
    # teardown waits its grace period (500 ms) and exits anyway. The tree is
    # generated here, so the case does not depend on the host.
    cases = [
        ("SIGTERM", lambda cl: cl.p.send_signal(signal.SIGTERM), 143),
        ("SIGHUP", lambda cl: cl.p.send_signal(signal.SIGHUP), 129),
        ("stdin closed", lambda cl: cl.p.stdin.close(), 0),
    ]
    for name, terminate, want in cases:
        # The walker reads .gitignore files only inside a git work tree, so
        # the tree holds .git; opening the FIFO for reading blocks until a
        # writer comes, which never happens.
        t = tempfile.mkdtemp(prefix="jnv-walk-")
        cl = None
        try:
            os.mkdir(os.path.join(t, ".git"))
            os.mkfifo(os.path.join(t, ".gitignore"))
            os.mkdir(os.path.join(t, "sub"))
            with open(os.path.join(t, "sub", "a.txt"), "w") as f:
                f.write("hello walk\n")
            cl = Client()
            cl.wait_event(_is_backend_info, timeout=5)
            mid = cl.start("search", {"path": t, "pattern": "hello"})
            time.sleep(1.5)
            err, _ = cl.wait_reply(mid, timeout=0.2)
            report(f"{name}: the walk is still in flight", err == "timeout",
                   f"the search answered: {err!r}")
            cl._stop = True
            t0 = time.monotonic()
            terminate(cl)
            try:
                cl.p.wait(timeout=10)
            except subprocess.TimeoutExpired:
                cl.p.kill()
                cl.p.wait()
            exit_ms = (time.monotonic() - t0) * 1000
            rc = cl.p.returncode
            print(f"      {name} with a walk blocked: exited in {exit_ms:.0f} ms")
            report(f"{name}: backend exits {want}", rc == want, f"want returncode {want}, got {rc}")
            report(f"{name}: exits within 1000 ms", exit_ms <= 1000,
                   f"exited after {exit_ms:.0f} ms (killed at 10 s if it hung)")
        finally:
            if cl is not None and cl.p.poll() is None:
                cl.p.kill()
                cl.p.wait()
            shutil.rmtree(t, ignore_errors=True)


def _exited_events(cl, sid):
    return [i for i, e in enumerate(list(cl.events))
            if isinstance(e, list) and e[0] == 2 and e[1] == "kernel_event"
            and e[2][0].get("session_id") == sid and (e[2][0].get("event") or {}).get("kind") == "exited"]


def t_kernel_died_by_itself():
    # A kernel that dies while its backend lives (an OOM kill, a crash,
    # os._exit): the backend says so once with a kernel_event of kind
    # "exited", sends nothing of that kernel after it, and refuses the next
    # run instead of sending it to a kernel that is gone. A kernel the backend
    # stops itself is not reported.
    cl = Client()
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"].append({"cell_type": "code", "id": "die", "metadata": {}, "execution_count": None, "outputs": [],
                        "source": "import os\nfor i in range(3000):\n    print(i, flush=True)\nos._exit(3)"})
    json.dump(nb, open(nb_path, "w"))
    kpids = []
    try:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        kpids = _kernel_pids_of(cl.p.pid)
        err, _ = cl.call("stop_kernel", {"session_id": sid})
        time.sleep(1.0)
        report("a kernel the backend stops is not reported as exited", err is None and not _exited_events(cl, sid),
               f"err={err} exited={_exited_events(cl, sid)}")
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        kpids = _kernel_pids_of(cl.p.pid)
        report("died: the kernel runs", err is None and len(kpids) == 1, f"err={err} kernels={kpids}")
        if len(kpids) != 1:
            return
        os.kill(kpids[0], signal.SIGKILL)
        ev = cl.wait_event(lambda e: isinstance(e, list) and e[0] == 2 and e[1] == "kernel_event"
                           and (e[2][0].get("event") or {}).get("kind") == "exited", timeout=10)
        time.sleep(0.5)
        report("a kernel killed from outside is reported once", ev is not None and len(_exited_events(cl, sid)) == 1,
               f"exited events: {_exited_events(cl, sid)}")
        err, _ = cl.call("execute", {"session_id": sid, "cell_id": "c1"})
        report("a run after the death is refused, not sent to a kernel that is gone",
               err is not None and "kernel not started" in str(err), f"err={err}")
        # a kernel that exits while it prints: nothing of it follows the notice
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        kpids = _kernel_pids_of(cl.p.pid)
        n0 = len(cl.events)
        err2, _ = cl.call("execute", {"session_id": sid, "cell_id": "die"})
        deadline = time.time() + 20
        while time.time() < deadline and not [i for i in _exited_events(cl, sid) if i >= n0]:
            time.sleep(0.05)
        time.sleep(1.0)
        evs = list(cl.events)
        at = [i for i in _exited_events(cl, sid) if i >= n0]
        late = [i for i, e in enumerate(evs) if at and i > at[0] and isinstance(e, list) and e[0] == 2
                and e[1] == "cell_event" and e[2][0].get("session_id") == sid]
        printed = [e for e in evs[n0:] if isinstance(e, list) and e[0] == 2 and e[1] == "cell_event"
                   and e[2][0]["event"].get("kind") == "stream"]
        report("a kernel that exits by itself while printing is reported once, after what it printed",
               err is None and err2 is None and len(at) == 1 and printed and not late,
               f"err={err} err2={err2} exited={at} streams={len(printed)} cell events after the notice={len(late)}")
        # and the next start gives the notebook a kernel again
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        cl.events.clear()
        cl.call("execute", {"session_id": sid, "cell_id": "c1"})
        ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                           and e[2][0]["event"]["kind"] == "stream", timeout=15)
        report("after a death the next start runs cells again", err is None and ev is not None, f"err={err}")
        kpids = _kernel_pids_of(cl.p.pid)
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        cl.stop()
        for p in _wait_all_dead(kpids, timeout=3):
            try:
                os.kill(p, 9)
            except OSError:
                pass
        os.unlink(nb_path)


# ── Pixi environments (#47) ─────────────────────────────────────────────
# A project that holds its interpreter in .pixi/envs/default is used by
# auto_venv like a .venv, but only when ipykernel is installed there.
def _kernel_python():
    # The interpreter the suite's python3 kernel runs on (tests/lib/suite/test_env.sh).
    return os.environ.get("JNV_KERNEL_PYTHON")


def _same_dir(a, b):
    return os.path.realpath(os.path.dirname(a)) == os.path.realpath(os.path.dirname(b))


def _pixi_env_with_kernel(env, py):
    """An env at `env` whose bin/python is `py` and that registers the python3 kernel."""
    (env / "bin").mkdir(parents=True)
    os.symlink(py, env / "bin" / "python")
    kdir = env / "share" / "jupyter" / "kernels" / "python3"
    kdir.mkdir(parents=True)
    (kdir / "kernel.json").write_text(json.dumps({
        "argv": ["python", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
        "display_name": "Python 3 (ipykernel)", "language": "python",
    }))


def _open_in(root_nb):
    cl = Client()
    json.dump(make_test_nb(), open(root_nb, "w"))
    _, res = cl.call("open", {"path": str(root_nb)})
    return cl, res["session_id"]


def t_pixi_auto_venv():
    py = _kernel_python()
    if not py:
        report("pixi auto_venv: JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-pixi-"))
    cl = None
    try:
        env = root / "proj" / ".pixi" / "envs" / "default"
        _pixi_env_with_kernel(env, py)
        cl, sid = _open_in(root / "proj" / "nb.ipynb")
        err, st = cl.call("start_kernel", {"session_id": sid, "auto_venv": True}, timeout=30)
        argv = (st or {}).get("argv") or []
        want = str(env / "bin" / "python")
        report("pixi auto_venv: the kernel runs on the Pixi env's python",
               err is None and bool(argv) and _same_dir(argv[0], want)
               and os.path.basename(argv[0]) == "python",
               f"err={err} argv0={argv[:1]} want {want}")
        cl.call("update_cell_source", {"session_id": sid, "cell_id": "c1", "source": "import sys; print(1)"})
        cl.events.clear()
        cl.call("execute", {"session_id": sid, "cell_id": "c1"})
        ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                           and e[2][0]["event"]["kind"] == "stream", timeout=15)
        report("pixi auto_venv: a cell runs on it",
               ev is not None and ev[2][0]["event"]["text"].rstrip() == "1", "no stream event" if ev is None else "")
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        if cl:
            cl.stop()
        shutil.rmtree(root, ignore_errors=True)


def t_pixi_without_ipykernel():
    py = _kernel_python()
    if not py:
        report("pixi without ipykernel: JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-pixi-"))
    cl = None
    try:
        # an outer .venv that has a kernel, and a closer Pixi env whose python
        # has no ipykernel (a script that fails any use, and no kernels dir)
        outer = root / ".venv"
        _pixi_env_with_kernel(outer, py)
        pixi_py = root / "proj" / ".pixi" / "envs" / "default" / "bin" / "python"
        pixi_py.parent.mkdir(parents=True)
        pixi_py.write_text("#!/bin/sh\nexit 1\n")
        pixi_py.chmod(0o755)
        cl, sid = _open_in(root / "proj" / "nb.ipynb")
        err, st = cl.call("start_kernel", {"session_id": sid, "auto_venv": True}, timeout=30)
        argv = (st or {}).get("argv") or []
        a0 = argv[0] if argv else ""
        report("pixi without ipykernel: the Pixi python is not used", err is None and bool(argv)
               and not a0.startswith(str(pixi_py.parent)) and not _same_dir(a0, str(pixi_py)),
               f"err={err} argv0={a0}")
        report("pixi without ipykernel: the outer .venv is not taken in its place",
               err is None and bool(argv) and not _same_dir(a0, str(outer / "bin" / "python")),
               f"argv0={a0}")
        msgs = [e for e in cl.events if isinstance(e, list) and len(e) > 2 and e[0] == 2 and e[1] == "user_message"]
        installing = [m for m in msgs if "installing ipykernel" in json.dumps(m[2])]
        report("pixi without ipykernel: no ipykernel is installed into it", not installing, str(installing[:1]))
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        if cl:
            cl.stop()
        shutil.rmtree(root, ignore_errors=True)


def t_pixi_python_path():
    py = _kernel_python()
    if not py:
        report("pixi python_path: JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-pixi-"))
    cl = None
    try:
        env = root / "proj" / ".pixi" / "envs" / "default"
        _pixi_env_with_kernel(env, py)
        cl, sid = _open_in(root / "proj" / "nb.ipynb")
        err, st = cl.call("start_kernel", {"session_id": sid, "python_path": str(env / "bin" / "python")},
                          timeout=30)
        report("pixi python_path: the kernel is named pixi-python",
               err is None and (st or {}).get("kernel_name") == "pixi-python",
               f"err={err} kernel_name={(st or {}).get('kernel_name')}")
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        if cl:
            cl.stop()
        shutil.rmtree(root, ignore_errors=True)


# ── kernel start carried by open, kernel_ready, start races ─────────────
def _runtime_env():
    """A private runtime dir for one backend (JUPYNVIM_RUNTIME_DIR) and an
    environment that uses it: the kernel dirs of that backend are then
    exactly the kernel-* dirs below <dir>/jupynvim."""
    rt = tempfile.mkdtemp(prefix="jnvrt")
    env = dict(os.environ)
    env["JUPYNVIM_RUNTIME_DIR"] = rt
    return rt, env


def _kernel_dirs(rt):
    return glob.glob(os.path.join(rt, "jupynvim", "*", "kernel-*"))


def _wait_no_kernel_dirs(rt, timeout=5):
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        if not _kernel_dirs(rt):
            return True
        time.sleep(0.05)
    return not _kernel_dirs(rt)


def _nb_with_kernelspec(name, language):
    nb = make_test_nb()
    nb["metadata"] = {"kernelspec": {"display_name": name, "language": language, "name": name}}
    return nb


def _timed_open(make_nb, limit=0.1):
    """Opens a notebook with the carried start in a fresh backend, up to three tries (perfclock.retry):
    a try is clean when the test and the backend did not wait for a CPU while it ran. The last try's
    backend, notebook and runtime dir stay for the case, in the returned state; the earlier ones are
    stopped. Returns (state, verdict, tries)."""
    perf = _perfclock()
    st = {}

    def drop():
        if "cl" in st:
            st.pop("cl").stop()
            shutil.rmtree(st.pop("rt"), ignore_errors=True)
            os.unlink(st.pop("nb"))

    def measure():
        drop()
        rt, env = _runtime_env()
        cl = Client(env)
        nb_path = tmp_nb()
        json.dump(make_nb(), open(nb_path, "w"))
        msgid = cl.next_id
        with perf.ProcSampler() as sampler:
            sampler.add(os.getpid())
            sampler.add(cl.p.pid)
            err, res, took = cl.call_timed("open", {"path": nb_path, "start_kernel": {"auto_venv": False}})
        st.update(cl=cl, rt=rt, nb=nb_path, msgid=msgid, err=err, res=res or {}, took=took)
        return took, sampler.clean()

    verdict, tries = perf.retry(measure, limit)
    return st, verdict, tries


def t_b1_open_carries_the_kernel_start():
    st, verdict, tries = _timed_open(make_test_nb)
    cl, rt, nb_path, res, err = st["cl"], st["rt"], st["nb"], st["res"], st["err"]
    sid = res.get("session_id")
    report("B1 open with start_kernel is answered", err is None and bool(sid), str(err))
    report_timed("B1 open with start_kernel replies within 100 ms", verdict, tries, 0.1)
    report("B1 the open reply says the start runs", res.get("kernel_start") == "started", str(res.get("kernel_start")))
    ready = cl.wait_note("kernel_ready", sid, timeout=30)
    starting = cl.wait_note("kernel_starting", sid, timeout=1)
    done = cl.wait_note("kernel_start_done", sid, timeout=1)
    report("B1 kernel_starting, kernel_start_done and kernel_ready all come", bool(ready and starting and done),
           f"starting={starting} done={done} ready={ready}")
    if ready and starting and done:
        reply_at = _reply_index(cl, st["msgid"])
        report("B1 the open reply comes before the end of the start (decided by order, not by time)",
               reply_at is not None and reply_at < done[0] < ready[0], f"reply {reply_at}, done {done[0]}, ready {ready[0]}")
        report("B1 they come in the order starting, done, ready", starting[0] < done[0] < ready[0],
               f"at {starting[0]}, {done[0]}, {ready[0]}")
        argv = starting[1].get("argv") or []
        report("B1 kernel_starting names the interpreter that is spawned",
               bool(argv) and os.access(argv[0], os.X_OK) and starting[1].get("language") == "python"
               and bool(starting[1].get("kernel_name")) and bool(starting[1].get("display_name")),
               str(starting[1]))
        result = done[1].get("result") or {}
        kid = result.get("kernel_id")
        report("B1 kernel_start_done carries the result with the kernel_id, the argv and the language",
               "error" not in done[1] and bool(kid) and result.get("argv") == argv and result.get("language") == "python"
               and bool(result.get("kernel_name")),
               str(done[1]))
        report("B1 kernel_ready names that kernel and the time to idle",
               ready[1].get("kernel_id") == kid and isinstance(ready[1].get("idle_ms"), int)
               and 0 < ready[1]["idle_ms"] < 30000,
               str(ready[1]))
        cl.events.clear()
        err, _ = cl.call("execute", {"session_id": sid, "cell_id": "c1"})
        ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                           and e[2][0]["event"]["kind"] == "stream", timeout=10)
        report("B1 a cell runs on the kernel the open started",
               err is None and ev is not None and ev[2][0]["event"]["text"].rstrip() == "hi", str(err))
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)
    shutil.rmtree(rt, ignore_errors=True)


def t_b2_unresolvable_spec_ends_the_start_with_an_error():
    st, verdict, tries = _timed_open(lambda: _nb_with_kernelspec("no-such-kernel-xyz", "no-such-language-xyz"))
    cl, rt, nb_path, res, err = st["cl"], st["rt"], st["nb"], st["res"], st["err"]
    sid = res.get("session_id")
    report("B2 open still replies and says the start runs", err is None and res.get("kernel_start") == "started",
           f"{err} {res.get('kernel_start')}")
    report_timed("B2 open with an unresolvable kernelspec replies within 100 ms", verdict, tries, 0.1)
    done = cl.wait_note("kernel_start_done", sid, timeout=10)
    ok = done is not None and bool(done[1].get("error")) and "result" not in done[1]
    report("B2 the done notification carries an error and no result", ok, str(done))
    report("B2 the error names the kernelspec", done is not None and "no-such-kernel-xyz" in str(done[1].get("error")),
           str(done))
    time.sleep(0.3)
    report("B2 no kernel_starting, no kernel_ready and one done", not cl.notes("kernel_starting", sid)
           and not cl.notes("kernel_ready", sid) and len(cl.notes("kernel_start_done", sid)) == 1,
           f"{cl.notes('kernel_starting', sid)} {cl.notes('kernel_ready', sid)} {cl.notes('kernel_start_done', sid)}")
    report("B2 no kernel dir was made", not _kernel_dirs(rt), str(_kernel_dirs(rt)))
    cl.stop()
    os.unlink(nb_path)
    shutil.rmtree(rt, ignore_errors=True)


# A kernel start that fails to launch, in each of the three forms of a start: the interpreter is gone, or
# it runs and dies. Each ends with one error (a done notification for the carried start, the reply for
# the others), no kernel_ready, no kernel dir, and leaves the session able to start a kernel.
def _failing_interpreters(root):
    dying = Path(root) / "dying-python"
    dying.write_text("#!/bin/sh\necho jnv-boom >&2\nexit 3\n")
    dying.chmod(0o755)
    return {"missing": str(Path(root) / "no-such-dir" / "python"), "dying": str(dying)}


def t_b2b_a_start_that_fails_to_launch_ends_with_one_error_and_no_ready():
    root = Path(tempfile.mkdtemp(prefix="jnv-b2b-"))
    interpreters = _failing_interpreters(root)
    try:
        for form in ("carried", "rpc", "restart"):
            for failure, py in interpreters.items():
                tag = f"B2b {form} start, interpreter {failure}"
                rt, env = _runtime_env()
                cl = Client(env)
                nb_path = tmp_nb()
                json.dump(make_test_nb(), open(nb_path, "w"))
                try:
                    bad = {"python_path": py}
                    if form == "carried":
                        _, res = cl.call("open", {"path": nb_path, "start_kernel": bad})
                        sid = res["session_id"]
                        done = cl.wait_note("kernel_start_done", sid, timeout=40)
                        err = done[1].get("error") if done else None
                        result = done[1].get("result") if done else None
                        time.sleep(0.3)
                        report(f"{tag}: one kernel_start_done with an error and no result",
                               len(cl.notes("kernel_start_done", sid)) == 1 and bool(err) and result is None, str(done))
                    else:
                        _, res = cl.call("open", {"path": nb_path})
                        sid = res["session_id"]
                        err, result = cl.call({"rpc": "start_kernel", "restart": "restart_kernel"}[form],
                                              {"session_id": sid, **bad}, timeout=40)
                        report(f"{tag}: the reply is an error and has no result", bool(err) and result is None, f"{err} {result}")
                        report(f"{tag}: no kernel_start_done is sent", not cl.notes("kernel_start_done", sid), "")
                    if failure == "dying":
                        report(f"{tag}: the error carries what the interpreter wrote", "jnv-boom" in str(err), str(err))
                    report(f"{tag}: no kernel_ready came, no kernel dir or process is left",
                           _wait_no_kernel_dirs(rt, 8) and not cl.notes("kernel_ready", sid)
                           and not _kernel_pids_of(cl.p.pid), f"{_kernel_dirs(rt)} {cl.notes('kernel_ready', sid)}")
                    # the failed start left the session able to start
                    err2, r2 = cl.call("start_kernel", {"session_id": sid}, timeout=40)
                    kid = (r2 or {}).get("kernel_id")
                    ready = cl.wait_note("kernel_ready", sid, timeout=40, where=lambda p: p.get("kernel_id") == kid)
                    report(f"{tag}: a start after it succeeds and becomes ready",
                           err2 is None and bool(kid) and ready is not None, f"{err2} {r2} {ready}")
                    cl.call("stop_kernel", {"session_id": sid})
                finally:
                    cl.stop()
                    os.unlink(nb_path)
                    shutil.rmtree(rt, ignore_errors=True)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def t_b3_close_ends_a_start_in_flight():
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    err, res = cl.call("open", {"path": nb_path, "start_kernel": {"auto_venv": False}})
    sid = (res or {}).get("session_id")
    # the kernel is being spawned: the start takes a few hundred ms
    time.sleep(0.05)
    err, _ = cl.call("close", {"session_id": sid})
    report("B3 close answers while the start runs", err is None, str(err))
    done = cl.wait_note("kernel_start_done", sid, timeout=30)
    ok = done is not None and "result" not in done[1] and "closed" in str(done[1].get("error"))
    report("B3 the start ends with an error that names the close", ok, str(done))
    report("B3 no kernel dir is left within 5 s", _wait_no_kernel_dirs(rt, 5), str(_kernel_dirs(rt)))
    time.sleep(0.2)
    left = _kernel_pids_of(cl.p.pid)
    report("B3 no kernel process is left", not left, str(left))
    report("B3 no kernel_ready for a closed notebook", not cl.notes("kernel_ready", sid), str(cl.notes("kernel_ready", sid)))
    for p in left:
        try:
            os.kill(p, 9)
        except OSError:
            pass
    cl.stop()
    os.unlink(nb_path)
    shutil.rmtree(rt, ignore_errors=True)


def t_b4_start_and_restart_report_a_kernel_id_and_its_ready():
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    report("B4 an open without start_kernel starts nothing", "kernel_start" not in res and not cl.notes("kernel_starting", sid),
           str(res.get("kernel_start")))
    err, r1 = cl.call("start_kernel", {"session_id": sid}, timeout=30)
    r1 = r1 or {}
    k1 = r1.get("kernel_id")
    report("B4 start_kernel replies with a kernel_id", err is None and isinstance(k1, str) and len(k1) > 8, f"{err} {r1}")
    report("B4 start_kernel replies with the kernel's name, language and argv",
           bool(r1.get("kernel_name")) and r1.get("language") == "python" and bool(r1.get("argv")), str(r1))
    ready1 = cl.wait_note("kernel_ready", sid, timeout=30, where=lambda p: p.get("kernel_id") == k1)
    report("B4 kernel_ready follows for that kernel", ready1 is not None and ready1[1].get("idle_ms", 0) > 0, str(ready1))
    report("B4 the RPC start sends no kernel_starting and no kernel_start_done",
           not cl.notes("kernel_starting", sid) and not cl.notes("kernel_start_done", sid), "")
    err, r2 = cl.call("restart_kernel", {"session_id": sid}, timeout=30)
    r2 = r2 or {}
    k2 = r2.get("kernel_id")
    report("B4 restart_kernel replies with a new kernel_id", err is None and isinstance(k2, str) and k2 != k1, f"{err} {k1} {k2}")
    report("B4 restart_kernel replies with the kernel's name, language and argv",
           bool(r2.get("kernel_name")) and r2.get("language") == "python" and bool(r2.get("argv")), str(r2))
    ready2 = cl.wait_note("kernel_ready", sid, timeout=30, where=lambda p: p.get("kernel_id") == k2)
    report("B4 the restarted kernel becomes ready", ready2 is not None, str(cl.notes("kernel_ready", sid)))
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                       and e[2][0]["event"]["kind"] == "stream", timeout=10)
    report("B4 a cell runs on the restarted kernel", ev is not None, "")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)
    shutil.rmtree(rt, ignore_errors=True)


def t_b5_a_newer_start_replaces_one_in_flight():
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    _, res = cl.call("open", {"path": nb_path})
    sid = res["session_id"]
    first = cl.request("start_kernel", {"session_id": sid})
    # the first start is past its number and spawning (it takes a few hundred ms)
    time.sleep(0.05)
    second = cl.request("start_kernel", {"session_id": sid})
    err1, r1 = cl.wait_reply(first, timeout=30)
    err2, r2 = cl.wait_reply(second, timeout=30)
    report("B5 the first start reports that a newer one replaced it", r1 is None and "newer" in str(err1), f"{err1} {r1}")
    report("B5 the second start succeeds", err2 is None and bool((r2 or {}).get("kernel_id")), f"{err2} {r2}")
    report("B5 the second start replies with the kernel's name, language and argv",
           bool((r2 or {}).get("kernel_name")) and (r2 or {}).get("language") == "python" and bool((r2 or {}).get("argv")),
           str(r2))
    k2 = (r2 or {}).get("kernel_id")
    ready = cl.wait_note("kernel_ready", sid, timeout=30, where=lambda p: p.get("kernel_id") == k2)
    report("B5 the second kernel becomes ready", ready is not None, "")
    time.sleep(0.3)
    report("B5 kernel_ready came once", len(cl.notes("kernel_ready", sid)) == 1, str(cl.notes("kernel_ready", sid)))
    pids = _kernel_pids_of(cl.p.pid)
    report("B5 one kernel runs", len(pids) == 1 and len(_kernel_dirs(rt)) == 1, f"{pids} {_kernel_dirs(rt)}")
    cl.events.clear()
    cl.call("execute", {"session_id": sid, "cell_id": "c1"})
    ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == "c1"
                       and e[2][0]["event"]["kind"] == "stream", timeout=10)
    report("B5 a cell runs on it", ev is not None, "")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)
    shutil.rmtree(rt, ignore_errors=True)


def _gated_python(root, py):
    """An interpreter that waits for the file `release` (at most 60 s, so a failed run leaves nothing
    behind for long) and then runs `py`: a kernel start through it stays in flight until the test
    writes the file. Returns (the interpreter, the release file)."""
    release = Path(root) / "release"
    slow = Path(root) / "slow-python"
    slow.write_text('#!/bin/sh\ni=0\nwhile [ ! -e "%s" ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done\n'
                    'exec "%s" "$@"\n' % (release, py))
    slow.chmod(0o755)
    return slow, release


def _wait_gated(cl, timeout=20):
    """True once the backend runs the held interpreter: a start through it is in flight."""
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        if any("slow-python" in _proc_cmd(p) for p in _kernel_pids_of(cl.p.pid)):
            return True
        time.sleep(0.05)
    return False


# A kernel start has three forms (the carried start of an open, the start_kernel request, the
# restart_kernel request) and three things that end one in flight (a close, a start_kernel, a
# restart_kernel). Every pair is run through an interpreter held until the test releases it, so the
# first start is in flight when the event comes, whatever the host does.
RACE_FIRST = ("carried", "rpc", "restart")
RACE_EVENT = ("close", "rpc", "restart")


def _race_case(first, event):
    tag = f"B5b {first} start then {event}"
    py = _kernel_python()
    if not py:
        report(f"{tag}: JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-b5b-"))
    slow, release = _gated_python(root, py)
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    kernels = []
    try:
        held = {"python_path": str(slow)}
        method = {"rpc": "start_kernel", "restart": "restart_kernel"}
        if first == "carried":
            _, res = cl.call("open", {"path": nb_path, "start_kernel": dict(held)})
            sid = res["session_id"]
            first_id = None
        else:
            _, res = cl.call("open", {"path": nb_path})
            sid = res["session_id"]
            first_id = cl.request(method[first], {"session_id": sid, **held})
        report(f"{tag}: the first start is in flight", _wait_gated(cl), "the held interpreter never ran")
        if event == "close":
            err_e, r_e = cl.call("close", {"session_id": sid})
            report(f"{tag}: the close is answered while the start is in flight", err_e is None, str(err_e))
        else:
            ev_id = cl.request(method[event], {"session_id": sid})
            err_e, r_e = cl.wait_reply(ev_id, timeout=60)
        kid = (r_e or {}).get("kernel_id") if event != "close" else None
        release.write_text("")
        if first == "carried":
            done = cl.wait_note("kernel_start_done", sid, timeout=60)
            err1 = (done[1].get("error") if done else "no kernel_start_done came")
            result1 = (done[1].get("result") if done else None)
            time.sleep(0.3)
            report(f"{tag}: kernel_start_done came once", len(cl.notes("kernel_start_done", sid)) == 1,
                   str(cl.notes("kernel_start_done", sid)))
        else:
            err1, result1 = cl.wait_reply(first_id, timeout=60)
        want = "closed" if event == "close" else "newer"
        report(f"{tag}: the first start ends with the error that names the {'close' if event == 'close' else 'newer start'}",
               result1 is None and want in str(err1), f"{err1} {result1}")
        if event == "close":
            report(f"{tag}: no kernel dir is left", _wait_no_kernel_dirs(rt, 10), str(_kernel_dirs(rt)))
            time.sleep(0.2)
            kernels = _kernel_pids_of(cl.p.pid)
            report(f"{tag}: no kernel process is left", not kernels, str(kernels))
            report(f"{tag}: no kernel_ready came", not cl.notes("kernel_ready", sid), str(cl.notes("kernel_ready", sid)))
        else:
            report(f"{tag}: the {event} start succeeds with the kernel's id, name, language and argv",
                   err_e is None and bool(kid) and bool(r_e.get("kernel_name")) and r_e.get("language") == "python"
                   and bool(r_e.get("argv")), f"{err_e} {r_e}")
            ready = cl.wait_note("kernel_ready", sid, timeout=40, where=lambda p: p.get("kernel_id") == kid)
            time.sleep(0.3)
            kernels = _kernel_pids_of(cl.p.pid)
            report(f"{tag}: the newer kernel becomes ready, once, and it is the only kernel",
                   ready is not None and len(cl.notes("kernel_ready", sid)) == 1 and len(kernels) == 1
                   and len(_kernel_dirs(rt)) == 1, f"ready={ready} {cl.notes('kernel_ready', sid)} {kernels} {_kernel_dirs(rt)}")
            report(f"{tag}: no kernel exit is reported", not _exited_events(cl, sid), str(_exited_events(cl, sid)))
            err, ev = _first_stream(cl, sid)
            report(f"{tag}: a cell runs on the newer kernel",
                   err is None and ev is not None and ev[2][0]["event"]["text"].rstrip() == "hi", f"{err} {ev}")
            cl.call("stop_kernel", {"session_id": sid})
    finally:
        release.write_text("")
        cl.stop()
        for p in _wait_all_dead(kernels, timeout=1):
            try:
                os.kill(p, 9)
            except OSError:
                pass
        os.unlink(nb_path)
        shutil.rmtree(rt, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def t_b5b_a_start_in_flight_ends_when_a_close_or_a_newer_start_comes():
    for first in RACE_FIRST:
        for event in RACE_EVENT:
            _race_case(first, event)


# ── the carried start next to main's kernel generations, exits and specs ──
# The open's carried start and the start_kernel RPC end in one function
# (launch_into). These cases run what the kernel generations, the exit watcher,
# the kernel specs (python_path, Pixi, auto_venv, language fallback) and the
# widget plumbing do on a kernel the open started, and a start that lost its
# race to a newer one.
def _carried_start(start, nb=None, root=None):
    """Opens a notebook (in `root` when given) with the carried `start`, waits
    for the start to end: (client, sid, nb_path, starting, done, ready)."""
    cl = Client()
    nb_path = str(Path(root) / "nb.ipynb") if root else tmp_nb()
    json.dump(nb or make_test_nb(), open(nb_path, "w"))
    err, res = cl.call("open", {"path": nb_path, "start_kernel": start})
    sid = (res or {}).get("session_id")
    done = cl.wait_note("kernel_start_done", sid, timeout=30)
    starting = cl.wait_note("kernel_starting", sid, timeout=1)
    ready = cl.wait_note("kernel_ready", sid, timeout=30) if done and "error" not in done[1] else None
    return cl, sid, nb_path, starting, done, ready


def _first_stream(cl, sid, cell_id="c1"):
    cl.events.clear()
    err, _ = cl.call("execute", {"session_id": sid, "cell_id": cell_id})
    ev = cl.wait_event(lambda e: e[0] == 2 and e[1] == "cell_event" and e[2][0]["cell_id"] == cell_id
                       and e[2][0]["event"]["kind"] == "stream", timeout=15)
    return err, ev


def t_rb1_a_kernel_the_open_started_that_dies_is_reported():
    cl, sid, nb_path, starting, done, ready = _carried_start({"auto_venv": False})
    kpids = []
    try:
        report("RB1 the carried start ends with a result and kernel_ready",
               bool(done) and "error" not in done[1] and bool(ready), f"done={done} ready={ready}")
        kpids = _kernel_pids_of(cl.p.pid)
        report("RB1 one kernel runs", len(kpids) == 1, str(kpids))
        if len(kpids) != 1:
            return
        os.kill(kpids[0], signal.SIGKILL)
        ev = cl.wait_event(lambda e: isinstance(e, list) and e[0] == 2 and e[1] == "kernel_event"
                           and (e[2][0].get("event") or {}).get("kind") == "exited", timeout=10)
        time.sleep(0.5)
        report("RB1 the death of that kernel is reported once",
               ev is not None and len(_exited_events(cl, sid)) == 1, f"exited events: {_exited_events(cl, sid)}")
        err, _ = cl.call("execute", {"session_id": sid, "cell_id": "c1"})
        report("RB1 a run after the death is refused", err is not None and "kernel not started" in str(err), f"err={err}")
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        err2, ev = _first_stream(cl, sid)
        report("RB1 the next start gives the notebook a kernel again",
               err is None and err2 is None and ev is not None, f"err={err} {err2}")
        kpids = _kernel_pids_of(cl.p.pid)
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        cl.stop()
        for p in _wait_all_dead(kpids, timeout=3):
            try:
                os.kill(p, 9)
            except OSError:
                pass
        os.unlink(nb_path)


def t_rb2_a_start_that_lost_the_race_leaves_the_newer_kernel_alone():
    # The first start is held (an interpreter that waits for the test's
    # release file before it runs the kernel); the second, newer one installs
    # first. The first, released, then finds itself stale: it stops its own
    # kernel, fails with "newer", and neither stops the newer kernel nor moves
    # the session's kernel generation (the newer kernel's cells keep running).
    py = _kernel_python()
    if not py:
        report("RB2 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-rb2-"))
    release = root / "release"
    slow = root / "slow-python"
    # held until released, at most 60 s, so a failed run leaves nothing behind for long
    slow.write_text('#!/bin/sh\ni=0\nwhile [ ! -e "%s" ] && [ $i -lt 1200 ]; do sleep 0.05; i=$((i+1)); done\n'
                    'exec "%s" "$@"\n' % (release, py))
    slow.chmod(0o755)
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    try:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        first = cl.request("start_kernel", {"session_id": sid, "python_path": str(slow)})
        time.sleep(0.2)
        second = cl.request("start_kernel", {"session_id": sid})
        err2, r2 = cl.wait_reply(second, timeout=30)
        k2 = (r2 or {}).get("kernel_id")
        report("RB2 the newer start succeeds first", err2 is None and bool(k2), f"{err2} {r2}")
        # the held interpreter's process still waits, whatever the load; the newer kernel is the other one
        newer = [p for p in _kernel_pids_of(cl.p.pid) if "slow-python" not in _proc_cmd(p)]
        release.write_text("")
        err1, r1 = cl.wait_reply(first, timeout=40)
        report("RB2 the slow first start reports that a newer one replaced it",
               r1 is None and "newer" in str(err1), f"{err1} {r1}")
        time.sleep(0.3)
        pids = _kernel_pids_of(cl.p.pid)
        report("RB2 only the newer kernel is left, the same process", len(newer) == 1 and pids == newer,
               f"newer {newer} left {pids}")
        report("RB2 one kernel dir is left", len(_kernel_dirs(rt)) == 1, str(_kernel_dirs(rt)))
        report("RB2 no kernel exit is reported", not _exited_events(cl, sid), str(_exited_events(cl, sid)))
        ready = [p for _, p in cl.notes("kernel_ready", sid)]
        report("RB2 kernel_ready came for the newer kernel only",
               len(ready) == 1 and ready[0].get("kernel_id") == k2, str(ready))
        err, ev = _first_stream(cl, sid)
        report("RB2 a cell runs on the newer kernel (its events still reach the cell)",
               err is None and ev is not None and ev[2][0]["event"]["text"].rstrip() == "hi", f"{err} {ev}")
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        release.write_text("")
        cl.stop()
        os.unlink(nb_path)
        shutil.rmtree(rt, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)


def t_rb3_the_carried_start_resolves_its_spec_as_the_rpc_start_does():
    py = _kernel_python()
    if not py:
        report("RB3 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    # a. an explicit kernel_name
    cl, sid, nb_path, starting, done, ready = _carried_start({"kernel_name": "python3"})
    r = (done[1].get("result") if done else None) or {}
    report("RB3 an explicit kernel_name starts that kernelspec",
           bool(starting) and starting[1].get("kernel_name") == "python3" and r.get("kernel_name") == "python3"
           and bool(ready), f"starting={starting} done={done}")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)
    # b. python_path of a Pixi env and of a venv: the spec main's python_path_spec makes
    for label, parts, name, display in (
        ("a Pixi env", (".pixi", "envs", "default"), "pixi-python", "Python (Pixi)"),
        ("a venv", (".venv",), "venv-python", "Python (venv)"),
    ):
        root = Path(tempfile.mkdtemp(prefix="jnv-rb3-"))
        try:
            env = root.joinpath("proj", *parts)
            _pixi_env_with_kernel(env, py)
            want = str(env / "bin" / "python")
            proj = root / "proj"
            cl, sid, nb_path, starting, done, ready = _carried_start({"python_path": want}, root=proj)
            r = (done[1].get("result") if done else None) or {}
            s = starting[1] if starting else {}
            report(f"RB3 python_path of {label}: kernel_starting names {name} ({display}) and the interpreter",
                   s.get("kernel_name") == name and s.get("display_name") == display
                   and (s.get("argv") or [None])[0] == want and s.get("language") == "python", str(s))
            report(f"RB3 python_path of {label}: the result carries the same kernel_name and argv",
                   r.get("kernel_name") == name and r.get("argv") == s.get("argv") and bool(ready), str(done))
            err, ev = _first_stream(cl, sid)
            report(f"RB3 python_path of {label}: a cell runs", err is None and ev is not None, f"{err}")
            cl.call("stop_kernel", {"session_id": sid})
            cl.stop()
        finally:
            shutil.rmtree(root, ignore_errors=True)
    # c. auto_venv in a project with a Pixi env that has ipykernel, and with one that has none
    root = Path(tempfile.mkdtemp(prefix="jnv-rb3-"))
    try:
        env = root / "proj" / ".pixi" / "envs" / "default"
        _pixi_env_with_kernel(env, py)
        cl, sid, nb_path, starting, done, ready = _carried_start({"auto_venv": True}, root=root / "proj")
        argv = (starting[1] if starting else {}).get("argv") or []
        report("RB3 auto_venv: the carried start runs on the Pixi env's python",
               bool(argv) and _same_dir(argv[0], str(env / "bin" / "python")) and bool(ready), f"argv0={argv[:1]} {done}")
        err, ev = _first_stream(cl, sid)
        report("RB3 auto_venv: a cell runs on it", err is None and ev is not None, f"{err}")
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
    finally:
        shutil.rmtree(root, ignore_errors=True)
    root = Path(tempfile.mkdtemp(prefix="jnv-rb3-"))
    try:
        outer = root / ".venv"
        _pixi_env_with_kernel(outer, py)
        pixi_py = root / "proj" / ".pixi" / "envs" / "default" / "bin" / "python"
        pixi_py.parent.mkdir(parents=True)
        pixi_py.write_text("#!/bin/sh\nexit 1\n")
        pixi_py.chmod(0o755)
        cl, sid, nb_path, starting, done, ready = _carried_start({"auto_venv": True}, root=root / "proj")
        argv = (starting[1] if starting else {}).get("argv") or []
        a0 = argv[0] if argv else ""
        report("RB3 auto_venv: a Pixi env without ipykernel is not used and the outer .venv is not taken in its place",
               bool(argv) and not a0.startswith(str(pixi_py.parent)) and not _same_dir(a0, str(outer / "bin" / "python")),
               f"argv0={a0}")
        msgs = [e for e in cl.events if isinstance(e, list) and len(e) > 2 and e[0] == 2 and e[1] == "user_message"]
        report("RB3 auto_venv: no ipykernel is installed into the Pixi env",
               not [m for m in msgs if "installing ipykernel" in json.dumps(m[2])], "")
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
    finally:
        shutil.rmtree(root, ignore_errors=True)
    # d. a notebook whose kernelspec is gone: the language fallback picks an installed kernel
    cl, sid, nb_path, starting, done, ready = _carried_start({"auto_venv": False},
                                                             nb=_nb_with_kernelspec("python3-jnv-gone", "python"))
    r = (done[1].get("result") if done else None) or {}
    report("RB3 a notebook kernelspec that is gone falls back by language and starts",
           bool(done) and "error" not in done[1] and r.get("language") == "python"
           and r.get("kernel_name") not in (None, "python3-jnv-gone") and bool(ready), f"{done}")
    cl.call("stop_kernel", {"session_id": sid})
    cl.stop()
    os.unlink(nb_path)


# ── broken kernelspecs (T9) ─────────────────────────────────────────────
# A kernelspec whose interpreter cannot be found is never chosen by default,
# is marked in the list, and a start that names it says so in one line.
# Every case here gives its backend a JUPYTER_PATH of its own (never the
# suite's shared one, which holds the python3 the other cases start), and a
# home of its own, so only the specs a case writes (and what PATH shows) are
# there.
GONE = "/nonexistent/jnv-miniconda3/bin/python"


def _spec_env(specs):
    """(root, runtime dir, env) for a backend that finds exactly `specs` in its JUPYTER_PATH:
    {name: {"argv0": ..., "display": ..., "language": "python", "env": {...}}}."""
    root = Path(tempfile.mkdtemp(prefix="jnv-t9-"))
    for name, sp in specs.items():
        kdir = root / "kernels" / name
        kdir.mkdir(parents=True)
        kj = {
            "argv": [sp["argv0"], "-m", "ipykernel_launcher", "-f", "{connection_file}"],
            "display_name": sp.get("display", name),
            "language": sp.get("language", "python"),
        }
        if sp.get("env"):
            kj["env"] = sp["env"]
        (kdir / "kernel.json").write_text(json.dumps(kj))
    (root / "home").mkdir()
    rt, env = _runtime_env()
    env["JUPYTER_PATH"] = str(root)
    # a home of its own for the backend's search of kernelspecs; the kernel's python keeps
    # finding the packages the real home's user site holds
    env["HOME"] = str(root / "home")
    env["PYTHONUSERBASE"] = subprocess.check_output(
        [_kernel_python(), "-c", "import site; print(site.USER_BASE)"], text=True).strip()
    for k in ("CONDA_PREFIX", "CONDA_EXE", "VIRTUAL_ENV"):
        env.pop(k, None)
    return root, rt, env


def _t9_specs():
    """python3 whose interpreter is gone, and the python3-jnvok that works (its display name sorts first)."""
    return {
        "python3": {"argv0": GONE, "display": "Python 3 (jnv broken)"},
        "python3-jnvok": {"argv0": _kernel_python(), "display": "A Python (jnvok)"},
    }


def _replaced(name="python3", path=GONE, reason="missing"):
    return {"kernel_name": name, "path": path, "reason": reason}


def _t9_open(env, nb, start=None):
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(nb, open(nb_path, "w"))
    params = {"path": nb_path}
    if start is not None:
        params["start_kernel"] = start
    _, res = cl.call("open", params)
    return cl, nb_path, (res or {}).get("session_id")


def t_b6_a_broken_kernelspec_is_never_chosen_by_default():
    if not _kernel_python():
        report("B6 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root, rt, env = _spec_env(_t9_specs())
    py = _kernel_python()
    try:
        # the carried start (open)
        cl, nb_path, sid = _t9_open(env, _nb_with_kernelspec("python3", "python"), {"auto_venv": False})
        done = cl.wait_note("kernel_start_done", sid, timeout=40)
        r = (done[1].get("result") if done else None) or {}
        report("B6 the carried start starts python3-jnvok, not the broken python3",
               bool(done) and "error" not in done[1] and r.get("kernel_name") == "python3-jnvok"
               and (r.get("argv") or [None])[0] == py, str(done))
        report("B6 the carried start's result names what it replaced and why", r.get("replaced") == _replaced(), str(r))
        starting = cl.wait_note("kernel_starting", sid, timeout=5)
        report("B6 kernel_starting names the kernel that starts",
               bool(starting) and starting[1].get("kernel_name") == "python3-jnvok", str(starting))
        ready = cl.wait_note("kernel_ready", sid, timeout=30)
        report("B6 the replacement kernel becomes ready and a cell runs",
               bool(ready) and _first_stream(cl, sid)[1] is not None, str(ready))
        # the RPC start
        cl.call("stop_kernel", {"session_id": sid})
        err, r2 = cl.call("start_kernel", {"session_id": sid, "auto_venv": False}, timeout=40)
        r2 = r2 or {}
        report("B6 the start_kernel RPC starts python3-jnvok and names what it replaced",
               err is None and r2.get("kernel_name") == "python3-jnvok" and r2.get("replaced") == _replaced(), f"{err} {r2}")
        # a restart re-resolves
        err, r3 = cl.call("restart_kernel", {"session_id": sid, "auto_venv": False}, timeout=40)
        r3 = r3 or {}
        report("B6 restart_kernel re-resolves the same way",
               err is None and r3.get("kernel_name") == "python3-jnvok" and r3.get("replaced") == _replaced(), f"{err} {r3}")
        report("B6 a cell runs on the restarted kernel", _first_stream(cl, sid)[1] is not None, "")
        # a notebook that names no kernel (the python3 default) takes the same way
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
        os.unlink(nb_path)
        nb = make_test_nb()
        nb["metadata"] = {}
        cl, nb_path, sid = _t9_open(env, nb, {"auto_venv": False})
        done = cl.wait_note("kernel_start_done", sid, timeout=40)
        r = (done[1].get("result") if done else None) or {}
        report("B6 a notebook with no kernelspec takes the python3 default the same way",
               bool(done) and r.get("kernel_name") == "python3-jnvok" and r.get("replaced") == _replaced(), str(done))
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
        os.unlink(nb_path)
        # the language match takes it when no name does: no `python3-` prefix, so the language decides
        specs = {"jnv-lang": {"argv0": GONE, "display": "Jnv lang", "language": "python"},
                 "other-ok": {"argv0": py, "display": "A Python (other ok)", "language": "python"}}
        rootl, rtl, envl = _spec_env(specs)
        try:
            cl, nb_path, sid = _t9_open(envl, _nb_with_kernelspec("jnv-lang", "python"), {"auto_venv": False})
            done = cl.wait_note("kernel_start_done", sid, timeout=40)
            r = (done[1].get("result") if done else None) or {}
            report("B6 the language match takes the replacement when no name matches",
                   bool(done) and r.get("kernel_name") == "other-ok" and r.get("replaced") == _replaced("jnv-lang"), str(done))
            cl.call("stop_kernel", {"session_id": sid})
            cl.stop()
            os.unlink(nb_path)
        finally:
            shutil.rmtree(rootl, ignore_errors=True)
            shutil.rmtree(rtl, ignore_errors=True)
        # a working spec is started as it is, with nothing replaced
        specs = _t9_specs()
        specs["python3"]["argv0"] = py
        root2, rt2, env2 = _spec_env(specs)
        try:
            cl, nb_path, sid = _t9_open(env2, _nb_with_kernelspec("python3", "python"), {"auto_venv": False})
            done = cl.wait_note("kernel_start_done", sid, timeout=40)
            r = (done[1].get("result") if done else None) or {}
            report("B6 a working python3 starts as itself and replaces nothing",
                   bool(done) and r.get("kernel_name") == "python3" and "replaced" not in r, str(done))
            cl.call("stop_kernel", {"session_id": sid})
            cl.stop()
            os.unlink(nb_path)
        finally:
            shutil.rmtree(root2, ignore_errors=True)
            shutil.rmtree(rt2, ignore_errors=True)
    finally:
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(rt, ignore_errors=True)


def t_b7_an_explicit_broken_kernelspec_fails_with_one_line():
    root, rt, env = _spec_env(_t9_specs())
    want = f"kernel 'python3' cannot start: {GONE} is missing"
    try:
        # the RPC start with kernel_name
        cl, nb_path, sid = _t9_open(env, _nb_with_kernelspec("python3", "python"))
        err, res = cl.call("start_kernel", {"session_id": sid, "kernel_name": "python3"}, timeout=20)
        report("B7 an explicit broken kernel_name errors with the one line", err == want and res is None, f"{err!r}")
        report("B7 the one line holds no spawn context", "spawning" not in str(err) and "\n" not in str(err), f"{err!r}")
        err, res = cl.call("restart_kernel", {"session_id": sid, "kernel_name": "python3"}, timeout=20)
        report("B7 restart_kernel with an explicit broken kernel_name errors the same way", err == want, f"{err!r}")
        # python_path of an interpreter that is gone
        err, _ = cl.call("start_kernel", {"session_id": sid, "python_path": GONE}, timeout=20)
        report("B7 a python_path that is gone names the kernel and the path",
               err == f"kernel 'venv-python' cannot start: {GONE} is missing", f"{err!r}")
        pixi = "/nonexistent/jnv-proj/.pixi/envs/default/bin/python"
        err, _ = cl.call("start_kernel", {"session_id": sid, "python_path": pixi}, timeout=20)
        report("B7 a Pixi python_path that is gone says so as well",
               err == f"kernel 'pixi-python' cannot start: {pixi} is missing", f"{err!r}")
        # no kernel was made, and the session starts one after the error
        report("B7 no kernel dir or process is left", _wait_no_kernel_dirs(rt, 5) and not _kernel_pids_of(cl.p.pid), str(_kernel_dirs(rt)))
        err, r = cl.call("start_kernel", {"session_id": sid, "kernel_name": "python3-jnvok", "auto_venv": False}, timeout=40)
        report("B7 an explicit working kernel_name starts after the errors", err is None and r.get("kernel_name") == "python3-jnvok", f"{err} {r}")
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
        os.unlink(nb_path)
        # the carried start with an explicit name: the same line in the done notification
        cl, nb_path, sid = _t9_open(env, _nb_with_kernelspec("python3", "python"), {"kernel_name": "python3"})
        done = cl.wait_note("kernel_start_done", sid, timeout=20)
        report("B7 the carried start ends with the same line", bool(done) and done[1].get("error") == want and "result" not in done[1], str(done))
        time.sleep(0.3)
        report("B7 no kernel_starting and no kernel_ready came",
               not cl.notes("kernel_starting", sid) and not cl.notes("kernel_ready", sid), "")
        cl.stop()
        os.unlink(nb_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(rt, ignore_errors=True)


def _argv0_shapes(root):
    """The shapes of an argv[0] that cannot be found, and the working bare name that must not be marked."""
    py = _kernel_python()
    work = Path(root) / "shapes"
    (work / "bin").mkdir(parents=True)
    dangling = work / "bin" / "python"
    os.symlink(str(work / "removed-base" / "bin" / "python3"), dangling)
    on_path = work / "pathdir"
    on_path.mkdir()
    os.symlink(py, on_path / "jnvpython")
    off_path = work / "emptydir"
    off_path.mkdir()
    # a file that cannot be executed, and two scripts whose interpreter cannot be found
    noexec = work / "bin" / "not-executable"
    noexec.write_text("#!/bin/sh\nexit 0\n")
    noexec.chmod(0o644)
    gone_shebang = work / "bin" / "gone-shebang"
    gone_shebang.write_text("#!/nonexistent/jnv-interp/bin/python3\n")
    gone_shebang.chmod(0o755)
    gone_env = work / "bin" / "gone-env"
    gone_env.write_text("#!/usr/bin/env jnv-no-such-program-xyz\n")
    gone_env.chmod(0o755)
    return {
        "jnv-absent": {"argv0": GONE, "display": "Z absent"},
        "jnv-dangling": {"argv0": str(dangling), "display": "Z dangling"},
        "jnv-bare-gone": {"argv0": "jnv-no-such-python-xyz", "display": "Z bare gone"},
        "jnv-bare-ok-on-spec-path": {"argv0": "jnvpython", "display": "Z bare ok",
                                      "env": {"PATH": f"{on_path}:/usr/bin:/bin"}},
        "jnv-bare-off-spec-path": {"argv0": "jnvpython", "display": "Z bare off",
                                    "env": {"PATH": str(off_path)}},
        "jnv-absolute-ok": {"argv0": py, "display": "Z absolute ok"},
        "jnv-noexec": {"argv0": str(noexec), "display": "Z not executable"},
        "jnv-gone-shebang": {"argv0": str(gone_shebang), "display": "Z gone shebang"},
        "jnv-gone-env": {"argv0": str(gone_env), "display": "Z gone env"},
    }, str(dangling), {"noexec": str(noexec), "shebang": str(gone_shebang), "env": str(gone_env)}


def t_b8_list_kernels_marks_the_broken_specs():
    if not _kernel_python():
        report("B8 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    root = Path(tempfile.mkdtemp(prefix="jnv-b8-"))
    try:
        shapes, dangling, odd = _argv0_shapes(root)
        specs = {**_t9_specs(), **shapes}
        root2, rt, env = _spec_env(specs)
        try:
            cl = Client(env)
            err, res = cl.call("list_kernels", {})
            by = {k["name"]: k for k in (res or [])}
            report("B8 list_kernels marks python3 broken with the path and the reason",
                   by.get("python3", {}).get("broken") == {"path": GONE, "reason": "missing"}, str(by.get("python3")))
            report("B8 python3-jnvok is not marked", "broken" not in by.get("python3-jnvok", {"broken": 1}), str(by.get("python3-jnvok")))
            report("B8 a dangling link is marked missing",
                   by.get("jnv-dangling", {}).get("broken") == {"path": dangling, "reason": "missing"}, str(by.get("jnv-dangling")))
            report("B8 a bare name that is on no PATH is marked not on PATH",
                   by.get("jnv-bare-gone", {}).get("broken") == {"path": "jnv-no-such-python-xyz", "reason": "not on PATH"},
                   str(by.get("jnv-bare-gone")))
            report("B8 a working bare name on the spec's own PATH is not marked",
                   "broken" not in by.get("jnv-bare-ok-on-spec-path", {"broken": 1}), str(by.get("jnv-bare-ok-on-spec-path")))
            report("B8 the same name off the spec's PATH is marked",
                   by.get("jnv-bare-off-spec-path", {}).get("broken") == {"path": "jnvpython", "reason": "not on PATH"},
                   str(by.get("jnv-bare-off-spec-path")))
            report("B8 an absolute interpreter that exists is not marked",
                   "broken" not in by.get("jnv-absolute-ok", {"broken": 1}), str(by.get("jnv-absolute-ok")))
            report("B8 a file that cannot be executed is marked not executable",
                   by.get("jnv-noexec", {}).get("broken") == {"path": odd["noexec"], "reason": "not executable"}, str(by.get("jnv-noexec")))
            report("B8 a script whose #! interpreter is gone is marked missing, naming the interpreter",
                   by.get("jnv-gone-shebang", {}).get("broken") == {"path": "/nonexistent/jnv-interp/bin/python3", "reason": "missing"},
                   str(by.get("jnv-gone-shebang")))
            report("B8 a #!/usr/bin/env script whose program is on no PATH is marked not on PATH",
                   by.get("jnv-gone-env", {}).get("broken") == {"path": "jnv-no-such-program-xyz", "reason": "not on PATH"},
                   str(by.get("jnv-gone-env")))
            # a bare name that is on the spec's PATH starts (the regression guard)
            cl2, nb_path, sid = _t9_open(env, make_test_nb())
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "jnv-bare-ok-on-spec-path"}, timeout=40)
            report("B8 the working bare-name spec starts", err is None and (r or {}).get("kernel_name") == "jnv-bare-ok-on-spec-path", f"{err} {r}")
            cl2.call("stop_kernel", {"session_id": sid})
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "jnv-bare-off-spec-path"}, timeout=20)
            report("B8 the same name off the spec's PATH fails with the one line",
                   err == "kernel 'jnv-bare-off-spec-path' cannot start: jnvpython was not found on PATH", f"{err!r}")
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "jnv-dangling"}, timeout=20)
            report("B8 a dangling link fails with the one line",
                   err == f"kernel 'jnv-dangling' cannot start: {dangling} is missing", f"{err!r}")
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "jnv-noexec"}, timeout=20)
            report("B8 a file that cannot be executed fails with the one line",
                   err == f"kernel 'jnv-noexec' cannot start: {odd['noexec']} is not executable", f"{err!r}")
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "jnv-gone-env"}, timeout=20)
            report("B8 a script whose env program is on no PATH fails with the one line",
                   err == "kernel 'jnv-gone-env' cannot start: jnv-no-such-program-xyz was not found on PATH", f"{err!r}")
            cl2.stop()
            os.unlink(nb_path)
            cl.stop()
        finally:
            shutil.rmtree(root2, ignore_errors=True)
            shutil.rmtree(rt, ignore_errors=True)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def t_b9_no_working_kernel_names_the_path():
    root, rt, env = _spec_env({"jnvbroken": {"argv0": GONE, "display": "Jnv broken", "language": "jnvlang"}})
    try:
        nb = _nb_with_kernelspec("jnvbroken", "jnvlang")
        want_prefix = "no working kernel for 'jnvbroken'"
        cl, nb_path, sid = _t9_open(env, nb, {"auto_venv": False})
        done = cl.wait_note("kernel_start_done", sid, timeout=20)
        err = (done[1].get("error") if done else None) or ""
        report("B9 the carried start ends with no working kernel and names the path",
               err.startswith(want_prefix) and GONE in err and "\n" not in err, f"{err!r}")
        report("B9 the error says which spec and why", f"'jnvbroken' {GONE} is missing" in err, f"{err!r}")
        err2, res = cl.call("start_kernel", {"session_id": sid, "auto_venv": False}, timeout=20)
        report("B9 the start_kernel RPC says the same", err2 == err and res is None, f"{err2!r}")
        err3, _ = cl.call("restart_kernel", {"session_id": sid, "auto_venv": False}, timeout=20)
        report("B9 restart_kernel says the same", err3 == err, f"{err3!r}")
        report("B9 nothing started", not cl.notes("kernel_starting", sid) and _wait_no_kernel_dirs(rt, 5), str(_kernel_dirs(rt)))
        cl.stop()
        os.unlink(nb_path)
        # a notebook that names no spec at all keeps today's text
        cl, nb_path, sid = _t9_open(env, _nb_with_kernelspec("jnv-never-existed", "jnvother"), {"auto_venv": False})
        done = cl.wait_note("kernel_start_done", sid, timeout=20)
        err = (done[1].get("error") if done else None) or ""
        report("B9 a notebook whose kernelspec and language match nothing keeps 'no kernelspec found'",
               err.startswith("no kernelspec found for 'jnv-never-existed'"), f"{err!r}")
        cl.stop()
        os.unlink(nb_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(rt, ignore_errors=True)


def t_b10_a_project_env_whose_python_dangles_is_not_chosen():
    if not _kernel_python():
        report("B10 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    py = _kernel_python()
    work = Path(tempfile.mkdtemp(prefix="jnv-b10-"))
    root, rt, env = _spec_env(_t9_specs())
    try:
        # a project whose .venv has a registered kernel and a python that links to a removed interpreter
        proj = work / "proj"
        venv = proj / ".venv"
        _pixi_env_with_kernel(venv, str(work / "removed-base" / "bin" / "python3"))
        # a second project whose .venv has no kernel at all (offered with an ipykernel install), same link
        proj2 = work / "proj2"
        (proj2 / ".venv" / "bin").mkdir(parents=True)
        os.symlink(str(work / "removed-base" / "bin" / "python3"), proj2 / ".venv" / "bin" / "python")
        # auto_venv skips the broken env: the notebook's kernel replaces it, and no python from PATH runs
        for label, nb_dir, env_dir in (("a venv with a registered kernel", proj, venv), ("a venv offered with an ipykernel install", proj2, proj2 / ".venv")):
            nb_path = str(nb_dir / "nb.ipynb")
            json.dump(_nb_with_kernelspec("python3", "python"), open(nb_path, "w"))
            cl = Client(env)
            _, res = cl.call("open", {"path": nb_path, "start_kernel": {"auto_venv": True}})
            sid = res["session_id"]
            done = cl.wait_note("kernel_start_done", sid, timeout=40)
            r = (done[1].get("result") if done else None) or {}
            a0 = (r.get("argv") or [""])[0]
            report(f"B10 auto_venv over {label} whose python dangles starts the notebook's kernel instead",
                   bool(done) and "error" not in done[1] and not a0.startswith(str(env_dir)) and a0 == py
                   and r.get("replaced") == _replaced(), str(done))
            report(f"B10 a cell runs on it ({label})", _first_stream(cl, sid)[1] is not None, "")
            # list_kernels for the notebook's directory marks the project env broken
            _, ks = cl.call("list_kernels", {"dir": str(nb_dir)})
            mine = [k for k in (ks or []) if (k.get("argv") or [""])[0] == str(env_dir / "bin" / "python")]
            report(f"B10 list_kernels marks the project env broken ({label})",
                   bool(mine) and mine[0].get("broken") == {"path": str(env_dir / "bin" / "python"), "reason": "missing"}, str(mine))
            # picking it explicitly (the picker's start, its name from the list) fails with the one line
            if mine:
                err, _ = cl.call("start_kernel", {"session_id": sid, "kernel_name": mine[0]["name"]}, timeout=20)
                want = f"kernel '{mine[0]['name']}' cannot start: {env_dir / 'bin' / 'python'} is missing"
                report(f"B10 an explicit start of that env fails with the one line ({label})", err == want, f"{err!r}")
            # and python_path, which the editor passes for a venv it found itself
            err, _ = cl.call("start_kernel", {"session_id": sid, "python_path": str(env_dir / "bin" / "python")}, timeout=20)
            report(f"B10 python_path of it fails with the one line ({label})",
                   err == f"kernel 'venv-python' cannot start: {env_dir / 'bin' / 'python'} is missing", f"{err!r}")
            cl.call("stop_kernel", {"session_id": sid})
            cl.stop()
        # a working env above the broken one is taken
        outer = work / "proj" / ".venv"
        shutil.rmtree(outer)
        _pixi_env_with_kernel(work / ".venv", py)
        _pixi_env_with_kernel(outer, str(work / "removed-base" / "bin" / "python3"))
        nb_path = str(proj / "nb.ipynb")
        cl = Client(env)
        _, res = cl.call("open", {"path": nb_path, "start_kernel": {"auto_venv": True}})
        sid = res["session_id"]
        done = cl.wait_note("kernel_start_done", sid, timeout=40)
        a0 = (((done[1].get("result") if done else None) or {}).get("argv") or [""])[0]
        report("B10 a working env above the broken one is taken", bool(done) and _same_dir(a0, str(work / ".venv" / "bin" / "python")), str(done))
        cl.call("stop_kernel", {"session_id": sid})
        cl.stop()
    finally:
        shutil.rmtree(work, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(rt, ignore_errors=True)


def t_b11_an_interpreter_that_goes_between_the_check_and_the_spawn_says_so_in_one_line():
    # A project env offered with an ipykernel install: its python passes the check at the start, and the
    # install step that comes before the spawn (a script that removes itself when asked to pip install)
    # takes it away, so the spawn is what finds it gone.
    work = Path(tempfile.mkdtemp(prefix="jnv-b11-"))
    root, rt, env = _spec_env(_t9_specs())
    try:
        proj = work / "proj"
        py = proj / ".venv" / "bin" / "python"
        py.parent.mkdir(parents=True)
        py.write_text("#!/bin/sh\ncase \"$1\" in\n  -c) exit 1 ;;\n  -m) if [ \"$2\" = pip ]; then rm -f -- \"$0\"; exit 0; fi ;;\nesac\nexit 0\n")
        py.chmod(0o755)
        nb_path = str(proj / "nb.ipynb")
        json.dump(_nb_with_kernelspec("python3", "python"), open(nb_path, "w"))
        cl = Client(env)
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        _, ks = cl.call("list_kernels", {"dir": str(proj)})
        mine = [k for k in (ks or []) if (k.get("argv") or [""])[0] == str(py)]
        report("B11 the env is listed with an ipykernel install and is not broken (its python is there)",
               bool(mine) and "[installs ipykernel]" in mine[0]["display_name"] and "broken" not in mine[0], str(mine))
        if mine:
            err, r = cl.call("start_kernel", {"session_id": sid, "kernel_name": mine[0]["name"]}, timeout=60)
            report("B11 the install step ran and took the interpreter away", not py.exists(), "")
            report("B11 the start fails with the one line that names the kernel and the path",
                   err == f"kernel '{mine[0]['name']}' cannot start: {py} is missing", f"{err!r}")
        report("B11 no kernel dir or process is left", _wait_no_kernel_dirs(rt, 5) and not _kernel_pids_of(cl.p.pid), str(_kernel_dirs(rt)))
        cl.stop()
    finally:
        shutil.rmtree(work, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)
        shutil.rmtree(rt, ignore_errors=True)


def _launcher_shapes(work, py):
    """Launcher scripts that run by themselves, each named for the form of its `#!` line: {name: (line, spec env)}.
    Each script's body runs the kernel python with the arguments it was given; `work` holds the scripts
    and the directories of the Unicode-space paths (short names: their lines stay under the 128 bytes every
    kernel reads), and the env shapes get a PATH of a directory holding links named jnvpy and jnvpy2."""
    d1, d2 = work / "bin1", work / "bin2"
    d1.mkdir()
    d2.mkdir()
    os.symlink(py, d1 / "jnvpy")
    os.symlink(py, d2 / "jnvpy2")
    deep = work
    while len(f"#!{deep / 'py'}".encode()) < 300:
        deep = deep / ("d" * 40)
    deep.mkdir(parents=True)
    os.symlink(py, deep / "py")
    ideo = work / "我的\u3000环境"
    ideo.mkdir()
    os.symlink(py, ideo / "p")
    nbsp = work / "my\u00a0env"
    nbsp.mkdir()
    os.symlink(py, nbsp / "p")
    path1 = f"{d1}:/usr/bin:/bin"
    shapes = {
        "l-long-abs": (f"#!{deep / 'py'}", {}),
        "l-envS-dq": ('#!/usr/bin/env -S "jnvpy" -u', {"PATH": path1}),
        "l-envS-sq": ("#!/usr/bin/env -S 'jnvpy' -u", {"PATH": path1}),
        "l-envS-dq-mid": ('#!/usr/bin/env -S jnv"py" -u', {"PATH": path1}),
        "l-envS-bs-c": ("#!/usr/bin/env -S jnvpy\\c -u", {"PATH": path1}),
        "l-envS-dollar": ("#!/usr/bin/env -S ${JNVPROG} -u", {"PATH": path1, "JNVPROG": "jnvpy"}),
        "l-env-path-assign": (f"#!/usr/bin/env PATH={d2}:/usr/bin:/bin jnvpy2", {"PATH": path1}),
        "l-envS-path-assign": (f"#!/usr/bin/env -S PATH={d2}:/usr/bin:/bin jnvpy2 -u", {"PATH": path1}),
        "l-ideo-abs": (f"#!{ideo / 'p'}", {}),
        "l-nbsp-abs": (f"#!{nbsp / 'p'}", {}),
        "l-hash-glued": ("#!/usr/bin/env jnvpy#x", {"PATH": path1}),
        # a form no kernel or env reads differently: judged, and found working
        "l-envS-plain": ("#!/usr/bin/env -S jnvpy -u", {"PATH": path1}),
    }
    return shapes


def t_b12_launcher_scripts_that_run_are_listed_and_start():
    # A launcher script whose #! line the check cannot read whole, or that a kernel or env reads
    # another way than the check (a long line, env -S quotes, a backslash or ${VAR}, a PATH
    # assignment, a Unicode space in a path, a '#'), is not judged: it is listed as working, and
    # a start by explicit name is not refused. The forms that are judged keep their marks.
    py = _kernel_python()
    if not py:
        report("B12 JNV_KERNEL_PYTHON is set", False, "run through tests/lib/suite/test_env.sh")
        return
    work = Path(tempfile.mkdtemp(prefix="jnvb12-"))
    root = rt = None
    try:
        shapes = _launcher_shapes(work, py)
        body = f"import os, sys\nos.execv({py!r}, [{py!r}] + sys.argv[1:])\n"
        gone = work / "gone-launch"
        gone.write_text("#!/usr/bin/env -S jnv-b12-no-such-program -u\n" + body)
        gone.chmod(0o755)
        specs, runs = {}, {}
        for name, (line, senv) in shapes.items():
            script = work / name / "launch"
            script.parent.mkdir()
            script.write_bytes(line.encode() + b"\n" + body.encode())
            script.chmod(0o755)
            env = dict(os.environ)
            env.update(senv)
            try:
                r = subprocess.run([str(script), "-c", "print('runs')"], capture_output=True, text=True,
                                   env=env, timeout=30)
                runs[name] = r.returncode == 0 and r.stdout.strip() == "runs"
            except (OSError, subprocess.TimeoutExpired):
                # Linux hands env the rest of a `#!/usr/bin/env PATH=... prog` line as one
                # argument: env takes all of it as the assignment and runs the script again,
                # forever, until the timeout kills it. Such a script does not run by itself here.
                runs[name] = False
            print(f"  B12 {name}: a #! line of {len(line.encode())} bytes; the script "
                  f"{'runs' if runs[name] else 'does not run'} by itself on this host")
            specs[name] = {"argv0": str(script), "display": name, **({"env": senv} if senv else {})}
        specs["l-gone-env"] = {"argv0": str(gone), "display": "gone env", "env": {"PATH": "/usr/bin:/bin"}}
        long_line = len(shapes["l-long-abs"][0].encode())
        report("B12 the long line is 300 to 500 bytes", 300 <= long_line <= 500, str(long_line))
        for name in ("l-ideo-abs", "l-nbsp-abs"):
            n = len(shapes[name][0].encode())
            report(f"B12 the {name} line is under the 128 bytes every kernel reads", n < 128, str(n))
        root, rt, env = _spec_env(specs)
        cl = Client(env)
        err, res = cl.call("list_kernels", {})
        by = {k["name"]: k for k in (res or [])}
        for name in shapes:
            report(f"B12 {name} is listed working", name in by and "broken" not in by[name],
                   f"marked {by[name].get('broken')}" if name in by else "not listed")
        # the guard: a line read whole and the same way by every kernel is still judged
        report("B12 an env script whose program is on no PATH is still marked",
               by.get("l-gone-env", {}).get("broken") == {"path": "jnv-b12-no-such-program", "reason": "not on PATH"},
               str(by.get("l-gone-env", {}).get("broken")))
        # a start by explicit name is not refused, for the scripts that run by themselves on this host
        cl2, nb_path, sid = _t9_open(env, make_test_nb())
        for name in ("l-long-abs", "l-envS-dq", "l-ideo-abs", "l-envS-plain"):
            if not runs[name]:
                print(f"  B12 {name} does not run by itself on this host: only its listing is checked")
                continue
            err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": name}, timeout=40)
            report(f"B12 {name} starts by its name", err is None and (r or {}).get("kernel_name") == name, f"{err} {r}")
            cl2.call("stop_kernel", {"session_id": sid})
        err, r = cl2.call("start_kernel", {"session_id": sid, "kernel_name": "l-gone-env"}, timeout=20)
        report("B12 the marked script still fails with the one line",
               err == "kernel 'l-gone-env' cannot start: jnv-b12-no-such-program was not found on PATH", f"{err!r}")
        cl2.stop()
        os.unlink(nb_path)
        cl.stop()
        # a notebook that names such a kernel starts it by default (the carried start of the open),
        # with nothing replaced, and a cell runs on it
        for name in ("l-long-abs", "l-envS-dq"):
            if not runs[name]:
                continue
            cl3, nb_path, sid = _t9_open(env, _nb_with_kernelspec(name, "python"), {"auto_venv": False})
            done = cl3.wait_note("kernel_start_done", sid, timeout=40)
            res = (done[1].get("result") if done else None) or {}
            report(f"B12 a notebook of the {name} kernel starts it by default, replacing nothing",
                   bool(done) and "error" not in done[1] and res.get("kernel_name") == name and not res.get("replaced"),
                   str(done)[:300])
            report(f"B12 a cell runs on the {name} kernel", _first_stream(cl3, sid)[1] is not None, "")
            cl3.call("stop_kernel", {"session_id": sid})
            cl3.stop()
            os.unlink(nb_path)
    finally:
        for d in (root, rt, work):
            if d is not None:
                shutil.rmtree(d, ignore_errors=True)


def _flooded_notebook(carried):
    """A notebook whose kernel (started by the open when `carried`, else by a
    start_kernel request) floods the cell `flood` with output: (client, sid,
    nb_path, runtime dir, the cell's stream events so far). The backend appends
    each stream event to the cell's one stream output by copying the whole text,
    so the longer the flood runs the slower the event pump gets and the more
    events the kernel has queued behind it."""
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"].append({"cell_type": "code", "id": "flood", "metadata": {}, "execution_count": None, "outputs": [],
                        "source": "import sys\ni = 0\nwhile True:\n    i += 1\n    print('old', i, 'x' * 200000, flush=True)"})
    json.dump(nb, open(nb_path, "w"))
    if carried:
        _, res = cl.call("open", {"path": nb_path, "start_kernel": {"auto_venv": False}})
        sid = res["session_id"]
        cl.wait_note("kernel_ready", sid, timeout=30)
    else:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        cl.call("start_kernel", {"session_id": sid}, timeout=30)
    cl.call("execute", {"session_id": sid, "cell_id": "flood"})

    def streams():
        return [1 for _, e in list(cl.seen) if isinstance(e, list) and e[0] == 2 and e[1] == "cell_event"
                and e[2][0].get("cell_id") == "flood" and (e[2][0].get("event") or {}).get("kind") == "stream"]
    t0 = time.monotonic()
    while time.monotonic() - t0 < 60 and len(streams()) < 300:
        time.sleep(0.05)
    took = time.monotonic() - t0
    # the kernel keeps flooding while the pump (now slow) falls further behind
    time.sleep(2.0)
    return cl, sid, nb_path, rt, len(streams()), took


def _flood_events_after(cl, sid, at, wait=2.0):
    """The flood's cell events that came after the message at `at` in cl.seen."""
    time.sleep(wait)
    return [e for i, (_, e) in enumerate(list(cl.seen)) if at is not None and i > at and isinstance(e, list)
            and e[0] == 2 and e[1] == "cell_event" and e[2][0].get("session_id") == sid
            and e[2][0].get("cell_id") == "flood"]


def _reply_index(cl, msgid):
    return next((i for i, (_, e) in enumerate(list(cl.seen)) if isinstance(e, list) and e[0] == 1 and e[1] == msgid), None)


def t_rb8_starts_sent_together_are_numbered_in_the_order_sent():
    # Two start requests in one write: the one sent last is the newer start,
    # whatever order their tasks run in. A restart takes its start only after
    # its stop, so a start numbered in its task was found older than a restart
    # sent just before it: it failed as replaced and the restart's kernel
    # stayed. Each pair is sent three times.
    rt, env = _runtime_env()
    cl = Client(env)
    nb_path = tmp_nb()
    json.dump(make_test_nb(), open(nb_path, "w"))
    try:
        _, res = cl.call("open", {"path": nb_path})
        sid = res["session_id"]
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=30)
        report("RB8 the first kernel starts", err is None, str(err))
        for first in ("restart_kernel", "start_kernel"):
            for round_ in range(3):
                a_id, b_id = cl.next_id, cl.next_id + 1
                cl.next_id += 2
                frames = b""
                for msgid, method in ((a_id, first), (b_id, "start_kernel")):
                    payload = msgpack.packb([0, msgid, method, [{"session_id": sid}]])
                    frames += struct.pack(">I", len(payload)) + payload
                cl.p.stdin.write(frames)
                cl.p.stdin.flush()
                err_a, r_a = cl.wait_reply(a_id, timeout=40)
                err_b, r_b = cl.wait_reply(b_id, timeout=40)
                kb = (r_b or {}).get("kernel_id")
                report(f"RB8 {first} then start_kernel, round {round_ + 1}: the {first} sent first is the one replaced",
                       r_a is None and "newer" in str(err_a), f"{err_a} {r_a}")
                report(f"RB8 {first} then start_kernel, round {round_ + 1}: the start sent last starts",
                       err_b is None and bool(kb), f"{err_b} {r_b}")
                ready = cl.wait_note("kernel_ready", sid, timeout=30, where=lambda p: p.get("kernel_id") == kb)
                time.sleep(0.3)
                pids = _kernel_pids_of(cl.p.pid)
                report(f"RB8 {first} then start_kernel, round {round_ + 1}: its kernel is the one that runs",
                       ready is not None and len(pids) == 1 and len(_kernel_dirs(rt)) == 1,
                       f"ready={ready} pids={pids} dirs={_kernel_dirs(rt)}")
        err, ev = _first_stream(cl, sid)
        report("RB8 a cell runs on the last kernel", err is None and ev is not None, str(err))
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        cl.stop()
        os.unlink(nb_path)
        shutil.rmtree(rt, ignore_errors=True)


def t_rb4_a_kernel_that_is_replaced_sends_no_cell_event_after_the_replacing_start_answers():
    # A kernel floods its cell with output; a start_kernel replaces it. The
    # replacing start moves the session's kernel generation on before it
    # answers, so no event of the replaced kernel (what it still had queued
    # included) reaches the cell or the frontend after that answer.
    cl, sid, nb_path, rt, n, took = _flooded_notebook(carried=False)
    try:
        report("RB4 the old kernel floods its cell", n >= 300, f"{n} stream events in {took:.1f} s")
        second = cl.request("start_kernel", {"session_id": sid})
        err2, r2 = cl.wait_reply(second, timeout=40)
        report("RB4 the replacing start succeeds", err2 is None and bool((r2 or {}).get("kernel_id")), f"{err2} {r2}")
        late = _flood_events_after(cl, sid, _reply_index(cl, second))
        report("RB4 no event of the replaced kernel follows the answer of the start that replaced it",
               not late and _reply_index(cl, second) is not None, f"{len(late)} events after the answer")
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        cl.stop()
        os.unlink(nb_path)
        shutil.rmtree(rt, ignore_errors=True)


def t_rb7_a_closed_notebook_gets_no_cell_event_from_the_kernel_the_open_started():
    # The same for close: the kernel the open started floods its cell, the
    # notebook is closed; after close answers none of the kernel's queued
    # events reaches the cell or the frontend, and no kernel is left.
    cl, sid, nb_path, rt, n, took = _flooded_notebook(carried=True)
    try:
        report("RB7 the carried kernel floods its cell", n >= 300, f"{n} stream events in {took:.1f} s")
        pids = _kernel_pids_of(cl.p.pid)
        closing = cl.request("close", {"session_id": sid})
        err, _ = cl.wait_reply(closing, timeout=40)
        report("RB7 close answers", err is None, f"{err}")
        late = _flood_events_after(cl, sid, _reply_index(cl, closing))
        report("RB7 no event of the closed notebook's kernel follows the answer of close",
               not late and _reply_index(cl, closing) is not None, f"{len(late)} events after the answer")
        report("RB7 no kernel process is left", not _wait_all_dead(pids, timeout=5), str(pids))
    finally:
        cl.stop()
        os.unlink(nb_path)
        shutil.rmtree(rt, ignore_errors=True)


def t_rb5_the_widget_plumbing_of_a_kernel_the_open_started():
    # What a start installs for widgets (the comm sender, the models' reset) is the
    # same for the kernel the open started as for a start_kernel request's.
    cl = None
    nb_path = tmp_nb()
    nb = make_test_nb()
    nb["cells"] = [
        {"cell_type": "code", "id": "w1", "metadata": {}, "execution_count": None, "outputs": [],
         "source": "import ipywidgets as w\ns = w.IntSlider(value=3, max=10, description='n')\ns"},
        {"cell_type": "code", "id": "w2", "metadata": {}, "execution_count": None, "outputs": [],
         "source": "print(s.value)"},
    ]
    json.dump(nb, open(nb_path, "w"))
    view_mime = "application/vnd.jupyter.widget-view+json"

    def idle(sid, cell):
        return cl.wait_event(lambda e: isinstance(e, list) and e[0] == 2 and e[1] == "cell_event"
                             and e[2][0].get("cell_id") == cell and e[2][0]["event"].get("kind") == "status"
                             and e[2][0]["event"].get("state") == "idle", timeout=30)
    try:
        cl = Client()
        _, res = cl.call("open", {"path": nb_path, "start_kernel": {"auto_venv": False}})
        sid = res["session_id"]
        done = cl.wait_note("kernel_start_done", sid, timeout=60)
        ready = cl.wait_note("kernel_ready", sid, timeout=60)
        report("RB5 the carried start ends and the kernel is ready", bool(done) and "error" not in done[1] and bool(ready),
               f"{done} {ready}")
        cl.events.clear()
        cl.call("execute", {"session_id": sid, "cell_id": "w1"})
        report("RB5 the widget's cell runs", idle(sid, "w1") is not None, "")
        mid = None
        for e in list(cl.events):
            if isinstance(e, list) and e[0] == 2 and e[1] == "cell_event" and e[2][0].get("cell_id") == "w1":
                ev = e[2][0]["event"]
                view = (ev.get("data") or {}).get(view_mime) if ev.get("kind") in ("execute_result", "display_data") else None
                if view:
                    mid = view["model_id"]
        report("RB5 the cell's output is a widget view", mid is not None, "")
        opened = [e for e in list(cl.events) if isinstance(e, list) and e[0] == 2 and e[1] == "widget_event"
                  and e[2][0]["event"].get("kind") == "open" and e[2][0]["event"].get("model_name") == "IntSliderModel"]
        report("RB5 the model opens in the frontend", bool(opened), "")
        err, r = cl.call("widget_update", {"session_id": sid, "model_id": mid, "state": {"value": 42}, "cell_id": "w1"})
        report("RB5 an update is sent to the kernel the open started", err is None and bool((r or {}).get("msg_id")), f"{err} {r}")
        cl.events.clear()
        cl.call("execute", {"session_id": sid, "cell_id": "w2"})
        idle(sid, "w2")
        text = "".join(e[2][0]["event"].get("text", "") for e in list(cl.events)
                       if isinstance(e, list) and e[0] == 2 and e[1] == "cell_event" and e[2][0].get("cell_id") == "w2"
                       and e[2][0]["event"].get("kind") == "stream")
        report("RB5 the kernel clamps 42 to 10", text.strip() == "10", f"printed {text!r}")
        n0 = len(cl.events)
        err, _ = cl.call("start_kernel", {"session_id": sid}, timeout=60)
        report("RB5 a start that replaces that kernel returns", err is None, f"{err}")
        reset = [e for e in list(cl.events)[n0:] if isinstance(e, list) and e[0] == 2 and e[1] == "widget_event"
                 and e[2][0]["event"].get("kind") == "reset"]
        report("RB5 the frontend hears a reset", bool(reset), "")
        _, st = cl.call("widget_state", {"session_id": sid})
        m = next((x for x in (st or {}).get("models", []) if x.get("model_id") == mid), None)
        report("RB5 the slider stays in widget_state, no longer live", m is not None and m.get("live") is False, f"{m}")
        err, _ = cl.call("widget_update", {"session_id": sid, "model_id": mid, "state": {"value": 4}})
        report("RB5 an update to the dead model is refused", err is not None and "not connected" in str(err), f"{err}")
        cl.call("stop_kernel", {"session_id": sid})
    finally:
        if cl:
            cl.stop()
        os.unlink(nb_path)


def t_rb6_a_backend_that_shuts_down_does_not_report_the_kernels_it_stopped_as_exited():
    # SIGTERM: the backend stops its kernels itself, one session after the
    # other (the generation moves on first, the kernel stays in its slot), so
    # the exit watcher of each kernel must say nothing. Three notebooks, so the
    # watchers of the first ones have time to run while the later kernels are
    # stopped.
    cl = Client()
    paths, sids, kpids = [], [], []
    try:
        for _ in range(3):
            path = tmp_nb()
            paths.append(path)
            json.dump(make_test_nb(), open(path, "w"))
            _, res = cl.call("open", {"path": path, "start_kernel": {"auto_venv": False}})
            sids.append(res["session_id"])
        ready = [cl.wait_note("kernel_ready", sid, timeout=60) for sid in sids]
        kpids = _kernel_pids_of(cl.p.pid)
        report("RB6 three kernels run", len(kpids) == 3 and all(ready), f"{kpids} {ready}")
        cl.p.send_signal(signal.SIGTERM)
        try:
            cl.p.wait(timeout=15)
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.5)
        report("RB6 the backend exits on SIGTERM", cl.p.poll() is not None, "still running")
        report("RB6 the kernels are gone", not _wait_all_dead(kpids, timeout=5), str(kpids))
        said = [x for sid in sids for x in _exited_events(cl, sid)]
        report("RB6 no exit of a kernel it stopped itself is reported", not said, str(said))
    finally:
        cl.stop()
        for p in _wait_all_dead(kpids, timeout=1):
            try:
                os.kill(p, 9)
            except OSError:
                pass
        for path in paths:
            os.unlink(path)


TESTS = [
    t_ping, t_list_kernels, t_open_close, t_kernel_lifecycle,
    t_run_cell_streams, t_run_cell_expression, t_run_cell_error,
    t_save_roundtrip, t_image_output, t_execute_result_event_carries_metadata,
    t_image_bin, t_image_text_kept, t_lazy_open, t_skim_open, t_kitty_write,
    t_insert_delete_move, t_silent_execute, t_t14_requests_sent_together_are_all_answered,
    t_executes_keep_their_order,
    t_kernel_killed_on_disconnect, t_kernel_killed_on_sigterm,
    t_kernel_closed_while_starting_is_stopped, t_lsp_child_ends_with_the_backend,
    t_kernel_starting_at_exit_is_stopped,
    t_snapshot_is_lossless, t_restore_session_saves_what_open_saves,
    t_restore_keeps_the_file_form, t_restore_pairs_cells_by_the_place_they_had_in_the_file,
    t_restore_pairs_a_cell_whose_type_changed,
    t_live_save_keeps_every_cell_of_a_file_with_unusable_ids,
    t_restore_reads_only_a_regular_file,
    t_restored_session_runs, t_restore_session_errors, t_restore_session_int_patches,
    t_restore_session_logs_its_timing,
    t_backend_info_comes_first, t_exit_codes_name_the_signal,
    t_exit_while_a_search_walk_is_blocked,
    t_kernel_died_by_itself,
    t_pixi_auto_venv, t_pixi_without_ipykernel, t_pixi_python_path,
    t_b1_open_carries_the_kernel_start,
    t_b2_unresolvable_spec_ends_the_start_with_an_error,
    t_b2b_a_start_that_fails_to_launch_ends_with_one_error_and_no_ready,
    t_b3_close_ends_a_start_in_flight,
    t_b4_start_and_restart_report_a_kernel_id_and_its_ready,
    t_b5_a_newer_start_replaces_one_in_flight,
    t_b5b_a_start_in_flight_ends_when_a_close_or_a_newer_start_comes,
    t_rb1_a_kernel_the_open_started_that_dies_is_reported,
    t_rb2_a_start_that_lost_the_race_leaves_the_newer_kernel_alone,
    t_rb3_the_carried_start_resolves_its_spec_as_the_rpc_start_does,
    t_rb4_a_kernel_that_is_replaced_sends_no_cell_event_after_the_replacing_start_answers,
    t_rb5_the_widget_plumbing_of_a_kernel_the_open_started,
    t_rb6_a_backend_that_shuts_down_does_not_report_the_kernels_it_stopped_as_exited,
    t_rb7_a_closed_notebook_gets_no_cell_event_from_the_kernel_the_open_started,
    t_rb8_starts_sent_together_are_numbered_in_the_order_sent,
    t_b6_a_broken_kernelspec_is_never_chosen_by_default,
    t_b7_an_explicit_broken_kernelspec_fails_with_one_line,
    t_b8_list_kernels_marks_the_broken_specs,
    t_b9_no_working_kernel_names_the_path,
    t_b10_a_project_env_whose_python_dangles_is_not_chosen,
    t_b11_an_interpreter_that_goes_between_the_check_and_the_spawn_says_so_in_one_line,
    t_b12_launcher_scripts_that_run_are_listed_and_start,
]


if __name__ == "__main__":
    print(f"backend integration tests ({len(TESTS)} cases)")
    for t in TESTS:
        try:
            t()
        except Exception as e:
            report(t.__name__, False, f"crash: {e!r}")
    if UNDECIDED:
        print(f"\n{len(UNDECIDED)} timed cases undecided (host busy): " + "; ".join(UNDECIDED))
    print(f"\nbackend: {PASS}/{PASS+FAIL} passed")
    sys.exit(0 if FAIL == 0 else 1)
