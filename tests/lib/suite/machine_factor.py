"""The machine factor of the timed checks, for the Python helpers (not an entry point).

One number for a whole suite run: how much slower this machine runs than the 16 core M3 Max the limits were set on,
clamp(max(cpu, timer), 1, 8). tests/lib/suite/machine_factor.lua measures it and says what it is made of; the suite
measures it once (tests/lib/suite/machine_factor.sh) and exports JNV_MACHINE_FACTOR, which this module reads. With no
such variable it reads the run's kept reading ($JNV_RUN_ROOT/machine_factor), else measures one now in a Neovim of its
own and keeps it there. On this Mac at rest it is 1.00 and every limit is as written.

  factor()      the factor (at least 1)
  limit(x)      an absolute upper bound held at this machine's speed: x times the factor
  ratio(r)      a ratio limit 1 + m held at it: 1 + m times the factor, at most RATIO_CAP (never under r)
  note()        " (x<f> for this machine)" after a limit, "" at 1
  pinned(f)     a context in which the factor is f (a rule's own check on made-up figures reads the same everywhere)
  report(...)   the runner rule of a measurement over its limit (below): True when it is reported and passes
  runner_pinned(on)  a context in which this is a GitHub runner or not (GITHUB_ACTIONS set to true, or unset)
"""
import contextlib
import os
import shutil
import subprocess

CAP = 8.0
RATIO_CAP = 1.5
HERE = os.path.dirname(os.path.abspath(__file__))
MEASURE = os.path.join(HERE, "machine_factor.lua")

_cached = None


def _measure():
    """A reading made now: its two lines as they are kept (the reading, what it is made of), or None when no Neovim
    gave one."""
    nvim = os.environ.get("JNV_NVIM") or shutil.which("nvim")
    if not nvim:
        return None
    try:
        out = subprocess.run([nvim, "--clean", "--headless", "-l", MEASURE, "--measure"], capture_output=True,
                             text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    text = out.stdout
    return text if out.returncode == 0 and text[:1].isdigit() else None


def factor():
    """The factor of this run (see the module's docstring)."""
    global _cached
    try:
        set_ = float(os.environ.get("JNV_MACHINE_FACTOR", ""))
        return max(1.0, set_)
    except ValueError:
        pass
    if _cached is not None:
        return _cached
    root = os.environ.get("JNV_RUN_ROOT", "")
    path = os.path.join(root, "machine_factor") if root else ""
    line = None
    if path and os.path.exists(path):
        try:
            with open(path) as fh:
                line = fh.readline().strip() or None
        except OSError:
            line = None
    if not (line and line[:1].isdigit()):
        text = _measure()
        line = text.splitlines()[0] if text else None
        if text and path:
            try:
                with open(path, "w") as fh:
                    fh.write(text)
            except OSError:
                pass
    try:
        _cached = max(1.0, min(CAP, float(line.split()[0]))) if line else 1.0
    except ValueError:
        _cached = 1.0
    os.environ["JNV_MACHINE_FACTOR"] = "%.2f" % _cached
    return _cached


def limit(x):
    return x * factor()


def ratio(r):
    return max(r, min(RATIO_CAP, 1.0 + (r - 1.0) * factor()))


def note():
    f = factor()
    return "" if f <= 1.0 else " (x%.2f for this machine)" % f


# The runner rule of a measurement (a performance figure against its budget, never a functional check): on a GitHub
# runner (GITHUB_ACTIONS=true) a figure over its limit (the limit already held at the machine factor) but within
# RUNNER_SLACK times it prints a REPORT line that names the check, the figure and the limit, and passes; beyond that
# it fails. Anywhere else a figure over its limit fails, as always (tests/lib/suite/machine_factor.lua says the same;
# tests/ci/check_log.py lists the REPORT lines of a run and does not count them as failures).
RUNNER_SLACK = 3


def on_runner():
    """On a GitHub runner?"""
    return os.environ.get("GITHUB_ACTIONS") == "true"


def num(x):
    """A figure as a REPORT line gives it: four significant digits, a whole number from 1000 on."""
    return "%.0f" % x if abs(x) >= 1000 else "%.4g" % x


def report(check, figure, limit, unit="", base=0.0, runner=None, say=None):
    """The verdict of a measurement over its limit, called when the check's own comparison missed (`ok = figure <=
    limit or report(...)`): True when the miss is reported (the REPORT line printed, through `say`, print by default:
    the check passes), False when it fails. `base` is what the figure and the limit count from (1 for a ratio, whose
    margin over 1 is what RUNNER_SLACK multiplies); `runner` stands for GITHUB_ACTIONS (the rule's own checks)."""
    if runner is None:
        runner = on_runner()
    if not runner or figure != figure or limit - base <= 0 or figure - base > RUNNER_SLACK * (limit - base):
        return False
    line = "REPORT %s: %s%s over its limit %s%s%s, within %d times it on a GitHub runner: reported, not failed" % (
        check, num(figure), unit, num(limit), unit, note(), RUNNER_SLACK)
    (say or print)(line)
    return True


@contextlib.contextmanager
def pinned(f):
    """The factor is f inside the block (JNV_MACHINE_FACTOR set, the old value back after)."""
    old = os.environ.get("JNV_MACHINE_FACTOR")
    os.environ["JNV_MACHINE_FACTOR"] = "%.2f" % f
    try:
        yield
    finally:
        if old is None:
            os.environ.pop("JNV_MACHINE_FACTOR", None)
        else:
            os.environ["JNV_MACHINE_FACTOR"] = old


@contextlib.contextmanager
def runner_pinned(on):
    """Inside the block this is a GitHub runner (on: GITHUB_ACTIONS=true) or not (unset), the old value back after: a
    rule's own check on made-up figures, which expects a miss to fail, reads the same on a runner."""
    old = os.environ.get("GITHUB_ACTIONS")
    if on:
        os.environ["GITHUB_ACTIONS"] = "true"
    else:
        os.environ.pop("GITHUB_ACTIONS", None)
    try:
        yield
    finally:
        if old is None:
            os.environ.pop("GITHUB_ACTIONS", None)
        else:
            os.environ["GITHUB_ACTIONS"] = old
