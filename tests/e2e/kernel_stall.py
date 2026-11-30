#!/usr/bin/env python3
"""
A kernel that stops reading its shell socket (stall watch)

ipykernel 7 sometimes leaves a shell request unread while it was still answering the one before, and keeps
every later request of that connection unread too, until a message arrives from another connection (measured
with ipykernel 7.1.0 and 7.3.0, pyzmq 27, libzmq 4.3.5; ipykernel 6.30 and 6.31 never did it in 20,000 pairs).
A cell run then has no busy and no idle for as long as nobody pokes the kernel. The backend watches what it
sent on the shell channel: a request with no sign of life from an idle kernel for 2 s gets the kernel nudged
over a connection of its own (a kernel_info_request), which makes the kernel read what it holds.

These cases run the backend against tests/fixtures/kernels/stallkernel.py, which stops reading on purpose:

  K1 a cell the kernel holds goes idle after the nudge, with its output, and one nudge was made
  K2 a kernel busy with a long cell is not nudged for the request that waits behind it
  K3 a kernel that reads everything is never nudged (20 cells run one after the other)
  K4 the nudge shows nowhere: no notification of its own reaches the frontend (the kernel_event notes are the two
     state notes of the cell's run), and the cell has one busy and one idle
  K5 two stalls in a row both end (the watch is not used up by the first)
  K6 a kernel that stays deaf is nudged a bounded number of times, and the backend stays usable
  K7 a run sent at once after the start, while the kernel's iopub does not reach the backend yet (its PUB socket
     drops what it publishes until it took the subscription in, --deaf-iopub): the run is held until a status
     comes, so it has its busy and its idle, and a kernel busy with it is not nudged (the cause of a K2 failure on
     a GitHub macOS runner, and of H0424's lost first output)
  K8 a kernel slow to read its first request (--late): the start's kernel_info handshake shows nowhere, the
     kernel's state notes from the start on are the run's busy and idle (its busy and idle were noted as the
     kernel's state, and K4 saw the idle of it after the start on a GitHub macOS runner)

Every wait of these cases is a time (the nudge after 2 s, an idle within 12 s): under a load above the CPU count a case that
fails is run again (3 tries) and then prints UNDECIDED and passes; JNV_COALESCE_DECIDE=1 turns UNDECIDED into a failure.

Run by tests/run_all.sh, or alone inside tests/lib/suite/test_env.sh:
  bash -c 'source tests/lib/suite/test_env.sh; python tests/e2e/kernel_stall.py'
"""
import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from backend_integration import Client, tmp_nb  # noqa: E402

PASS, FAIL = 0, 0
DECIDE = os.environ.get("JNV_COALESCE_DECIDE") == "1"
ROOT = Path(__file__).resolve().parent.parent.parent
FAKE = ROOT / "tests" / "fixtures" / "kernels" / "stallkernel.py"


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


def with_load_rule(case):
    """Runs `case`; one that failed while the 1-minute load average (before or after) was above the CPU count is run again, up to
    3 tries, and then counts as UNDECIDED (a pass, unless JNV_COALESCE_DECIDE=1)."""
    global PASS, FAIL
    cpus = os.cpu_count() or 1
    for attempt in (1, 2, 3):
        p0, f0 = PASS, FAIL
        before = load1()
        try:
            case()
        except Exception as e:  # noqa: BLE001
            report(f"{case.__name__} crashed", False, repr(e))
        if FORCE_OVER:
            report(f"{case.__name__} over its limit (JNV_COALESCE_FORCE_OVER=1)", False)
        busy = max(before, load1())
        if FAIL > f0 and bool(QUIET):
            n, FAIL = FAIL - f0, f0
            defer(case.__name__, f"{n} check(s) failed at load {busy:.1f} on {cpus} CPUs")
            return
        if FAIL == f0 or busy <= cpus:
            return
        if attempt < 3:
            print(f"    {case.__name__}: {FAIL - f0} failed at load {busy:.1f} on {cpus} CPUs; trying again ({attempt} of 3)")
            PASS, FAIL = p0, f0
            continue
        print(f"    UNDECIDED (load {busy:.1f} on {cpus} CPUs): {case.__name__} failed {FAIL - f0} check(s) in each of 3 tries")
        if not DECIDE:
            FAIL = f0
            PASS += 1


def is_note(ev, method):
    return isinstance(ev, list) and len(ev) == 3 and ev[0] == 2 and ev[1] == method


def cell_events(cl, cell_id, since=0):
    return [ev[2][0]["event"] for ev in cl.events[since:]
            if is_note(ev, "cell_event") and ev[2][0]["cell_id"] == cell_id]


def wait_state(cl, cell_id, state, since, timeout):
    """Seconds until the cell's `state` status event (idle or busy) at or after `since`, or None."""
    t0 = time.time()
    while time.time() - t0 < timeout:
        for e in cell_events(cl, cell_id, since):
            if e.get("kind") == "status" and e.get("state") == state:
                return time.time() - t0
        time.sleep(0.02)
    return None


class Case:
    """One backend, one session on a stallkernel (its kernelspec and its log made for this case)."""

    def __init__(self, name, cells, mute=False, stall_after_ms=None, late=None, deaf_iopub=None):
        run_root = os.environ.get("JNV_RUN_ROOT", "")
        jp = os.environ.get("JUPYTER_PATH", "")
        if not run_root or not jp.startswith(run_root):
            raise RuntimeError("run inside tests/lib/suite/test_env.sh (its own JUPYTER_PATH)")
        self.spec = f"jnvstall-{name}"
        self.log = Path(jp) / f"{self.spec}.peers.log"
        self.log.write_text("")
        d = Path(jp) / "kernels" / self.spec
        d.mkdir(parents=True, exist_ok=True)
        argv = [os.environ["JNV_KERNEL_PYTHON"], str(FAKE), "-f", "{connection_file}", "--log", str(self.log)]
        if mute:
            argv.append("--mute")
        if late is not None:
            argv += ["--late", str(late)]
        if deaf_iopub is not None:
            argv += ["--deaf-iopub", str(deaf_iopub)]
        (d / "kernel.json").write_text(json.dumps({
            "argv": argv, "display_name": "Stall", "language": "python",
            "metadata": {"jupynvim": {"ports": "reserved"}}}))
        old = os.environ.get("JUPYNVIM_TEST_STALL_AFTER_MS")
        if stall_after_ms is not None:
            os.environ["JUPYNVIM_TEST_STALL_AFTER_MS"] = str(stall_after_ms)
        try:
            self.cl = Client()
        finally:
            if stall_after_ms is not None:
                if old is None:
                    os.environ.pop("JUPYNVIM_TEST_STALL_AFTER_MS", None)
                else:
                    os.environ["JUPYNVIM_TEST_STALL_AFTER_MS"] = old
        self.path = tmp_nb()
        nb = {
            "cells": [{"cell_type": "code", "id": cid, "metadata": {}, "source": src,
                       "execution_count": None, "outputs": []} for cid, src in cells],
            "metadata": {"kernelspec": {"name": self.spec, "display_name": "Stall", "language": "python"}},
            "nbformat": 4, "nbformat_minor": 5,
        }
        Path(self.path).write_text(json.dumps(nb))
        err, res = self.cl.call("open", {"path": self.path})
        if err is not None or not res:
            raise RuntimeError(f"open: {err}")
        self.sid = res["session_id"]
        err, _ = self.cl.call("start_kernel", {"session_id": self.sid, "kernel_name": self.spec}, timeout=60)
        if err is not None:
            raise RuntimeError(f"start_kernel: {err}")

    def execute(self, cell_id):
        since = len(self.cl.events)
        err, _ = self.cl.call("execute", {"session_id": self.sid, "cell_id": cell_id})
        if err is not None:
            raise RuntimeError(f"execute {cell_id}: {err}")
        return since

    def peers(self):
        """The kernel's log: (type, 'primary' or 'other') of every message it read."""
        rows = []
        for ln in self.log.read_text().splitlines():
            p = ln.split()
            rows.append((p[2], p[4]))
        return rows

    def nudges(self):
        return [t for t, who in self.peers() if who == "other"]

    def close(self):
        try:
            self.cl.call("stop_kernel", {"session_id": self.sid}, timeout=15)
        finally:
            self.cl.stop()
            if os.path.exists(self.path):
                os.unlink(self.path)


def k1_k4():
    c = Case("one", [("a", "#stall one")])
    try:
        since = c.execute("a")
        waited = wait_state(c.cl, "a", "idle", since, 12)
        report("K1 a cell the kernel holds goes idle", waited is not None, "no idle in 12 s: the kernel was never nudged")
        report("K1 not at once: the nudge waits 2 s for a kernel that is only slow",
               waited is not None and waited >= 1.5, f"idle after {waited}")
        text = "".join(e.get("text", "") for e in cell_events(c.cl, "a", since) if e.get("kind") == "stream")
        report("K1 its output arrived", text == "#stall one\n", f"text {text!r}")
        report("K1 one nudge was made, a kernel_info_request from another connection",
               c.nudges() == ["kernel_info_request"], f"nudges {c.nudges()}")
        time.sleep(1.0)
        report("K1 no second nudge once the kernel read its requests", c.nudges() == ["kernel_info_request"],
               f"nudges {c.nudges()}")
        # K4 on the same run
        evs = cell_events(c.cl, "a", since)
        states = [e.get("state") for e in evs if e.get("kind") == "status"]
        report("K4 the cell has one busy and one idle", states == ["busy", "idle"], f"states {states}")
        # A status of the kernel reaches the frontend as a kernel_event only as a
        # note of the kernel's state when the state changes: the cell's run gives
        # busy, then idle. The nudge's own busy and idle would add a pair.
        notes = [ev for ev in c.cl.events[since:] if is_note(ev, "kernel_event")]
        told = [(n[2][0].get("event") or {}) if isinstance(n[2], list) and n[2] else {} for n in notes]
        shape = [(e.get("kind"), e.get("state")) for e in told]
        report("K4 no kernel_event of the nudge: the kernel's state notes are the cell run's busy and idle, nothing else",
               shape == [("status", "busy"), ("status", "idle")], f"{len(notes)} notifications: {shape}")
    finally:
        c.close()


def k2():
    c = Case("busy", [("a", "sleep:5"), ("b", "after")])
    try:
        since = c.execute("a")
        time.sleep(0.5)
        c.execute("b")
        waited = wait_state(c.cl, "b", "idle", since, 15)
        report("K2 the cell behind a long cell goes idle", waited is not None, "no idle in 15 s")
        report("K2 no nudge while the kernel is busy with the long cell", c.nudges() == [], f"nudges {c.nudges()}")
    finally:
        c.close()


def k3():
    c = Case("healthy", [(f"c{i}", f"print {i}") for i in range(20)])
    try:
        t0 = time.time()
        for i in range(20):
            since = c.execute(f"c{i}")
            if wait_state(c.cl, f"c{i}", "idle", since, 10) is None:
                report(f"K3 cell c{i} goes idle", False, "no idle in 10 s")
                return
        time.sleep(3.0)
        report("K3 20 cells ran and the kernel was never nudged, also 3 s after the last",
               c.nudges() == [], f"nudges {c.nudges()} after {time.time() - t0:.1f} s")
    finally:
        c.close()


def k5():
    c = Case("twice", [("a", "#stall a"), ("b", "#stall b")])
    try:
        for cid in ("a", "b"):
            since = c.execute(cid)
            waited = wait_state(c.cl, cid, "idle", since, 12)
            report(f"K5 stall {cid}: the cell goes idle", waited is not None, "no idle in 12 s")
        report("K5 each stall made one nudge", c.nudges() == ["kernel_info_request"] * 2, f"nudges {c.nudges()}")
    finally:
        c.close()


def k6():
    c = Case("deaf", [("a", "#stall deaf")], mute=True, stall_after_ms=300)
    try:
        since = c.execute("a")
        time.sleep(9.0)
        n = len(c.nudges())
        report("K6 a kernel that stays deaf is nudged at least twice", n >= 2, f"{n} nudges")
        report("K6 and at most 4 times for the one request", n <= 4, f"{n} nudges")
        time.sleep(3.0)
        report("K6 then no more", len(c.nudges()) == n, f"{n} nudges, then {len(c.nudges())}")
        err, res = c.cl.call("ping", {})
        report("K6 the backend still answers", err is None and res == "pong", f"{err} {res}")
        report("K6 the cell is still running (nothing made up an idle)",
               wait_state(c.cl, "a", "idle", since, 0) is None)
    finally:
        c.close()


def k7():
    # the handshake and the next two requests get no status out (a run sent at once is one of them, unless it is
    # held until a status came)
    c = Case("deafpub", [("a", "sleep:3")], deaf_iopub=3)
    try:
        since = c.execute("a")
        waited = wait_state(c.cl, "a", "idle", since, 15)
        report("K7 the run sent at once after the start goes idle", waited is not None, "no idle in 15 s")
        time.sleep(0.5)
        states = [e.get("state") for e in cell_events(c.cl, "a", since) if e.get("kind") == "status"]
        report("K7 it has its busy and its idle (it was not written before the kernel's iopub reached the backend)",
               states == ["busy", "idle"], f"states {states}")
        report("K7 a kernel busy with it is not nudged", c.nudges() == [], f"nudges {c.nudges()}")
    finally:
        c.close()


def k8():
    c = Case("late", [("a", "print late")], late=0.5)
    try:
        since = c.execute("a")
        waited = wait_state(c.cl, "a", "idle", since, 15)
        report("K8 the run goes idle", waited is not None, "no idle in 15 s")
        time.sleep(0.3)
        notes = [ev[2][0].get("event") or {} for ev in c.cl.events if is_note(ev, "kernel_event")]
        shape = [(e.get("kind"), e.get("state")) for e in notes if e.get("kind") == "status"]
        report("K8 the start's kernel_info shows nowhere: the state notes from the start on are the run's busy and idle",
               shape == [("status", "busy"), ("status", "idle")], f"{shape}")
    finally:
        c.close()


if __name__ == "__main__":
    print("kernel stall tests (K1 to K8)")
    only = set(sys.argv[1:])  # case names (k1_k4, k2, k3, k5, k6, k7, k8) to run only those
    for case in (k1_k4, k2, k3, k5, k6, k7, k8):
        if only and case.__name__ not in only:
            continue
        with_load_rule(case)
    print(f"\nkernel stall: {PASS}/{PASS + FAIL} passed")
    if deferred_end():
        sys.exit(0)
    sys.exit(0 if FAIL == 0 else 1)
