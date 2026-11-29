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
