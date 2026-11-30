#!/usr/bin/env python3
"""
Stream batches on a real kernel, driven through jupynvim-core's RPC: the
backend sends stream text in batches (16 ms windows, 1 MiB at most), every
other event flushes the batch first so nothing changes its place, and a kernel
that exits has everything it wrote delivered before the exit is reported.

  S1  10,000 one-line prints (print(i, flush=True)): at most
      ceil(D / 16 ms) + 1 + ceil(bytes / 1 MiB) stream notifications, D the
      time from the first to the last of them; the text complete and in order,
      the model holding it as one output, every stream before the idle (B1)
  S2  stdout and stderr interleaved line by line keep their order in the
      events and in the model
  S3  a display between prints keeps its place, in the events and the model
  S4  a clear_output(wait=True) progress loop ends with its last frame
  S5  a kernel that exits while the backend's pump is slow (the test knob
      JUPYNVIM_TEST_PUMP_DELAY_US=300): 20,000 flushed 1 KB lines, a note
      written to fd 2, then os._exit(1): every line and the note arrive, in
      order, before the one exited notice, and the model holds them (G4-194)
  S6  the output an Output widget captures overtakes nothing: the prints
      around a `with out:` keep their order and reach the cell, the captured
      one reaches the widget
  S7  a display, its update, a result and an error keep their place between
      prints, in the events and in the model
  S8  3 MB in 1 KB lines: no notification holds much more than 1 MiB, the
      count stays within the bound and the text is complete and in order

B1 is a timed check, so it follows the plan's load rule: over its limit it
fails only when the 1-minute load average before and after was at most the
CPU count; otherwise it retries (3 tries) and then prints UNDECIDED and
passes. JNV_COALESCE_DECIDE=1 turns UNDECIDED into a failure.

Run by tests/run_all.sh, or alone inside tests/lib/suite/test_env.sh:
  bash -c 'source tests/lib/suite/test_env.sh; python tests/e2e/stream_batches.py'
JUPYNVIM_CORE=<binary> runs another backend build (the pre-feature proof).
"""
import json
import math
import os
import sys
import time
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import backend_integration as bi  # noqa: E402
from backend_integration import Client, tmp_nb  # noqa: E402

if os.environ.get("JUPYNVIM_CORE"):
    bi.CORE = Path(os.environ["JUPYNVIM_CORE"])

PASS, FAIL = 0, 0
WINDOW = 0.016
CAP = 1 << 20
DECIDE = os.environ.get("JNV_COALESCE_DECIDE") == "1"


def report(name, ok, detail=""):
    global PASS, FAIL
    PASS += int(ok)
    FAIL += int(not ok)
    print(f"  {'[PASS]' if ok else '[FAIL]'} {name}{(' -- ' + detail) if detail and not ok else ''}")


def load1():
    try:
        return os.getloadavg()[0]
    except OSError:
        return 0.0


# Beside other sections of a parallel suite (JNV_SECTION_QUIET names a file, given by tests/lib/suite/sections.sh) the
# host is never quiet: a timed check over its limit is not judged there but deferred, and when no check failed the run
# names the deferred checks in that file and ends 0, so the suite runs this again alone, where the load rule decides.
# JNV_COALESCE_FORCE_OVER=1 makes every timed check read as over its limit (the tests of this rule only:
# tests/spec/suite/timed_beside_spec.sh).
QUIET = os.environ.get("JNV_SECTION_QUIET", "")
FORCE_OVER = os.environ.get("JNV_COALESCE_FORCE_OVER") == "1"
DEFERRED = []


def defer(name, detail):
    DEFERRED.append(name)
    print(f"  [DEFERRED] {name} -- over its limit beside other sections (run again alone): {detail}", flush=True)


def deferred_end():
    """True when the run ends 0 for a run again alone: no check failed and some were deferred (the line is written)."""
    if FAIL or not DEFERRED:
        return False
    with open(QUIET, "w") as f:
        f.write(f"{len(DEFERRED)} timing check(s) over their limit beside other sections: {'; '.join(DEFERRED)}\n")
    print(f"\n{len(DEFERRED)} timing check(s) deferred: the suite runs this again alone", flush=True)
    return True


class TimedClient(Client):
    """A Client that notes when each message arrived (self.at[i] for
    self.events[i], on the reader thread, as soon as it is read)."""

    def __init__(self):
        self.at = []
        super().__init__()

    def _read_loop(self):
        import struct

        fd = self.p.stdout.fileno()
        while not self._stop:
            try:
                hdr = b""
                while len(hdr) < 4:
                    chunk = os.read(fd, 4 - len(hdr))
                    if not chunk:
                        return
                    hdr += chunk
                (n,) = struct.unpack(">I", hdr)
                payload = bytearray()
                while len(payload) < n:
                    chunk = os.read(fd, min(n - len(payload), 1 << 20))
                    if not chunk:
                        return
                    payload += chunk
                at = time.monotonic()
                msg = bi.msgpack.unpackb(bytes(payload), raw=False)
                self.at.append(at)
                self.events.append(msg)
            except OSError:
                return


class Nb:
    """One notebook with one code cell `c` and its own kernel."""

    def __init__(self, source, env=None):
        saved = {}
        for k, v in (env or {}).items():
            saved[k] = os.environ.get(k)
            os.environ[k] = v
        try:
            self.cl = TimedClient()
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        self.path = tmp_nb()
        nb = {
            "cells": [{"cell_type": "code", "id": "c", "metadata": {}, "source": source,
                       "execution_count": None, "outputs": []}],
            "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
            "nbformat": 4, "nbformat_minor": 5,
        }
        with open(self.path, "w") as f:
            json.dump(nb, f)
        _, res = self.cl.call("open", {"path": self.path})
        self.sid = res["session_id"]
        err, _ = self.cl.call("start_kernel", {"session_id": self.sid}, timeout=60)
        if err is not None:
            raise RuntimeError(f"start_kernel: {err}")

    def run(self, mark=None):
        """Runs the cell; returns the index of the first event after the
        request."""
        n0 = len(self.cl.events)
        err, _ = self.cl.call("execute", {"session_id": self.sid, "cell_id": "c"}, timeout=30)
        if err is not None:
            raise RuntimeError(f"execute: {err}")
        return n0

    def wait_idle(self, n0, timeout=120):
        """Index of the cell's idle after n0, or None."""
        deadline = time.time() + timeout
        i = n0
        while time.time() < deadline:
            evs = self.cl.events
            while i < len(evs):
                e = evs[i]
                if is_cell_event(e) and e[2][0]["event"].get("kind") == "status" and e[2][0]["event"].get("state") == "idle":
                    return i
                i += 1
            time.sleep(0.02)
        return None

    def snapshot_outputs(self):
        err, snap = self.cl.call("snapshot", {"session_id": self.sid})
        cell = next((c for c in (snap or {}).get("cells", []) if c["id"] == "c"), {})
        return cell.get("outputs", [])

    def close(self):
        try:
            self.cl.call("stop_kernel", {"session_id": self.sid})
        finally:
            self.cl.stop()
            try:
                os.unlink(self.path)
            except OSError:
                pass


def is_cell_event(e):
    return isinstance(e, list) and len(e) > 2 and e[0] == 2 and e[1] == "cell_event" and e[2][0].get("cell_id") == "c"


def cell_events(cl, lo, hi=None):
    """(index, arrival, event) for the cell's events in cl.events[lo:hi]."""
    hi = len(cl.events) if hi is None else hi
    return [(i, cl.at[i], cl.events[i][2][0]["event"]) for i in range(lo, min(hi, len(cl.at))) if is_cell_event(cl.events[i])]


def streams(evs, name=None):
    return [(i, at, ev) for (i, at, ev) in evs if ev.get("kind") == "stream" and (name is None or ev["name"] == name)]


def lines_of(outputs):
    return [(o.get("name"), o.get("text")) for o in outputs if o.get("output_type") == "stream"]


# ── S1 ───────────────────────────────────────────────────────────────────
def s1_once(nb):
    n0 = nb.run()
    idle = nb.wait_idle(n0)
    if idle is None:
        return False, "no idle within 120 s", None
    evs = cell_events(nb.cl, n0, idle + 1)
    st = streams(evs)
    text = "".join(ev["text"] for _, _, ev in st)
    want = "".join(f"{i}\n" for i in range(10000))
    if text != want:
        return False, f"the text is not the 10,000 lines in order ({len(text)} of {len(want)} bytes, {len(st)} notifications)", None
    if any(i > idle for i, _, _ in st):
        return False, "a stream came after the idle", None
    d = st[-1][1] - st[0][1]
    limit = math.ceil(d / WINDOW) + 1 + math.ceil(len(text.encode()) / CAP)
    return len(st) <= limit, f"{len(st)} stream notifications for D={d * 1000:.0f} ms, limit {limit}", (len(st), limit, d)


def s1():
    nb = Nb("for i in range(10000):\n    print(i, flush=True)")
    try:
        verdict = None
        for attempt in range(3):
            l0 = load1()
            ok, detail, _ = s1_once(nb)
            if FORCE_OVER and ok:
                ok, detail = False, "over its limit (JNV_COALESCE_FORCE_OVER=1): " + detail
            l1 = load1()
            cpus = os.cpu_count() or 1
            if ok:
                verdict = (True, detail)
                break
            if "limit" in detail and bool(QUIET):
                verdict = ("defer", detail + f" (load {l0:.1f}/{l1:.1f} on {cpus} CPUs)")
                break
            if "limit" not in detail or max(l0, l1) <= cpus:
                verdict = (False, detail)
                break
            print(f"    attempt {attempt + 1}: {detail} at load {l0:.1f}/{l1:.1f} on {cpus} CPUs, trying again")
            verdict = (None, detail + f" (load {l0:.1f}/{l1:.1f} on {cpus} CPUs)")
        if verdict[0] is None:
            print(f"    UNDECIDED {verdict[1]}")
            verdict = (not DECIDE, "UNDECIDED: " + verdict[1])
        if verdict[0] == "defer":
            defer("S1 10,000 flushed prints: batches within the bound", verdict[1])
        else:
            report("S1 10,000 flushed prints: batches within ceil(D/16 ms)+1+ceil(bytes/1 MiB), text complete and in order, every stream before the idle",
                   verdict[0], verdict[1])
        print(f"    S1 measured: {verdict[1]} (load {load1():.1f} on {os.cpu_count()} CPUs)")
        outs = lines_of(nb.snapshot_outputs())
        want = "".join(f"{i}\n" for i in range(10000))
        report("S1 the model holds the 10,000 lines as one stdout output", outs == [("stdout", want)],
               f"{len(outs)} outputs, {sum(len(t or '') for _, t in outs)} bytes")
    finally:
        nb.close()


# ── S2 ───────────────────────────────────────────────────────────────────
def s2():
    nb = Nb("import sys\nfor i in range(300):\n    print(i, flush=True)\n    print(i, file=sys.stderr, flush=True)")
    try:
        n0 = nb.run()
        idle = nb.wait_idle(n0, 60)
        evs = streams(cell_events(nb.cl, n0, (idle or len(nb.cl.events)) + 1))
        want = []
        for i in range(300):
            want += [("stdout", f"{i}\n"), ("stderr", f"{i}\n")]
        # events: a run of one name is one or more events; compare the text per run
        got = []
        for _, _, ev in evs:
            if got and got[-1][0] == ev["name"]:
                got[-1] = (ev["name"], got[-1][1] + ev["text"])
            else:
                got.append((ev["name"], ev["text"]))
        report("S2 stdout and stderr interleaved arrive in their order", idle is not None and got == want,
               f"idle={idle} {len(got)} runs, first difference {next(((g, w) for g, w in zip(got, want) if g != w), None)}")
        outs = lines_of(nb.snapshot_outputs())
        report("S2 the model holds them as the kernel wrote them", outs == want, f"{len(outs)} outputs of {len(want)}")
    finally:
        nb.close()


# ── S3 ───────────────────────────────────────────────────────────────────
def s3():
    nb = Nb("for i in range(300):\n    print(f'a{i}', flush=True)\n    if i % 50 == 49:\n"
            "        display({'text/plain': f'd{i}'}, raw=True)\nprint('end', flush=True)")
    try:
        n0 = nb.run()
        idle = nb.wait_idle(n0, 60)
        evs = cell_events(nb.cl, n0, (idle or len(nb.cl.events)) + 1)
        got, text = [], ""
        for _, _, ev in evs:
            if ev.get("kind") == "stream":
                text += ev["text"]
            elif ev.get("kind") == "display_data":
                got.append(("stream", text))
                got.append(("display", ev["data"]["text/plain"]))
                text = ""
        got.append(("stream", text))
        want, buf = [], ""
        for i in range(300):
            buf += f"a{i}\n"
            if i % 50 == 49:
                want += [("stream", buf), ("display", f"d{i}")]
                buf = ""
        want.append(("stream", buf + "end\n"))
        report("S3 a display between prints keeps its place in the events", idle is not None and got == want,
               f"idle={idle} got {[(k, len(v)) for k, v in got]}")
        outs = nb.snapshot_outputs()
        shape = [("stream", o["text"]) if o["output_type"] == "stream" else ("display", o["data"]["text/plain"]) for o in outs]
        report("S3 and in the model", shape == want, f"{len(outs)} outputs")
    finally:
        nb.close()


# ── S4 ───────────────────────────────────────────────────────────────────
def s4():
    nb = Nb("import time\nfrom IPython.display import clear_output\nfor i in range(200):\n"
            "    clear_output(wait=True)\n    print(f'frame {i}', flush=True)\n    time.sleep(0.002)")
    try:
        n0 = nb.run()
        idle = nb.wait_idle(n0, 60)
        evs = cell_events(nb.cl, n0, (idle or len(nb.cl.events)) + 1)
        # replay the events as the frontend does
        outs, pending = [], False
        for _, _, ev in evs:
            k = ev.get("kind")
            if k == "clear_output":
                if ev["wait"]:
                    pending = True
                else:
                    outs = []
            elif k == "stream":
                if ev.get("clear_first"):
                    outs = []
                pending = False
                if outs and outs[-1][0] == ev["name"]:
                    outs[-1] = (ev["name"], outs[-1][1] + ev["text"])
                else:
                    outs.append((ev["name"], ev["text"]))
        report("S4 a clear_output(wait=True) loop ends with its last frame in the events",
               idle is not None and outs == [("stdout", "frame 199\n")], f"idle={idle} replay {outs[:3]}")
        model = lines_of(nb.snapshot_outputs())
        report("S4 and in the model", model == [("stdout", "frame 199\n")], f"{model[:3]}")
    finally:
        nb.close()


# ── S5 ───────────────────────────────────────────────────────────────────
def exited_of(e, sid):
    return (isinstance(e, list) and len(e) > 2 and e[0] == 2 and e[1] == "kernel_event"
            and e[2][0].get("session_id") == sid and (e[2][0].get("event") or {}).get("kind") == "exited")


def s5():
    code = ("import os, time\nfor i in range(20000):\n    print(f'{i:06d} ' + 'x' * 1000, flush=True)\n"
            "os.write(2, b'crash note\\n')\ntime.sleep(0.5)\nos._exit(1)")
    nb = Nb(code, env={"JUPYNVIM_TEST_PUMP_DELAY_US": "300"})
    try:
        t_run = time.monotonic()
        n0 = nb.run()
        deadline = time.time() + 300
        at = None
        i = n0
        while time.time() < deadline and at is None:
            evs = nb.cl.events
            while i < len(evs):
                if exited_of(evs[i], nb.sid):
                    at = i
                    break
                i += 1
            if at is None:
                time.sleep(0.2)
        time.sleep(1.0)
        evs = nb.cl.events
        exits = [j for j in range(n0, len(evs)) if exited_of(evs[j], nb.sid)]
        report("S5 the exit is reported once", len(exits) == 1, f"exited notices at {exits}")
        # the scenario is real: 20,000 events at 300 us each is 6 s of pump work at least, and the kernel is long
        # gone by then (the knob took effect and the marker met a pump with events still queued)
        took = nb.cl.at[exits[0]] - t_run if exits else 0.0
        report("S5 the pump was slower than the kernel (at least 6 s of pump work)", took >= 6.0, f"the exit notice came {took:.1f} s after the run")
        lines = [(j, evs[j][2][0]["event"]) for j in range(n0, len(evs)) if is_cell_event(evs[j])
                 and evs[j][2][0]["event"].get("kind") == "stream"]
        out = "".join(ev["text"] for _, ev in lines if ev["name"] == "stdout")
        err = "".join(ev["text"] for _, ev in lines if ev["name"] == "stderr")
        want = "".join(f"{i:06d} " + "x" * 1000 + "\n" for i in range(20000))
        n_lines = out.count("\n")
        report("S5 every printed line arrived, in order", out == want, f"{n_lines} of 20000 lines, {len(out)} of {len(want)} bytes")
        # ipykernel 6 and later copy what a process writes to its fds to the real pipe as well, which the backend
        # forwards again (a known fault of the pipe forwarding, not of the batches): one copy or two of the note
        report("S5 and the crash note", err in ("crash note\n", "crash note\n" * 2), f"stderr text {err!r}")
        after = [j for j, _ in lines if exits and j > exits[0]]
        report("S5 all of it before the exited notice", exits and not after, f"{len(after)} stream events after the notice")
        last = lines[-1][1] if lines else {}
        report("S5 the note is the last thing the kernel wrote", last.get("name") == "stderr" and last.get("text", "").endswith("crash note\n"),
               f"last stream {last.get('name')} {str(last.get('text'))[-20:]!r}")
        outs = lines_of(nb.snapshot_outputs())
        report("S5 the model holds the lines and the note", s5_model_holds(outs, want, err),
               f"{[(n, len(t or '')) for n, t in outs]}")
    finally:
        nb.close()


def s5_model_holds(outs, want, err):
    """Does the model hold every printed line and the note (S5)? With two copies of the note, the raw-fd one (known
    issue 73: ipykernel 6 and later copy what a process writes to its fds to the real pipe, which the backend forwards
    again, attributed to the running execute) has no place in iopub's order: it can reach the event channel before the
    iopub stdout of the last printed line, which then stands in an output of its own after it (H0946; the round 4
    ubuntu run held [stdout 20158992 bytes, stderr 11, stdout 1008, stderr 11]). Without that copy the model is the
    lines and the note, as with one copy."""
    note = "crash note\n"
    if outs == [("stdout", want), ("stderr", err)]:
        return True
    if err != note * 2:
        return False
    for k, (name, text) in enumerate(outs[:-1]):
        if name == "stderr" and text == note:
            merged = []
            for o in outs[:k] + outs[k + 1:]:
                if merged and merged[-1][0] == o[0]:
                    merged[-1] = (o[0], merged[-1][1] + o[1])
                else:
                    merged.append(o)
            return merged == [("stdout", want), ("stderr", note)]
    return False


# ── S6 ───────────────────────────────────────────────────────────────────
def s6():
    nb = Nb("import ipywidgets as w\nfrom IPython.display import display\nout = w.Output()\ndisplay(out)\n"
            "print('before', flush=True)\nwith out:\n    print('inside', flush=True)\nprint('after', flush=True)")
    try:
        n0 = nb.run()
        idle = nb.wait_idle(n0, 60)
        time.sleep(0.5)
        evs = cell_events(nb.cl, n0, len(nb.cl.events))
        text = "".join(ev["text"] for _, _, ev in streams(evs))
        report("S6 the prints around a captured print reach the cell in order, the captured one does not",
               idle is not None and text == "before\nafter\n", f"idle={idle} cell stream text {text!r}")
        widget = [e for e in nb.cl.events[n0:] if isinstance(e, list) and len(e) > 2 and e[0] == 2 and e[1] == "widget_event"]
        sawin = any("inside" in json.dumps(w[2][0], default=str) for w in widget)
        report("S6 the captured print reaches the Output widget", sawin, f"{len(widget)} widget events")
        outs = lines_of(nb.snapshot_outputs())
        report("S6 the model holds the cell's own prints as one output", outs == [("stdout", "before\nafter\n")], f"{outs}")
    finally:
        nb.close()


# ── S7 ───────────────────────────────────────────────────────────────────
def s7():
    base = ("print('p1', flush=True)\n"
            "h = display({'text/plain': 'v1'}, raw=True, display_id='d1')\n"
            "print('p2', flush=True)\n"
            "h.update({'text/plain': 'v2'}, raw=True)\n"
            "print('p3', flush=True)\n")
    nb = Nb(base + "42")
    try:
        for last, result_kind in (("42", "execute_result"), ("raise ValueError('boom')", "error")):
            err, _ = nb.cl.call("update_cell_source", {"session_id": nb.sid, "cell_id": "c", "source": base + last})
            n0 = nb.run()
            idle = nb.wait_idle(n0, 60)
            evs = cell_events(nb.cl, n0, (idle or len(nb.cl.events)) + 1)
            got = []
            for _, _, ev in evs:
                k = ev.get("kind")
                if k == "stream":
                    got.append(("stream", ev["text"]))
                elif k == "display_data":
                    got.append(("display_data", ev["data"]["text/plain"]))
                elif k == "update_display_data":
                    got.append(("update", ev["data"]["text/plain"]))
                elif k in ("execute_result", "error"):
                    got.append((k, ""))
            want = [("stream", "p1\n"), ("display_data", "v1"), ("stream", "p2\n"), ("update", "v2"),
                    ("stream", "p3\n"), (result_kind, "")]
            report(f"S7 a display, its update and a {result_kind} keep their place between prints, in the events",
                   idle is not None and err is None and got == want, f"idle={idle} got {got}")
            outs = nb.snapshot_outputs()
            shape = []
            for o in outs:
                t = o["output_type"]
                shape.append((t, o["text"]) if t == "stream" else (t, (o.get("data") or {}).get("text/plain", "")))
            want_model = [("stream", "p1\n"), ("display_data", "v2"), ("stream", "p2\np3\n"),
                          (result_kind, "42" if result_kind == "execute_result" else "")]
            report(f"S7 and in the model ({result_kind})", shape == want_model, f"{shape}")
    finally:
        nb.close()


# ── S8 ───────────────────────────────────────────────────────────────────
def s8():
    line = "x" * 1199
    nb = Nb(f"line = 'x' * 1199\nfor i in range(2500):\n    print(line, flush=True)")
    try:
        n0 = nb.run()
        idle = nb.wait_idle(n0, 120)
        evs = streams(cell_events(nb.cl, n0, (idle or len(nb.cl.events)) + 1))
        sizes = [len(ev["text"].encode()) for _, _, ev in evs]
        text = "".join(ev["text"] for _, _, ev in evs)
        report("S8 3 MB in 1.2 KB lines: the text is complete and in order", idle is not None and text == (line + "\n") * 2500,
               f"idle={idle} {len(text)} bytes in {len(sizes)} notifications")
        report("S8 no notification holds more than 1 MiB and one line", max(sizes or [0]) <= CAP + 1300,
               f"largest {max(sizes or [0])} bytes")
        d = evs[-1][1] - evs[0][1] if evs else 0
        limit = math.ceil(d / WINDOW) + 1 + math.ceil(len(text.encode()) / CAP)
        # the load rule: a count over the limit decides only at a load within the CPU count
        over = len(evs) > limit or FORCE_OVER
        busy = max(load1(), 0.0) > (os.cpu_count() or 1)
        if over and bool(QUIET):
            defer("S8 the count stays within the bound", f"{len(evs)} notifications for D={d * 1000:.0f} ms, limit {limit}")
        else:
            report("S8 and the count stays within ceil(D/16 ms)+1+ceil(bytes/1 MiB)", (not over) or (busy and not DECIDE),
                   f"{len(evs)} notifications for D={d * 1000:.0f} ms, limit {limit}, load {load1():.1f}")
    finally:
        nb.close()


TESTS = [s1, s2, s3, s4, s5, s6, s7, s8]

if __name__ == "__main__":
    print(f"stream batches ({len(TESTS)} cases)")
    only = set(sys.argv[1:])
    for t in TESTS:
        if only and t.__name__ not in only:
            continue
        t0 = time.time()
        try:
            t()
        except Exception as e:  # noqa: BLE001
            report(t.__name__, False, f"crash: {e!r}")
        print(f"    ({t.__name__} took {time.time() - t0:.1f} s)")
    print(f"\nstream batches: {PASS}/{PASS + FAIL} passed")
    if deferred_end():
        sys.exit(0)
    sys.exit(0 if FAIL == 0 else 1)
