#!/usr/bin/env python3
"""The copy of the source tree that tests/run_concurrent.sh runs each suite in.

  python3 -I tests/lib/suite/copy_tree.py SRC DST

DST (made by this) holds a copy of SRC without the build dir core/target,
without __pycache__ and node_modules anywhere, and without the top-level
examples playground and the hidden dirs other than .github at the top
(version control and local tool state, not part of the source), and the .git
there whatever it is (a dir, or the file of a work tree made by git worktree
or with a separate git dir). The names left out at the top are left out there
and nowhere below it (pkg/examples, a hidden dir in pkg and a dir pkg/target
come over). Symlinks
stay symlinks. Exit status 0, or 1 with a message on stderr when the copy
fails (SRC missing, DST there already, a file that cannot be read), or 2 for
a wrong call.

When SRC is the top of a git work tree it also leaves out every path at or
under an entry that git ignores only through .git/info/exclude or the
person's excludes file (core.excludesFile, or git's default one): a scratch
file kept out of sight in a checkout, or a notes.local that *.local in the
global ignore file hides. The copy has no .git, so a test that reads the
tree there (the layout audit of the suite) sees the .gitignore files alone,
and would find such a file loose. What a .gitignore file ignores is copied,
wherever it is (a suite may read a file the build leaves behind, and the copy
still ignores it): also in a dir that holds files only the exclude files
name, where those files stay out one by one. A tracked file git also ignores
is copied too.

The entries come from two listings of git, `ls-files --others --ignored
--directory` with the standard excludes and with the .gitignore files alone;
an entry only the first has is left out, unless it is a dir with an entry of
the second under it. A dir that a pattern ignores is one entry in both
listings, so that a build dir of any size is never walked. A dir with an entry
of the second listing under it holds ignored files of both kinds: git prints
it as one entry and, in the versions at hand, the entries under it too, but
a version may print only the dir, so the files under it are listed once more
for that dir alone (git run from inside it, with no pathspec, so that a glob
character in the name means nothing). Each of them is left out when the
exclude files alone ignore it (not when a .gitignore file ignores it or the
dir it is in), and so is a dir under it that then holds no file that is
copied. With no .git at SRC, SRC inside a work tree but not its top, or git
missing or failing (or taking over JNV_COPY_GIT_SECONDS, 60 by default, for
one call, the listing of such a dir too), the walk above is all there is: git
is never started for a tree with no .git (a Mac without developer tools would
show its install prompt for it).

Standard library only, so it runs under python3 -I.
"""
import os
import shutil
import subprocess
import sys
import unicodedata

# the names left out wherever they are
SKIP_ANYWHERE = ("__pycache__", "node_modules")
# variables that make git look somewhere else than the dir it is given, or at another index (a hook sets them: a
# pre-commit hook of another repository exports GIT_INDEX_FILE, and with it every tracked file of this tree is
# untracked to git, so a tracked file the excludes name would be left out); GIT_CEILING_DIRECTORIES stops the search
# for the work tree above the dir the run is in, which for a dir of the tree is below the top
GIT_WHERE = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_INDEX_FILE",
             "GIT_CEILING_DIRECTORIES")


def git_seconds():
    """How long one git call may take (JNV_COPY_GIT_SECONDS, 60 s by default; the spec of this file shortens it)."""
    try:
        return max(1, int(os.environ.get("JNV_COPY_GIT_SECONDS", "60")))
    except ValueError:
        return 60


def git(src, *args):
    """git -C SRC ARGS: its stdout as bytes, or None when it fails or cannot be started."""
    env = {k: v for k, v in os.environ.items() if k not in GIT_WHERE}
    try:
        p = subprocess.run(("git", "-C", src) + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, env=env, timeout=git_seconds())
    except (OSError, subprocess.SubprocessError):
        return None
    return p.stdout if p.returncode == 0 else None


def key(path):
    """A path as git names it, to compare with the names the walk reads: macOS lists a name composed
    (NFC) that its file system may hold decomposed."""
    return unicodedata.normalize("NFC", path) if sys.platform == "darwin" else path


def ignored(src, exclude):
    """The untracked entries git ignores with the exclude option EXCLUDE, as git prints them (a dir
    ends in /), or None."""
    out = git(src, "ls-files", "-z", "--others", "--ignored", exclude, "--directory")
    if out is None:
        return None
    return [key(os.fsdecode(e)) for e in out.split(b"\0") if e]


def above(path):
    """The dirs above PATH (no trailing /) as git prints a dir, with the /: a/b/c gives a/ and a/b/."""
    out = []
    i = path.find("/")
    while i != -1:
        out.append(path[:i + 1])
        i = path.find("/", i + 1)
    return out


def ignored_under(src, d):
    """The files under the dir D of SRC (D ends in /) that git ignores, one by one, as paths from SRC, or None.
    git runs from inside D with no pathspec, so a glob character or a colon in the name means nothing to it."""
    out = git(os.path.join(src, d), "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--full-name")
    if out is None:
        return None
    return [key(os.fsdecode(e)) for e in out.split(b"\0") if e]


def exclude_only(src):
    """The paths (no trailing /) of the entries git ignores only through the exclude files, as a set;
    empty when SRC is not the top of a git work tree or git cannot list it."""
    if not os.path.lexists(os.path.join(src, ".git")):
        return set()
    top = git(src, "rev-parse", "--show-toplevel")
    try:
        is_top = top is not None and os.path.samefile(os.fsdecode(top.rstrip(b"\n")), src)
    except OSError:
        is_top = False
    if not is_top:
        return set()
    every = ignored(src, "--exclude-standard")
    by_gitignore = ignored(src, "--exclude-per-directory=.gitignore")
    if every is None or by_gitignore is None:
        return set()
    listed = set(by_gitignore)
    whole = {e for e in listed if e.endswith("/")}  # the dirs a .gitignore file ignores whole
    holding = set()  # the dirs with something a .gitignore file ignores in them
    for e in by_gitignore:
        holding.update(above(e.rstrip("/")))

    def left_out(e):
        """ignored through the exclude files alone: not by a .gitignore file, nor inside a dir it ignores whole"""
        return e not in listed and not any(a in whole for a in above(e.rstrip("/")))

    out = set()
    mixed = []
    for e in every:
        if not left_out(e):
            continue
        if e.endswith("/") and e in holding:
            mixed.append(e)  # ignored files of both kinds in it: its files one by one, below
        else:
            out.add(e.rstrip("/"))
    for d in mixed:
        files = ignored_under(src, d)
        if files is None:
            return set()
        copied = set()  # the dirs under d that hold a file that is copied
        for f in files:
            if not left_out(f):
                copied.update(above(f))
        for f in files:
            if left_out(f):
                out.add(f)
                out.update(a[:-1] for a in above(f) if a.startswith(d) and a != d and a not in copied)
    return out


def make_skip(src, only):
    """The ignore function of copytree: the skips of the walk above, and the paths in ONLY."""
    core = os.path.join(src, "core")

    def skip(d, names):
        out = {n for n in names if n in SKIP_ANYWHERE}
        if d == src:
            out |= {n for n in names if n == "examples" or n == ".git"
                    or (n.startswith(".") and n != ".github" and os.path.isdir(os.path.join(d, n)))}
        elif d == core and "target" in names:
            out.add("target")
        if only:
            rel = os.path.relpath(d, src)
            prefix = "" if rel == "." else rel + "/"
            out |= {n for n in names if key(prefix + n) in only}
        return out

    return skip


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: python3 -I tests/lib/suite/copy_tree.py SRC DST\n")
        return 2
    src, dst = argv[1], argv[2]
    try:
        shutil.copytree(src, dst, symlinks=True, ignore=make_skip(src, exclude_only(src)))
    except shutil.Error as e:
        # copytree walks on past a file it cannot copy and raises with the list of them at the end
        failed = e.args[0] if e.args and isinstance(e.args[0], list) else [(src, dst, str(e))]
        sys.stderr.write("copy_tree: copying %s to %s failed:\n" % (src, dst))
        for f in failed[:5]:
            sys.stderr.write("  %s: %s\n" % (f[0], f[2]))
        return 1
    except OSError as e:
        sys.stderr.write("copy_tree: copying %s to %s failed: %s\n" % (src, dst, e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
