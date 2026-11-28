#!/usr/bin/env python3
"""The helper of tests/lib/open/lazyvim.sh: what is easier in Python than in sh.

    python3 -I tests/lib/open/lazyvim_check.py hash FIXTURE_DIR
    python3 -I tests/lib/open/lazyvim_check.py pins LOCKFILE LAZY_DIR
    python3 -I tests/lib/open/lazyvim_check.py shims SHIM_DIR SPAWN_LOG
    python3 -I tests/lib/open/lazyvim_check.py watch --root PID --marks FILE --spawns FILE

hash   the first 12 hex digits of the sha256 over the fixture's files, in the
       sorted order of their relative paths, each as its path and its bytes
       (so a changed, added, removed or renamed file changes it, and the order
       a directory lists in does not); .DS_Store is no part of the fixture.
pins   `git rev-parse HEAD` in LAZY_DIR/<name> for every name of LOCKFILE; a
       line for each plugin that is not at its commit, and exit 1. A plugin
       dir with no .git is named as such (git run there would answer for the
       repo around it, such as the checkout the home sits in).
shims  a perl wrapper in SHIM_DIR for each tool a start must not run (git,
       curl, wget, npm, tree-sitter, cc and the other compilers, make, node),
       which appends "<name> <epoch> <arguments>" to SPAWN_LOG and runs the
       real tool: a spawn by name is seen however short it lives.
watch  the verdict of a LazyVim start (what `bash tests/lib/open/lazyvim.sh
       check` runs while Neovim runs in a pane): samples the process tree
       under PID every 20 ms (a spawn by path that lives a few tens of
       milliseconds is seen too), reads the marks the fixture's hooks wrote
       and the spawn log, and checks that
         - VimEnter and VeryLazy were reached within 10 s of the start ("t0"),
         - jupynvim loaded (the User LazyLoad mark) before VeryLazy,
         - the merged options are offline: no treesitter parser, mason tool
           or mason-lspconfig server to install, every lspconfig server with
           mason = false (the "offline" mark),
         - no forbidden tool ran from the start until 2 s after VeryLazy
           (a node that is a language server is no spawn of that kind),
         - Neovim quit by itself (the "quit" mark) within the limit.
       It prints `ok ...` and `FAIL ...` lines and exits 1 on the first FAIL.

Stdlib only.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

# what must not run from the start until QUIET_AFTER_VERYLAZY s after VeryLazy
FORBIDDEN = ("git", "curl", "wget", "npm", "npx", "tree-sitter", "cc", "gcc", "clang", "c++", "make", "node")
QUIET_AFTER_VERYLAZY = 2.0
REACH_WITHIN = 10.0
# a node that serves a language server is not a spawn of the kind
LSP_NODE_RE = re.compile(r"lang(?:uage)?[-_ ]?server", re.I)
POLL = 0.02


def fixture_hash(root):
    files = []
    for top, dirs, names in os.walk(root):
        dirs.sort()
        for n in names:
            if n == ".DS_Store":
                continue
            full = os.path.join(top, n)
            files.append((os.path.relpath(full, root).replace(os.sep, "/"), full))
    files.sort()
    h = hashlib.sha256()
    for rel, full in files:
        with open(full, "rb") as f:
            data = f.read()
        h.update(rel.encode("utf-8") + b"\0" + data + b"\0")
    return h.hexdigest()[:12]


def check_pins(lock_path, lazy_dir):
    with open(lock_path, "r", encoding="utf-8") as f:
        lock = json.load(f)
    bad = []
    for name in sorted(lock):
        want = lock[name].get("commit", "")
        d = os.path.join(lazy_dir, name)
        if not os.path.isdir(d):
            bad.append(f"{name} is not installed (the lock pins {want})")
            continue
        if not os.path.exists(os.path.join(d, ".git")):
            bad.append(f"{name} has no git dir in {d} (the lock pins {want})")
            continue
        r = subprocess.run(["git", "-C", d, "rev-parse", "HEAD"], capture_output=True, text=True)
        got = r.stdout.strip()
        if r.returncode != 0 or got != want:
            bad.append(f"{name} is at {got or '?'}, the lock pins {want}")
    return len(lock), bad


def _perl_quote(s):
    return "'" + s.replace("\\", "\\\\").replace("'", "\\'") + "'"


def make_shims(shim_dir, log):
    os.makedirs(shim_dir, exist_ok=True)
    path = [p for p in os.environ.get("PATH", "").split(os.pathsep)
            if p and os.path.realpath(p) != os.path.realpath(shim_dir)]
    made = []
    for name in FORBIDDEN:
        real = shutil.which(name, path=os.pathsep.join(path))
        if not real:
            continue
        script = (
            "#!/usr/bin/perl\n"
            "use Time::HiRes qw(time);\n"
            f"my $name = {_perl_quote(name)};\n"
            f"my $real = {_perl_quote(real)};\n"
            f"if (open(my $fh, '>>', {_perl_quote(log)})) {{\n"
            "  printf $fh \"%s %.6f %s\\n\", $name, time, join(' ', @ARGV);\n"
            "  close $fh;\n"
            "}\n"
            "exec { $real } $name, @ARGV or die \"exec $real: $!\";\n"
        )
        target = os.path.join(shim_dir, name)
        with open(target, "w") as f:
            f.write(script)
        os.chmod(target, 0o755)
        made.append(name)
    return made


def _forbidden(exe, args):
    if exe not in FORBIDDEN:
        return False
    if exe == "node" and LSP_NODE_RE.search(args):
        return False
    return True


def _tree(root):
    """{pid: (ppid, args)} of every process under root, root excluded."""
    r = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,args="], capture_output=True, text=True)
    procs = {}
    for line in r.stdout.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 2 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        procs[int(parts[0])] = (int(parts[1]), parts[2] if len(parts) > 2 else "")
    kids = {}
    for pid, (ppid, _) in procs.items():
        kids.setdefault(ppid, []).append(pid)
    out, todo = {}, [root]
    while todo:
        for k in kids.get(todo.pop(), []):
            if k not in out:
                out[k] = procs[k]
                todo.append(k)
    return out


def _read_marks(path):
    marks = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split(" ", 2)
                if len(parts) >= 2:
                    try:
                        marks.setdefault(parts[0], (float(parts[1]), parts[2] if len(parts) > 2 else ""))
                    except ValueError:
                        pass
    except OSError:
        pass
    return marks


def _read_spawns(path):
    out = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\n").split(" ", 2)
                if len(parts) >= 2:
                    try:
                        out.append((parts[0], float(parts[1]), parts[2] if len(parts) > 2 else ""))
                    except ValueError:
                        pass
    except OSError:
        pass
    return out


def watch(root, marks_path, spawns_path, limit):
    seen = {}  # pid -> (first seen, args)
    t_start = time.time()
    deadline = t_start + limit
    quit_at = None
    while time.time() < deadline:
        now = time.time()
        for pid, (_, args) in _tree(root).items():
            seen.setdefault(pid, (now, args))
        marks = _read_marks(marks_path)
        if "quit" in marks and quit_at is None:
            quit_at = time.time()
        if quit_at is not None and time.time() - quit_at > 0.4:
            break
        time.sleep(POLL)
    marks = _read_marks(marks_path)
    fails = 0

    def ok(msg):
        print("ok " + msg)

    def fail(msg):
        nonlocal fails
        fails += 1
        print("FAIL " + msg)

    t0 = marks.get("t0", (None,))[0]
    if t0 is None:
        fail("lazyvim check: no t0 mark, Neovim never started")
        return 1
    for k, what in (("vimenter", "VimEnter"), ("verylazy", "VeryLazy")):
        if k not in marks:
            fail(f"lazyvim check: {what} was not reached within {REACH_WITHIN:g} s")
        elif marks[k][0] - t0 > REACH_WITHIN:
            fail(f"lazyvim check: {what} came {marks[k][0] - t0:.2f} s after the start, over {REACH_WITHIN:g} s")
        else:
            ok(f"lazyvim check: {what} {marks[k][0] - t0:.2f} s after the start")
    if "verylazy" not in marks:
        return 1
    very = marks["verylazy"][0]
    if "lazyload_jupynvim" in marks and marks["lazyload_jupynvim"][0] <= very:
        ok("lazyvim check: jupynvim loaded before VeryLazy")
    else:
        fail("lazyvim check: jupynvim did not load before VeryLazy (no User LazyLoad for it)")
    off = marks.get("offline")
    if off and off[1].strip() == "ok":
        ok("lazyvim check: the merged options are offline (no parser, tool or server to install, every server mason = false)")
    else:
        fail("lazyvim check: the merged options are not offline: " + (off[1].strip() if off else "no offline mark"))
    if "quit" in marks:
        ok("lazyvim check: Neovim ran to its own quit")
    else:
        fail("lazyvim check: Neovim did not quit by itself")

    window_end = very + QUIET_AFTER_VERYLAZY
    bad = []
    for pid, (t, args) in sorted(seen.items(), key=lambda kv: kv[1][0]):
        toks = args.split()
        exe = os.path.basename(toks[0]) if toks else ""
        if t <= window_end and _forbidden(exe, args):
            bad.append(f"{exe} (pid {pid}, {t - t0:+.2f} s after the start): {args[:120]}")
    for name, t, args in _read_spawns(spawns_path):
        if t <= window_end and _forbidden(name, name + " " + args):
            bad.append(f"{name} ({t - t0:+.2f} s after the start): {args[:120]}")
    if bad:
        for b in bad:
            fail("lazyvim check: a tool that fetches or builds ran before 2 s after VeryLazy: " + b)
    else:
        ok(f"lazyvim check: no git, curl, wget, npm, tree-sitter, cc or non-LSP node until {QUIET_AFTER_VERYLAZY:g} s after "
           f"VeryLazy (the process tree sampled {len(seen)} processes)")
    return 1 if fails else 0


def main(argv):
    if len(argv) >= 3 and argv[1] == "hash":
        print(fixture_hash(argv[2]))
        return 0
    if len(argv) == 4 and argv[1] == "pins":
        n, bad = check_pins(argv[2], argv[3])
        for b in bad:
            print(b)
        if not bad:
            print(f"{n} pins hold")
        return 1 if bad else 0
    if len(argv) == 4 and argv[1] == "shims":
        print(" ".join(make_shims(argv[2], argv[3])))
        return 0
    if len(argv) >= 2 and argv[1] == "watch":
        opts = {"--root": None, "--marks": None, "--spawns": None, "--limit": "40"}
        a = argv[2:]
        i = 0
        while i < len(a):
            if a[i] in opts and i + 1 < len(a):
                opts[a[i]] = a[i + 1]
                i += 2
            else:
                print(__doc__, file=sys.stderr)
                return 2
        if not (opts["--root"] and opts["--marks"] and opts["--spawns"]):
            print(__doc__, file=sys.stderr)
            return 2
        return watch(int(opts["--root"]), opts["--marks"], opts["--spawns"], float(opts["--limit"]))
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
