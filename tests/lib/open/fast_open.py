#!/usr/bin/env python3
"""The sampler and the verdict of the fast-open timing harness (tests/screen/open/fast_open_screen.sh).

    fast_open.py sample --root PID [--also PID ...] --out FILE --stop FILE --ready FILE [--begin FILE] [--interval S] [--max S]
    fast_open.py verdict --set DIR [--target] [--decide] [--can-add N] [--mode edit|launch] [--lv]
    fast_open.py selftest

Run it with `python3 -I`.

sample follows the tmux server of the run and every process below it (the pane's shell, Neovim,
the backend, the kernel), and each --also process (the script that polls the pane) with what is
below it, every `interval` seconds, with the counters tests/lib/vkitty/perfclock.py reads (CPU
time, time spent waiting for a CPU, time on efficiency cores), and writes FILE when the file STOP
appears: {"clean": ..., "cpu": ..., "wait": ..., "offcore": ..., "procs": N, "names": [...]}. A run is clean
when, summed over those processes, the time they waited for a CPU plus their time on efficiency
cores is at most a tenth of their CPU time plus 5 ms (perfclock's rule for other processes). A
process that started after the sampler counts from its start; those that were there before count
from the sampler's first reading, or from the appearance of the file BEGIN when it is given (a
run that starts Neovim first and measures from a later t0). It creates READY when it follows.

verdict reads a set directory, one folder per run (run-nb-00 and run-py-00 are the warm-ups):

    run.txt     key=value lines of the harness: kind, warm, mode, t0_us (the clock the run is
                measured from), a_us and b_us (the clock before and after the capture of the pane
                that first showed the notebook, or the source line of a plain file), error
    marks.txt   the hooks' marks (tests/lib/open/fast_open_hooks.lua)
    trace.json  the hooks' trace of what waited and what was asked of the backend
    procs.json  what sample wrote
    log/core.log the backend's log of that run

A run's paint is the midpoint of that capture after t0, its ready the `ready` mark after t0.
The verdict is the medians of the measured runs against their limits (paint under 200 ms, ready
under 600 ms, at most 500 ms with --target), a clean run over 250 ms (paint) or 800 ms (ready)
failing on its own, and the structural checks, which decide on every measured run:

  - nothing of jupynvim's waits between the BufReadCmd and the return of open (no vim.wait,
    call_sync, vim.fn.system, systemlist, jobwait or vim.system():wait()), the rule of
    tests/spec/open/fast_open_spec.lua F1 on the real UI
  - no kitty_attach with a tty and no call_sync from the BufReadCmd to the kernel's readiness
  - the first open request carries start_kernel and no start_kernel request is sent
  - the notebook is on screen before the kernel is ready
  - the backend's log: connected minus written back at most 50 ms, no gap of 1 s or more
    between the ports being written, connected and idle
  - after the warm-up no interpreter is run with -c, through vim.system or vim.fn.system (the
    site-packages probe)
  - with --lv (launch mode): VeryLazy after the return of open
  - no hook could be installed (a hook_error mark)

A median within its limit passes. Over it, six or more clean runs decide on their median;
with fewer, the harness adds runs (rc 3 while --can-add allows) and then calls the figure
UNDECIDED (a note, a failure with --decide). With a plain file's runs, the notebook's median
paint is at most the plain file's median by the same rule.

Every time limit (the medians' and a clean run's) is a number for the M3 Max it was set on and is
held at the run's machine factor (tests/lib/suite/machine_factor.py: 1.00 on that Mac at rest,
where every limit is as written; x1.2 to x1.7 on GitHub's Ubuntu runner, about x4 on its macOS
runner). So is the clean rule: the followed processes' wait for a CPU is allowed the factor times
as much, and on a machine slower than the M3 Max (a factor above 1) time on the efficiency cores
does not make a run disturbed when the processes ran on them alone (cpu less off core time within
the rule's share): a process clamped below the default QoS, as the jobs of GitHub's macOS runner
are, runs there in every run, which is the machine's steady state and not a disturbance (the
rule of tests/lib/outputs/image_measure.py steady_offcore). A median or a clean run decided over
its held limit then follows the runner rule (machine_factor.py report): on a GitHub runner a
figure within 3 times the limit prints a REPORT line and passes; beyond that, and anywhere else,
it fails.
"""
import argparse
import collections
import ctypes
import json
import os
import re
import signal
import statistics
import sys
import time

sys.dont_write_bytecode = True   # a run of the harness writes no bytecode into the repository tree

_LIB = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _LIB not in sys.path:
    sys.path.insert(0, _LIB)

from vkitty import perfclock  # noqa: E402

PAINT_LIMIT = 200.0        # median, ms, under
READY_LIMIT = 600.0        # median, ms, under
READY_TARGET = 500.0       # median, ms, at most (--target)
PAINT_RUN = 250.0          # a clean run over it fails
READY_RUN = 800.0
MIN_CLEAN = 6              # clean runs that decide a median
MIN_CLEAN_PY = 3           # clean plain-file runs that decide the comparison
CONNECT_AFTER_WRITE = 50   # ms, connected minus written back
GAP_LIMIT = 1000           # ms, between two phases of the start

PASS, FAIL, NEED, UNDECIDED = "pass", "fail", "need", "undecided"


# ----------------------------------------------------------------- sampler ---

_libc = None


def _libproc():
    global _libc
    if _libc is None and sys.platform == "darwin":
        _libc = ctypes.CDLL(None, use_errno=True)
        _libc.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
        _libc.proc_name.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    return _libc


def children(pid):
    """The pids whose parent is pid."""
    if sys.platform == "darwin":
        libc = _libproc()
        n = 64
        while True:
            buf = (ctypes.c_int * n)()
            got = libc.proc_listchildpids(pid, buf, ctypes.sizeof(buf))
            if got <= 0:
                return []
            if got < n:
                return [p for p in buf[:got] if p > 0]
            n *= 4
    out = []
    try:
        names = os.listdir("/proc")
    except OSError:
        return out
    for name in names:
        if not name.isdigit():
            continue
        try:
            with open("/proc/%s/stat" % name, "rb") as fh:
                data = fh.read().decode("utf-8", "replace")
            # pid (comm) state ppid ...: comm may hold spaces and parentheses
            ppid = int(data[data.rindex(")") + 2:].split()[1])
        except (OSError, ValueError, IndexError):
            continue
        if ppid == pid:
            out.append(int(name))
    return out


def descendants(root):
    """Every process below root."""
    found, todo = [], [root]
    while todo:
        for child in children(todo.pop()):
            if child not in found:
                found.append(child)
                todo.append(child)
    return found


def proc_name(pid):
    if sys.platform == "darwin":
        try:
            buf = ctypes.create_string_buffer(256)
            if _libproc().proc_name(pid, buf, 256) > 0:
                return buf.value.decode("utf-8", "replace")
        except (OSError, ValueError, AttributeError):
            pass
        return "?"
    try:
        with open("/proc/%d/comm" % pid, encoding="utf-8", errors="replace") as fh:
            return fh.read().strip()
    except OSError:
        return "?"


class Tracker:
    """The first and the latest counters of each followed process."""

    def __init__(self):
        self.first = {}
        self.last = {}
        self.names = {}
        self.before = set()

    def start(self, pids):
        """Processes that exist when the sampler starts count from now."""
        self.before = set(pids)

    def read(self, pid):
        got = perfclock.proc_counters(pid)
        if got is None:
            return
        if pid not in self.first:
            # a process that started later counts from its start (zero), one that was there
            # before from the first reading
            self.first[pid] = got if pid in self.before else (0.0, 0.0, 0.0 if got[2] is not None else None)
            self.names[pid] = proc_name(pid)
        self.last[pid] = got

    def rebase(self):
        """What is there now counts from now."""
        self.before = set(self.last)
        for pid, got in self.last.items():
            self.first[pid] = got

    def totals(self):
        cpu = wait = offcore = 0.0
        known_off = False
        for pid, first in self.first.items():
            last = self.last.get(pid)
            if last is None:
                continue
            cpu += max(0.0, last[0] - first[0])
            wait += max(0.0, last[1] - first[1])
            if last[2] is not None and first[2] is not None:
                offcore += max(0.0, last[2] - first[2])
                known_off = True
        return {"cpu": cpu, "wait": wait, "offcore": offcore if known_off else None, "procs": len(self.last)}

    def clean(self):
        """True when the followed processes were not disturbed; also when nothing is known (at a factor of 1:
        the verdict judges the totals again at the run's factor, clean_of)."""
        if not self.last:
            return True
        return clean_of(self.totals(), 1.0)


def clean_of(t, factor):
    """Whether the totals `t` of a run ({"cpu", "wait", "offcore"}: seconds; offcore None where it is not known)
    say the host did not disturb it, at the machine factor `factor`: the wait for a CPU plus the time on the
    efficiency cores at most perfclock's share of the CPU time plus its slack, that bound held at the factor, and
    above a factor of 1 no time on the efficiency cores counted when the processes ran there alone (the steady
    state of a clamped machine; see the module's docstring). At 1 it is the rule as it always was."""
    cpu, wait, off = t.get("cpu") or 0.0, t.get("wait") or 0.0, t.get("offcore")
    share = perfclock.PROC_SHARE * cpu + perfclock.PROC_SLACK
    steady = factor > 1.0 and off is not None and cpu - off <= share
    return wait + (0.0 if steady or off is None else off) <= share * max(1.0, factor)


def followed(roots):
    """The processes to follow: each root, with everything below it, but never this sampler."""
    me = os.getpid()
    out = []
    for root in roots:
        for pid in [root] + descendants(root):
            if pid != me and pid not in out:
                out.append(pid)
    return out


def cmd_sample(args):
    tracker = Tracker()
    roots = [args.root] + list(args.also)
    tracker.start(followed(roots))
    done = []
    signal.signal(signal.SIGTERM, lambda *_: done.append(1))
    signal.signal(signal.SIGINT, lambda *_: done.append(1))
    with open(args.ready, "w", encoding="utf-8") as fh:
        fh.write("ok\n")
    rebased = args.begin is None
    end = time.monotonic() + args.max
    while not done and not os.path.exists(args.stop) and time.monotonic() < end:
        for pid in followed(roots):
            tracker.read(pid)
        if not rebased and os.path.exists(args.begin):
            # the readings the sampler holds were taken before the file appeared (at most one
            # interval ago): the figures count from there
            tracker.rebase()
            rebased = True
        time.sleep(args.interval)
    for pid in list(tracker.last):
        tracker.read(pid)
    t = tracker.totals()
    t["clean"] = tracker.clean()
    t["names"] = sorted(set(tracker.names.values()))
    tmp = args.out + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(t, fh)
    os.replace(tmp, args.out)
    return 0


# ----------------------------------------------------------------- reading ---

class Run:
    pass


def _kv(path):
    out = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                k, sep, v = line.rstrip("\n").partition("=")
                if sep:
                    out[k] = v
    except OSError:
        pass
    return out


def _marks(path):
    out = collections.OrderedDict()
    allm = []
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                parts = line.rstrip("\n").split(" ", 2)
                if len(parts) < 2:
                    continue
                try:
                    t = float(parts[1])
                except ValueError:
                    continue
                allm.append((parts[0], t, parts[2] if len(parts) > 2 else ""))
    except OSError:
        pass
    return allm


def _json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


_RE_WRITTEN = re.compile(r"kernel ports: written back by the kernel in (\d+) ms")
_RE_CONNECTED = re.compile(r"kernel sockets connected (\d+) ms after spawn")
_RE_IDLE = re.compile(r"kernel idle (\d+) ms after spawn")


def core_phases(path):
    """The milliseconds after the kernel's spawn of the three phases the backend logs."""
    got = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                for key, rx in (("written", _RE_WRITTEN), ("connected", _RE_CONNECTED), ("idle", _RE_IDLE)):
                    m = rx.search(line)
                    if m and key not in got:
                        got[key] = int(m.group(1))
    except OSError:
        pass
    return got


def load_run(path):
    r = Run()
    r.dir = path
    r.name = os.path.basename(path)
    kv = _kv(os.path.join(path, "run.txt"))
    r.kind = kv.get("kind", "nb")
    r.warm = kv.get("warm") == "1"
    r.error = kv.get("error", "")
    r.mode = kv.get("mode", "edit")
    t0 = kv.get("t0_us")
    a, b = kv.get("a_us"), kv.get("b_us")
    r.t0 = int(t0) / 1e6 if t0 else None
    r.paint = None
    r.cap = None
    if r.t0 is not None and a and b:
        r.paint = ((int(a) + int(b)) / 2 / 1e6 - r.t0) * 1000.0
        r.cap = (int(b) - int(a)) / 1000.0
    r.marks = _marks(os.path.join(path, "marks.txt"))
    first = {}
    for name, t, text in r.marks:
        first.setdefault(name, t)
    r.mark = first
    r.ready = None
    if r.t0 is not None:
        for name, t, _text in r.marks:
            if name == "ready" and t >= r.t0:
                r.ready = (t - r.t0) * 1000.0
                break
    r.trace = _json(os.path.join(path, "trace.json"))
    procs = _json(os.path.join(path, "procs.json"))
    if procs and procs.get("cpu") is not None and procs.get("wait") is not None:
        r.clean = clean_of(procs, perfclock.machine_factor())
    else:
        r.clean = bool(procs and procs.get("clean"))
    r.known = procs is not None
    r.phases = core_phases(os.path.join(path, "log", "core.log"))
    try:
        with open(os.path.join(path, "screen.txt"), encoding="utf-8", errors="replace") as fh:
            r.screen = [ln.rstrip() for ln in fh if ln.strip()]
    except OSError:
        r.screen = None
    return r


def load_set(path):
    runs = []
    for name in sorted(os.listdir(path)):
        if name.startswith("run-") and os.path.isdir(os.path.join(path, name)):
            runs.append(load_run(os.path.join(path, name)))
    return runs


# ------------------------------------------------------------- the verdict ---

def p50(values, cleans, ok, can_add):
    """The median of values against ok(median): (state, the median that decided, its basis,
    clean runs). A median within the limit passes; over it, MIN_CLEAN or more clean runs decide
    on their median; fewer ask for more runs while can_add allows, then it is undecided."""
    if not values:
        return UNDECIDED, None, "none", 0
    med = statistics.median(values)
    if ok(med):
        return PASS, med, "all", sum(1 for c in cleans if c)
    clean = [v for v, c in zip(values, cleans) if c]
    if len(clean) >= MIN_CLEAN:
        m = statistics.median(clean)
        return (PASS if ok(m) else FAIL), m, "clean", len(clean)
    return (NEED if can_add > 0 else UNDECIDED), med, "busy", len(clean)


def structural(r, kind_launch_lv):
    """The structural failures of one measured notebook run: [(check, detail)]."""
    bad = []
    t = r.trace
    if t is None or t.get("error"):
        bad.append(("trace", "no readable trace (%s)" % (t.get("error") if t else "no file")))
        return bad
    for name, _t, text in r.marks:
        if name == "hook_error":
            bad.append(("hooks", text))
    if not t.get("installed"):
        bad.append(("hooks", "the hooks were not installed"))
    rpc = t.get("rpc", [])
    if not any(c.get("method") == "open" for c in rpc):
        bad.append(("open request", "no open request was recorded (the wraps saw no backend client)"))
    # F1 on the real UI: nothing of jupynvim's waits inside the window
    for w in t.get("waits", []):
        if w.get("who") == "jupynvim" and w.get("win"):
            bad.append(("no wait in the open", "%s at %s (%.1f ms)" % (w["via"], w["where"], w.get("ms") or 0)))
    for p in t.get("procs", []):
        waited = p.get("waited")
        if p.get("who") == "jupynvim" and waited and waited.get("win"):
            bad.append(("no wait in the open", "vim.system():wait() of %s made at %s" % (" ".join(p.get("cmd", [])[:3]), p["where"])))
    for c in rpc:
        if c.get("via") == "call_sync" and c.get("win"):
            bad.append(("no wait in the open", "call_sync %s at %s" % (c["method"], c.get("where"))))
    # no kitty_attach with a tty, no call_sync from the BufReadCmd to the kernel's readiness
    t_read = (t.get("window") or {}).get("read")
    t_ready = r.mark.get("ready")
    for c in rpc:
        if c.get("method") == "kitty_attach" and (c.get("params") or {}).get("tty"):
            bad.append(("no kitty_attach with a tty", "kitty_attach with tty %s at %s" % (c["params"]["tty"], c.get("where"))))
        if c.get("via") == "call_sync" and t_read is not None and c.get("t", 0) >= t_read \
                and (t_ready is None or c.get("t", 0) <= t_ready):
            bad.append(("no call_sync", "call_sync %s at %s" % (c["method"], c.get("where"))))
    # the start is carried by the open
    opens = [c for c in rpc if c.get("method") == "open"]
    if opens and not (opens[0].get("params") or {}).get("has_start"):
        bad.append(("the open carries the start", "the first open request has no start_kernel"))
    for c in rpc:
        if c.get("method") == "start_kernel":
            bad.append(("no separate start_kernel", "a start_kernel request was sent (%s at %s)" % (c.get("via"), c.get("where"))))
    # on screen before the kernel is ready
    if r.paint is None:
        bad.append(("paint before ready", "no paint"))
    elif r.ready is None:
        bad.append(("paint before ready", "no ready"))
    elif not r.paint < r.ready:
        bad.append(("paint before ready", "paint %.0f ms is not before ready %.0f ms" % (r.paint, r.ready)))
    # the backend's phases
    ph = r.phases
    missing = [k for k in ("written", "connected", "idle") if k not in ph]
    if missing and r.ready is not None:
        bad.append(("kernel phases", "core.log has no %s line" % "/".join(missing)))
    if "written" in ph and "connected" in ph:
        d = ph["connected"] - ph["written"]
        if d > CONNECT_AFTER_WRITE:
            bad.append(("connected within 50 ms of the ports", "connected %d ms after the ports were written back (written %d, connected %d)" % (d, ph["written"], ph["connected"])))
    for a, b in (("written", "connected"), ("connected", "idle")):
        if a in ph and b in ph and ph[b] - ph[a] >= GAP_LIMIT:
            bad.append(("no phase gap of 1 s", "%s to %s took %d ms" % (a, b, ph[b] - ph[a])))
    # no site-packages probe after the warm-up
    for p in t.get("procs", []) + t.get("waits", []):
        if p.get("probe"):
            cmd = p.get("cmd", [])
            bad.append(("no probe after the warm-up", "an interpreter ran with -c (%s at %s): %s" % (
                p.get("via"), p.get("where"), " ".join(cmd[:3]) if isinstance(cmd, list) else cmd)))
    if kind_launch_lv:
        vl, ret = r.mark.get("verylazy"), r.mark.get("open_return")
        if vl is None or ret is None:
            bad.append(("VeryLazy after the open", "no verylazy or open_return mark"))
        elif vl <= ret:
            bad.append(("VeryLazy after the open", "VeryLazy ran %.1f ms before open returned" % ((ret - vl) * 1000)))
    return bad


def fmt(v):
    return "none" if v is None else "%.0f" % v


def verdict(runs, target, decide, can_add, lv, launch):
    """Print the table and the checks; returns (rc, lines failed, undecided)."""
    nb = [r for r in runs if r.kind == "nb" and not r.warm]
    py = [r for r in runs if r.kind == "py" and not r.warm]
    out = []
    fails = []
    notes = []
    need = []

    def say(s=""):
        print(s)

    say("run          paint ready clean | cap  read  win  ret | written conn idle")
    for r in runs:
        ph = r.phases
        t_read = r.mark.get("bufreadcmd")
        t_ret = r.mark.get("open_return")
        key = (t_read - r.t0) * 1000 if (t_read is not None and r.t0 is not None) else None
        ret = (t_ret - r.t0) * 1000 if (t_ret is not None and r.t0 is not None) else None
        win = (t_ret - t_read) * 1000 if (t_ret is not None and t_read is not None) else None
        say("%-12s %5s %5s %-5s | %3s %4s %4s %4s | %6s %5s %5s%s" % (
            r.name[4:], fmt(r.paint), fmt(r.ready), "yes" if r.clean else ("no" if r.known else "?"),
            fmt(r.cap), fmt(key), fmt(win), fmt(ret), fmt(ph.get("written")), fmt(ph.get("connected")), fmt(ph.get("idle")),
            "  warm-up" if r.warm else ("  " + r.error if r.error else "")))
    say("(ms: cap is the capture that showed the notebook, read the BufReadCmd after t0, win the BufReadCmd to the")
    say(" return of open, ret open's return after t0; written, conn and idle are after the kernel's spawn)")
    say()

    if len(nb) == 0:
        fails.append("no measured notebook run")
    for r in nb:
        if r.error:
            fails.append("%s: %s" % (r.name, r.error))
            # what held it: its marks after t0, every wait and backend call of its window that took 100 ms or more
            # (whoever made it), and the last lines of the screen it ended on
            if r.t0 is not None:
                say("   note %s: marks %s" % (r.name, ", ".join("%s +%.0f" % (n, (t - r.t0) * 1000)
                                                           for n, t, _ in r.marks if t >= r.t0)))
            for w in (r.trace or {}).get("waits", []) + (r.trace or {}).get("rpc", []):
                if w.get("win") and (w.get("ms") or 0) >= 100:
                    say("   note %s: in the window, %s%s of %s at %s took %.0f ms" % (
                        r.name, w.get("via"), " " + w["method"] if w.get("method") else "", w.get("who", "?"),
                        w.get("where"), w["ms"]))
            for line in (r.screen or [])[-4:]:
                say("   note %s: its screen at the end: %s" % (r.name, line[:150]))
    # the medians, every limit held at the machine factor (the module's docstring)
    f = perfclock.machine_factor()
    note = " (x%.2f for this machine)" % f if f > 1.0 else ""
    paint_limit, paint_run, ready_run = PAINT_LIMIT * f, PAINT_RUN * f, READY_RUN * f
    ready_limit = (READY_TARGET if target else READY_LIMIT) * f
    paint_ok = lambda m: m < paint_limit
    ready_ok = (lambda m: m <= ready_limit) if target else (lambda m: m < ready_limit)
    inf = float("inf")
    for label, vals, ok, held, limit, per_run in (
            ("paint", [r.paint if r.paint is not None else inf for r in nb], paint_ok, paint_limit,
             "under %s%s" % (_num(paint_limit), note), paint_run),
            ("ready", [r.ready if r.ready is not None else inf for r in nb], ready_ok, ready_limit,
             ("at most %s%s" if target else "under %s%s") % (_num(ready_limit), note), ready_run)):
        if not nb:
            continue
        cleans = [r.clean for r in nb]
        state, m, basis, n_clean = p50(vals, cleans, ok, can_add)
        shown = "none" if m is None or m == inf else "%.1f" % m
        name = "%s median %s ms (limit %s ms; %d of %d runs clean, decided on %s runs)" % (label, shown, limit, n_clean, len(nb), basis)
        if state == PASS:
            say("ok %s" % name)
        elif state == FAIL and m != inf and perfclock.MF.report("fast-open %s median" % label, m, held, unit=" ms", say=say):
            say("ok %s (reported: the runner rule)" % name)
        elif state == FAIL:
            fails.append(name)
        elif state == NEED:
            need.append(name)
        else:
            notes.append(name)
        # a clean run over its limit fails on its own
        for r, v in zip(nb, vals):
            if v > per_run and v != inf and r.clean:
                if not perfclock.MF.report("fast-open %s: clean run %s" % (label, r.name), v, per_run, unit=" ms", say=say):
                    fails.append("%s: clean run %s took %.0f ms (a clean run over %s ms%s fails)" % (label, r.name, v, _num(per_run), note))
            elif v > per_run and v != inf:
                say("   note %s: %s took %.0f ms over %s ms, a disturbed run (not clean)" % (label, r.name, v, _num(per_run)))
    # the plain file
    if lv:
        if len(py) == 0:
            fails.append("no measured plain-file run")
        elif nb:
            nbv = [r.paint if r.paint is not None else inf for r in nb]
            pyv = [r.paint for r in py if r.paint is not None]
            if len(pyv) < len(py):
                fails.append("a plain-file run showed no source line")
            elif pyv:
                med_nb, med_py = statistics.median(nbv), statistics.median(pyv)
                name = "notebook paint median %.1f ms at most the plain file's %.1f ms" % (med_nb, med_py)
                if med_nb <= med_py:
                    say("ok %s" % name)
                else:
                    cnb = [r.paint for r in nb if r.clean and r.paint is not None]
                    cpy = [r.paint for r in py if r.clean and r.paint is not None]
                    if len(cnb) >= MIN_CLEAN and len(cpy) >= MIN_CLEAN_PY:
                        m1, m2 = statistics.median(cnb), statistics.median(cpy)
                        name = "notebook paint median %.1f ms at most the plain file's %.1f ms (clean runs: %d and %d)" % (m1, m2, len(cnb), len(cpy))
                        if m1 <= m2:
                            say("ok %s" % name)
                        else:
                            fails.append(name)
                    else:
                        (need if can_add > 0 else notes).append(name + " (clean runs: %d of %d notebook, %d of %d plain)" % (len(cnb), len(nb), len(cpy), len(py)))
    # the structural checks
    by_check = collections.OrderedDict()
    for r in nb:
        for check, detail in structural(r, lv and launch):
            by_check.setdefault(check, []).append("%s: %s" % (r.name, detail))
    names = ["no wait in the open", "no kitty_attach with a tty", "no call_sync", "the open carries the start",
             "no separate start_kernel", "paint before ready", "connected within 50 ms of the ports",
             "no phase gap of 1 s", "kernel phases", "no probe after the warm-up", "VeryLazy after the open",
             "hooks", "trace", "open request"]
    for check in names:
        if check in by_check:
            for line in by_check[check][:4]:
                fails.append("%s: %s" % (check, line))
            if len(by_check[check]) > 4:
                fails.append("%s: and %d more runs" % (check, len(by_check[check]) - 4))
        elif nb and (check not in ("VeryLazy after the open",) or (lv and launch)):
            say("ok %s (%d runs)" % (check, len(nb)))
    for check in by_check:
        if check not in names:
            for line in by_check[check][:4]:
                fails.append("%s: %s" % (check, line))
    for f in fails:
        say("FAIL %s" % f)
    for n in notes:
        if decide:
            say("FAIL %s (undecided: too few clean runs, and DECIDE is on)" % n)
            fails.append(n)
        else:
            say("UNDECIDED %s (too few clean runs: the host was busy)" % n)
    for n in need:
        say(("note, too few clean runs to decide it: %s" if fails else "NEED MORE RUNS %s") % n)
    if fails:
        say("%d FAST-OPEN CHECKS FAILED" % len(fails))
        return 1
    if need:
        return 3
    say("ALL FAST-OPEN CHECKS PASSED")
    return 0


def _num(x):
    """A limit as the lines give it: a whole number as one (600), else one decimal (1002.0)."""
    return "%d" % x if float(x).is_integer() else "%.1f" % x


def cmd_verdict(args):
    try:
        load = os.getloadavg()
        print("host: load average %.1f %.1f %.1f on %d cpus" % (load + (os.cpu_count() or 0,)))
    except OSError:
        pass
    runs = load_set(args.set)
    return verdict(runs, args.target, args.decide, args.can_add, args.lv, args.mode == "launch")


# ---------------------------------------------------------------- self test ---

def _fake_run(root, name, kind, warm, paint, ready, clean, mode="edit", phases=(250, 255, 330), trace=None, marks=None,
              procs=None):
    d = os.path.join(root, name)
    os.makedirs(os.path.join(d, "log"), exist_ok=True)
    t0 = 1000.0
    kv = ["kind=%s" % kind, "warm=%d" % warm, "mode=%s" % mode, "t0_us=%d" % (t0 * 1e6)]
    if paint is not None:
        kv += ["a_us=%d" % ((t0 + paint / 1000.0) * 1e6), "b_us=%d" % ((t0 + paint / 1000.0) * 1e6)]
    with open(os.path.join(d, "run.txt"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(kv) + "\n")
    lines = []
    if ready is not None:
        lines.append("bufreadcmd %.6f" % (t0 + 0.012))
        lines.append("open_return %.6f" % (t0 + 0.060))
        lines.append("ready %.6f k 300" % (t0 + ready / 1000.0))
    for m in marks or []:
        lines.append(m)
    with open(os.path.join(d, "marks.txt"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")
    with open(os.path.join(d, "procs.json"), "w", encoding="utf-8") as fh:
        json.dump(dict(procs or {}, clean=clean), fh)
    if kind == "nb":
        if trace is None:
            trace = {"version": 1, "installed": True, "window": {"read": t0 + 0.012, "ret": t0 + 0.060},
                     "waits": [], "procs": [], "other": {},
                     "rpc": [{"via": "call_blocking", "method": "open", "t": t0 + 0.02, "win": True,
                              "params": {"has_start": True, "keys": ["path", "start_kernel"]}}]}
        with open(os.path.join(d, "trace.json"), "w", encoding="utf-8") as fh:
            json.dump(trace, fh)
        w, c, i = phases
        with open(os.path.join(d, "log", "core.log"), "w", encoding="utf-8") as fh:
            fh.write("INFO kernel ports: written back by the kernel in %d ms\n" % w)
            fh.write("INFO kernel sockets connected %d ms after spawn\n" % c)
            fh.write("INFO kernel idle %d ms after spawn\n" % i)


def cmd_selftest(_args):
    import tempfile
    failures = []

    def case(name, build, want_rc, want_text, **kw):
        # every case at a factor of 1 off a runner (the limits as written) unless it says otherwise
        root = tempfile.mkdtemp(prefix="fast_open_selftest.")
        old = perfclock._factor
        perfclock._factor = kw.get("factor", 1.0)
        try:
            build(root)
            import io
            from contextlib import redirect_stdout
            buf = io.StringIO()
            with redirect_stdout(buf), perfclock.MF.runner_pinned(kw.get("runner", False)):
                rc = verdict(load_set(root), kw.get("target", False), kw.get("decide", False),
                             kw.get("can_add", 0), kw.get("lv", False), kw.get("launch", False))
            text = buf.getvalue()
            if rc != want_rc or want_text not in text:
                failures.append("%s: rc %s (want %s), text has %r: %s" % (name, rc, want_rc, want_text, want_text in text))
                print(text)
            else:
                print("  ok %s" % name)
        finally:
            perfclock._factor = old
            for dp, dn, fn in os.walk(root, topdown=False):
                for f in fn:
                    os.remove(os.path.join(dp, f))
                for d in dn:
                    os.rmdir(os.path.join(dp, d))
            os.rmdir(root)

    def nbset(paints, readies, clean=True, **kw):
        def build(root):
            _fake_run(root, "run-nb-00", "nb", 1, 150, 500, True)
            for i, (p, rd) in enumerate(zip(paints, readies)):
                c = clean[i] if isinstance(clean, list) else clean
                _fake_run(root, "run-nb-%02d" % (i + 1), "nb", 0, p, rd, c, **kw)
        return build

    ten = [140.0] * 10
    case("fast runs pass", nbset(ten, [450.0] * 10), 0, "ALL FAST-OPEN CHECKS PASSED")
    case("ready 550 passes in suite mode", nbset(ten, [550.0] * 10), 0, "ALL FAST-OPEN CHECKS PASSED")
    case("ready 550 fails in target mode", nbset(ten, [550.0] * 10), 1, "FAIL ready median", target=True)
    case("paint over 200 on clean runs fails", nbset([230.0] * 10, [450.0] * 10), 1, "FAIL paint median")
    case("a clean run over 250 fails", nbset([140.0] * 9 + [260.0], [450.0] * 10), 1, "clean run run-nb-10 took 260 ms")
    case("a disturbed run over 250 is a note", nbset([140.0] * 9 + [260.0], [450.0] * 10, clean=[True] * 9 + [False]), 0, "a disturbed run")
    case("busy host: over the limit with 2 clean runs asks for more", nbset([230.0] * 10, [450.0] * 10, clean=[True] * 2 + [False] * 8), 3,
         "NEED MORE RUNS paint median", can_add=10)
    case("busy host after the extra runs is undecided, a pass", nbset([230.0] * 10, [450.0] * 10, clean=[True] * 2 + [False] * 8), 0,
         "UNDECIDED paint median")
    case("busy host with DECIDE fails", nbset([230.0] * 10, [450.0] * 10, clean=[True] * 2 + [False] * 8), 1,
         "FAIL paint median", decide=True)
    case("a disturbed median over the limit with 6 clean runs under it passes",
         nbset([140.0] * 6 + [400.0] * 4, [450.0] * 10, clean=[True] * 6 + [False] * 4), 0, "decided on")
    case("no ready fails", nbset(ten, [None] * 10), 1, "FAIL ready median")

    # the machine factor: every limit held at it (x1.67, GitHub's Ubuntu runner, read a ready median of 606.6 ms
    # against 600 written; its macOS runner, about x4, 748.8 ms with no clean run)
    case("at x1.67 a ready median of 606.6 ms passes (the limit held at 1002)", nbset(ten, [606.6] * 10), 0,
         "ok ready median 606.6 ms (limit under 1002 (x1.67 for this machine) ms", factor=1.67)
    case("at x1.67 paint over its held limit (334) on clean runs fails", nbset([340.0] * 10, [450.0] * 10), 1,
         "FAIL paint median 340.0 ms", factor=1.67)
    case("at x2 a clean run over 1600 (800 held) fails", nbset(ten, [450.0] * 9 + [1700.0]), 1,
         "clean run run-nb-10 took 1700 ms (a clean run over 1600 ms (x2.00 for this machine) fails)", factor=2.0)
    case("on a runner a median over its held limit within 3 times it is reported and passes", nbset(ten, [1300.0] * 10), 0,
         "REPORT fast-open ready median: 1300 ms over its limit 1200 ms", factor=2.0, runner=True)
    case("on a runner a clean run within 3 times its held limit is reported", nbset(ten, [450.0] * 9 + [1700.0]), 0,
         "REPORT fast-open ready: clean run run-nb-10: 1700 ms over its limit 1600 ms", factor=2.0, runner=True)
    case("on a runner a median beyond 3 times its held limit fails", nbset(ten, [3700.0] * 10), 1,
         "FAIL ready median 3700.0 ms", factor=2.0, runner=True)
    case("off a runner a median over its held limit fails", nbset(ten, [1300.0] * 10), 1, "FAIL ready median 1300.0 ms",
         factor=2.0)
    # the clean rule at the factor: a run whose processes ran on the efficiency cores alone (cpu 0.5 s, all of it off
    # core) is the steady state of a clamped machine above a factor of 1, and a disturbed run at 1
    clamped = {"cpu": 0.5, "wait": 0.04, "offcore": 0.5}
    case("x3: runs on the efficiency cores alone are clean and decide (700 ms over 600 held)",
         nbset([700.0] * 10, [1500.0] * 10, procs=clamped), 1, "paint median 700.0 ms (limit under 600 (x3.00 for this machine) ms; 10 of 10 runs clean", factor=3.0)
    case("x3: and within the held limits they pass", nbset([400.0] * 10, [1500.0] * 10, procs=clamped), 0,
         "ALL FAST-OPEN CHECKS PASSED", factor=3.0)
    case("x1: the same runs are disturbed (their time on the efficiency cores)", nbset([230.0] * 10, [450.0] * 10, procs=clamped), 3,
         "NEED MORE RUNS paint median 230.0 ms (limit under 200 ms; 0 of 10 runs clean", can_add=10)
    split = {"cpu": 0.5, "wait": 0.0, "offcore": 0.25}
    case("x3: a run split between the two kinds of cores is still disturbed", nbset([700.0] * 10, [1500.0] * 10, procs=split), 3,
         "0 of 10 runs clean", factor=3.0, can_add=10)
    case("x3: the wait for a CPU is allowed 3 times as much (0.12 s of 0.5 s)",
         nbset([700.0] * 10, [1500.0] * 10, procs={"cpu": 0.5, "wait": 0.12, "offcore": 0.0}), 1, "10 of 10 runs clean", factor=3.0)

    # a run that ended with no ready names what held its window: a wait of anyone's, and the screen it ended on
    def held(root):
        nbset(ten, [450.0] * 10, trace={
            "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1009.9},
            "waits": [{"via": "vim.wait", "who": "other", "where": "lazy/x.lua:12", "win": True, "ms": 9800}],
            "procs": [], "other": {},
            "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": True},
                     "ms": 40}]})(root)
        d = os.path.join(root, "run-nb-03")
        with open(os.path.join(d, "run.txt"), "a", encoding="utf-8") as fh:
            fh.write("error=no ready within 10 s\n")
        with open(os.path.join(d, "screen.txt"), "w", encoding="utf-8") as fh:
            fh.write("# cell 1\n\nPress ENTER or type command to continue\n")
    case("a run with no ready names the wait that held its window", held, 1,
         "note run-nb-03: in the window, vim.wait of other at lazy/x.lua:12 took 9800 ms")
    case("and the screen it ended on", held, 1, "note run-nb-03: its screen at the end: Press ENTER or type command")
    case("and its marks after t0", held, 1, "note run-nb-03: marks bufreadcmd +12, open_return +60, ready +450")
    bad_phase = nbset(ten, [450.0] * 10, phases=(250, 1450, 1500))
    case("connected 1.2 s after the ports fails", bad_phase, 1, "FAIL connected within 50 ms of the ports")
    case("a kernel that boots late (written back at 1.3 s) is not a phase fault", nbset(ten, [450.0] * 10, phases=(1300, 1305, 1380)), 0,
         "ALL FAST-OPEN CHECKS PASSED")
    case("a separate start_kernel fails", nbset(ten, [450.0] * 10, trace={
        "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1000.06}, "waits": [], "procs": [], "other": {},
        "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": False}},
                {"via": "call", "method": "start_kernel", "t": 1000.09, "win": False}]}), 1, "FAIL the open carries the start")
    case("a wait in the window fails", nbset(ten, [450.0] * 10, trace={
        "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1000.06},
        "waits": [{"via": "vim.wait", "who": "jupynvim", "where": "lua/jupynvim/init.lua:1", "win": True, "ms": 70}],
        "procs": [], "other": {}, "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": True}}]}),
         1, "FAIL no wait in the open")
    case("a kitty_attach with a tty fails", nbset(ten, [450.0] * 10, trace={
        "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1000.06}, "waits": [], "procs": [], "other": {},
        "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": True}},
                {"via": "call", "method": "kitty_attach", "t": 1000.1, "win": False, "params": {"tty": "/dev/tty"}}]}),
         1, "FAIL no kitty_attach with a tty")
    case("a probe after the warm-up fails", nbset(ten, [450.0] * 10, trace={
        "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1000.06}, "waits": [],
        "procs": [{"via": "vim.system", "who": "C", "where": "[C]", "t": 1000.2, "win": False, "cmd": ["/x/python3", "-c", "import sys"], "probe": True}],
        "other": {}, "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": True}}]}),
         1, "FAIL no probe after the warm-up")
    case("a probe by vim.fn.system after the warm-up fails", nbset(ten, [450.0] * 10, trace={
        "version": 1, "installed": True, "window": {"read": 1000.012, "ret": 1000.06},
        "waits": [{"via": "vim.fn.system", "who": "jupynvim", "where": "lua/jupynvim/init.lua:2773", "t": 1000.2, "win": False,
                   "cmd": ["/x/python3", "-c", "import sys"], "probe": True, "ms": 20}],
        "procs": [], "other": {}, "rpc": [{"via": "call_blocking", "method": "open", "t": 1000.02, "win": True, "params": {"has_start": True}}]}),
         1, "FAIL no probe after the warm-up")
    case("paint after ready fails", nbset([450.0] * 10, [440.0] * 10), 1, "FAIL paint before ready")
    case("launch with VeryLazy before the open's return fails",
         nbset(ten, [450.0] * 10, mode="launch", marks=["verylazy 1000.030000"]), 1, "FAIL VeryLazy after the open", lv=True, launch=True)

    def lv_set(nb_paint, py_paint, clean_nb=True, clean_py=True):
        def build(root):
            _fake_run(root, "run-nb-00", "nb", 1, 150, 500, True)
            _fake_run(root, "run-py-00", "py", 1, 150, None, True)
            for i in range(10):
                _fake_run(root, "run-nb-%02d" % (i + 1), "nb", 0, nb_paint, 450.0, clean_nb)
            for i in range(5):
                _fake_run(root, "run-py-%02d" % (i + 1), "py", 0, py_paint, None, clean_py)
        return build

    case("notebook at most the plain file passes", lv_set(150.0, 160.0), 0, "ok notebook paint median 150.0 ms at most the plain file's 160.0", lv=True)
    case("notebook slower than the plain file on clean runs fails", lv_set(170.0, 150.0), 1, "FAIL notebook paint median", lv=True)
    case("notebook slower than the plain file on busy runs asks for more", lv_set(170.0, 150.0, False, False), 3,
         "NEED MORE RUNS notebook paint median", lv=True, can_add=10)
    if failures:
        print("FAIL %d verdict cases" % len(failures))
        for f in failures:
            print("  " + f)
        return 1
    print("ALL FAST-OPEN VERDICT CASES PASSED")
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("sample")
    s.add_argument("--root", type=int, required=True)
    s.add_argument("--also", type=int, action="append", default=[])
    s.add_argument("--out", required=True)
    s.add_argument("--stop", required=True)
    s.add_argument("--ready", required=True)
    s.add_argument("--begin")
    s.add_argument("--interval", type=float, default=0.02)
    s.add_argument("--max", type=float, default=110.0)
    s.set_defaults(fn=cmd_sample)
    v = sub.add_parser("verdict")
    v.add_argument("--set", required=True)
    v.add_argument("--target", action="store_true")
    v.add_argument("--decide", action="store_true")
    v.add_argument("--can-add", type=int, default=0)
    v.add_argument("--mode", default="edit")
    v.add_argument("--lv", action="store_true")
    v.set_defaults(fn=cmd_verdict)
    t = sub.add_parser("selftest")
    t.set_defaults(fn=cmd_selftest)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
