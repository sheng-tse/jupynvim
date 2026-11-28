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

    def wait_reply(self, msgid, timeout=10):
        start = time.time()
        while time.time() - start < timeout:
            for ev in self.events:
                if isinstance(ev, list) and ev[0] == 1 and ev[1] == msgid:
                    return ev[2], ev[3]
            time.sleep(0.02)
        return "timeout", None

    def call(self, method, params, timeout=10):
        return self.wait_reply(self.start(method, params), timeout)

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
        b64 = ev[2][0]["event"]["data"]["image/png"]
        ok = isinstance(b64, str) and len(b64) > 100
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


def model_from_snapshot(snap, path, origin=None):
    """The model the editor sends (the keys Lua's to_model builds). `origin`
    maps a cell id to the place the cell had in the file it was read from, as
    the editor remembers it (file_index, 0-based); a cell it does not list is
    one the editor made and carries none."""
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
    report("execute_result, display_data and error outputs come back as written",
           cells.get("c3", {}).get("outputs") == fx["c3"]["outputs"])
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


B64_IMAGE = ("image/png", "image/jpeg", "image/gif")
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
               line is not None and re.search(r"; file form: kept for 6 cells in \d+\.\d ms$", line) is not None,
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
               line is not None and re.search(r"; file form: none in \d+\.\d ms$", line) is not None, str(line))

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


TESTS = [
    t_ping, t_list_kernels, t_open_close, t_kernel_lifecycle,
    t_run_cell_streams, t_run_cell_expression, t_run_cell_error,
    t_save_roundtrip, t_image_output, t_execute_result_event_carries_metadata,
    t_insert_delete_move, t_silent_execute, t_executes_keep_their_order,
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
]


if __name__ == "__main__":
    print(f"backend integration tests ({len(TESTS)} cases)")
    for t in TESTS:
        try:
            t()
        except Exception as e:
            report(t.__name__, False, f"crash: {e!r}")
    print(f"\nbackend: {PASS}/{PASS+FAIL} passed")
    sys.exit(0 if FAIL == 0 else 1)
