#!/usr/bin/env python3
"""
Redraw rate and event loop lateness of one notebook under a stream burst, on a
real editor with a real backend and kernel: Neovim runs headless with a UI
attached over its socket (every `flush` of the UI is timestamped), the plugin
is set up the way tests/e2e/lua_e2e.lua sets it up, and a notebook with two
cells runs in it.

  R1  `for i in tqdm(range(3000), mininterval=0, miniters=1): time.sleep(0.001)`:
      a progress bar rewritten about a thousand times a second.
        B2   renders of the notebook and UI flushes: at most 32 in every 1 s window
  R2  100,000 flushed prints of 72 bytes:
        B2   the same
        B6   the event loop's lateness, a 5 ms timer's tick against its time:
             p99 at most 33 ms, max at most 100 ms
  R3  after both cells are idle (no frame pending, nothing drawn for a while):
      the notebook's rows, text mode, equal what a fresh open of the saved notebook
      shows: the progress bar's last frame, the head rows of the print, the
      `N lines hidden (100000 total)` row and the tail rows.

B2 counts, so it decides at any load. B6 is a timed check and follows the plan's
load rule: over its limit it fails only when the 1-minute load average before
and after the run was at most the CPU count; otherwise R2 runs again (3 tries)
and then prints UNDECIDED and passes. JNV_COALESCE_DECIDE=1 turns UNDECIDED into
a failure. The wait for a cell to become idle is a hang guard, not a budget: how long a
burst takes is the kernel's own speed (a bare jupyter_client takes 26.5 s for R2's prints where
the whole run here takes 25.9 s on a 16-core Mac; a 3-vCPU CI VM took 87 s alone and past 300 s
beside two other sections). So a cell has 300 s, and past them as long as its output grew in the
last 30 s, at most 900 s in all; a cell that is not idle by then and whose output stood still for
30 s, or that ran 900 s, fails the run.

Run by tests/run_all.sh (section "redraw rate"), or alone inside the run env:
  bash -c 'source tests/lib/suite/test_env.sh; python tests/e2e/redraw_rate.py'
JUPYNVIM_CORE=<binary> runs another backend build; `nvim` is the first one on PATH.
"""
import json
import math
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

import msgpack

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CORE = os.environ.get("JUPYNVIM_CORE") or os.path.join(ROOT, "core/target/release/jupynvim-core")
DECIDE = os.environ.get("JNV_COALESCE_DECIDE") == "1"
IDLE_CAP = 300.0
# past IDLE_CAP the wait goes on while the cell's output grew in this many seconds (a run still making progress), at
# most IDLE_CEIL s in all: three times the cap, as sections_spec.sh's fake suites get 3 x DEADLINE. The slowest run
# seen needed about 360 s (R2 on the 3-vCPU CI VM beside two other sections, past 300 s; 87 s alone there), so a
# throughput regression that works off a backlog for longer still fails.
PROGRESS_S = 30.0
IDLE_CEIL = 3 * IDLE_CAP
IDLE_DETAIL = (f"not idle, and its output stood still for {PROGRESS_S:.0f} s past the {IDLE_CAP:.0f} s, "
               f"or it ran {IDLE_CEIL:.0f} s")
WINDOW_MAX = 32
LATE_P99_MS = 33.0
LATE_MAX_MS = 100.0
PROBE_MS = 5

PASS, FAIL = 0, 0


def report(name, ok, detail=""):
    global PASS, FAIL
    PASS += int(ok)
    FAIL += int(not ok)
    print(f"  {'[PASS]' if ok else '[FAIL]'} {name}{(' -- ' + detail) if detail and not ok else ''}", flush=True)


def note(msg):
    print(f"    {msg}", flush=True)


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


# ── a Neovim msgpack-RPC client with a UI attached ───────────────────────────
class Nvim:
    def __init__(self, sock_path, timeout=30.0):
        deadline = time.time() + timeout
        self.sock = None
        while time.time() < deadline:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(sock_path)
                self.sock = s
                break
            except OSError:
                s.close()
                time.sleep(0.05)
        if self.sock is None:
            raise RuntimeError(f"nvim never listened on {sock_path}")
        self.lock = threading.Lock()
        self.cv = threading.Condition()
        self.next_id = 1
        self.replies = {}
        self.flush_t = []
        self.flush_on = False
        self.dead = False
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        up = msgpack.Unpacker(raw=False, max_buffer_size=1 << 30)
        while True:
            try:
                data = self.sock.recv(1 << 20)
            except OSError:
                break
            if not data:
                break
            at = time.monotonic()
            up.feed(data)
            for msg in up:
                kind = msg[0]
                if kind == 1:
                    with self.cv:
                        self.replies[msg[1]] = (msg[2], msg[3])
                        self.cv.notify_all()
                elif kind == 2 and msg[1] == "redraw":
                    if self.flush_on:
                        for ev in msg[2]:
                            if ev and ev[0] == "flush":
                                self.flush_t.append(at)
                elif kind == 0:
                    with self.lock:
                        self.sock.sendall(msgpack.packb([1, msg[1], None, None]))
        with self.cv:
            self.dead = True
            self.cv.notify_all()

    def request(self, method, *args, timeout=120.0):
        with self.lock:
            mid = self.next_id
            self.next_id += 1
            self.sock.sendall(msgpack.packb([0, mid, method, list(args)]))
        end = time.time() + timeout
        with self.cv:
            while mid not in self.replies:
                if self.dead:
                    raise RuntimeError(f"nvim went away during {method}")
                left = end - time.time()
                if left <= 0:
                    raise RuntimeError(f"nvim did not answer {method} in {timeout} s")
                self.cv.wait(left)
            err, res = self.replies.pop(mid)
        if err:
            raise RuntimeError(f"{method}: {err}")
        return res

    def lua(self, code, *args, timeout=120.0):
        return self.request("nvim_exec_lua", code, list(args), timeout=timeout)


# ── the editor ───────────────────────────────────────────────────────────────
INIT_LUA = """
vim.opt.runtimepath:prepend(%(root)r)
vim.o.swapfile = false
require("jupynvim").setup({ log_level = "info", core_path = %(core)r, auto_venv = false })
"""

# The probe: a 5 ms timer on the editor's loop. Every tick notes the time, the render count and the
# frame clock's counters when there is one, so a window of ticks gives renders per second, and
# the gap between two ticks, less the 5 ms, is how long the loop was kept from its timer.
PROBE_LUA = """
local P = { t = {}, r = {}, f = {}, n = 0 }
_G.__probe = P
local R = require("jupynvim.notebook.render")
local okF, F = pcall(require, "jupynvim.notebook.frame")
local hr = vim.uv.hrtime
P.timer = vim.uv.new_timer()
P.timer:start(%(ms)d, %(ms)d, function()
  local n = P.n + 1
  P.n = n
  P.t[n] = hr()
  P.r[n] = R._render_n or 0
  local fr = 0
  if okF and type(F) == "table" and F._stats then
    for _, s in pairs(F._stats) do fr = fr + (s.frames or 0) end
  end
  P.f[n] = fr
end)
"""

PROBE_STOP_LUA = """
local P = _G.__probe
if P and P.timer then P.timer:stop(); P.timer:close(); P.timer = nil end
_G.__probe = nil
return { t = P.t, r = P.r, f = P.f }
"""


class Editor:
    def __init__(self, workdir, nb_path):
        self.workdir = workdir
        self.nb_path = nb_path
        self.sock_path = os.path.join(workdir, "nvim.sock")
        init = os.path.join(workdir, "init.lua")
        with open(init, "w") as f:
            f.write(INIT_LUA % {"root": ROOT, "core": CORE})
        self.proc = subprocess.Popen(
            [shutil.which("nvim") or "nvim", "--headless", "--listen", self.sock_path, "-i", "NONE", "-u", init],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True)
        self.nv = Nvim(self.sock_path)
        self.nv.request("nvim_ui_attach", 120, 40, {"ext_linegrid": True, "rgb": True})
        self.nv.flush_on = True

    def version(self):
        return self.nv.lua("local v = vim.version(); return v.major .. '.' .. v.minor .. '.' .. v.patch")

    def open(self):
        self.nv.request("nvim_command", "edit " + self.nb_path.replace(" ", "\\ "))
        ok = self.wait_lua(
            "local nb = require('jupynvim.notebook').get(vim.api.nvim_get_current_buf());"
            " return nb ~= nil and nb.kernel_started == true", 90)
        if not ok:
            raise RuntimeError("the notebook did not open with a started kernel in 90 s")
        return self.nv.lua("return vim.api.nvim_get_current_buf()")

    def wait_lua(self, expr, secs, every=0.1):
        end = time.time() + secs
        while time.time() < end:
            if self.nv.lua(expr):
                return True
            time.sleep(every)
        return False

    def run_cell(self, idx):
        """Put the cursor on cell idx (1-based) and run it; returns its execution count before."""
        return self.nv.lua("""
            local idx = ...
            local buf = vim.api.nvim_get_current_buf()
            local nb = require('jupynvim.notebook').get(buf)
            local r = require('jupynvim.notebook.cellmode').ranges(buf)[idx]
            local ec = nb.cells[idx].execution_count
            vim.api.nvim_win_set_cursor(0, { r.start + 1, 0 })
            require('jupynvim').run_cell(buf, { advance = false })
            return (type(ec) == 'number') and ec or 0
        """, idx)

    def wait_idle(self, idx, before, cap=IDLE_CAP, progress=PROGRESS_S):
        """The cell ran (its execution count moved) and is idle. Returns the seconds it took, or None: not idle
        after `cap` s and its output (the count of outputs and each stream's length) the same for `progress` s,
        or not idle after IDLE_CEIL s."""
        t0 = time.time()
        expr = """
            local idx, before = ...
            local nb = require('jupynvim.notebook').get(vim.api.nvim_get_current_buf())
            local OT = require('jupynvim.notebook.outtext')
            local c = nb.cells[idx]
            local st = nb.cell_state[c.id]
            local ec = (type(c.execution_count) == 'number') and c.execution_count or 0
            local size = { tostring(#(c.outputs or {})) }
            for _, o in ipairs(c.outputs or {}) do
              if o.output_type == 'stream' then size[#size + 1] = tostring(OT.text_key(o)) end
            end
            return { ec ~= before and st ~= nil and st.exec_state == 'idle', table.concat(size, ':') }
        """
        size, grew = None, t0
        while True:
            idle, now_size = self.nv.lua(expr, idx, before)
            now = time.time()
            if idle:
                return now - t0
            if now_size != size:
                size, grew = now_size, now
            if now - t0 >= cap and (now - grew >= progress or now - t0 >= IDLE_CEIL):
                return None
            time.sleep(0.2)

    def settle(self, quiet=0.7, cap=60.0):
        """Nothing is drawn any more: no frame or sync pending, and neither the render count nor the
        flush count moved for `quiet` seconds. Returns True when it got there."""
        end = time.time() + cap
        last, since = None, time.time()
        while time.time() < end:
            cur = self.nv.lua("""
                local buf = vim.api.nvim_get_current_buf()
                local R = require('jupynvim.notebook.render')
                return { R._render_n or 0, require('jupynvim')._output_sync_pending(buf) and 1 or 0 }
            """)
            sig = (cur[0], cur[1], len(self.nv.flush_t))
            if sig != last or cur[1] == 1:
                last, since = sig, time.time()
            elif time.time() - since >= quiet:
                return True
            time.sleep(0.1)
        return False

    def lines(self):
        return self.nv.lua("return vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false)")

    def close(self):
        try:
            self.nv.request("nvim_command", "qa!", timeout=10)
        except Exception:  # noqa: BLE001
            pass
        try:
            self.proc.wait(timeout=15)
        except Exception:  # noqa: BLE001
            pass
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except Exception:  # noqa: BLE001
                pass
        if self.proc.poll() is None:
            self.proc.kill()


# ── the measures ─────────────────────────────────────────────────────────────
def max_in_window(times, window=1.0):
    """The most events in any window of `window` seconds (windows end at an event)."""
    best, j = 0, 0
    for i, t in enumerate(times):
        while times[j] <= t - window:
            j += 1
        best = max(best, i - j + 1)
    return best


def render_windows(probe, window_ns=1_000_000_000):
    """(most renders, most frames) in any 1 s window, from the probe's samples: the count at the
    first tick inside the window against the count at the last one before it."""
    ts, rs, fs = probe["t"], probe["r"], probe["f"]
    best_r = best_f = 0
    j = 0
    for i in range(len(ts)):
        while ts[j] <= ts[i] - window_ns:
            j += 1
        base = max(j - 1, 0)
        best_r = max(best_r, rs[i] - rs[base])
        best_f = max(best_f, fs[i] - fs[base])
    return best_r, best_f


def lateness_ms(probe):
    ts = probe["t"]
    return [max(0.0, (ts[i] - ts[i - 1]) / 1e6 - PROBE_MS) for i in range(1, len(ts))]


def pct(xs, p):
    if not xs:
        return 0.0
    s = sorted(xs)
    k = min(len(s) - 1, max(0, int(math.ceil(p / 100.0 * len(s))) - 1))
    return s[k]


class Run:
    """One run of one cell with the probe and the flush stamps around it."""

    def __init__(self, ed, idx, label):
        self.ed, self.idx, self.label = ed, idx, label

    def go(self):
        ed = self.ed
        ed.nv.lua(PROBE_LUA % {"ms": PROBE_MS})
        ed.nv.flush_t.clear()
        self.load0 = load1()
        before = ed.run_cell(self.idx)
        t0 = time.monotonic()
        took = ed.wait_idle(self.idx, before)
        ed.settle()
        self.t_end = time.monotonic()
        self.load1 = load1()
        self.took = took
        self.flush = [t for t in ed.nv.flush_t if t >= t0]
        self.probe = ed.nv.lua(PROBE_STOP_LUA)
        self.n_before = before
        return took is not None


def make_notebook(path):
    r1 = ("import time\nfrom tqdm import tqdm\n"
          "for i in tqdm(range(3000), mininterval=0, miniters=1):\n    time.sleep(0.001)")
    r2 = 'for i in range(100000):\n    print(f"line {i:06d} " + "x" * 60, flush=True)'
    nb = {
        "cells": [
            {"cell_type": "code", "id": "r1", "metadata": {}, "source": r1, "execution_count": None, "outputs": []},
            {"cell_type": "code", "id": "r2", "metadata": {}, "source": r2, "execution_count": None, "outputs": []},
        ],
        "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
        "nbformat": 4, "nbformat_minor": 5,
    }
    with open(path, "w") as f:
        json.dump(nb, f)


def check_b2(label, run):
    renders, frames = render_windows(run.probe)
    flushes = max_in_window(run.flush)
    n = len(run.flush)
    dur = run.t_end - (run.flush[0] if run.flush else run.t_end)
    note(f"{label}: idle after {run.took if run.took is None else round(run.took, 1)} s, "
         f"{n} flushes (at most {flushes} in 1 s), renders at most {renders} in 1 s, "
         f"frames at most {frames} in 1 s, load {run.load0:.1f} to {run.load1:.1f}")
    report(f"{label} B2 renders of the notebook: at most {WINDOW_MAX} in every 1 s window",
           renders <= WINDOW_MAX, f"{renders} in one second")
    report(f"{label} B2 UI flushes: at most {WINDOW_MAX} in every 1 s window",
           flushes <= WINDOW_MAX, f"{flushes} in one second ({n} in {dur:.1f} s)")
    return renders, flushes


def b6_numbers(run):
    late = lateness_ms(run.probe)
    return pct(late, 99), max(late or [0.0]), len(late)


def main():
    if not os.environ.get("JNV_RUN_ROOT"):
        print("FAIL redraw rate: no run environment; run it inside tests/lib/suite/test_env.sh")
        return 1
    if not os.path.exists(CORE):
        print(f"SKIP redraw rate: build core first ({CORE})")
        return 0
    if not shutil.which("nvim"):
        print("FAIL redraw rate: no nvim on PATH")
        return 1
    work = tempfile.mkdtemp(prefix="jnv_redraw_", dir=os.environ.get("TMPDIR"))
    nb_path = os.path.join(work, "burst.ipynb")
    make_notebook(nb_path)
    ed = None

    def _alarm(*_):
        print("FAIL redraw rate: hard cap reached (2400 s)", flush=True)
        if ed is not None:
            ed.close()
        os._exit(1)

    signal.signal(signal.SIGALRM, _alarm)
    signal.alarm(2400)
    try:
        ed = Editor(work, nb_path)
        print(f"redraw rate (nvim {ed.version()}, backend {os.path.basename(CORE)})", flush=True)
        ed.open()

        # R1: the progress bar
        r1 = Run(ed, 1, "R1")
        ok1 = r1.go()
        report(f"R1 the cell is idle within {IDLE_CAP:.0f} s, or later while its output grows", ok1, IDLE_DETAIL)
        if ok1:
            check_b2("R1", r1)

        # R2: 100,000 prints
        ncpu = os.cpu_count() or 1
        r2 = None
        for attempt in range(1, 4):
            r2 = Run(ed, 2, "R2")
            ok2 = r2.go()
            report(f"R2 the cell is idle within {IDLE_CAP:.0f} s, or later while its output grows", ok2, IDLE_DETAIL)
            if not ok2:
                break
            renders, flushes = check_b2("R2", r2)
            p99, mx, nticks = b6_numbers(r2)
            note(f"R2: lateness of the {PROBE_MS} ms probe over {nticks} ticks: p99 {p99:.1f} ms, max {mx:.1f} ms "
                 f"(attempt {attempt})")
            over = p99 > LATE_P99_MS or mx > LATE_MAX_MS or FORCE_OVER
            quiet = max(r2.load0, r2.load1) <= ncpu
            if not over:
                report(f"R2 B6 lateness p99 at most {LATE_P99_MS:.0f} ms", True)
                report(f"R2 B6 lateness max at most {LATE_MAX_MS:.0f} ms", True)
                break
            if bool(QUIET):
                defer("R2 B6 lateness", f"p99 {p99:.1f} ms, max {mx:.1f} ms at load {r2.load0:.1f} to {r2.load1:.1f}")
                break
            if quiet or attempt == 3 and DECIDE:
                report(f"R2 B6 lateness p99 at most {LATE_P99_MS:.0f} ms", p99 <= LATE_P99_MS,
                       f"p99 {p99:.1f} ms at load {r2.load0:.1f} to {r2.load1:.1f}")
                report(f"R2 B6 lateness max at most {LATE_MAX_MS:.0f} ms", mx <= LATE_MAX_MS,
                       f"max {mx:.1f} ms at load {r2.load0:.1f} to {r2.load1:.1f}")
                break
            note(f"R2 B6 over its limit at load {r2.load0:.1f} to {r2.load1:.1f} on {ncpu} CPUs: not a measurement")
            if attempt == 3:
                print(f"  [PASS] R2 B6 UNDECIDED (load {max(r2.load0, r2.load1):.1f} on {ncpu} CPUs)", flush=True)
                global PASS
                PASS += 1

        # R3: what is drawn equals a fresh open of the saved notebook
        live = ed.lines()
        ed.nv.request("nvim_command", "write")
        ed.nv.request("nvim_command", "bwipeout!")
        buf = ed.open()
        ed.settle()
        fresh = ed.lines()
        ed.nv.request("nvim_command", "bwipeout!")
        same = live == fresh
        detail = ""
        if not same:
            for i in range(max(len(live), len(fresh))):
                a = live[i] if i < len(live) else "<none>"
                b = fresh[i] if i < len(fresh) else "<none>"
                if a != b:
                    detail = f"row {i + 1}: live {a[:90]!r} fresh {b[:90]!r} ({len(live)} and {len(fresh)} rows)"
                    break
        report("R3 the live rows equal a fresh open of the saved notebook (both cells)", same, detail)
        text = "\n".join(live)
        report("R3 the progress bar ends at 100% with 3000/3000", "100%" in text and "3000/3000" in text,
               "no 3000/3000 row")
        report("R3 the long print shows its head, the hidden count and its tail",
               "line 000000 " in text and "(100000 total)" in text and "line 099999 " in text,
               "head, `(100000 total)` or `line 099999` missing")
        if buf is None:
            report("R3 reopen", False, "no buffer")
    except Exception as e:  # noqa: BLE001
        report("redraw rate run", False, f"crash: {e!r}")
    finally:
        signal.alarm(0)
        if ed is not None:
            ed.close()
        shutil.rmtree(work, ignore_errors=True)
    print(f"\nredraw rate: {PASS}/{PASS + FAIL} passed", flush=True)
    if deferred_end():
        return 0
    return 0 if FAIL == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
