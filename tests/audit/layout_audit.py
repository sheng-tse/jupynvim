#!/usr/bin/env python3
"""Layout audit for the jupynvim tree.

    python3 -I tests/audit/layout_audit.py [REPO]
    python3 -I tests/audit/layout_audit.py --self-test
    python3 -I tests/audit/layout_audit.py --list

REPO defaults to the folder two above this file's folder. The rules run on
made-up trees first, so the audit can never pass by having gone blind (where
REPO is a git checkout, also git's list on made-up repos); --self-test stops
there, --list prints the allowlist with its reasons. Every violation prints
as `RULE path: text`; the last line is `ALL LAYOUT AUDIT CHECKS PASSED` (exit 0)
or `N LAYOUT AUDIT VIOLATIONS` (exit 1). Exit 2 is a usage error.

Every tracked file lives in a folder named for its purpose, by kind first and
then by area (tests/README.md says where each kind goes):

  L1 loose   a folder that holds folders holds no files, except those in ALLOW,
             each with its reason. A folder with no subfolders holds files
             freely, however many
  L2 kind    a test named for its kind sits in that kind's folder: *_screen.sh
             under tests/screen/, *_spec.lua under tests/spec/, *_e2e.lua under
             tests/e2e/. tests/lib/ and tests/fixtures/ are exempt: a helper may
             be named for what it serves
  L3 topdir  every folder of tests/ is a kind folder (TEST_KINDS)
  L4 modpath a Rust module path names each module where it is: in every
             listed text file (no history, vendor/, golden/ or fixtures/),
             `<crate>::a::b` (a crate a Cargo.toml names) and, in a .rs file
             of a crate's src, `crate::a::b`, are followed through the
             crate's src/a.rs or src/a/mod.rs, src/a/b.rs or src/a/b/mod.rs;
             the first name that is no module file there, that the file of
             the module it stands in does not bind at its top level (a fn,
             type, const, static, macro_rules!, an inline mod, a use, or
             maybe a glob use or a macro call), but that is a module
             elsewhere in that crate is a path left behind by a move. Brace
             groups are left to cargo

The audit sees the tree the way git does. In a git checkout (REPO holds a
.git) list_files() takes git's own list, `git ls-files --cached --others
--exclude-standard`, less the entries that are no file or symlink on disk (a
path deleted but still in the index, a nested repository, a submodule), so
every exclude git honours counts: the .gitignore files, .git/info/exclude and
the excludes file (core.excludesFile, else $XDG_CONFIG_HOME/git/ignore). The
suite's test env points XDG_CONFIG_HOME into the run, so git gets the caller's
own back from JNV_CALLER_XDG_CONFIG_HOME, which tests/lib/suite/test_env.sh
keeps (empty: it was unset). A variable that names another repository (a git
hook's GIT_DIR) never stands in for REPO. A tree with no .git (a copy, an
unpacked archive, the copies of run_concurrent.sh, which hold only what git
lists in the checkout they copy) is walked instead, with no git needed, and so
is a checkout where git is missing or fails (a note on stderr says so): the
walk returns every file that no .gitignore in it ignores, and load_ignores()
gives the matcher it uses. Either way a folder is what git sees, so one with no
listed file below it does not exist here. A loose file git does not track says
so in its message (UNTRACKED_NOTE): a scratch file needs no folder.

The matcher follows gitignore(5) and git's wildmatch, compared byte by byte
with no regex: a pattern compiles to tokens, split into one segment per path
folder, and two loops match them, each going back only to its last star, so
the cost is bounded by pattern size times path size and nothing can fail to
compile. Blank lines and "#" comments are skipped, trailing spaces are dropped
unless escaped, "!" re-includes, a trailing "/" matches folders only, a "/"
anywhere else anchors the pattern to the folder of its .gitignore (otherwise
it matches at any depth below it), "*" and "?" never match "/", "[...]" is a
set, a whole segment "**" matches any number of folders, and at the end of a
pattern everything inside. Deeper .gitignore files win over higher ones and
the last matching line wins. A file inside an ignored folder stays ignored
(git never reads below it), and a .git entry is always skipped.

A line that can match nothing is dropped, as git treats it: an unterminated
"[", a trailing backslash, or an unknown "[:name:]". A .gitignore that cannot
be read counts as absent, and like git the walk does not follow a .gitignore
that is a symlink. The walk compares names exactly on every system, whatever
core.ignorecase says (git's own list follows it), and lists what git lists:
files and symlinks.
"""
import sys

sys.dont_write_bytecode = True

import contextlib  # noqa: E402
import io  # noqa: E402
import os  # noqa: E402
import shutil  # noqa: E402
import signal  # noqa: E402
import stat  # noqa: E402
import subprocess  # noqa: E402
import tempfile  # noqa: E402

# The allowlist: (glob, reason) for every file that may sit beside folders. The
# glob is matched against the whole path from the repo root, and "*" never
# crosses a "/". A new entry needs a reason a file cannot simply move for.
_SERVICE = "a one-module service every subsystem uses; a folder would hold one file"
_RUST_ONE = "a subsystem of one module; a folder would hold this one file"
ALLOW = [
    ("README.md", "read at the root"),
    ("LICENSE", "license detection"),
    ("CHANGELOG.md", "release history, at its conventional path"),
    ("CODE_OF_CONDUCT.md", "GitHub reads it there"),
    ("CONTRIBUTING.md", "GitHub reads it there"),
    ("SECURITY.md", "GitHub reads it there"),
    (".github/pull_request_template.md", "GitHub reads it there"),
    (".gitignore", "git reads it there"),
    ("tests/README.md", "where each kind of test goes"),
    ("tests/*/README.md", "a kind folder's own guide"),
    ("tests/run_all.sh", "the suite's entry point; the README and CI run it by this path"),
    ("tests/run_concurrent.sh", "run by this path"),
    ("tests/lib/vkitty/*.py", "imported as vkitty.<name> from the package root"),
    ("tests/lib/vkitty/README.md", "the package's own guide"),
    ("tests/lib/vkitty/requirements.txt", "pip reads it"),
    ("tests/lib/vkitty/python.sh", "run_all.sh sources it by this path"),
    ("tests/fixtures/lazyvim/*",
     "a Neovim config dir copied whole into a config home: init.lua, lazy-lock.json and lazyvim.json are read at its root"),
    ("tests/lib/mathgrammar/*",
     "its modules load each other by relative URL and its README records their sha256"),
    ("tests/fixtures/lsp/julia/*/Project.toml", "Julia reads a package's Project.toml at its root, next to src/"),
    ("tests/fixtures/lsp/r/*/DESCRIPTION", "R reads a package's DESCRIPTION at its root, next to R/ and man/"),
    ("tests/fixtures/lsp/r/*/NAMESPACE", "R reads a package's NAMESPACE at its root, next to R/ and man/"),
    ("lua/jupynvim/init.lua", 'require("jupynvim")'),
    ("lua/jupynvim/health.lua", ":checkhealth jupynvim"),
    ("lua/jupynvim/install.lua", "build hooks load it by path, the README names it"),
    ("lua/jupynvim/log.lua", _SERVICE),
    ("lua/jupynvim/native.lua", _SERVICE),
    ("lua/jupynvim/palette.lua", _SERVICE),
    ("lua/jupynvim/rpc.lua", _SERVICE),
    ("core/Cargo.toml", "workspace root; the README builds in core/"),
    ("core/Cargo.lock", "workspace root; the README builds in core/"),
    ("core/*/Cargo.toml", "package root"),
    ("core/*/build.rs", "package root"),
    ("core/web/Info.plist", "build.rs embeds it from the package root"),
    ("core/src/main.rs", "the backend's entry point; core/Cargo.toml names it"),
    ("core/src/kitty.rs", "Kitty graphics: " + _RUST_ONE),
    ("core/src/session.rs", "a notebook's session: " + _RUST_ONE),
    ("core/src/widgets.rs", "the widget model store: " + _RUST_ONE),
    ("core/src/writes.rs", "the exit's write gate: " + _RUST_ONE),
    ("core/native/src/lib.rs", "the library's root and its C exports; core/native/Cargo.toml names it"),
    ("core/imghead/src/lib.rs", "the image header readers' crate root; core/imghead/Cargo.toml names it"),
    ("core/web/src/main.rs", "the web helper's entry point; core/web/Cargo.toml names it"),
    ("core/web/src/frame.rs", "frames: " + _RUST_ONE),
    ("core/web/src/host.rs", "the host loop: " + _RUST_ONE),
    ("core/web/src/log.rs", "the helper's log: " + _RUST_ONE),
    ("core/web/src/svg.rs", "SVG renders: " + _RUST_ONE),
    ("core/*/tests/*.rs", "cargo builds each one as a test"),
    ("core/native/vendor/**", "vendored crates keep their upstream layout; cargo builds them by path"),
]

# L3: the folders of tests/ (tests/README.md says what each one holds).
TEST_KINDS = ("audit", "ci", "container", "e2e", "fixtures", "lib", "screen", "spec")

# L2: the name that says a test's kind, and where a name does not.
SUFFIX_KIND = {"_screen.sh": "screen", "_spec.lua": "spec", "_e2e.lua": "e2e"}
SUFFIX_EXEMPT = ("tests/lib/", "tests/fixtures/")

# Tokens of a pattern, besides a one-character str and a set, which is
# (negated, chars, ranges, classes). A segment is a str when it has no
# wildcard, a token list, or GLOBSTAR when it is exactly "**".
ANY = object()  # "?"
STAR = object()  # "*"
GLOBSTAR = object()  # any number of path segments
_ESCAPED_SLASH = object()  # "\/": splits like "/", but "**\/" needs a folder

GLOB_SPECIAL = "*?[\\"

_LOWER = frozenset(map(chr, range(97, 123)))
_UPPER = frozenset(map(chr, range(65, 91)))
_DIGIT = frozenset(map(chr, range(48, 58)))
_PRINT = frozenset(map(chr, range(32, 127)))
_SPACE = frozenset(" \t\n\r")  # git's own table: no vertical tab, no form feed
CLASSES = {
    "alnum": _LOWER | _UPPER | _DIGIT,
    "alpha": _LOWER | _UPPER,
    "blank": frozenset(" \t"),
    "cntrl": frozenset(map(chr, (*range(32), 127))),
    "digit": _DIGIT,
    "graph": _PRINT - _SPACE,
    "lower": _LOWER,
    "print": _PRINT,
    "punct": _PRINT - _LOWER - _UPPER - _DIGIT - _SPACE,
    "space": _SPACE,
    "upper": _UPPER,
    "xdigit": _DIGIT | frozenset("abcdefABCDEF"),
}


class _Lead(str):
    """The literal start of a pattern, compared as text before its first wildcard.

    git compares a pattern's literal start first and hands the rest to
    wildmatch, where "**" then opens the pattern: in "a**/x" it spans folders
    and the text after "a" need not start a new one (it matches ax, a/x and
    ab/c/x). Only a literal start right before such a "**" needs this.
    """


def _octets(s):
    """s with one character per byte of its UTF-8 form: git compares bytes."""
    if s.isascii():
        return s
    try:
        return s.encode("utf-8", "surrogateescape").decode("latin-1")
    except UnicodeEncodeError:
        return s


def _set_at(pat, i):
    """The set that opens at pat[i] as (token, index after it); None if it never closes."""
    n = len(pat)
    i += 1
    neg = pat[i:i + 1] in ("!", "^")
    if neg:
        i += 1
    start = i
    close = -1  # the "]" the last "[:" found: it also ends every "[:" before it
    chars, ranges, classes = set(), [], []
    prev = ""  # what a "-" here would start a range from
    while i < n:
        c = pat[i]
        if c == "]" and i > start:
            return (neg, frozenset(chars), tuple(ranges), tuple(classes)), i + 1
        if c == "\\":
            i += 1
            if i == n:
                return None
            prev = pat[i]
            chars.add(prev)
        elif c == "-" and prev and i + 1 < n and pat[i + 1] != "]":
            i += 1
            if pat[i] == "\\":
                i += 1
                if i == n:
                    return None
            ranges.append((prev, pat[i]))
            prev = ""
        elif pat.startswith("[:", i):
            if close < i + 2:
                close = pat.find("]", i + 2)
            if close < 0:
                return None
            end = close
            if end == i + 2 or pat[end - 1] != ":":
                chars.add(c)  # an unfinished "[:" is plain set content
                prev = c
            else:
                cls = CLASSES.get(pat[i + 2:end - 1])
                if cls is None:
                    return None
                classes.append(cls)
                prev = ""
                i = end
        else:
            chars.add(c)
            prev = c
        i += 1
    return None


def _tokens(pat):
    """The tokens of a pattern; None when it can match nothing."""
    out = []
    i, n = 0, len(pat)
    while i < n:
        c = pat[i]
        i += 1
        if c == "\\":
            if i == n:
                return None
            out.append(_ESCAPED_SLASH if pat[i] == "/" else pat[i])
            i += 1
        elif c == "*":
            out.append(STAR)
        elif c == "?":
            out.append(ANY)
        elif c == "[":
            got = _set_at(pat, i - 1)
            if got is None:
                return None
            token, i = got
            out.append(token)
        else:
            out.append(c)
    return out


def _segment(tokens):
    if all(type(t) is str for t in tokens):
        return "".join(tokens)
    if len(tokens) > 1 and all(t is STAR for t in tokens):
        return GLOBSTAR
    return tokens


def _segments(tokens):
    """Tokens split on every literal "/" (a "/" in a set stays in its set)."""
    segs, cur = [], []
    for t in tokens:
        if t == "/" or t is _ESCAPED_SLASH:
            seg = _segment(cur)
            if seg is GLOBSTAR and t is _ESCAPED_SLASH:
                segs.append([STAR])
            segs.append(seg)
            cur = []
        else:
            cur.append(t)
    seg = _segment(cur)
    if seg is GLOBSTAR:
        segs.append([STAR])  # a trailing "**" needs something inside
    segs.append(seg)
    return segs


def _trim_spaces(line):
    """line without its unescaped trailing spaces."""
    last_space = None
    i, n = 0, len(line)
    while i < n:
        c = line[i]
        if c == " ":
            if last_space is None:
                last_space = i
        else:
            if c == "\\":
                i += 1
            last_space = None
        i += 1
    return line if last_space is None else line[:last_space]


def _lead_of(pat):
    """How much of pat, an anchored pattern, is a _Lead (0 for most patterns)."""
    k = 0
    while k < len(pat) and pat[k] not in GLOB_SPECIAL:
        k += 1
    end = k
    while pat.startswith("*", end):
        end += 1
    if k == 0 or end - k < 2 or pat[k - 1] == "/":
        return 0
    return k if end == len(pat) or pat.startswith(("/", "\\/"), end) else 0


def parse_line(line):
    """One .gitignore line as (segments, negate, folders_only).

    None for a line that names nothing: a blank, a comment or a line that can
    match nothing.
    """
    line = _octets(line)
    if line.endswith("\r"):
        line = line[:-1]
    if line.startswith("#"):
        return None
    line = _trim_spaces(line.split("\0", 1)[0])
    neg = line.startswith("!")
    if neg:
        line = line[1:]
    dir_only = line.endswith("/")
    if dir_only:
        line = line[:-1]
    if not line:
        return None
    anchored = "/" in line
    if line.startswith("/"):
        line = line[1:]
    lead = _lead_of(line) if anchored else 0
    tokens = _tokens(line[lead:])
    if tokens is None:
        return None
    segs = _segments(tokens)
    if not anchored:
        segs.insert(0, GLOBSTAR)
    if lead:
        segs.insert(0, _Lead(line[:lead]))
    return segs, neg, dir_only


def _in_set(token, c):
    neg, chars, ranges, classes = token
    hit = c in chars or any(a <= c <= b for a, b in ranges) or any(c in k for k in classes)
    return hit != neg


def _seg_match(seg, name):
    """True when one path segment matches a segment of a pattern."""
    if type(seg) is str:
        return seg == name
    i = j = mark = 0
    star = -1
    n, m = len(name), len(seg)
    while i < n:
        t = seg[j] if j < m else None
        if t is STAR:
            star, mark = j, i
            j += 1
        elif t is not None and (t is ANY or t == name[i] or (type(t) is tuple and _in_set(t, name[i]))):
            i += 1
            j += 1
        elif star >= 0:
            mark += 1
            i, j = mark, star + 1
        else:
            return False
    while j < m and seg[j] is STAR:
        j += 1
    return j == m


def wild_match(segs, sub):
    """True when sub, a path below the folder of the .gitignore, matches segs."""
    if len(segs) == 2 and segs[0] is GLOBSTAR:
        return _seg_match(segs[1], sub[sub.rfind("/") + 1:])  # a plain name, at any depth
    j = 0
    if type(segs[0]) is _Lead:
        if not sub.startswith(segs[0]):
            return False
        sub = sub[len(segs[0]):]
        j = 1
    parts = sub.split("/")
    i = mark = 0
    star = -1
    n, m = len(parts), len(segs)
    while i < n:
        seg = segs[j] if j < m else None
        if seg is GLOBSTAR:
            star, mark = j, i
            j += 1
        elif seg is not None and _seg_match(seg, parts[i]):
            i += 1
            j += 1
        elif star >= 0:
            mark += 1
            i, j = mark, star + 1
        else:
            return False
    while j < m and segs[j] is GLOBSTAR:
        j += 1
    return j == m


class Ignores:
    """The .gitignore files of one tree.

    read(folder) returns the text of folder/.gitignore ("" is the tree's root
    folder) or None; each folder is read once.
    """

    def __init__(self, read):
        self._read = read
        self._rules = {}

    def rules(self, folder):
        got = self._rules.get(folder)
        if got is None:
            text = self._read(folder)
            got = []
            if text is not None:
                if text.startswith("\ufeff"):
                    text = text[1:]
                got = [r for r in map(parse_line, text.split("\n")) if r]
            self._rules[folder] = got
        return got

    def _says(self, parts, octets, folders, n, is_dir):
        """What the .gitignore files say about the first n parts of a path.

        folders holds the rules of the folder at each depth, built here once:
        the calls for one path's prefixes share it.
        """
        while len(folders) < n:
            folders.append(self.rules("/".join(parts[:len(folders)])))
        for depth in range(n - 1, -1, -1):
            rules = folders[depth]
            if not rules:
                continue
            sub = "/".join(octets[depth:n])
            for segs, neg, dir_only in reversed(rules):
                if (is_dir or not dir_only) and wild_match(segs, sub):
                    return not neg
        return False

    def match(self, rel, is_dir=False):
        """What the .gitignore files say about rel itself (its folders unchecked)."""
        parts = rel.split("/")
        if ".git" in parts:
            return True
        return self._says(parts, _octets(rel).split("/"), [], len(parts), is_dir)

    def ignored(self, rel, is_dir=False):
        """True when git would ignore rel: rel itself or any folder above it."""
        rel = rel.strip("/")
        parts = rel.split("/")
        if ".git" in parts:
            return True
        octets = _octets(rel).split("/")
        folders = []
        n = len(parts)
        return (any(self._says(parts, octets, folders, i, True) for i in range(1, n))
                or self._says(parts, octets, folders, n, is_dir))


def load_ignores(root):
    """The matcher for every .gitignore in the tree at root."""
    root = os.path.abspath(root)

    def read(folder):
        # Anything but a readable regular file counts as absent. O_NONBLOCK
        # keeps a pipe from stopping the walk.
        path = os.path.join(root, folder, ".gitignore") if folder else os.path.join(root, ".gitignore")
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except (OSError, ValueError):
            return None
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return None
            with open(fd, encoding="utf-8", errors="surrogateescape", newline="", closefd=False) as fh:
                return fh.read()
        except (OSError, ValueError):
            return None
        finally:
            os.close(fd)

    return Ignores(read)


# ── git's own list ──────────────────────────────────────
# What `git rev-parse --local-env-vars` names (git 2.51): each one points git
# at a repository, so a caller's (a git hook's GIT_DIR) never stands in for REPO.
LOCAL_GIT_ENV = frozenset((
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
    "GIT_OBJECT_DIRECTORY", "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_GRAFT_FILE",
    "GIT_INDEX_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE", "GIT_PREFIX", "GIT_SHALLOW_FILE",
    "GIT_COMMON_DIR",
))
GIT_TIMEOUT = 120


def _git_env(environ, root):
    """environ as git runs for root: no repository-local variable, the caller's own
    XDG_CONFIG_HOME (JNV_CALLER_XDG_CONFIG_HOME; empty: none, so git reads
    $HOME/.config/git/), no search above root, no optional lock."""
    env = {k: v for k, v in environ.items() if k not in LOCAL_GIT_ENV}
    if "JNV_CALLER_XDG_CONFIG_HOME" in environ:
        caller = environ["JNV_CALLER_XDG_CONFIG_HOME"]
        if caller:
            env["XDG_CONFIG_HOME"] = caller
        else:
            env.pop("XDG_CONFIG_HOME", None)
    env["GIT_CEILING_DIRECTORIES"] = os.path.dirname(os.path.realpath(root))
    env["GIT_OPTIONAL_LOCKS"] = "0"
    return env


def _git_work_tree(root, environ):
    """git's path when root holds a .git (a folder or a gitfile) and git is on PATH."""
    if not os.path.lexists(os.path.join(root, ".git")):
        return None
    return shutil.which("git", path=environ.get("PATH", os.defpath))


def _first_line(raw):
    for line in raw.decode("utf-8", "backslashreplace").splitlines():
        if line.strip():
            return line.strip()
    return ""


def _on_disk(root, raw):
    """git's -z list as sorted paths, each once (an unmerged path comes once per
    stage), kept when it is a file or a symlink on disk: an index entry deleted
    from disk, a skip-worktree entry, a submodule and a nested repository (an
    entry ending in "/") drop out, the last two as folders, and so does the
    empty entry after the last NUL (root itself)."""
    out = set()
    for entry in raw.split(b"\0"):
        rel = os.fsdecode(entry)
        try:
            mode = os.lstat(os.path.join(root, rel)).st_mode
        except OSError:
            continue
        if stat.S_ISREG(mode) or stat.S_ISLNK(mode):
            out.add(rel)
    return sorted(out)


def git_files(root, environ=None):
    """git's own list of the work tree at root, or None: root holds no .git, there is
    no git, or git failed (a note on stderr says so)."""
    return _git_ls(root, environ, ["--cached", "--others", "--exclude-standard"], True)


def git_untracked(root, environ=None):
    """The files of git's list that git does not track (`--others --exclude-standard`), or None."""
    return _git_ls(root, environ, ["--others", "--exclude-standard"], False)


def _git_ls(root, environ, args, say):
    """`git ls-files -z ARGS` at root as _on_disk paths, or None (say: with the note on stderr)."""
    environ = os.environ if environ is None else environ
    root = os.path.abspath(root)
    git = _git_work_tree(root, environ)
    if not git:
        return None
    cmd = [git, "-c", "core.fsmonitor=false", "ls-files", "-z"] + args
    try:
        r = subprocess.run(cmd, cwd=root, env=_git_env(environ, root), stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=GIT_TIMEOUT)
    except (OSError, subprocess.SubprocessError) as e:
        why = f"{type(e).__name__}: {e}"
    else:
        if r.returncode == 0:
            return _on_disk(root, r.stdout)
        why = f"exit {r.returncode}: {_first_line(r.stderr)}"
    if say:
        print(f"layout audit: git ls-files failed in {root} ({why}); listing by the .gitignore files alone",
              file=sys.stderr)
    return None


def list_files(root, ignores=None, environ=None):
    """Every file under root that git would not ignore, as sorted relative paths.

    With no matcher given, a git work tree's list is git's own (git_files, in
    environ, default os.environ); otherwise, and where git gives none, the walk
    below, with ignores or load_ignores(root).
    """
    root = os.path.abspath(root)
    if ignores is None:
        names = git_files(root, environ)
        if names is not None:
            return names
        ignores = load_ignores(root)
    ign = ignores
    out = []
    stack = [""]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(os.path.join(root, folder) if folder else root) as it:
                entries = list(it)
        except OSError:
            continue
        for e in entries:
            if e.name == ".git":
                continue
            rel = folder + "/" + e.name if folder else e.name
            try:
                is_dir = e.is_dir(follow_symlinks=False)
                is_file = e.is_file(follow_symlinks=False) or e.is_symlink()
            except OSError:
                continue
            if not (is_dir or is_file) or ign.match(rel, is_dir):
                continue
            if is_dir:
                stack.append(rel)
            else:
                out.append(rel)
    out.sort()
    return out


def _folder_of(rel):
    return rel.rpartition("/")[0]


def _suffix_kind(rel):
    for suffix, kind in SUFFIX_KIND.items():
        if rel.endswith(suffix):
            return kind
    return None


def audit_files(files):
    """What a list of repo-relative files breaks, as [(rule, path, message)]."""
    folders = set()
    for rel in files:
        folder = _folder_of(rel)
        while folder and folder not in folders:
            folders.add(folder)
            folder = _folder_of(folder)
    holders = {_folder_of(folder) for folder in folders}
    allow = [parse_line("/" + glob)[0] for glob, _ in ALLOW]
    loose, kinds, topdirs = [], [], set()
    for rel in sorted(files):
        folder = _folder_of(rel)
        parts = rel.split("/")
        no_kind = len(parts) > 2 and parts[0] == "tests" and parts[1] not in TEST_KINDS
        if no_kind:
            topdirs.add("tests/" + parts[1])
        # ALLOW names kind folders: a README in any other is no kind folder's guide.
        if folder in holders and (no_kind or not any(wild_match(s, rel) for s in allow)):
            loose.append(("L1-loose", rel, (folder or ".") + " holds folders; move this file into "
                          "the folder for its kind and area, or allowlist it with its reason"))
        kind = _suffix_kind(rel)
        if kind and not rel.startswith(("tests/" + kind + "/",) + SUFFIX_EXEMPT):
            kinds.append(("L2-kind", rel, f"a {kind} test belongs under tests/{kind}/"))
    listed = ", ".join(TEST_KINDS)
    return loose + kinds + [("L3-topdir", d, f"not a kind folder ({listed})") for d in sorted(topdirs)]


# L4: the files whose text may name a Rust module path, and those that keep old text.
MODPATH_EXTS = frozenset((".sh", ".bash", ".lua", ".py", ".rs", ".toml", ".yml", ".yaml", ".md",
                          ".c", ".h", ".mjs", ".cjs", ".js", ".txt"))
MODPATH_SKIP_DIRS = frozenset(("vendor", "golden", "fixtures"))
MODPATH_HISTORY = ("CHANGELOG.md",)
_IDENT_START = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_")


def _read_text(root, rel):
    try:
        with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def _crate_names(text):
    """The crate names a Cargo.toml gives: [lib] name and each [[bin]] name, else [package] name."""
    table, package, names = None, None, []
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("["):
            double = line.startswith("[[")
            table = ("[[" if double else "[") + line[2 if double else 1:].split("]", 1)[0].strip()
            continue
        key, eq, value = line.partition("=")
        value = value.strip()
        if not eq or key.strip() != "name" or value[:1] not in ("'", '"') or value.find(value[0], 1) < 0:
            continue
        name = value[1:value.find(value[0], 1)]
        if table == "[package":
            package = name
        elif table in ("[lib", "[[bin"):
            names.append(name)
    names = names or ([package] if package else [])
    return [n.replace("-", "_") for n in names]


def _crates(root, files):
    """{crate name: its src folder} of every Cargo.toml in core/ and core/*/."""
    out = {}
    for rel in files:
        parts = rel.split("/")
        if parts[0] == "core" and parts[-1] == "Cargo.toml" and len(parts) in (2, 3):
            for name in _crate_names(_read_text(root, rel)):
                out[name] = _folder_of(rel) + "/src"
    return out


def _is_word(ch):
    return ch.isalnum() or ch == "_"


def _ident_end(text, i):
    """Where the identifier starting at i ends; i when none starts there."""
    if i >= len(text) or text[i] not in _IDENT_START:
        return i
    i += 1
    while i < len(text) and _is_word(text[i]):
        i += 1
    return i


def _modpaths(text, names):
    """(start, end, crate word, [segments]) of each path `<crate word>::a::b` in text, left to right:
    the crate word is `crate`, `$crate` or one of names, with no word character or ":" before it."""
    out = []
    i = text.find("::")
    while i >= 0:
        q = i
        while q and _is_word(text[q - 1]):
            q -= 1
        word, start = text[q:i], q
        if word == "crate" and q and text[q - 1] == "$":
            start -= 1
        end = _ident_end(text, i + 2)
        if ((word == "crate" or word in names) and end > i + 2
                and not (start and (_is_word(text[start - 1]) or text[start - 1] == ":"))):
            segments = [text[i + 2:end]]
            while text.startswith("::", end) and _ident_end(text, end + 2) > end + 2:
                nxt = _ident_end(text, end + 2)
                segments.append(text[end + 2:nxt])
                end = nxt
            out.append((start, end, text[start:i], segments))
            i = text.find("::", end)
        else:
            i = text.find("::", i + 2)
    return out


# What a module file binds at its top level, read with no regex (the matcher's rule):
# the words and the punctuation that matter of its code, comments and literals left out.
_RS_ITEM_WORDS = frozenset(("fn", "struct", "enum", "union", "trait", "type", "const", "static", "mod"))
_RS_PUNCT = frozenset("{}()[];,*!#")
_RS_OPEN, _RS_CLOSE = frozenset("{(["), frozenset("})]")
_RS_USE_DEPTH = 64  # brace groups nested deeper in a use are not read: the name may be there


def _rs_word_end(text, i):
    """Where a Rust identifier starting at i ends; i when none starts there."""
    if i >= len(text) or not (text[i].isalpha() or text[i] == "_"):
        return i
    i += 1
    while i < len(text) and (text[i].isalnum() or text[i] == "_"):
        i += 1
    return i


def _rs_str_end(text, i):
    """Just past the quote that ends a string whose text starts at i."""
    while i < len(text):
        if text[i] == "\\":
            i += 2
        elif text[i] == '"':
            return i + 1
        else:
            i += 1
    return len(text)


def _rs_tokens(text):
    """The words, `::` and the punctuation of _RS_PUNCT in Rust code, in order.

    Comments (block comments nest), strings, raw strings and char literals are
    skipped whole (a b or c before a quote reads as a word of its own), so a
    word inside one is never code. An unclosed comment or literal runs to the
    end.
    """
    out, i, n = [], 0, len(text)
    while i < n:
        ch = text[i]
        j = _rs_word_end(text, i)
        if j > i:
            word, nxt = text[i:j], text[j:j + 1]
            if word == "r" and nxt == "#" and _rs_word_end(text, j + 1) > j + 1:  # r#name
                k = _rs_word_end(text, j + 1)
                out.append(text[j + 1:k])
                i = k
            elif word in ("r", "br", "cr") and nxt in ('"', "#"):
                h = j
                while h < n and text[h] == "#":
                    h += 1
                if h < n and text[h] == '"':
                    close = text.find('"' + "#" * (h - j), h + 1)
                    i = n if close < 0 else close + 1 + h - j
                else:
                    out.append(word)
                    i = j
            else:
                out.append(word)
                i = j
        elif text.startswith("//", i):
            end = text.find("\n", i)
            i = n if end < 0 else end
        elif text.startswith("/*", i):
            level, i = 1, i + 2
            while i < n and level:
                if text.startswith("/*", i):
                    level, i = level + 1, i + 2
                elif text.startswith("*/", i):
                    level, i = level - 1, i + 2
                else:
                    i += 1
        elif ch == '"':
            i = _rs_str_end(text, i + 1)
        elif ch == "'":
            if text[i + 1:i + 2] == "\\":  # '\n', '\'', '\u{1F600}'
                close = text.find("'", i + 3)
                i = n if close < 0 else close + 1
            elif text[i + 2:i + 3] == "'":  # 'x'
                i += 3
            else:  # 'a, 'label
                i += 1
        elif text.startswith("::", i):
            out.append("::")
            i += 2
        else:
            if ch in _RS_PUNCT:
                out.append(ch)
            i += 1
    return out


def _rs_is_word(tok):
    return bool(tok) and (tok[0].isalpha() or tok[0] == "_")


def _rs_use_tree(toks, i, last, level=0):
    """(names a use tree binds, whether it holds a glob, the index after it); last is the
    final word of the path the tree's brace group follows, for its `self`."""
    names, glob, n = set(), False, len(toks)
    if i < n and toks[i] == "::":
        i += 1
    path = []
    while i < n:
        t = toks[i]
        if t == "*":
            return names, True, i + 1
        if t == "{":
            if level >= _RS_USE_DEPTH:
                return names, True, i + 1
            i += 1
            while i < n and toks[i] not in ("}", ";"):
                sub, g, j = _rs_use_tree(toks, i, path[-1] if path else last, level + 1)
                names |= sub
                glob = glob or g
                i = j if j > i else i + 1
                if i < n and toks[i] == ",":
                    i += 1
            return names, glob, i + 1 if i < n and toks[i] == "}" else i
        if not _rs_is_word(t) or (path and t == "as"):
            break
        path.append(t)
        i += 1
        if i < n and toks[i] == "::":
            i += 1
            continue
        if i < n and toks[i] == "as":
            if i + 1 < n and _rs_is_word(toks[i + 1]):
                names.add(toks[i + 1])
            return names, glob, i + 2
        if path[-1] != "self":
            names.add(path[-1])
        elif len(path) == 1 and last:
            names.add(last)
        return names, glob, i
    return names, glob, i


def _rs_bindings(text):
    """(the names a module file binds at its top level, whether a glob use there may bind any).

    Top level is brace depth 0: an item inside a fn, an impl or an inline mod
    is not the file's. A macro called at the top level (thread_local!, a
    cfg_if!) may make any item its words name, so each of
    them counts as bound, and a `::*` in it as a glob; so do the words of an
    `extern` block, whose fns and statics are the file's.
    """
    toks = _rs_tokens(text)
    names, glob, n = set(), False, len(toks)
    depth, macro, i = 0, False, 0
    while i < n:
        t = toks[i]
        if t in _RS_OPEN:
            if depth == 0 and i and toks[i - 1] == "!" and not (i > 1 and toks[i - 2] == "#"):
                macro = True
            elif depth == 0 and t == "{" and i and toks[i - 1] == "extern":
                macro = True
            depth += 1
        elif t in _RS_CLOSE:
            depth = max(depth - 1, 0)
            macro = macro and depth > 0
        elif macro:
            if _rs_is_word(t):
                names.add(t)
            elif t == "*" and toks[i - 1] == "::":
                glob = True
        elif depth == 0:
            nxt = toks[i + 1] if i + 1 < n else ""
            if t in _RS_ITEM_WORDS and _rs_is_word(nxt):
                names.add(nxt)
                if t == "static" and nxt == "mut" and i + 2 < n:
                    names.add(toks[i + 2])
            elif t == "macro_rules" and nxt == "!" and i + 2 < n:
                names.add(toks[i + 2])
            elif t == "extern" and nxt == "crate" and i + 2 < n:
                alias = i + 4 < n and toks[i + 3] == "as"
                names.add(toks[i + 4] if alias else toks[i + 2])
            elif t == "use":
                bound, g, j = _rs_use_tree(toks, i + 1, None)
                names |= bound
                glob = glob or g
                i = max(j, i + 1)
                continue
        i += 1
    return names, glob


def _rs_binds(root, fileset, src, folder, name, cache):
    """True when the module whose folder is folder may bind name: its file (lib.rs or main.rs at
    the crate's src, else folder.rs or folder/mod.rs) binds it at its top level, or holds a glob use."""
    files = ([src + "/lib.rs", src + "/main.rs"] if folder == src else [folder + ".rs", folder + "/mod.rs"])
    for rel in files:
        if rel not in fileset:
            continue
        if rel not in cache:
            cache[rel] = _rs_bindings(_read_text(root, rel))
        names, glob = cache[rel]
        if glob or name in names:
            return True
    return False


def modpath_findings(root, files):
    """L4: each Rust module path of the listed files that names a module where it is not."""
    crates = _crates(root, files)
    if not crates:
        return []
    fileset = set(files)
    binds = {}  # module file: what it binds
    index = {name: {} for name in crates}  # crate: {module name: [module paths]}
    for name, src in crates.items():
        for rel in files:
            if rel.startswith(src + "/") and rel.endswith(".rs"):
                path = rel[len(src) + 1:-len(".rs")].split("/")
                if path[-1] == "mod":
                    path.pop()
                elif len(path) == 1 and path[0] in ("lib", "main"):
                    continue
                if path:
                    index[name].setdefault(path[-1], []).append("::".join(path))
    found = []
    for rel in files:
        parts = rel.split("/")
        if (os.path.splitext(parts[-1])[1] not in MODPATH_EXTS or parts[-1] in MODPATH_HISTORY
                or MODPATH_SKIP_DIRS.intersection(parts[:-1])):
            continue
        text = _read_text(root, rel)
        own = [n for n, src in crates.items() if rel.endswith(".rs") and rel.startswith(src + "/")]
        line, at = 1, 0
        for start, end, crate, segments in _modpaths(text, crates):
            if crate.endswith("crate"):
                if not own:
                    continue
                crate = own[0]
            folder = crates[crate]
            for seg in segments:
                if folder + "/" + seg + ".rs" in fileset or folder + "/" + seg + "/mod.rs" in fileset:
                    folder += "/" + seg
                    continue
                if seg in index[crate] and not _rs_binds(root, fileset, crates[crate], folder, seg, binds):
                    line += text.count("\n", at, start)
                    at = start
                    places = " or ".join(f"{crate}::{p}" for p in sorted(index[crate][seg]))
                    found.append(("L4-modpath", rel, f"line {line}: {text[start:end]} names no module {seg} "
                                  f"there; it is {places}"))
                break
    return found


# An L1 file git does not track is most often a scratch file: what fits it is not a folder.
UNTRACKED_NOTE = (" (git does not track it: delete it, keep it in examples/, which git ignores, "
                  "or have git ignore it)")


def audit(root, environ=None):
    """What the tree at root breaks, as [(rule, path, message)]."""
    files = list_files(root, environ=environ)
    found = audit_files(files) + modpath_findings(root, files)
    if any(rule == "L1-loose" for rule, _, _ in found):
        new = git_untracked(root, environ) or ()
        if new:
            new = set(new)
            found = [(rule, path, msg + UNTRACKED_NOTE if rule == "L1-loose" and path in new else msg)
                     for rule, path, msg in found]
    return found


# ── self-test ───────────────────────────────────────────
# Before every audit the rules run on made-up trees: this clean tree, with one
# example of every ALLOW entry, plus each case's files. A rule that stops
# catching what it is meant to catch fails the audit.
SELF_TEST_TREE = """
README.md LICENSE CHANGELOG.md CODE_OF_CONDUCT.md CONTRIBUTING.md SECURITY.md
.github/pull_request_template.md .github/workflows/release.yml
tests/README.md tests/lib/README.md tests/run_all.sh tests/run_concurrent.sh
tests/audit/layout_audit.py tests/e2e/a_e2e.lua tests/e2e/driver.py
tests/spec/cells/a_spec.lua tests/spec/suite/b_spec.py tests/spec/suite/c_spec.sh
tests/screen/cells/a_screen.sh tests/screen/cells/frame_layout.sh
tests/fixtures/styler/a.json tests/lib/suite/env.sh tests/ci/check.sh
tests/fixtures/lazyvim/init.lua tests/fixtures/lazyvim/lua/config/a.lua
tests/container/web/run.sh
tests/lib/vkitty/__init__.py tests/lib/vkitty/README.md tests/lib/vkitty/requirements.txt
tests/lib/vkitty/python.sh tests/lib/vkitty/fonts/a.ttf
tests/lib/mathgrammar/a.mjs tests/lib/mathgrammar/golden/a.json
tests/fixtures/lsp/julia/A/Project.toml tests/fixtures/lsp/julia/A/src/A.jl
tests/fixtures/lsp/r/a/DESCRIPTION tests/fixtures/lsp/r/a/NAMESPACE tests/fixtures/lsp/r/a/R/a.R
lua/jupynvim/init.lua lua/jupynvim/health.lua lua/jupynvim/install.lua lua/jupynvim/log.lua
lua/jupynvim/native.lua lua/jupynvim/palette.lua lua/jupynvim/rpc.lua
lua/jupynvim/notebook/render.lua
core/Cargo.toml core/Cargo.lock core/src/main.rs core/src/kitty.rs core/src/session.rs
core/src/widgets.rs core/src/writes.rs core/src/kernel/mod.rs
core/native/Cargo.toml core/native/build.rs core/native/src/lib.rs core/native/src/runtime/mod.rs
core/native/tests/abi.rs core/native/tests/data/a.bin
core/native/vendor/usvg/src/lib.rs core/native/vendor/usvg/src/parser/a.rs
core/imghead/Cargo.toml core/imghead/src/lib.rs
core/web/Info.plist core/web/src/main.rs core/web/src/frame.rs core/web/src/host.rs core/web/src/log.rs
core/web/src/svg.rs core/web/src/engine/mod.rs
""".split()
SELF_TEST_IGNORE = ".DS_Store\n__pycache__/\n*.pyc\ncore/target/\n*.skip\n!keep.skip\n"
# The crates of the L4 cases: the backend (a [[bin]]) and the library (a [lib] name).
# The stale paths are written in two pieces, so this file's own text names none (L4 reads it too).
_OLD_GUARD = "jupynvim_core" + "::guard"
_OLD_ABI = "jupynvim" + "::abi"
_LIB = "jupynvim"
_SELF_TEST_CARGO = {"core/Cargo.toml": '[package]\nname = "jupynvim-core"\n\n[[bin]]\nname = "jupynvim-core"\n',
                    "core/native/Cargo.toml": '[package]\nname = "libjupynvim"\n\n[lib]\nname = "jupynvim"\n'}
SELF_TEST_CPU_SECONDS = 5


class _TooSlow(Exception):
    """Not an OSError: the walk's own handlers must not take it for a bad folder."""


def _in_cpu_budget(call):
    """call(), stopped past its budget of CPU time, which a busy machine does not
    use up: a matcher gone slow fails its case instead of hanging the suite."""
    def expired(*_):
        raise _TooSlow(f"still running after {SELF_TEST_CPU_SECONDS} s of CPU")
    old = signal.signal(signal.SIGPROF, expired)
    signal.setitimer(signal.ITIMER_PROF, SELF_TEST_CPU_SECONDS)
    try:
        return call()
    finally:
        signal.setitimer(signal.ITIMER_PROF, 0)
        signal.signal(signal.SIGPROF, old)


def _gitignore_mode_000(root):
    """Unreadable, so absent; root reads anything, and its rules then still hold."""
    path = os.path.join(root, ".gitignore")
    os.chmod(path, 0)
    return () if os.access(path, os.R_OK) else None


def _gitignore_loop(root):
    path = os.path.join(root, ".gitignore")
    os.remove(path)
    os.symlink(".gitignore", path)


# (what it shows, files to add as {path: text}, the (rule, path) pairs it must
# give and no others[, a step on the made tree, which may return other pairs])
SELF_TEST_CASES = (
    ("a clean tree", {}, ()),
    ("a file at the top of tests/", {"tests/notes.txt": ""}, (("L1", "tests/notes.txt"),)),
    ("a file in tests/lib/ beside a folder", {"tests/lib/loose.py": ""},
     (("L1", "tests/lib/loose.py"),)),
    ("a file in tests/spec/ beside an area", {"tests/spec/a_spec.py": ""},
     (("L1", "tests/spec/a_spec.py"),)),
    ("a file in lua/jupynvim/ not allowlisted", {"lua/jupynvim/stray.lua": ""},
     (("L1", "lua/jupynvim/stray.lua"),)),
    ("a file in core/", {"core/stray.txt": ""}, (("L1", "core/stray.txt"),)),
    ("a file in core/native/ beside vendor/", {"core/native/stray.txt": ""},
     (("L1", "core/native/stray.txt"),)),
    ("a file beside a folder of folders", {"tests/fixtures/loose.txt": "", "tests/fixtures/a/b/c.json": ""},
     (("L1", "tests/fixtures/loose.txt"),)),
    ("a file beside nothing but a folder of folders",
     {"tests/fixtures/only/loose.txt": "", "tests/fixtures/only/a/b/c.json": ""},
     (("L1", "tests/fixtures/only/loose.txt"),)),
    ("a file at the root", {"notes.txt": ""}, (("L1", "notes.txt"),)),
    ("a nested .gitignore beside a folder", {"lua/.gitignore": ""}, (("L1", "lua/.gitignore"),)),
    ("a screen test under tests/spec/", {"tests/spec/a/x_screen.sh": ""},
     (("L2", "tests/spec/a/x_screen.sh"),)),
    ("a spec under tests/screen/", {"tests/screen/a/x_spec.lua": ""},
     (("L2", "tests/screen/a/x_spec.lua"),)),
    ("an e2e driver under tests/spec/", {"tests/spec/a/x_e2e.lua": ""},
     (("L2", "tests/spec/a/x_e2e.lua"),)),
    ("a spec beside the product code", {"lua/jupynvim/notebook/x_spec.lua": ""},
     (("L2", "lua/jupynvim/notebook/x_spec.lua"),)),
    ("a helper named for what it serves", {"tests/lib/a/x_screen.sh": "", "tests/fixtures/a/x_spec.lua": ""},
     ()),
    ("a folder that is no kind", {"tests/foo/x.sh": ""}, (("L3", "tests/foo"),)),
    ("a folder of folders that is no kind", {"tests/foo/a/x.sh": "", "tests/foo/b/y.sh": ""},
     (("L3", "tests/foo"),)),
    ("a README in a folder that is no kind", {"tests/foo/README.md": "", "tests/foo/a/x.sh": ""},
     (("L1", "tests/foo/README.md"), ("L3", "tests/foo"))),
    ("a leaf of many files", {f"tests/lib/leaf/f{i}.py": "" for i in range(40)}, ()),
    ("ignored files and folders",
     {"tests/.DS_Store": "", "core/target/x": "", "core/target/release/y": "", "tests/x.pyc": "",
      "tests/lib/a/x.py": "", "tests/lib/a/__pycache__/x.pyc": "", "tests/foo/__pycache__/x.pyc": ""},
     ()),
    ("a nested .gitignore entry",
     {"tests/spec/a/.gitignore": "b/\n", "tests/spec/a/x_spec.lua": "", "tests/spec/a/b/y.txt": ""}, ()),
    ("a ! re-include", {"tests/drop.skip": "", "tests/keep.skip": ""}, (("L1", "tests/keep.skip"),)),
    ("a .gitignore of mode 000", {"tests/x.skip": ""}, (("L1", "tests/x.skip"),), _gitignore_mode_000),
    ("a .gitignore that is a symlink loop", {"tests/x.skip": ""}, (("L1", "tests/x.skip"),),
     _gitignore_loop),
    ("a reversed range", {".gitignore": "[z-a].txt\n", "tests/z.txt": "", "tests/a.txt": "", "tests/m.txt": ""},
     (("L1", "tests/a.txt"), ("L1", "tests/m.txt"))),
    ("a line of many stars",
     {".gitignore": "*a" * 30 + "*b\n", "tests/" + "a" * 200: "", "tests/" + "a" * 199 + "b": ""},
     (("L1", "tests/" + "a" * 200),)),
) + (
    # the crate roots (L1) and the Rust module paths (L4)
    ("a crate root's file beside a group",
     {"core/src/connfile.rs": "", "core/native/src/pool.rs": "", "core/web/src/stray.rs": "",
      "core/src/kernel/connfile.rs": ""},
     (("L1", "core/src/connfile.rs"), ("L1", "core/native/src/pool.rs"), ("L1", "core/web/src/stray.rs"))),
    ("module paths a move left behind",
     dict(_SELF_TEST_CARGO, **{"core/src/kernel/guard.rs": f'log("INFO {_OLD_GUARD}: gone");\n',
                               "core/native/src/runtime/abi.rs": "",
                               "core/native/tests/t.rs": f"use {_OLD_ABI}::*;\n",
                               "core/src/rpc/x.rs": "fn f() {\n    crate::guard::run();\n}\n"}),
     (("L4", "core/src/kernel/guard.rs"), ("L4", "core/native/tests/t.rs"), ("L4", "core/src/rpc/x.rs"))),
    # A path to an item the module it stands in binds is right, whatever modules the crate has
    # elsewhere: w1-ansi's `use crate::outtext::decode;` (a fn) beside w2-images' image/decode.rs.
    ("names a module binds, named like modules elsewhere",
     dict(_SELF_TEST_CARGO, **{
         "core/native/src/image/mod.rs": "pub mod decode;\npub mod fit;\npub mod probe;\npub mod scan;\n",
         "core/native/src/image/decode.rs": "", "core/native/src/image/fit.rs": "",
         "core/native/src/image/probe.rs": "", "core/native/src/image/scan.rs": "",
         "core/native/src/outtext/mod.rs": "mod doc;\n/// Decodes.\npub fn decode(_: &[u8]) {}\n"
                                          "macro_rules! scan {\n    () => {};\n}\npub static mut r#fit: u8 = 0;\n",
         "core/native/src/outtext/doc.rs": "#[cfg(test)]\nmod tests {\n    use crate::outtext::decode;\n"
                                          "    use crate::outtext::scan;\n    use crate::outtext::fit;\n}\n",
         "core/src/kernel/tests.rs": "", "core/src/kernel/guard.rs": "",
         "core/src/main.rs": "mod kernel;\nuse kernel::guard;\n",
         "core/src/rpc/y.rs": "fn f() {\n    crate::guard::run();\n}\n",
         "core/src/session.rs": "#[cfg(test)]\nmod tests {\n    pub fn t() {}\n}\n",
         "core/src/kitty.rs": "// see crate::session::tests::t\n",
         "core/native/src/runtime/abi.rs": "", "core/native/src/runtime/jobs.rs": "",
         "core/native/src/runtime/panic.rs": "", "core/native/src/runtime/pool.rs": "",
         "core/native/src/runtime/wake.rs": "",
         "core/native/src/lib.rs": "pub mod runtime;\npub use runtime::abi;\n"
                                   "pub use runtime::{wake::{self}, pool as jobs};\n"
                                   "extern crate core as panic;\nuse ::std::process as probe;\n",
         "core/native/tests/t.rs": f"use {_OLD_ABI}::X;\nuse {_LIB}::wake::Y;\nuse {_LIB}::jobs::Z;\n"
                                   f"use {_LIB}::panic::W;\nuse {_LIB}::probe::P;\n"}),
     ()),
    ("names a glob, a macro or an extern block may bind",
     dict(_SELF_TEST_CARGO, **{
         "core/native/src/image/mod.rs": "pub mod decode;\npub mod fit;\npub mod probe;\n",
         "core/native/src/image/decode.rs": "", "core/native/src/image/fit.rs": "",
         "core/native/src/image/probe.rs": "",
         "core/native/src/palette/mod.rs": "mod tables;\npub use self::tables::*;\n",
         "core/native/src/palette/tables.rs": "use crate::palette::decode;\n",
         "core/native/src/runtime/mod.rs": "cfg_if! {\n    pub use self::imp::*;\n}\n",
         "core/native/src/runtime/x.rs": "use crate::runtime::decode;\n",
         "core/native/src/outtext/mod.rs": "thread_local! {\n    static fit: u8 = 0;\n}\n"
                                          'extern "C" {\n    fn probe();\n}\n',
         "core/native/src/outtext/doc.rs": "use crate::outtext::fit;\nuse crate::outtext::probe;\n"}),
     ()),
    # Below the top level, in a comment or in a literal nothing binds: the stale path is still found.
    ("a stale path beside names that do not bind it",
     dict(_SELF_TEST_CARGO, **{
         "core/src/kernel/connfile.rs": "",
         "core/src/main.rs": "#![allow(connfile)]\nthread_local! {\n    static A: u8 = 0;\n}\nmod kernel;\n"
                             "use kernel::connfile::Dir;\nuse kernel::connfile as _;\n"
                             "fn main() {\n    use crate::kernel::connfile;\n}\n"
                             "#[cfg(test)]\nmod tests {\n    use super::*;\n    fn connfile() {}\n}\n"
                             "// fn connfile\n/* a /* nested */ fn connfile */\nconst D: char = '\"';\n"
                             "const Q: char = '\\\"';\n"
                             'const S: &str = " fn connfile ";\nconst R: &str = r#"a " fn connfile "#;\n',
         "core/src/rpc/x.rs": "fn f() {\n    crate::connfile::x();\n}\n",
         "core/native/src/runtime/pool.rs": "", "core/native/src/runtime/jobs.rs": "",
         "core/native/src/lib.rs": "pub mod runtime;\npub use runtime::pool as jobs;\n",
         "core/native/tests/t.rs": f"use {_LIB}::pool::Y;\n"}),
     (("L4", "core/src/rpc/x.rs"), ("L4", "core/native/tests/t.rs"))),
    ("a use nested past what is read",
     dict(_SELF_TEST_CARGO, **{
         "core/native/src/image/mod.rs": "pub mod decode;\n", "core/native/src/image/decode.rs": "",
         "core/native/src/outtext/mod.rs": "use a::" + "{" * 5000 + "b" + "}" * 5000 + ";\n",
         "core/native/src/outtext/doc.rs": "use crate::outtext::decode;\n"}),
     ()),
    ("module paths that name modules where they are",
     dict(_SELF_TEST_CARGO, **{"core/src/kernel/guard.rs": 'log("INFO jupynvim_core::kernel::guard: gone");\n',
                               "core/native/src/runtime/abi.rs": "",
                               "core/native/tests/t.rs": "jupynvim::jnv_open();\nuse crate::guard;\n",
                               "core/src/a.rs": "", "core/src/a/b.rs": "", "core/src/rpc/x.rs": "crate::a::b::f();\n",
                               "CHANGELOG.md": f"- {_OLD_GUARD}\n",
                               "core/native/vendor/usvg/src/lib.rs": f"use {_OLD_ABI}::X;\n"}),
     (("L1", "core/src/a.rs"),)),
)


def _make_tree(root, files):
    for rel, text in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)


def _clean_tree(add):
    files = dict.fromkeys(SELF_TEST_TREE, "")
    files[".gitignore"] = SELF_TEST_IGNORE
    files.update(add)
    return files


def _wrong(want, found):
    """How found, the audit's [(rule, path, message)], differs from want, the (rule, path) pairs."""
    want = set(want)
    got = {(rule.split("-")[0], path) for rule, path, _ in found}
    wrong = [f"missed {r} {p}" for r, p in sorted(want - got)]
    return "; ".join(wrong + [f"wrong {r} {p}" for r, p in sorted(got - want)])


def _run_case(root, add, want, step=None):
    """What a case got wrong, as text; "" when it is right.

    Every case runs in the one clean tree at root: its files go in, and out
    again afterwards, and a file of the clean tree it changed gets its clean
    text back, so each case sees the clean tree plus its own files, and the
    tree is written once, not once per case (self_test checks it is clean at
    the end).
    """
    try:
        _make_tree(root, add)
        other = step(root) if step else None
        return _wrong(want if other is None else other, _in_cpu_budget(lambda: audit(root)))
    finally:
        clean = _clean_tree({})
        for rel in set(add) | {".gitignore"}:
            path = os.path.join(root, rel)
            if os.path.lexists(path):  # also the mode 000 one and the symlink loop
                os.remove(path)
            if rel in clean:
                _make_tree(root, {rel: clean[rel]})


def _not_clean(root):
    """How the files under root differ from the clean tree, as text; "" when they do not."""
    clean, found = _clean_tree({}), {}
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            with open(path, encoding="utf-8", errors="replace") as fh:
                found[os.path.relpath(path, root).replace(os.sep, "/")] = fh.read()
    wrong = [f"left {rel}" for rel in sorted(set(found) - set(clean))]
    wrong += [f"lost {rel}" for rel in sorted(set(clean) - set(found))]
    wrong += [f"changed {rel}" for rel in sorted(set(clean) & set(found)) if clean[rel] != found[rel]]
    return "; ".join(wrong)


# Where REPO is a git checkout, git's list runs on made-up repos too: a person's
# checkout, with scratch.txt in .git/info/exclude, a .venv/ only an excludes file
# names, a file only the caller's default excludes file names, a file forced in
# past the .gitignore and a tracked file deleted from disk.
SELF_TEST_GIT_FILES = {"scratch.txt": "", ".venv/pyvenv.cfg": "", ".venv/bin/python": "",
                       "tests/notes.local": "", "tests/forced.skip": "", "tests/gone.txt": ""}
SELF_TEST_GIT_ENV = ("SELF-TEST git env: JNV_RUN_ROOT is set but JNV_CALLER_XDG_CONFIG_HOME is not, "
                     "so git would read the run's config dir; tests/lib/suite/test_env.sh keeps it")


def _git_setup(root, env, git):
    """Makes root a checkout as a person's is; "" when that worked, else the line to report."""
    genv = _git_env(env, root)
    for args in (["-c", "init.defaultBranch=main", "init", "-q"], ["add", "-f", "tests/forced.skip", "tests/gone.txt"]):
        cmd = "git " + " ".join(args)
        try:
            r = subprocess.run([git] + args, cwd=root, env=genv, stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=GIT_TIMEOUT)
        except (OSError, subprocess.SubprocessError) as e:
            return f"SELF-TEST git setup: {cmd} did not run: {type(e).__name__}: {e}"
        if r.returncode:
            return f"SELF-TEST git setup: {cmd} exited {r.returncode}: {_first_line(r.stderr)}"
        if args[-1] == "-q":
            info = os.path.join(root, ".git", "info")
            os.makedirs(info, exist_ok=True)
            with open(os.path.join(info, "exclude"), "a", encoding="utf-8") as fh:
                fh.write("\nscratch.txt\n")
    os.remove(os.path.join(root, "tests", "gone.txt"))
    return ""


def _git_cases(top):
    """What git's list gets wrong on the made-up repos, as lines; [] when nothing."""
    git = shutil.which("git", path=os.environ.get("PATH", os.defpath))
    excludes = os.path.join(top, "excludes")
    gitconfig = os.path.join(top, "gitconfig")
    quoted = '"' + excludes.replace("\\", "\\\\").replace('"', '\\"') + '"'
    _make_tree(top, {"home/.keep": "", "run/git/ignore": "", "caller/git/ignore": "*.local\n",
                     "excludes": ".venv/\n", "gitconfig": f"[core]\n\texcludesFile = {quoted}\n"})
    env = dict(os.environ, HOME=os.path.join(top, "home"), XDG_CONFIG_HOME=os.path.join(top, "run"),
               JNV_CALLER_XDG_CONFIG_HOME=os.path.join(top, "caller"), GIT_CONFIG_NOSYSTEM="1")
    bad = []
    for i, (name, config, want) in enumerate((
            ("git: info/exclude and core.excludesFile", gitconfig,
             (("L1", "tests/forced.skip"), ("L1", "tests/notes.local"))),
            ("git: the caller's default excludes file", os.devnull,
             (("L1", "tests/forced.skip"), ("L1", ".venv/pyvenv.cfg"))))):
        root = os.path.join(top, f"repo{i}")
        case_env = dict(env, GIT_CONFIG_GLOBAL=config)
        _make_tree(root, _clean_tree(SELF_TEST_GIT_FILES))
        wrong = _git_setup(root, case_env, git)
        if wrong:
            bad.append(wrong)
            continue
        found = _in_cpu_budget(lambda: audit(root, case_env))
        wrong = [_wrong(want, found)]
        noted = sorted(path for _, path, msg in found if msg.endswith(UNTRACKED_NOTE))
        if noted != sorted(path for _, path in want if path != "tests/forced.skip"):  # the one tracked file
            wrong.append("the untracked note on " + (", ".join(noted) or "nothing"))
        wrong = "; ".join(w for w in wrong if w)
        if wrong:
            bad.append(f"SELF-TEST {name}: {wrong}")
    root = os.path.join(top, "unreadable")
    _make_tree(root, _clean_tree({"tests/notes.txt": "", ".git": ""}))
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        found = _in_cpu_budget(lambda: audit(root, dict(env, GIT_CONFIG_GLOBAL=os.devnull)))
    wrong = [_wrong((("L1", "tests/notes.txt"),), found)]
    if not err.getvalue().startswith(f"layout audit: git ls-files failed in {root} ("):
        wrong.append("no note that git failed")
    wrong = "; ".join(w for w in wrong if w)
    if wrong:
        bad.append(f"SELF-TEST git: a .git git cannot read: {wrong}")
    return bad


def _main_contract(root):
    """What main gets wrong on a tree with one loose file, as text; "" when it is right."""
    _make_tree(root, {"tests/lib/a/x.py": "", "tests/loose.txt": ""})
    out = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
    with contextlib.redirect_stdout(out):
        code = main(["layout_audit.py", root], self_check=list)
    out.flush()
    if code != 1:
        return f"exit {code}"
    if out.buffer.getvalue().decode().splitlines()[-1:] != ["1 LAYOUT AUDIT VIOLATIONS"]:
        return "the count is not the last line"
    return ""


def _caught(call, *args):
    """call's text, or the error it stopped on."""
    try:
        return call(*args)
    except (_TooSlow, OSError, ValueError) as e:
        return f"{type(e).__name__}: {e}"


def self_test(git=False):
    """What the rules get wrong on the made-up trees, as lines; [] when nothing.

    git: also git's list on made-up repos, for a REPO that git lists (main
    passes whether it holds a .git and git is on PATH), with the check that a
    suite run kept the caller's XDG_CONFIG_HOME. A tree with no .git never runs
    git, so a machine without it never needs it.

    A main that breaks its contract ends the run here: main is what turns these
    lines into exit 1, so it cannot be left to report that it does not.
    """
    bad = []
    if git and os.environ.get("JNV_RUN_ROOT") and "JNV_CALLER_XDG_CONFIG_HOME" not in os.environ:
        bad.append(SELF_TEST_GIT_ENV)
    for glob, _ in ALLOW:
        segs = parse_line("/" + glob)[0]
        if not any(wild_match(segs, rel) for rel in SELF_TEST_TREE + [".gitignore"]):
            bad.append(f"SELF-TEST allowlist: no file of the clean tree shows {glob}; "
                       "add a file it matches to SELF_TEST_TREE")
    top = tempfile.mkdtemp(prefix="layout-audit.")
    try:
        cases = os.path.join(top, "cases")
        _make_tree(cases, _clean_tree({}))
        for name, add, want, *step in SELF_TEST_CASES:
            wrong = _caught(_run_case, cases, add, want, *step)
            if wrong:
                bad.append(f"SELF-TEST {name}: {wrong}")
        wrong = _caught(_not_clean, cases)
        if wrong:
            bad.append(f"SELF-TEST cases: the clean tree changed: {wrong}")
        if git:
            lines = _caught(_git_cases, os.path.join(top, "git"))
            bad.extend([f"SELF-TEST git: {lines}"] if isinstance(lines, str) else lines)
        wrong = _caught(_main_contract, os.path.join(top, "main"))
    finally:
        shutil.rmtree(top, ignore_errors=True)
    if wrong:
        bad.append(f"SELF-TEST main: {wrong}")
        print("\n".join(bad))
        print(f"{len(bad)} LAYOUT AUDIT VIOLATIONS")
        sys.exit(1)
    return bad


def main(argv, self_check=None):
    """self_check stands in for self_test, for the step of self_test that calls main."""
    args = argv[1:]
    # A name need not be valid text, and the terminal's encoding need not cover it.
    sys.stdout.reconfigure(errors="backslashreplace")
    if args == ["--list"]:
        for glob, reason in ALLOW:
            print(f"{glob}\t{reason}")
        return 0
    self_only = args == ["--self-test"]
    if not self_only and (len(args) > 1 or (args and args[0].startswith("-"))):
        print("usage: layout_audit.py [REPO] | --self-test | --list", file=sys.stderr)
        return 2
    here = os.path.dirname(os.path.abspath(__file__))
    repo = os.path.abspath(args[0]) if args and not self_only else os.path.dirname(os.path.dirname(here))
    if not self_only and not os.path.isdir(os.path.join(repo, "tests")):
        print(f"layout audit: no tests/ under {repo}", file=sys.stderr)
        return 2
    lines = self_check() if self_check else self_test(git=bool(_git_work_tree(repo, os.environ)))
    if not self_only:
        lines += [f"{rule} {path}: {text}" for rule, path, text in audit(repo)]
    for line in lines:
        print(line)
    if lines:
        print(f"{len(lines)} LAYOUT AUDIT VIOLATIONS")
        return 1
    print("ALL LAYOUT AUDIT CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
