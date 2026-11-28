#!/usr/bin/env python3
"""The second execute after a kernel start: is cell 2's output ever lost?

Cell 1 prints; cell 2 is run the moment cell 1's first output arrives (before
its reply and idle); cell 2 is lost when it has no output 15 s later. The
fault this guards (G1-138) was a kernel that stops answering after a request
that was sent while the reply to the one before it was owed (ipykernel 7 on a
busy machine, with reserved ports and with ports it writes back alike; see
core/src/kernel/gate.rs), so cell 2, and every cell after it, shows nothing.
This drives the backend directly (length-prefixed msgpack-rpc, as
backend_integration.py does) and counts the lost pairs.

Run by tests/run_all.sh (section 2, the case with --runs 40) inside a run
environment made by tests/lib/suite/test_env.sh, with a python that has
msgpack. Standalone, from the repo root:

  bash -c 'source tests/lib/suite/test_env.sh || exit 1; python tests/e2e/reserved_execute_e2e.py --kernel ipy-reserved --runs 40'

Options:
  --kernel K     ipy-reserved   ipykernel with "ports": "reserved" (the default)
                 ipy-binds      ipykernel writing its own ports back
                 ijulia         the user's IJulia (argv of julia-1.12's kernel.json)
                 irkernel       the user's IRkernel (argv of ir's kernel.json)
  --runs N       how many pairs of cells (default 40)
  --fresh        a new backend and a new kernel for every pair (the default)
  --reuse        one backend and one kernel, the pair repeated N times
  --core PATH    the backend binary (default core/target/release/jupynvim-core)
  --timeout S    seconds to wait for cell 2's output (default 15)
  --start-timeout S  seconds to wait for cell 1's first output (default 60); a
                 kernel that gave none is "silent", counted apart from the lost
                 pairs (a machine so busy that a kernel takes a minute to
                 answer is not what this tests)
  --c2-delay-ms LO,HI  a random wait in this range (ms) between cell 1's first
                 output and the send of cell 2, so that cell 2 lands at
                 another moment of cell 1's end on every run (default 0)
  --keep DIR     where a lost run's core.log and notes go (default: a new dir
                 in $TMPDIR, named in the last lines)
  --keep-ok      keep the core.log of runs that were not lost too
  --late         after a lost run, run a cell 3 and say whether cell 2's
                 messages came late
  --probe        after a lost run, an independent pyzmq DEALER sends a signed
                 kernel_info_request to the kernel's shell port: does the
                 kernel answer anybody (needs pyzmq)
  --observe      an independent pyzmq SUB on the kernel's iopub port from its
                 connection file, joined before cell 1; says what it saw for
                 cell 2 (needs pyzmq)
  --python P     the python of the ipykernel specs (default $JNV_KERNEL_PYTHON)
  --ipy-script S run ipykernel through the launcher script S instead of
                 python -m ipykernel_launcher (a debugging aid: a launcher that
                 logs the kernel's own view into $KDEBUG_LOG)
  --julia-depot D  JULIA_DEPOT_PATH=D:<the user's depot> for ijulia (writes go
                 to the first entry)
  --specs DIR    where the user's kernel.json of julia-1.12 and ir are read
                 (default: the Jupyter data dir under the user's home)

How a run goes: a kernelspec is written into a dir of its own (first on
JUPYTER_PATH; the user's kernel.json is only read, its argv copied); a
2-cell notebook is opened; start_kernel; execute cell 1 (print 'a'); the
moment its first stream cell_event arrives, execute cell 2 (print 'b'), sent
from the thread that reads the backend's output. The run is lost when cell 2
has no output after --timeout seconds. Prints one line per run and
"lost K of N"; exits 0 when K is 0, 1 when some run was lost, 2 when a run
could not start at all (the kernel did not start, the harness is not set up).
Every process it starts is stopped at its end, also on a signal.
"""
import argparse
import atexit
import json
import os
import random
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

try:
    import msgpack
except ImportError:  # pragma: no cover
    print("reserved_execute_e2e: python has no msgpack", file=sys.stderr)
    sys.exit(2)

ROOT = Path(__file__).resolve().parent.parent.parent
DEFAULT_CORE = ROOT / "core/target/release/jupynvim-core"

KERNELS = {
    # name: (spec name, language, metadata, source of the argv, cell codes)
    "ipy-reserved": ("jnv-ipy-reserved", "python", {"jupynvim": {"ports": "reserved"}}, None,
                     ("print('a')", "print('b')", "print('c')")),
    "ipy-binds": ("jnv-ipy-binds", "python", {}, None,
                  ("print('a')", "print('b')", "print('c')")),
    "ijulia": ("jnv-ijulia", "julia", {}, "julia-1.12",
               ('println("a")', 'println("b")', 'println("c")')),
    "irkernel": ("jnv-irkernel", "R", {}, "ir",
                 ('cat("a\\n")', 'cat("b\\n")', 'cat("c\\n")')),
}
OUTPUT_KINDS = ("stream", "display_data", "execute_result", "error")

_children = []
_children_lock = threading.Lock()


def _stop_children(*_):
    with _children_lock:
        procs = list(_children)
    for p in procs:
        try:
            p.terminate()
        except OSError:
            pass
    for p in procs:
        try:
            p.wait(timeout=3)
        except Exception:
            try:
                p.kill()
            except OSError:
                pass


atexit.register(_stop_children)


def _on_signal(signum, _frame):
    _stop_children()
    os._exit(128 + signum)


for _sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGALRM):
    signal.signal(_sig, _on_signal)


class Core:
    """One backend process. Every notification goes to `hook` from the thread
    that reads the backend's output, at the moment it is read."""

    def __init__(self, core, env, hook=None, stderr_path=None):
        # the backend's stderr (a panic message) goes beside its core.log
        self.err = open(stderr_path, "wb") if stderr_path else subprocess.DEVNULL
        self.p = subprocess.Popen([str(core)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.err, bufsize=0, env=env)
        with _children_lock:
            _children.append(self.p)
        self.hook = hook
        self.replies = {}
        self.cv = threading.Condition()
        self.next_id = 1
        self.wlock = threading.Lock()
        self.stopped = False
        threading.Thread(target=self._read_loop, daemon=True).start()

    def _read_exact(self, fd, n):
        buf = b""
        while len(buf) < n:
            chunk = os.read(fd, n - len(buf))
            if not chunk:
                return None
            buf += chunk
        return buf

    def _read_loop(self):
        fd = self.p.stdout.fileno()
        try:
            while True:
                hdr = self._read_exact(fd, 4)
                if hdr is None:
                    return
                body = self._read_exact(fd, struct.unpack(">I", hdr)[0])
                if body is None:
                    return
                t = time.monotonic()
                msg = msgpack.unpackb(body, raw=False)
                if isinstance(msg, list) and msg[0] == 1:
                    with self.cv:
                        self.replies[msg[1]] = (msg[2], msg[3], t)
                        self.cv.notify_all()
                elif isinstance(msg, list) and msg[0] == 2 and self.hook:
                    self.hook(msg[1], msg[2][0] if msg[2] else {}, t)
        except OSError:
            return

    def send(self, method, params):
        """Sends a request and returns its id."""
        with self.wlock:
            mid = self.next_id
            self.next_id += 1
            payload = msgpack.packb([0, mid, method, [params]])
            self.p.stdin.write(struct.pack(">I", len(payload)) + payload)
            self.p.stdin.flush()
        return mid

    def wait(self, mid, timeout):
        t0 = time.monotonic()
        with self.cv:
            while mid not in self.replies:
                left = timeout - (time.monotonic() - t0)
                if left <= 0:
                    return "timeout", None, None
                self.cv.wait(left)
            return self.replies[mid]

    def call(self, method, params, timeout=30):
        err, res, _ = self.wait(self.send(method, params), timeout)
        return err, res

    def stop(self):
        if self.stopped:
            return
        self.stopped = True
        try:
            self.p.stdin.close()
        except OSError:
            pass
        try:
            self.p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.p.terminate()
            try:
                self.p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.p.kill()
        with _children_lock:
            if self.p in _children:
                _children.remove(self.p)
        if self.err is not subprocess.DEVNULL:
            self.err.close()


class Observer(threading.Thread):
    """A pyzmq SUB on the kernel's iopub port, from its connection file: every
    message's type and parent msg_id, with the time it was read."""

    def __init__(self, conn):
        super().__init__(daemon=True)
        import zmq
        self.zmq = zmq
        self.conn = conn
        self.ctx = zmq.Context()
        self.sock = self.ctx.socket(zmq.SUB)
        self.sock.setsockopt(zmq.SUBSCRIBE, b"")
        self.sock.connect(f"{conn['transport']}://{conn['ip']}:{conn['iopub_port']}")
        self.seen = []
        self.lock = threading.Lock()
        self.stop_flag = False
        self.start()

    def run(self):
        zmq = self.zmq
        poller = zmq.Poller()
        poller.register(self.sock, zmq.POLLIN)
        while not self.stop_flag:
            if not poller.poll(100):
                continue
            frames = self.sock.recv_multipart()
            t = time.monotonic()
            try:
                i = frames.index(b"<IDS|MSG>")
                header = json.loads(frames[i + 2])
                parent = json.loads(frames[i + 3]).get("msg_id", "")
                with self.lock:
                    self.seen.append((t, header.get("msg_type", ""), parent))
            except (ValueError, IndexError):
                with self.lock:
                    self.seen.append((t, "?", ""))

    def about(self, parent):
        with self.lock:
            return [(t, ty) for t, ty, p in self.seen if p == parent]

    def stop(self):
        self.stop_flag = True
        self.join(timeout=2)
        self.sock.close(0)
        self.ctx.term()


def find_conn(core_pid, timeout=5):
    """The connection file of the kernel `core_pid` started, from the
    backend's private runtime dir (this user's, read only)."""
    cands = []
    for var in ("XDG_RUNTIME_DIR", "JUPYTER_RUNTIME_DIR", "TMPDIR"):
        v = os.environ.get(var)
        if v:
            cands.append(Path(v))
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout:
        for base in cands:
            for root in (base / "jupynvim", base, base / f"jupynvim-{os.geteuid()}"):
                for d in root.glob(f"core-*-{core_pid}-*/kernel-*/connection.json") if root.is_dir() else []:
                    try:
                        return json.loads(d.read_text())
                    except (OSError, ValueError):
                        pass
        time.sleep(0.05)
    return None


def shell_probe(conn, timeout=5.0):
    """An independent pyzmq DEALER on the kernel's shell port sends a signed
    kernel_info_request: the reply's msg_type, or None when the kernel's shell
    answers nobody within `timeout` s."""
    import hashlib
    import hmac
    import uuid
    import zmq
    ctx = zmq.Context()
    sock = ctx.socket(zmq.DEALER)
    sock.connect(f"{conn['transport']}://{conn['ip']}:{conn['shell_port']}")
    header = {"msg_id": uuid.uuid4().hex, "session": uuid.uuid4().hex, "username": "probe",
              "date": time.strftime("%Y-%m-%dT%H:%M:%S.000000Z", time.gmtime()),
              "msg_type": "kernel_info_request", "version": "5.3"}
    parts = [json.dumps(x).encode() for x in (header, {}, {}, {})]
    sig = hmac.new(conn["key"].encode(), b"".join(parts), hashlib.sha256).hexdigest().encode()
    sock.send_multipart([b"<IDS|MSG>", sig] + parts)
    got = None
    if sock.poll(int(timeout * 1000)):
        frames = sock.recv_multipart()
        try:
            got = json.loads(frames[frames.index(b"<IDS|MSG>") + 2]).get("msg_type")
        except (ValueError, IndexError):
            got = "?"
    sock.close(0)
    ctx.term()
    return got


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def user_kernel_json(name, specs_dir):
    cands = []
    if specs_dir:
        cands.append(Path(specs_dir) / name / "kernel.json")
    home = Path.home()
    cands += [home / "Library/Jupyter/kernels" / name / "kernel.json",
              home / ".local/share/jupyter/kernels" / name / "kernel.json"]
    for c in cands:
        if c.is_file():
            return json.loads(c.read_text())
    sys.exit(f"reserved_execute_e2e: no kernel.json for {name} (looked in {[str(c) for c in cands]})")


def write_spec(work, kernel, specs_dir, ipy_script="", python=""):
    name, lang, meta, src, _ = KERNELS[kernel]
    if src is None:
        py = python or os.environ.get("JNV_KERNEL_PYTHON") or sys.executable
        argv = [py, ipy_script, "-f", "{connection_file}"] if ipy_script else \
            [py, "-m", "ipykernel_launcher", "-f", "{connection_file}"]
    else:
        argv = list(user_kernel_json(src, specs_dir)["argv"])
    d = work / "jupyter" / "kernels" / name
    d.mkdir(parents=True, exist_ok=True)
    spec = {"argv": argv, "display_name": name, "language": lang}
    if meta:
        spec["metadata"] = meta
    (d / "kernel.json").write_text(json.dumps(spec))
    return name


def write_notebook(work, spec_name, lang, codes):
    nb = {
        "cells": [
            {"cell_type": "code", "id": cid, "metadata": {}, "source": src,
             "execution_count": None, "outputs": []}
            for cid, src in (("c1", codes[0]), ("c2", codes[1]), ("c3", codes[2]))
        ],
        "metadata": {"kernelspec": {"name": spec_name, "language": lang, "display_name": spec_name}},
        "nbformat": 4, "nbformat_minor": 5,
    }
    fd, path = tempfile.mkstemp(suffix=".ipynb", dir=work)
    os.close(fd)
    Path(path).write_text(json.dumps(nb))
    return path


class Pair:
    """One pair of cells: cell 2 is sent from the reading thread the moment
    cell 1's first stream cell_event is read."""

    def __init__(self, core_ref, sid, delay_ms=(0.0, 0.0)):
        self.core_ref = core_ref
        self.sid = sid
        self.delay_ms = delay_ms
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        with self.lock:
            self.armed = False
            self.fired = False
            self.t_c1_sent = self.t_c1_out = self.t_c2_sent = self.t_c2_out = None
            self.t_c2_reply = None
            self.c2_req = None
            self.c2_events = []   # (time, kind), cell 2's cell_events
            self.c3_events = []
            self.c2_id_event = threading.Event()
            self.c2_out_event = threading.Event()
            self.c3_out_event = threading.Event()
            self.done_event = threading.Event()

    def hook(self, method, params, t):
        if method != "cell_event" or params.get("session_id") != self.sid:
            return
        cid = params.get("cell_id")
        ev = params.get("event") or {}
        kind = ev.get("kind")
        fire = False
        with self.lock:
            if not self.armed:
                return
            if cid == "c1":
                if kind == "stream" and not self.fired:
                    self.fired = True
                    self.t_c1_out = t
                    fire = True
            elif cid == "c2":
                self.c2_events.append((t, kind))
                if kind in OUTPUT_KINDS and self.t_c2_out is None:
                    self.t_c2_out = t
                    self.c2_out_event.set()
                if kind == "execute_reply" and self.t_c2_reply is None:
                    self.t_c2_reply = t
                if kind == "status" and ev.get("state") == "idle":
                    self.done_event.set()
            elif cid == "c3":
                self.c3_events.append((t, kind))
                if kind in OUTPUT_KINDS:
                    self.c3_out_event.set()
        if fire:
            lo, hi = self.delay_ms
            if hi > 0:
                # a random wait lands cell 2 at a different moment of cell
                # 1's end on every run (the kernel's reply to cell 1 comes a
                # few ms after its first output)
                time.sleep(random.uniform(lo, hi) / 1000.0)
            # cell 2 goes out from this thread
            self.c2_req = self.core_ref().send("execute", {"session_id": self.sid, "cell_id": "c2"})
            self.t_c2_sent = time.monotonic()
            self.c2_id_event.set()


def core_env(work, run_log_dir, args):
    env = dict(os.environ)
    env.pop("JUPYNVIM_RUNTIME_DIR", None)
    env["JUPYTER_PATH"] = os.pathsep.join(p for p in (str(work / "jupyter"), os.environ.get("JUPYTER_PATH", "")) if p)
    env["JUPYNVIM_LOG_DIR"] = str(run_log_dir)
    env["KDEBUG_LOG"] = str(Path(run_log_dir) / "kernel-debug.log")  # read by --ipy-script launchers only
    if args.kernel == "ijulia" and args.julia_depot:
        env["JULIA_DEPOT_PATH"] = os.pathsep.join([args.julia_depot, str(Path.home() / ".julia")])
    return env


def lines_for(log, parent):
    """core.log lines about iopub messages whose parent is `parent`."""
    try:
        text = Path(log).read_text(errors="replace")
    except OSError:
        return -1
    return sum(1 for ln in text.splitlines() if "iopub recv" in ln and f"parent={parent}" in ln)


def one_pair(core, sid, pair, args):
    """Runs cell 1 and cell 2 on a started kernel; returns (state, note, the
    msg_id of cell 2). state is "ok", "lost" (cell 1 gave output and cell 2
    did not) or "silent" (cell 1 gave no output within --start-timeout: the
    kernel never got going, which says nothing about a second execute)."""
    pair.reset()
    with pair.lock:
        pair.armed = True
    pair.t_c1_sent = time.monotonic()
    err, res, _ = core.wait(core.send("execute", {"session_id": sid, "cell_id": "c1"}), 30)
    if err is not None:
        return "silent", f"execute c1 failed: {err}", None
    if not pair.c2_id_event.wait(args.start_timeout):
        return "silent", f"cell 1 gave no output within {args.start_timeout:g} s (cell 2 was never sent)", None
    err, res, _ = core.wait(pair.c2_req, 30)
    if err is not None:
        return "lost", f"execute c2 failed: {err}", None
    c2_id = (res or {}).get("msg_id")
    got = pair.c2_out_event.wait(args.timeout)
    if got:
        # let both cells finish, so the next pair starts clean
        pair.done_event.wait(5)
        return "ok", f"c1 out -> c2 sent {1000 * (pair.t_c2_sent - pair.t_c1_out):.2f} ms, c2 out {1000 * (pair.t_c2_out - pair.t_c2_sent):.0f} ms after", None
    return "lost", "cell 2 had no output", c2_id


def late_check(core, sid, pair, args):
    """E1: cell 3 after a loss. Cell 2's messages arriving after cell 3 was
    sent mean a receive path that stalled, not a message that was lost."""
    t3 = time.monotonic()
    mid = core.send("execute", {"session_id": sid, "cell_id": "c3"})
    core.wait(mid, 30)
    got = pair.c3_out_event.wait(args.timeout)
    time.sleep(0.5)
    with pair.lock:
        late = [(round(1000 * (t - t3)), k) for t, k in pair.c2_events if t >= t3]
        c2 = [k for _, k in pair.c2_events]
    return (f"E1 cell 3 output: {'yes' if got else 'NO'}; cell 2 events {c2}; "
            f"cell 2 events after cell 3 was sent: {late if late else 'none'}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--kernel", choices=sorted(KERNELS), default="ipy-reserved")
    ap.add_argument("--runs", type=int, default=40)
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--fresh", action="store_true")
    mode.add_argument("--reuse", action="store_true")
    ap.add_argument("--core", default=str(DEFAULT_CORE))
    ap.add_argument("--timeout", type=float, default=15.0)
    ap.add_argument("--start-timeout", type=float, default=60.0,
                    help="seconds to wait for cell 1's first output (a kernel that is slow to get going is not a lost second execute)")
    ap.add_argument("--keep", default="")
    ap.add_argument("--keep-ok", action="store_true", help="keep every run's core.log too")
    ap.add_argument("--c2-delay-ms", default="0",
                    help="wait LO,HI (or just HI) ms, random per run, after cell 1's first output before cell 2 is sent (default 0)")
    ap.add_argument("--late", action="store_true")
    ap.add_argument("--observe", action="store_true")
    ap.add_argument("--probe", action="store_true",
                    help="after a lost run, ask the kernel's shell with a pyzmq DEALER of its own")
    ap.add_argument("--julia-depot", default="")
    ap.add_argument("--specs", default="")
    ap.add_argument("--python", default="", help="the python of the ipykernel specs (default $JNV_KERNEL_PYTHON)")
    ap.add_argument("--ipy-script", default="",
                    help="run ipykernel through this launcher script instead of -m ipykernel_launcher (a debugging aid)")
    args = ap.parse_args()
    parts = [float(x) for x in args.c2_delay_ms.split(",")]
    args.c2_delay = (0.0, parts[0]) if len(parts) == 1 else (parts[0], parts[1])

    run = os.environ.get("JNV_RUN_ROOT", "")
    if not run or not os.path.isdir(run):
        print("reserved_execute_e2e: JNV_RUN_ROOT is not set; run this inside tests/lib/suite/test_env.sh", file=sys.stderr)
        return 2
    if not Path(args.core).is_file():
        print(f"reserved_execute_e2e: no backend at {args.core}", file=sys.stderr)
        return 2

    work = Path(tempfile.mkdtemp(prefix="reserved_exec.", dir=os.environ.get("TMPDIR") or run))
    keep = Path(args.keep) if args.keep else Path(tempfile.mkdtemp(prefix="reserved_exec_lost.", dir=os.environ.get("TMPDIR") or run))
    keep.mkdir(parents=True, exist_ok=True)
    atexit.register(lambda: shutil.rmtree(work, ignore_errors=True))
    spec_name = write_spec(work, args.kernel, args.specs, args.ipy_script, args.python)
    codes = KERNELS[args.kernel][4]
    lang = KERNELS[args.kernel][1]
    nb_path = write_notebook(work, spec_name, lang, codes)
    start_timeout = 60 if args.kernel.startswith("ipy") else 240

    lost = 0
    silent = 0
    started = 0
    failed_start = 0
    core = None
    pair = None
    observer = None
    sid = None
    t_all = time.monotonic()

    def start_backend(n):
        log_dir = work / f"log-{n}"
        log_dir.mkdir(exist_ok=True)
        holder = {}
        pr = Pair(lambda: holder["core"], None, args.c2_delay)
        c = Core(args.core, core_env(work, log_dir, args), hook=pr.hook, stderr_path=log_dir / "stderr.txt")
        holder["core"] = c
        err, res = c.call("open", {"path": nb_path}, timeout=30)
        if err is not None:
            c.stop()
            return None, None, None, None, None, f"open failed: {err}"
        s = res["session_id"]
        pr.sid = s
        err, res = c.call("start_kernel", {"session_id": s}, timeout=start_timeout)
        if err is not None:
            c.stop()
            return None, None, None, None, None, f"start_kernel failed: {err}"
        # a start that ran another kernel (a broken spec replaced by python3,
        # say) proves nothing about this one
        res = res or {}
        if res.get("replaced") or str(res.get("language", "")).lower() != lang.lower():
            c.stop()
            return None, None, None, None, None, f"another kernel started: {json.dumps(res)[:200]}"
        obs = None
        if args.observe:
            conn = find_conn(c.p.pid)
            if conn is None:
                c.stop()
                return None, None, None, None, None, "no connection file found for the observer"
            obs = Observer(conn)
            time.sleep(0.3)
        return c, pr, s, obs, log_dir, ""

    def finish_backend(c, obs):
        if obs:
            obs.stop()
        c.stop()

    def lost_report(state, c2_id, log_dir, pr, obs, c, s):
        extra = []
        if c2_id:
            n_log = lines_for(Path(log_dir) / "core.log", c2_id)
            extra.append(f"core.log iopub lines for cell 2: {n_log}")
            if obs:
                seen = obs.about(c2_id)
                extra.append(f"observer saw for cell 2: {[ty for _, ty in seen] if seen else 'nothing'}")
        try:
            err_text = (Path(log_dir) / "stderr.txt").read_text(errors="replace").strip()
        except OSError:
            err_text = ""
        if err_text:
            extra.append("backend stderr: " + err_text[-400:].replace("\n", " | "))
        if args.probe:
            conn = find_conn(c.p.pid, timeout=1)
            if conn is None:
                extra.append("probe: no connection file")
            else:
                extra.append(f"probe: independent kernel_info_request on the shell port answered with {shell_probe(conn)}")
        if args.late and state == "lost":
            extra.append(late_check(c, s, pr, args))
        return extra

    fresh = not args.reuse
    log_dir = None
    try:
        for n in range(1, args.runs + 1):
            if core is None:
                core, pair, sid, observer, log_dir, why = start_backend(n)
                if core is None:
                    failed_start += 1
                    print(f"run {n}: START FAILED: {why}")
                    sys.stdout.flush()
                    if failed_start >= 3:
                        break
                    continue
                started += 1
            state, note, c2_id = one_pair(core, sid, pair, args)
            is_lost = state != "ok"
            if is_lost:
                if state == "lost":
                    lost += 1
                else:
                    silent += 1
                extra = lost_report(state, c2_id, log_dir, pair, observer, core, sid)
                dest = keep / f"{state}-{n:03d}"
                dest.mkdir(exist_ok=True)
                for f in Path(log_dir).glob("*"):
                    shutil.copy(f, dest / f.name)
                label = "LOST" if state == "lost" else "SILENT"
                notes = [f"run {n}: {label}: {note}"] + extra
                (dest / "notes.txt").write_text("\n".join(notes) + "\n")
                print("\n".join(notes))
            else:
                print(f"run {n}: ok ({note})")
            sys.stdout.flush()
            if fresh:
                finish_backend(core, observer)
                core = None
                if args.keep_ok and not is_lost:
                    dest = keep / f"ok-{n:03d}"
                    dest.mkdir(exist_ok=True)
                    for f in Path(log_dir).glob("*"):
                        shutil.copy(f, dest / f.name)
                if not is_lost:
                    shutil.rmtree(Path(log_dir), ignore_errors=True)
    finally:
        if core is not None:
            finish_backend(core, observer)

    if failed_start:
        print(f"{failed_start} runs could not start the kernel; lost counts only the runs that started")
    if silent:
        print(f"{silent} runs: the kernel gave no output for cell 1 within {args.start_timeout:g} s (silent, not counted as lost)")
    print(f"kernel {args.kernel}, {'reuse' if args.reuse else 'fresh'}: lost {lost} of {args.runs} "
          f"({started} started, {silent} silent, {time.monotonic() - t_all:.0f} s); lost runs kept in {keep}")
    if started == 0 or failed_start >= 3 or silent >= 3:
        return 2
    return 0 if lost == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
