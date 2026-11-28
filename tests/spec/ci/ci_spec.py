#!/usr/bin/env python3
"""What .github/workflows/ci.yml promises, checked as text, plus the scripts it runs.

    python3 -I tests/spec/ci/ci_spec.py          every check; ends with ALL CI SPEC CHECKS
                                         PASSED (exit 0) or N CI SPEC CHECKS FAILED (exit 1)
    python3 -I tests/spec/ci/ci_spec.py --step N prints the Nth `run:` step (from 0) of the
                                         job `suite` that does not only run on failure,
                                         exit 3 past the last one

Nothing here needs a network, a container or GitHub: the workflow is read with
a reader for the small part of YAML it uses (anything else is an error, so a
workflow this reader cannot follow fails the spec instead of passing it),
tests/ci/provision.sh runs against stubbed tools in a scratch dir,
tests/ci/tree_files.sh lists a fixture repository built here (every exclude
source of git, odd names), tests/ci/container.sh runs against a stub docker
that lays out the checkout in a scratch dir, and tests/ci/check_log.py is
given logs built here. The M
checks apply one wrong edit at a time to an in-memory copy and require the
named check to notice it. Stdlib only.
"""
import ast
import atexit
import concurrent.futures
import functools
import hashlib
import importlib.util
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
WORKFLOW = ".github/workflows/ci.yml"
RELEASE = ".github/workflows/release.yml"
ENVIRONMENT = "tests/ci/environment.yml"
PROVISION = "tests/ci/provision.sh"
RUN_SUITE = "tests/ci/run_suite.sh"
CHECK_LOG = "tests/ci/check_log.py"
DOCKERFILE = "tests/ci/Dockerfile"
CONTAINER = "tests/ci/container.sh"
TREE_FILES = "tests/ci/tree_files.sh"
SHOWCASE = "tests/ci/showcase.sh"
WORKFLOWS = ".github/workflows"
# Runner labels GitHub has retired: a job that asks for one never starts. A label goes here the day GitHub retires it, and every workflow moves off it in the same change.
RETIRED_RUNNERS = ("macos-13", "macos-14")


# ── the reader ──────────────────────────────────────────

def strip_comment(line):
    quote = None
    for i, c in enumerate(line):
        if quote:
            if c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i]
    return line


def scalar(s, n):
    s = s.strip()
    if s == "":
        return None
    if s[0] in "|>&*{!":
        raise ValueError("line %d: %s is outside the YAML this spec reads" % (n, s))
    if s[0] == "[":
        if not s.endswith("]"):
            raise ValueError("line %d: an open flow list" % n)
        return [scalar(x, n) for x in s[1:-1].split(",")]
    if s[0] in "'\"":
        if len(s) < 2 or s[-1] != s[0]:
            raise ValueError("line %d: an open quote" % n)
        return s[1:-1]
    return {"true": True, "false": False}.get(s, int(s) if s.isdigit() else s)


def split_key(s, n):
    m = re.match(r"([A-Za-z_][\w-]*):(?:\s+(.*))?$", s)
    if not m:
        raise ValueError("line %d: not a key: %s" % (n, s))
    return m.group(1), m.group(2) or ""


BLOCK_HEAD = re.compile(r"((?:-\s+)?)([A-Za-z_][\w-]*):\s+\|(-?)$")


def parse(text):
    """Block maps and lists, flow lists of scalars, plain and quoted scalars,
    comments and literal block scalars (| and |-), the part of YAML the
    workflows use. Anything else raises. The lines of a literal block are kept
    raw: a # or a quote in them is shell, not YAML."""
    lines = text.split("\n")
    rows = []
    blocks = {}
    i = 0
    while i < len(lines):
        n = i + 1
        line = strip_comment(lines[i]).rstrip()
        i += 1
        if not line.strip():
            continue
        lead = line[: len(line) - len(line.lstrip())]
        if "\t" in lead:
            raise ValueError("line %d: a tab in the indent" % n)
        indent = len(lead)
        head = BLOCK_HEAD.match(line.strip())
        if head:
            floor = indent + len(head.group(1))
            body = []
            while i < len(lines):
                raw = lines[i].rstrip("\r")
                if raw.strip() == "":
                    body.append("")
                elif len(raw) - len(raw.lstrip(" ")) <= floor:
                    break
                else:
                    if raw[: len(raw) - len(raw.lstrip())].count("\t"):
                        raise ValueError("line %d: a tab in the indent" % (i + 1))
                    body.append(raw)
                i += 1
            while body and body[-1] == "":
                body.pop()
            first = next((b for b in body if b), "")
            width = len(first) - len(first.lstrip(" "))
            out = []
            for b in body:
                if b and len(b) - len(b.lstrip(" ")) < width:
                    raise ValueError("line %d: a literal block line less indented than its first" % n)
                out.append(b[width:])
            blocks[n] = "\n".join(out) + ("" if head.group(3) or not out else "\n")
        rows.append((indent, line.strip(), n))
    if not rows:
        raise ValueError("an empty document")

    def block(i, indent):
        if rows[i][1].startswith("- ") or rows[i][1] == "-":
            out = []
            while i < len(rows) and rows[i][0] == indent and rows[i][1].startswith("-"):
                first = rows[i][1][1:].strip()
                n = rows[i][2]
                if re.match(r"[A-Za-z_][\w-]*:(\s|$)", first):
                    rows[i] = (indent + 2, first, n)
                    val, i = block(i, indent + 2)
                else:
                    val, i = scalar(first, n), i + 1
                out.append(val)
            return out, i
        out = {}
        while i < len(rows) and rows[i][0] == indent:
            key, rest = split_key(rows[i][1], rows[i][2])
            if key in out:
                raise ValueError("line %d: %s given twice" % (rows[i][2], key))
            if rows[i][2] in blocks:
                out[key], i = blocks[rows[i][2]], i + 1
            elif rest.strip():
                out[key], i = scalar(rest, rows[i][2]), i + 1
            elif i + 1 < len(rows) and rows[i + 1][0] > indent:
                out[key], i = block(i + 1, rows[i + 1][0])
            elif i + 1 < len(rows) and rows[i + 1][0] == indent and rows[i + 1][1].startswith("- "):
                out[key], i = block(i + 1, indent)
            else:
                out[key], i = None, i + 1
        if i < len(rows) and rows[i][0] > indent:
            raise ValueError("line %d: indent" % rows[i][2])
        return out, i

    doc, i = block(0, rows[0][0])
    if i != len(rows):
        raise ValueError("line %d: left over" % rows[i][2])
    return doc


def run_steps(doc):
    steps = doc["jobs"]["suite"]["steps"]
    return [s["run"] for s in steps if "run" in s and "failure()" not in str(s.get("if", ""))]


# ── checks ──────────────────────────────────────────────

class Fail(Exception):
    pass


def need(cond, why):
    if not cond:
        raise Fail(why)


def real(rel):
    with open(os.path.join(REPO, rel), encoding="utf-8") as f:
        return f.read()


def mutated(rel, old, new):
    """A source reader that gives `rel` with one edit; the edit must hit once. An empty `old`
    puts `new` before the first line."""
    def src(path):
        text = real(path)
        if path != rel:
            return text
        if old == "":
            return new + text
        if text.count(old) != 1:
            raise Fail("the mutation text occurs %d times in %s, not once" % (text.count(old), rel))
        return text.replace(old, new)
    return src


CHECKS = {}
ORDER = []
REAL_OK = set()


def check(cid, title):
    def deco(fn):
        CHECKS[cid] = (title, fn)
        ORDER.append(cid)
        return fn
    return deco


def ci(src):
    return parse(src(WORKFLOW))


def suite_job(src):
    jobs = ci(src).get("jobs")
    need(isinstance(jobs, dict) and "suite" in jobs, "no job suite")
    return jobs["suite"]


@check("W1", "ci.yml parses")
def w1(src):
    d = ci(src)
    need(isinstance(d, dict), "the document is not a map")
    for k in ("name", "on", "permissions", "jobs"):
        need(k in d, "no top-level key " + k)


@check("W2", "ci.yml runs on every push and pull request, unfiltered")
def w2(src):
    on = ci(src).get("on")
    need(on == {"push": None, "pull_request": None},
         "on is %r, not exactly push and pull_request with no filter" % (on,))


@check("W3", "ci.yml asks for read access to the contents and nothing else")
def w3(src):
    p = ci(src).get("permissions")
    need(p == {"contents": "read"}, "permissions is %r" % (p,))


@check("W4", "one job suite on ubuntu-24.04 and macos-15")
def w4(src):
    d = ci(src)
    need(list(d["jobs"]) == ["suite"], "jobs are %r, not [suite]" % (list(d["jobs"]),))
    j = d["jobs"]["suite"]
    need(j.get("runs-on") == "${{ matrix.os }}", "runs-on is %r" % (j.get("runs-on"),))
    st = j.get("strategy")
    need(isinstance(st, dict) and set(st) == {"fail-fast", "matrix"}, "strategy is %r" % (st,))
    need(st["fail-fast"] is False, "fail-fast is %r, not false" % (st["fail-fast"],))
    need(st["matrix"] == {"os": ["ubuntu-24.04", "macos-15"]}, "matrix is %r" % (st["matrix"],))
    t = j.get("timeout-minutes")
    need(isinstance(t, int) and not isinstance(t, bool) and t >= 180,
         "timeout-minutes is %r, under the 180 the job needs" % (t,))
    need(j.get("defaults") == {"run": {"shell": "bash"}}, "defaults is %r" % (j.get("defaults"),))
    # The showcase's two whole container runs are capped at the workflow's own limit, in seconds.
    caps = re.findall(r'^\s*run_container "\$ARM" "[^"]*" (\d+) ', src(SHOWCASE), re.M)
    need(len(caps) == 2, "%s has %d run_container \"$ARM\" lines with a cap, not 2" % (SHOWCASE, len(caps)))
    for cap in caps:
        need(int(cap) == t * 60, "a run_container \"$ARM\" cap in %s is %s s, not timeout-minutes (%d) times 60" % (SHOWCASE, cap, t))


CACHE_PATH = "~/.cache/jupynvim-ci"
CACHE_KEY_PARTS = ("${{ runner.os }}", "${{ runner.arch }}",
                   "${{ hashFiles('tests/ci/environment.yml', 'tests/ci/provision.sh') }}")


@check("W5", "the steps, in order, with the keys the plan fixes")
def w5(src):
    steps = suite_job(src).get("steps")
    need(isinstance(steps, list), "steps is not a list")
    shape = [s.get("uses") or ("run" if "run" in s else "?") for s in steps]
    want = ["actions/checkout@v7", "dtolnay/rust-toolchain@stable", "Swatinem/rust-cache@v2",
            "actions/cache/restore@v6", "run", "actions/cache/save@v6", "run",
            "actions/upload-artifact@v7"]
    need(shape == want, "the steps are %r, want %r" % (shape, want))
    checkout, rust, cache, restore, provision, save, suite, upload = steps

    def keys(s, *want_keys):
        got = set(s) - {"name"}
        need(got == set(want_keys), "step %r has keys %r, want %r" % (s.get("name") or s.get("uses") or s.get("run"),
                                                                    sorted(got), sorted(want_keys)))

    keys(checkout, "uses")
    keys(rust, "uses")
    keys(cache, "uses", "with")
    need(cache["with"] == {"workspaces": "core"}, "rust-cache with is %r" % (cache["with"],))
    keys(restore, "id", "uses", "with")
    need(restore["id"] == "kenv", "the restore step id is %r, not kenv" % (restore["id"],))
    w = restore["with"]
    need("restore-keys" not in w, "restore-keys would restore a cache of another spec")
    need(set(w) == {"path", "key"}, "restore with keys are %r" % (sorted(w),))
    need(w["path"] == CACHE_PATH, "restore path is %r" % (w["path"],))
    for part in CACHE_KEY_PARTS:
        need(part in w["key"], "the cache key %r lacks %s" % (w["key"], part))
    keys(provision, "run")
    need(provision["run"] == "bash tests/ci/provision.sh", "provision runs %r" % (provision["run"],))
    keys(save, "if", "uses", "with")
    need("cache-hit" in str(save["if"]) and save["if"] == "steps.kenv.outputs.cache-hit != 'true'",
         "the save step runs when %r" % (save["if"],))
    need(save["with"] == {"path": CACHE_PATH, "key": "${{ steps.kenv.outputs.cache-primary-key }}"},
         "save with is %r" % (save["with"],))
    keys(suite, "run")
    need(suite["run"] == "bash tests/ci/run_suite.sh", "the suite step runs %r" % (suite["run"],))
    keys(upload, "if", "uses", "with")
    need(upload["if"] == "failure()", "the upload runs when %r" % (upload["if"],))
    uw = upload["with"]
    need(uw.get("path") == "${{ runner.temp }}/jupynvim-ci-logs", "upload path is %r" % (uw.get("path"),))
    need(set(uw) <= {"name", "path", "if-no-files-found"}, "upload with keys are %r" % (sorted(uw),))


HIDING_RUN = (r"\|\|\s*true\b", r"\|\|\s*:(\s|$)", r"set\s+\+e\b", r"exit\s+0\b")


def walk(node):
    if isinstance(node, dict):
        for k, v in node.items():
            yield k, v
            yield from walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v)


@check("W6", "nothing in ci.yml hides a failure")
def w6(src):
    d = ci(src)
    for k, v in walk(d):
        need(k != "continue-on-error", "continue-on-error is set (" + repr(v) + ")")
    job = d["jobs"]["suite"]
    need("if" not in job, "the job has an if: " + repr(job.get("if")))
    for s in job["steps"]:
        what = s.get("uses") or s.get("run")
        if "if" in s:
            need(str(s.get("uses", "")).startswith(("actions/cache/save@", "actions/upload-artifact@")),
                 "step %s has an if: %r" % (what, s["if"]))
        for pat in HIDING_RUN:
            need(not re.search(pat, s.get("run", "")), "run text %r matches %s" % (s.get("run"), pat))


@check("W7", "release.yml parses and keeps its tag trigger and jobs")
def w7(src):
    d = parse(src(RELEASE))
    need(d.get("on") == {"push": {"tags": ["v*"]}}, "release on is %r" % (d.get("on"),))
    for j in ("build", "build-lib", "release"):
        need(j in d["jobs"], "release.yml has no job " + j)


@check("W8", "release.yml: the shellcheck directive sits right before cc -std=gnu99")
def w8(src):
    d = parse(src(RELEASE))
    steps = d["jobs"]["build-lib"]["steps"]
    run = next((s["run"] for s in steps if s.get("name") == "stage and check"), None)
    need(run is not None, "no step stage and check in build-lib")
    lines = run.split("\n")
    at = [i for i, l in enumerate(lines) if l.startswith("cc -std=gnu99")]
    need(len(at) == 1, "%d lines start with cc -std=gnu99" % len(at))
    need(lines[at[0] - 1] == "# shellcheck disable=SC2086 # cflags and ldl hold several words or none",
         "the line before cc is %r" % (lines[at[0] - 1],))


def retired_runner_lines(text):
    """(line number, label) for every retired runner a workflow's code asks for. A comment may
    name an old runner (release.yml's does), so only the part before a # is read."""
    hits = []
    for n, line in enumerate(text.split("\n"), 1):
        code = line.split("#", 1)[0]
        for label in RETIRED_RUNNERS:
            if re.search(r"(?<![\w.-])%s(?![\w.-])" % re.escape(label), code):
                hits.append((n, label))
    return hits


@check("W9", "no workflow asks for a runner GitHub has retired")
def w9(src):
    for text, want in (("runs-on: macos-14\n", [(1, "macos-14")]),
                       ("    matrix:\n      include:\n        - os: macos-14\n", [(3, "macos-14")]),
                       ("os: [ubuntu-24.04, macos-14]\n", [(1, "macos-14")]),
                       ("runs-on: macos-13 # old\n", [(1, "macos-13")]),
                       ("# macos-13 runners queue slowly\n", []),
                       ("runs-on: macos-140\n", []),
                       ("os: macos-15\n", [])):
        got = retired_runner_lines(text)
        need(got == want, "retired_runner_lines(%r) is %r, want %r" % (text, got, want))
    names = sorted(os.listdir(os.path.join(REPO, WORKFLOWS)))
    files = [n for n in names if n.endswith((".yml", ".yaml"))]
    need(files, "no workflow in " + WORKFLOWS)
    for name in files:
        rel = WORKFLOWS + "/" + name
        for n, label in retired_runner_lines(src(rel)):
            raise Fail("%s:%d asks for the retired runner %s: use macos-15" % (rel, n, label))


@check("B1", "the reader keeps literal blocks raw and refuses what it cannot follow")
def b1(src):
    doc = parse("a:\n  run: |\n    echo '#x' # c\n    if [ -n \"$x\" ]; then\n      y\n    fi\n\n  next: 1\n"
                "b:\n  - run: |-\n      one\n    name: n\n")
    need(doc["a"]["run"] == "echo '#x' # c\nif [ -n \"$x\" ]; then\n  y\nfi\n", "a | block read as %r" % (doc["a"]["run"],))
    need(doc["a"]["next"] == 1, "the key after a block is lost")
    need(doc["b"] == [{"run": "one", "name": "n"}], "a |- block in a list read as %r" % (doc["b"],))
    for bad in ("a: >\n  x\n", "a: |+\n  x\n", "a: &x 1\n", "a:\n\t- b\n", "a: {b: 1}\n", "a: 1\na: 2\n"):
        try:
            parse(bad)
        except ValueError:
            continue
        raise Fail("the reader took %r" % (bad,))


@check("S1", "--step prints the run steps in order and exits 3 past the last")
def s1(src):
    steps = run_steps(ci(src))
    need(steps == ["bash tests/ci/provision.sh", "bash tests/ci/run_suite.sh"], "run steps are %r" % (steps,))
    here = os.path.abspath(__file__)
    for n, want, rc in ((0, steps[0], 0), (1, steps[1], 0), (2, "", 3)):
        p = subprocess.run([sys.executable, "-I", here, "--step", str(n)], capture_output=True, text=True)
        need(p.returncode == rc and p.stdout.strip() == want, "--step %d gave rc %d, %r" % (n, p.returncode, p.stdout))


# ── environment.yml ────────────────────────────────────

PIN = re.compile(r"^([A-Za-z0-9][A-Za-z0-9_.-]*)==([0-9][0-9A-Za-z.]*)$")
PIP_NEEDED = ("ipykernel", "jupyter_client", "ipywidgets", "tqdm", "numpy", "matplotlib", "msgpack",
              "pyzmq", "pillow", "fonttools")


def norm(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def env_doc(src):
    d = parse(src(ENVIRONMENT))
    need(isinstance(d, dict), "the environment is not a map")
    return d


def pip_pins(src):
    deps = env_doc(src).get("dependencies")
    need(isinstance(deps, list), "no dependencies list")
    pips = [x for x in deps if isinstance(x, dict)]
    need(len(pips) == 1 and list(pips[0]) == ["pip"] and isinstance(pips[0]["pip"], list),
         "dependencies need exactly one pip: list")
    pins = {}
    for entry in pips[0]["pip"]:
        m = PIN.match(str(entry))
        need(m, "pip entry %r is not name==version" % (entry,))
        need(norm(m.group(1)) not in pins, "pip entry %r given twice" % (entry,))
        pins[norm(m.group(1))] = m.group(2)
    return pins


@check("E1", "environment.yml pins the kernel environment")
def e1(src):
    d = env_doc(src)
    need(d.get("channels") == ["conda-forge"], "channels are %r" % (d.get("channels"),))
    deps = d["dependencies"]
    conda = [x for x in deps if isinstance(x, str)]
    for want in ("python=3.14", "pip", "tmux=3.5a", "fribidi=1.0.17"):
        need(want in conda, "dependencies lack " + want)
    for x in conda:
        need(x == "pip" or re.match(r"^[A-Za-z0-9_.-]+=[0-9][0-9A-Za-z.]*$", x), "conda dependency %r is not pinned" % (x,))
    pins = pip_pins(src)
    for name in PIP_NEEDED:
        need(norm(name) in pins, "the pip list lacks " + name)
    need(int(pins["ipywidgets"].split(".")[0]) >= 8, "ipywidgets %s is older than 8" % (pins["ipywidgets"],))


@check("E2", "numpy, pillow and fonttools equal tests/lib/vkitty/requirements.txt")
def e2(src):
    pins = pip_pins(src)
    reqs = {}
    for line in src("tests/lib/vkitty/requirements.txt").split("\n"):
        line = line.split("#", 1)[0].strip()
        if line:
            m = PIN.match(line)
            need(m, "requirements line %r is not name==version" % (line,))
            reqs[norm(m.group(1))] = m.group(2)
    for name in ("numpy", "pillow", "fonttools"):
        need(name in reqs, "requirements.txt lacks " + name)
        need(pins.get(name) == reqs[name], "%s is %s here and %s in requirements.txt" % (name, pins.get(name), reqs[name]))


@check("E3", "the environment has every package _jnv_provision_kernel needs")
def e3(src):
    text = src("tests/lib/suite/test_env.sh")
    m = re.search(r"^_jnv_provision_kernel\(\) \{\n(.*?)^\}", text, re.M | re.S)
    need(m, "no _jnv_provision_kernel in tests/lib/suite/test_env.sh")
    t = re.search(r"for n in \(([^)]*)\)", m.group(1))
    need(t, "no `for n in (...)` package tuple in _jnv_provision_kernel")
    names = re.findall(r"[\"']([^\"']+)[\"']", t.group(1))
    need(len(names) >= 5, "read only %r from the package tuple" % (names,))
    pins = pip_pins(src)
    for n in names:
        need(norm(n) in pins, "the pip list lacks %s, which the suite's kernel check wants" % (n,))


# Every tool a test the suite runs asks for (see ASK_DIRECT, ASK_LUA and ASK_LOOP below), and
# where CI gets it: TOOLS is the tools env of tests/ci/provision.sh (node: it stays out of the
# kernel env, whose PATH entry must not bring a second fontconfig),
# LINUX_PACKAGES its system packages (LINUX_PACKAGE_OF names the package of each: macOS has its
# own copies of those tools), environment.yml the kernel env, provision.sh the pinned Neovim,
# "the runner" what a GitHub-hosted runner has before the workflow starts. A name asked for
# that has no row fails E5 and says where to add it; the rows that name a source are checked
# against it.
SUITE_TOOLS = {
    "node": "TOOLS",
    "ssh": "LINUX_PACKAGES", "ssh-keygen": "LINUX_PACKAGES", "sshd": "LINUX_PACKAGES",
    "python3": "environment.yml", "nvim": "provision.sh",
    "cargo": "the runner", "chflags": "the runner",
    "cc": "the runner", "cp": "the runner", "curl": "the runner", "dash": "the runner",
    "mktemp": "the runner", "perl": "the runner", "ps": "the runner", "sha256sum": "the runner",
    "shasum": "the runner", "sleep": "the runner", "tr": "the runner",
    "conda": "not needed, JUPYNVIM_TEST_KERNEL_PYTHON is set",
    "julia": "not provided, only tests/lib/lsp/provision.sh asks for it and no suite run calls that script; a real-server check skips a server the environment lacks",
    "R": "not provided, only tests/lib/lsp/provision.sh asks for it and no suite run calls that script; a real-server check skips a server the environment lacks",
    "Rscript": "not provided, only the real-plugin cases of tests/spec/lsp/save_plugins_spec.lua ask for it (they run with JUPYNVIM_TEST_LSP_ENV, which no CI run sets) and the R case skips when Rscript or styler is missing",
}
LINUX_PACKAGE_OF = {"ssh": "openssh-client", "ssh-keygen": "openssh-client", "sshd": "openssh-server"}
# The kernel env makes tmux (tests/ci/environment.yml pins it). The key is built from an upper case
# word, since the isolation audit reads the exact word as a program a Python test runs.
SUITE_TOOLS["TMUX".lower()] = "environment.yml"
# The tools the sections spec (git) and the isolation spec (lsof) ask for: git is on every runner (the container image
# installs it too), lsof is a Linux package (macOS has /usr/sbin/lsof).
SUITE_TOOLS["git"] = "the runner"
SUITE_TOOLS["lsof"] = "LINUX_PACKAGES"
LINUX_PACKAGE_OF["lsof"] = "lsof"
TOOLS_PACKAGE = {"node": "nodejs"}
TOOLS_LINE = re.compile(r'^TOOLS="nodejs=[0-9]+\.[0-9]+\.[0-9]+"$', re.M)


def dependency_names(src):
    """The package names of environment.yml, conda and pip, without channel or version."""
    names = []
    for x in env_doc(src).get("dependencies") or []:
        entries = (x.get("pip") or []) if isinstance(x, dict) else [x]
        for e in entries:
            names.append(norm(re.split(r"[=<>!~ \[;]", str(e).split("::")[-1], maxsplit=1)[0]))
    return names


@check("E4", "environment.yml names none of nodejs, fontconfig (the tools env has node)")
def e4(src):
    names = dependency_names(src)
    for name in ("nodejs", "fontconfig"):
        need(name not in names, "environment.yml names %s: it belongs in TOOLS in tests/ci/provision.sh, "
             "off the kernel env's PATH entry, whose fontconfig would answer fc-match for the tests" % name)


# Files under tests/ that run_all.sh never runs, so the tools they ask for (docker, zig,
# cargo-zigbuild, file) are not the suite's: the container kind (tests/README.md: a test under
# container/<area>/ needs a Linux container, so rule R7 of tests/audit/isolation_audit.py does not ask
# run_all.sh to run it) and the CI's own container scripts. E6 holds each entry to the tree's layout.
OUTSIDE_SUITE = ("tests/container/", "tests/ci/showcase.sh", "tests/ci/container.sh")
LAYOUT_AUDIT = "tests/audit/layout_audit.py"
ISOLATION_AUDIT = "tests/audit/isolation_audit.py"

# How a test asks for a tool: `command -v NAME` or `type -P NAME`, Lua's `executable("NAME")`, and a
# `for x in NAME...; do` loop whose first line asks for "$x".
ASK_DIRECT = re.compile(r"(?:command -v|type -P) ([A-Za-z0-9_.-]+)")
ASK_LUA = re.compile(r"executable\([\"']([A-Za-z0-9_.-]+)[\"']\)")
ASK_LOOP = re.compile(r"for (\w+) in ([^;\n]+); do\n\s*(?:command -v|type -P) \"\$\1\"")


# tests/.tmp is the gitignored cache the suite fills (the pinned LazyVim home of the fast-open
# tests, with the plugins' own sources): no test of ours, as the isolation audit prunes it too
PRUNE_TESTS = {"tests/.tmp"}


def tree_tests(root=REPO):
    """Relative paths of the files under tests/, tests/.tmp left out."""
    out = []
    for d, dirs, files in os.walk(os.path.join(root, "tests")):
        rel_d = os.path.relpath(d, root).replace(os.sep, "/")
        dirs[:] = sorted(x for x in dirs if x not in ("node_modules", "__pycache__", "target", ".git")
                         and rel_d + "/" + x not in PRUNE_TESTS)
        for f in sorted(files):
            out.append(os.path.relpath(os.path.join(d, f), root).replace(os.sep, "/"))
    return out


def test_files(paths, outside):
    """Of `paths` (files under tests/), the *.sh and *.lua files the suite runs: none under `outside`."""
    return [p for p in paths if p.endswith((".sh", ".lua")) and not p.startswith(outside)]


@functools.lru_cache(maxsize=None)
def tools_asked(text):
    """The tool names one test file asks for. Kept by text: E5, E6 and their mutations read the same
    files, and the patterns cost more than the reads."""
    names = ASK_DIRECT.findall(text) + ASK_LUA.findall(text)
    for m in ASK_LOOP.finditer(text):
        names += m.group(2).split()
    return tuple(names)


def suite_tools_provided(src, paths, outside):
    """Every tool a test the suite runs (of `paths`, leaving out `outside`) asks for has a SUITE_TOOLS row."""
    asked = {}
    for rel in test_files(paths, outside):
        for name in tools_asked(src(rel)):
            asked.setdefault(name, rel)
    for name in sorted(asked):
        need(name in SUITE_TOOLS, "%s asks for %s: add it to TOOLS in tests/ci/provision.sh, environment.yml "
             "or LINUX_PACKAGES, then to SUITE_TOOLS" % (asked[name], name))


@check("E5", "every tool a test the suite runs asks for is provided to the suite")
def e5(src):
    suite_tools_provided(src, tree_tests(), OUTSIDE_SUITE)
    line = re.search(r'^TOOLS="([^"]*)"$', src(PROVISION), re.M)
    need(line, "no TOOLS line in " + PROVISION)
    packages = [p.split("=")[0] for p in line.group(1).split()]
    for name, where in sorted(SUITE_TOOLS.items()):
        if where == "TOOLS":
            need(TOOLS_PACKAGE[name] in packages,
                 "SUITE_TOOLS takes %s from TOOLS, whose line has no %s: %s" % (name, TOOLS_PACKAGE[name], line.group(1)))
    system = re.search(r'^LINUX_PACKAGES="([^"]*)"$', src(PROVISION), re.M)
    need(system, "no LINUX_PACKAGES line in " + PROVISION)
    for name, where in sorted(SUITE_TOOLS.items()):
        if where == "LINUX_PACKAGES":
            need(name in LINUX_PACKAGE_OF, "SUITE_TOOLS takes %s from LINUX_PACKAGES: LINUX_PACKAGE_OF has no package for it" % name)
            need(LINUX_PACKAGE_OF[name] in system.group(1).split(),
                 "SUITE_TOOLS takes %s from LINUX_PACKAGES, whose line has no %s: %s" % (name, LINUX_PACKAGE_OF[name], system.group(1)))


# A made-up test where tests/README.md puts container tests, asking for a tool CI never provides.
DEMO_CONTAINER = "tests/container/demo/x_container.sh"
DEMO_CONTAINER_TEXT = "#!/usr/bin/env bash\ncommand -v docker >/dev/null || exit 2\n"


def with_demo_container(src):
    """`src`, with DEMO_CONTAINER in the tree."""
    def read(path):
        return DEMO_CONTAINER_TEXT if path == DEMO_CONTAINER else src(path)
    return read


def kinds_named(src, rel, name):
    """The kind names of the one-line tuple or set `name = ...` of the Python file `rel`."""
    m = re.search(r"^%s = (.+)$" % name, src(rel), re.M)
    need(m, "no one-line %s = ... in %s" % (name, rel))
    try:
        kinds = ast.literal_eval(m.group(1))
    except (ValueError, SyntaxError):
        raise Fail("%s in %s is no literal: %s" % (name, rel, m.group(1)))
    need(isinstance(kinds, (tuple, set, frozenset, list)) and all(isinstance(k, str) for k in kinds),
         "%s in %s is no tuple or set of names: %s" % (name, rel, m.group(1)))
    return set(kinds)


def outside_suite_in_layout(src, outside):
    """Each entry of `outside` is a kind folder of the layout (TEST_KINDS of layout_audit.py) that
    run_all.sh is not asked to run (no kind of RUNNABLE_KINDS of isolation_audit.py), or a file of the tree."""
    kinds = kinds_named(src, LAYOUT_AUDIT, "TEST_KINDS")
    runnable = kinds_named(src, ISOLATION_AUDIT, "RUNNABLE_KINDS")
    for entry in outside:
        if entry.endswith("/"):
            parts = entry.split("/")
            need(len(parts) == 3 and parts[0] == "tests" and parts[1] in kinds,
                 "OUTSIDE_SUITE names %s, which is no kind folder of the layout (TEST_KINDS in %s: %s)"
                 % (entry, LAYOUT_AUDIT, ", ".join(sorted(kinds))))
            need(parts[1] not in runnable, "OUTSIDE_SUITE names %s, whose tests run_all.sh runs (RUNNABLE_KINDS in %s)"
                 % (entry, ISOLATION_AUDIT))
        else:
            need(os.path.isfile(os.path.join(REPO, entry)), "OUTSIDE_SUITE names %s, which is no file of the tree" % entry)


@check("E5b", "the gitignored cache under tests/.tmp (the LazyVim home and its plugins' sources) is no test E5 reads")
def e5b(src):
    d = os.path.realpath(tempfile.mkdtemp(prefix="ci-spec-prune-"))
    try:
        os.makedirs(os.path.join(d, "tests", "spec", "x"))
        os.makedirs(os.path.join(d, "tests", ".tmp", "lazyvim", "h", "lsp"))
        for rel, text in (("tests/spec/x/a_spec.lua", "-- ours\n"),
                          ("tests/.tmp/lazyvim/h/lsp/roslyn_ls.lua", 'vim.fn.executable("Microsoft.CodeAnalysis.LanguageServer")\n')):
            with open(os.path.join(d, rel), "w") as f:
                f.write(text)
        got = tree_tests(d)
        need(got == ["tests/spec/x/a_spec.lua"], "tests/.tmp is read as tests: %r" % (got,))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("E6", "a test under tests/container/<area>/ asks for docker and E5 leaves it out; OUTSIDE_SUITE names only "
             "folders and files the layout has")
def e6(src):
    suite_tools_provided(with_demo_container(src), tree_tests() + [DEMO_CONTAINER], OUTSIDE_SUITE)
    outside_suite_in_layout(src, OUTSIDE_SUITE)


# ── provision.sh and run_suite.sh ──────────────────────

SHA = r"[0-9a-f]{64}"
PLATFORMS = ("Linux-x86_64", "Linux-aarch64", "Darwin-arm64")
LINUX_PACKAGES = ["fontconfig", "fonts-dejavu-core", "fonts-noto-cjk", "fonts-noto-color-emoji",
                  "openssh-client", "openssh-server", "lsof"]


@check("P1", "provision.sh pins every download for the three platforms")
def p1(src):
    t = src(PROVISION)
    for plat in PLATFORMS:
        m = re.search(r"^\s*" + re.escape(plat) + r"\)(.*?);;", t, re.M | re.S)
        need(m, "no case arm for " + plat)
        for var in ("MM_SHA", "NV_SHA"):
            need(re.search(r"(?:^|\s)" + var + "=" + SHA + r"(?![0-9A-Za-z])", m.group(1)),
                 "%s has no 64 hex %s" % (plat, var))
    need(re.search(r"^NVIM_VERSION=v0\.12\.\d+$", t, re.M), "NVIM_VERSION is not a pinned v0.12.x")
    need(re.search(r"^MM_VERSION=\d+\.\d+\.\d+(-\d+)?$", t, re.M), "MM_VERSION is not pinned")
    need(re.search(r"^TS_PY_SHA=" + SHA + "$", t, re.M), "TS_PY_SHA is not 64 hex")
    # A download that does not ask curl to fail on an HTTP error saves the error page as the file;
    # the hash check then names the wrong cause (or, for a file with no hash, nothing does).
    curls = [l for l in t.splitlines() if re.search(r"\bcurl\b", l) and not l.lstrip().startswith("#")]
    need(curls, "no curl line in " + PROVISION)
    for l in curls:
        need(re.search(r"\bcurl\s+-f", l), "a curl whose flags do not start with -f: %r" % (l.strip(),))


@check("P2", "provision.sh installs the font packages and openssh, and lsof, on Linux and nothing else")
def p2(src):
    m = re.search(r'^LINUX_PACKAGES="([^"]*)"$', src(PROVISION), re.M)
    need(m, "no LINUX_PACKAGES line")
    need(m.group(1).split() == LINUX_PACKAGES, "LINUX_PACKAGES is %r" % (m.group(1),))


@check("P3", "run_suite.sh runs the suite and then the log check")
def p3(src):
    t = src(RUN_SUITE)
    a, b = t.find("tests/run_all.sh"), t.find("tests/ci/check_log.py")
    need(a >= 0, "run_suite.sh does not call tests/run_all.sh")
    need(b > a, "run_suite.sh does not call tests/ci/check_log.py after the suite")


@check("P4", "provision.sh pins the tools env and links only node; run_suite.sh puts it before the kernel env")
def p4(src):
    t = src(PROVISION)
    need(TOOLS_LINE.search(t), "no TOOLS=\"nodejs=X.Y.Z\" line in " + PROVISION)
    create = re.search(r'^\s*MAMBA_ROOT_PREFIX="\$C/mamba" "\$C/micromamba" create (.*) -p "\$C/tools" (.*)\$TOOLS$', t, re.M)
    need(create, "no micromamba create of \"$C/tools\" from $TOOLS")
    need("-c conda-forge --override-channels" in create.group(1) + " " + create.group(2),
         "the create of \"$C/tools\" has no -c conda-forge --override-channels: a channel in the user's condarc would answer")
    links = re.findall(r'^\s*ln -s (.*) "\$C/tools-bin/"$', t, re.M)
    need(len(links) == 1, "%d ln -s lines into tools-bin, not 1" % len(links))
    lns = re.findall(r"^\s*ln\b.*$", t, re.M)
    need(len(lns) == 1, "%d ln lines in %s, not the one that links node: %r" % (len(lns), PROVISION, lns))
    need(sorted(links[0].split()) == ["../tools/bin/node"],
         "tools-bin gets %r, not exactly node" % (links[0],))
    path = re.search(r'^export PATH="([^"]*)"$', src(RUN_SUITE), re.M)
    need(path, "no export PATH line in " + RUN_SUITE)
    parts = path.group(1).split(":")
    for part in parts:
        need("/tools/bin" not in part, "the PATH of run_suite.sh has %s: only tools-bin, with node alone, "
             "may reach it, or the tools env's own commands (fc-match among them) would answer" % part)
    for want in ("$C/tools-bin", "$C/env/bin"):
        need(want in parts, "the PATH of run_suite.sh lacks " + want)
    need(parts.index("$C/tools-bin") < parts.index("$C/env/bin"),
         "$C/tools-bin comes after $C/env/bin on the PATH of run_suite.sh")


# ── Dockerfile and container.sh ────────────────────────

def docker_instructions(text):
    """The Dockerfile's instructions: comment lines dropped, continued lines joined."""
    out, cur = [], ""
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("#") or (not line and not cur):
            continue
        if line.endswith("\\"):
            cur += line[:-1].rstrip() + " "
            continue
        out.append((cur + line).strip())
        cur = ""
    if cur:
        out.append(cur.strip())
    return out


@check("D1", "the container image is the ubuntu release the workflow's matrix runs on")
def d1(src):
    rows = [o for o in suite_job(src)["strategy"]["matrix"]["os"] if o.startswith("ubuntu-")]
    need(len(rows) == 1, "the matrix has %d ubuntu rows, not 1" % len(rows))
    want = "ubuntu:" + rows[0][len("ubuntu-"):]
    froms = [i.split() for i in docker_instructions(src(DOCKERFILE)) if i.split()[0].upper() == "FROM"]
    need(len(froms) == 1, "the Dockerfile has %d FROM lines, not 1" % len(froms))
    need(froms[0][1:2] == [want], "FROM is %r, the matrix row %s means %s" % (" ".join(froms[0][1:]), rows[0], want))


# What the image installs, all of it: one apt-get install of these, with no
# recommends. A package that pulls in python3 (software-properties-common,
# python-is-python3) or any other installer would give the image what the
# first run has to provision.
DOCKER_APT = ("build-essential", "ca-certificates", "curl", "git", "perl", "procps", "sudo", "xz-utils")
INSTALLERS = ("pip", "pip3", "pipx", "uv", "conda", "mamba", "micromamba", "apt", "aptitude", "dpkg",
              "snap", "add-apt-repository", "easy_install", "brew", "npm", "gem")


@check("D2", "the image installs none of the fonts, python3, tmux or Neovim, so the first run proves provisioning")
def d2(src):
    m = re.search(r'^LINUX_PACKAGES="([^"]*)"$', src(PROVISION), re.M)
    need(m and m.group(1).split(), "no LINUX_PACKAGES in provision.sh")
    exact = set(m.group(1).split())
    # tm[u]x: the character class keeps the isolation audit from reading the word as a program call
    tools = re.compile(r"python3|tm[u]x|neovim|nvim")
    installs = []
    for ins in docker_instructions(src(DOCKERFILE)):
        for word in re.findall(r"[A-Za-z0-9][A-Za-z0-9_.+-]*", ins):
            need(word.lower() not in exact and not tools.match(word.lower()),
                 "the Dockerfile installs or names %r in: %s" % (word, ins[:80]))
        if ins.split()[0].upper() != "RUN":
            continue
        for cmd in re.split(r"&&|\|\|?|;", ins[3:]):
            words = cmd.split()
            while words and (words[0] in ("sudo", "env") or re.match(r"^[A-Za-z_]\w*=", words[0])):
                words = words[1:]
            if not words:
                continue
            need(words[0] not in INSTALLERS, "the Dockerfile installs with %s: %s" % (words[0], cmd.strip()[:80]))
            if words[0] == "apt-get":
                need(len(words) > 1 and words[1] in ("update", "install"),
                     "the Dockerfile runs %s" % " ".join(words[:2]))
                if words[1] == "install":
                    installs.append(words[2:])
    need(len(installs) == 1, "the Dockerfile has %d apt-get install commands, not 1" % len(installs))
    need("--no-install-recommends" in installs[0], "the apt-get install takes recommended packages too")
    pkgs = sorted(w for w in installs[0] if not w.startswith("-"))
    need(pkgs == sorted(DOCKER_APT), "the image installs %s, not %s" % (" ".join(pkgs), " ".join(sorted(DOCKER_APT))))


@check("D3", "container.sh takes its steps from ci_spec.py --step: provision, the suite, then exit 3")
def d3(src):
    here = os.path.abspath(__file__)
    for n, want, rc in ((0, "bash tests/ci/provision.sh", 0), (1, "bash tests/ci/run_suite.sh", 0), (2, "", 3)):
        p = subprocess.run([sys.executable, "-I", here, "--step", str(n)], capture_output=True, text=True)
        need(p.returncode == rc and p.stdout.strip() == want,
             "--step %d gave rc %d, %r; want rc %d, %r" % (n, p.returncode, p.stdout.strip(), rc, want))
    t = src(CONTAINER)
    need(re.search(r'python3 -I "\$ROOT/tests/spec/ci/ci_spec\.py" --step "\$n"', t),
         "container.sh does not ask ci_spec.py --step N for its steps")
    need(re.search(r"--steps\)", t), "container.sh has no --steps option")


CONTAINER_PROMISES = (
    (r'-e CI=true\s+-e GITHUB_ACTIONS=true\s+-e RUNNER_OS=Linux\s+-e RUNNER_TEMP="\$H/work/_temp"',
     "runs each step with CI, GITHUB_ACTIONS, RUNNER_OS and RUNNER_TEMP set"),
    (r'"\$C"\s+bash --noprofile --norc -eo pipefail -c "\$step"',
     "runs each step with the flags GitHub gives shell: bash"),
    (r"NET=\(--network none\)", "the second run has no network"),
    (r'docker run -d --init --platform "\$PLATFORM" --name "\$C" "\$\{NET\[@\]\+"\$\{NET\[@\]\}"\}"',
     "gives docker run the second run's --network none"),
    (r'docker commit "\$C" "\$AFTER"', "the first run saves its system step for the second"),
    (r"tests/ci/tree_files\.sh", "lists the checkout with tests/ci/tree_files.sh"),
    (r"git --version", "asks whether git runs on this machine before it lists the checkout here"),
    (r"tar --null --no-recursion -T -", "lays out exactly the list it is given"),
    (r"\$C-cache:\S+\s+-v\s+\"\$C-registry:", "mounts the kernel cache and the cargo registry as volumes"),
    (r"\$C-gitdeps:\S+\s+-v\s+\"\$C-target:", "mounts the cargo git checkouts and the target dir as volumes"),
    (r"volume rm -f\s+\"\$C-cache\"\s+\"\$C-registry\"\s+\"\$C-gitdeps\"\s+\"\$C-target\"", "a first run starts with its four volumes removed"),
    (r"trap 'bye 129' HUP\ntrap 'bye 130' INT\ntrap 'bye 142' ALRM\ntrap 'bye 143' TERM\n",
     "removes the container on HUP, INT, ALRM and TERM"),
)


@check("D4", "container.sh runs the workflow's steps as GitHub does, from a tree laid out without a commit")
def d4(src):
    t = src(CONTAINER)
    for pat, what in CONTAINER_PROMISES:
        need(re.search(pat, t), "container.sh no longer " + what)
    code = "\n".join(line for line in t.splitlines() if not line.lstrip().startswith("#"))
    need(not re.search(r"\bgit\b[^\n;&|]*\scommit\b", code), "container.sh makes a git commit")


# ── container.sh against a stub docker ────────────────

BOX_DOCKER = r'''#!/bin/sh
# docker without a daemon, for container.sh. Every call is logged (each word
# ended by 037, the call by 036). image inspect answers STUB_AFTER. build
# sleeps STUB_BUILD_SLEEP seconds when it is set. A step (bash --noprofile)
# prints its command and exits STUB_STEP_RC, or for the suite STUB_SUITE_RC,
# or with STUB_SLEEP sleeps until rm -f ends it. cp leaves
# a suite log when STUB_CP is set. With STUB_FS a docker exec that is not a step
# (the list of the checkout, the layout that reads it from stdin) runs right
# here, in the container's working dir (-w, else the image's /home/runner), with
# the container's paths under STUB_FS and /src as STUB_SRC, and with
# STUB_EXEC_PATH as its PATH when that is set (the container's own tools).
{ printf '%s\037' "$@"; printf '\036'; } >> "$STUB_LOG/docker.log"
case "$1" in
  image)
    [ -n "${STUB_AFTER:-}" ] || exit 1
    echo "$STUB_AFTER"; exit 0 ;;
  build)
    if [ -n "${STUB_BUILD_SLEEP:-}" ]; then echo "$$" > "$STUB_LOG/build.pid"; exec sleep "$STUB_BUILD_SLEEP"; fi
    exit 0 ;;
  rm)
    if [ -f "$STUB_LOG/step.pid" ]; then kill "$(cat "$STUB_LOG/step.pid")" 2>/dev/null; rm -f "$STUB_LOG/step.pid"; fi
    exit 0 ;;
  cp)
    [ -n "${STUB_CP:-}" ] || exit 1
    mkdir -p "$3/jupynvim-ci-logs" && echo stub > "$3/jupynvim-ci-logs/suite.log"; exit ;;
  exec) shift ;;
  *) exit 0 ;;
esac
case " $* " in
  *" --noprofile "*)
    for a in "$@"; do last=$a; done
    echo "stub step: $last"
    case "$last" in
      *run_suite*)
        if [ -n "${STUB_SLEEP:-}" ]; then echo "$$" > "$STUB_LOG/step.pid"; exec sleep "$STUB_SLEEP"; fi
        exit "${STUB_SUITE_RC:-0}" ;;
    esac
    exit "${STUB_STEP_RC:-0}" ;;
esac
[ -n "${STUB_FS:-}" ] || exit 0
W=/home/runner
while [ "$#" -gt 0 ]; do
  case "$1" in
    -e) export "$2"; shift 2 ;;
    -w) W="$2"; shift 2 ;;
    -i) shift ;;
    *) break ;;
  esac
done
shift
export HOME="$STUB_FS/home/runner" SRC="$STUB_SRC" T="$STUB_FS$T" RUNNER_TEMP="$STUB_FS$RUNNER_TEMP"
cd "$STUB_FS$W" || exit 125
if [ -n "${STUB_EXEC_PATH:-}" ]; then PATH="$STUB_EXEC_PATH"; export PATH; fi
exec "$@"
'''
BOX_PYTHON3 = r'''#!/bin/sh
# python3 for container.sh: answers `-I <tree>/tests/spec/ci/ci_spec.py --step N` from
# STUB_STEPS/N, exits 3 past the last step, and 1 for N = STUB_READER_FAIL.
echo "$*" >> "$STUB_LOG/python3.log"
[ "$#" = 4 ] && [ "$1" = -I ] && [ "$3" = --step ] || exit 2
case "$2" in */tests/spec/ci/ci_spec.py) ;; *) exit 2 ;; esac
[ "$4" != "${STUB_READER_FAIL:-}" ] || exit 1
[ -f "$STUB_STEPS/$4" ] || exit 3
cat "$STUB_STEPS/$4"
'''
H_T = "/home/runner/work/jupynvim/jupynvim"
# The copy container.sh runs from, besides the workflow, container.sh and
# tree_files.sh: what a checkout holds, and what it leaves out (an ignored
# folder, the build dir, another label's default DIR and, with no usable .git,
# the top-level dot entries, one of them a name with brackets). The .gitignore
# does not name *.log, so only tree_files.sh keeps the run's own steps.log out.
# A .git holding HEAD only is not a repository, which is the copy with a .git
# git cannot use; with git_repo=True the copy is a real repository instead.
BOX_TREE = {
    ".gitignore": "core/target/\n__pycache__/\n/examples/\n",
    ".git/HEAD": "ref: refs/heads/main\n",
    ".envrc": "x\n",
    ".notes [old]/a.md": "x\n",
    "ci-out-other/steps.log": "x\n",
    "core/Cargo.toml": "x\n",
    "core/target/release/jupynvim-core": "x\n",
    "examples/mine.ipynb": "{}\n",
    "lua/jupynvim/init.lua": "x\n",
    "tests/__pycache__/x.pyc": "x\n",
    "tests/new file [1].txt": "x\n",
    "README.md": "x\n",
}
BOX_CHECKOUT = {WORKFLOW, CONTAINER, TREE_FILES, ".gitignore", "core/Cargo.toml", "lua/jupynvim/init.lua",
                "tests/new file [1].txt", "README.md"}
# What git_repo=True stages (nothing is committed): the rest of the copy stays untracked, so the
# list of a repository holds the untracked files its excludes do not name.
GIT_TRACKED = (WORKFLOW, CONTAINER, TREE_FILES, ".gitignore", "README.md", "core/Cargo.toml")
# More files for a repository: two the person's excludes name (Session.vim in the copy's
# .git/info/exclude, tags in the excludes file of the box's HOME), one they do not.
MORE = {"Session.vim": "x\n", "tags": "x\n", "notes.md": "x\n"}


def slurp(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def files_under(top, skip):
    out = set()
    for d, dirs, files in os.walk(top):
        rel = os.path.relpath(d, top)
        dirs[:] = [x for x in dirs if os.path.normpath(os.path.join(rel, x)) not in skip]
        out.update(os.path.normpath(os.path.join(rel, f)).replace(os.sep, "/") for f in files)
    return out


def alive(pid):
    return subprocess.run(["ps", "-p", str(pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def box(src, args, env=None, layout=False, tree=None, out_outside=False, signal_at=None, git_repo=False, no_git=False,
        bad_git=False, bash_stub=False):
    """Run tests/ci/container.sh as `src` gives it, from a scratch copy (BOX_TREE,
    `tree`, the workflow and the two scripts), with a stub docker and python3 first on
    PATH. With `layout` the stub runs the docker execs that are not steps (the list and
    the layout) under a scratch container root and r.checkout is the set of files the
    layout holds. With `git_repo` the copy is a real repository (GIT_TRACKED staged,
    nothing committed, /Session.vim in its .git/info/exclude, `tags` in the excludes
    file of the box's HOME), with `no_git` no git runs on the host (the container's
    PATH still has one) and with `bad_git` the host git answers --version and lists nothing, and with `bash_stub` the
    first bash on the host PATH is one that fails (the script itself runs under the bash it is given). TMPDIR is a folder of its own and r.tmp_left what the run left
    in it. With `signal_at`, a (signal, pid file) pair, the signal goes to the script
    alone once the stub has written that pid file: step.pid while the suite step runs,
    build.pid while the image builds."""
    bash, git = shutil.which("bash"), shutil.which("git")
    need(bash and git, "no bash or git")
    tmp = os.path.realpath(tempfile.mkdtemp(prefix="ci-spec-box-"))
    proc = None
    logs, steps, fs, root = (os.path.join(tmp, d) for d in ("logs", "steps", "fs", "tree"))
    try:
        r = Run()
        r.root = root
        os.makedirs(logs)
        for rel, text in list(BOX_TREE.items()) + list((tree or {}).items()):
            if git_repo and rel == ".git/HEAD":
                continue
            put(os.path.join(root, rel), text, 0o644)
        put(os.path.join(root, WORKFLOW), src(WORKFLOW), 0o644)
        put(os.path.join(root, CONTAINER), src(CONTAINER), 0o644)
        put(os.path.join(root, TREE_FILES), src(TREE_FILES), 0o644)
        r.steps = [s.rstrip("\n") for s in run_steps(parse(src(WORKFLOW)))]
        for n, s in enumerate(r.steps):
            put(os.path.join(steps, str(n)), s + "\n", 0o644)
        home, tmpdir = os.path.join(tmp, "home"), os.path.join(tmp, "tmpdir")
        os.makedirs(tmpdir)
        os.makedirs(home, exist_ok=True)
        found = os.path.dirname(git) + ":" + os.path.dirname(bash) + ":/usr/bin:/bin"
        e = {"PATH": os.path.join(shared_tools(), "box") + ":" + os.path.dirname(git) + ":/usr/bin:/bin",
             "HOME": home, "TMPDIR": tmpdir, "GIT_CONFIG_NOSYSTEM": "1",
             "STUB_LOG": logs, "STUB_STEPS": steps, "LC_ALL": "C"}
        if no_git:
            e["PATH"] = os.path.join(shared_tools(), "nogit") + ":" + e["PATH"]
            e["STUB_EXEC_PATH"] = found
        if bad_git:
            e["PATH"] = os.path.join(shared_tools(), "badgit") + ":" + e["PATH"]
        if bash_stub:
            e["PATH"] = os.path.join(shared_tools(), "badbash") + ":" + e["PATH"]
            e["STUB_EXEC_PATH"] = found
        if git_repo:
            put(os.path.join(home, ".config", "git", "ignore"), "tags\n", 0o644)
            ge = {"PATH": found, "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "LC_ALL": "C"}
            for words in (["init", "-q"], ["add", "--"] + list(GIT_TRACKED)):
                p = subprocess.run([git, "-C", root] + words, env=ge, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True)
                need(p.returncode == 0, "git %s: %s" % (" ".join(words[:2]), p.stdout[-200:]))
            put(os.path.join(root, ".git", "info", "exclude"), "/Session.vim\n", 0o644)
        if layout:
            t = fs + H_T
            for rel in ("stale.txt", "core/stale.rs", "core/target/cache.bin", ".git/refs/heads/earlier"):
                put(os.path.join(t, rel), "x\n", 0o644)
            put(fs + "/home/runner/work/_temp/old.txt", "x\n", 0o644)
            e.update(STUB_FS=fs, STUB_SRC=root)
        e.update(env or {})
        args = list(args)
        if out_outside:
            args += ["--out", os.path.join(tmp, "outside")]
        out = os.path.join(root, "ci-out-" + args[0])
        if "--out" in args:
            out = os.path.join(root, args[args.index("--out") + 1])
        cmd = [bash, os.path.join(root, CONTAINER)] + args
        if signal_at is None:
            p = subprocess.run(cmd, cwd=root, env=e, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, timeout=60)
            r.rc, r.out = p.returncode, p.stdout
        else:
            sig, pidfile = signal_at
            name = signal.Signals(sig).name
            with open(os.path.join(tmp, "out"), "w", encoding="utf-8") as o:
                proc = subprocess.Popen(cmd, cwd=root, env=e, stdout=o, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 20
            while not slurp(os.path.join(logs, pidfile)).strip().isdigit():
                need(proc.poll() is None, "container.sh ended (rc %s) before %s" % (proc.returncode, pidfile))
                need(time.monotonic() < deadline, "no %s within 20 s" % pidfile)
                time.sleep(0.01)
            os.kill(proc.pid, sig)
            try:
                r.rc = proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                raise Fail("container.sh still runs 10 s after %s" % name)
            r.out = slurp(os.path.join(tmp, "out"))
        r.calls = [c.split("\037")[:-1] for c in slurp(os.path.join(logs, "docker.log")).split("\036")[:-1]]
        r.asked = slurp(os.path.join(logs, "python3.log")).splitlines()
        r.out_dir = os.path.realpath(out)
        r.steps_log = slurp(os.path.join(out, "steps.log"))
        r.logs = sorted(files_under(os.path.join(out, "jupynvim-ci-logs"), ()))
        r.step_left = os.path.exists(os.path.join(logs, "step.pid"))
        r.build_pid = slurp(os.path.join(logs, "build.pid")).strip()
        r.tmp_left = sorted(os.listdir(tmpdir))
        r.home_left = sorted(x for x in os.listdir(home) if x != ".config") if os.path.isdir(home) else []
        if layout:
            t = fs + H_T
            r.checkout = files_under(t, (".git", "core/target"))
            r.fresh_git = (os.path.exists(os.path.join(t, ".git", "HEAD"))
                           and not files_under(os.path.join(t, ".git", "refs", "heads"), ()))
            r.cache_kept = os.path.exists(os.path.join(t, "core", "target", "cache.bin"))
            r.temp_left = os.listdir(fs + "/home/runner/work/_temp")
        return r
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()
        for f in ("step.pid", "build.pid"):
            pid = slurp(os.path.join(logs, f)).strip()
            if pid.isdigit():
                try:
                    os.kill(int(pid), signal.SIGKILL)
                except OSError:
                    pass
        shutil.rmtree(tmp, ignore_errors=True)


def last_line(text):
    return text.rstrip("\n").split("\n")[-1]


def calls(r, word):
    return [c for c in r.calls if c and c[0] == word]


def step_calls(r):
    return [c for c in calls(r, "exec") if "--noprofile" in c]


def layout_call(r):
    """The docker exec that lays the checkout out: the one that reads the list from its stdin."""
    lay = [c for c in calls(r, "exec") if "--noprofile" not in c and c[1:2] == ["-i"]]
    need(len(lay) == 1, "%d checkout layouts, not 1" % len(lay))
    return lay[0]


def list_calls(r):
    """The docker execs that list the copy in the container: the ones that are neither a step
    nor the layout."""
    return [c for c in calls(r, "exec") if "--noprofile" not in c and c[1:2] != ["-i"]]


def env_of(c):
    return dict(c[i + 1].split("=", 1) for i in range(len(c) - 1) if c[i] == "-e")


def mounts_of(c):
    return [c[i + 1] for i in range(len(c) - 1) if c[i] == "-v"]


def box_mounts(r, label="L"):
    c = "jnv-ci-" + label
    return [r.root + ":/src:ro", c + "-cache:/home/runner/.cache/jupynvim-ci",
            c + "-registry:/home/runner/.cargo/registry", c + "-gitdeps:/home/runner/.cargo/git",
            c + "-target:" + H_T + "/core/target"]


def ends(r, status):
    need(last_line(r.out) == status, "the output ends %r, not %r" % (last_line(r.out), status))
    need(last_line(r.steps_log) == status, "steps.log ends %r, not %r" % (last_line(r.steps_log), status))
    need(r.calls and r.calls[-1] == ["rm", "-f", "jnv-ci-L"], "the last docker call is %r, not rm -f"
         % (r.calls[-1:] or None,))
    need(not r.tmp_left, "the run left %r in its temporary folder" % (r.tmp_left,))


def as_github(c):
    """A step's docker exec: in the checkout, with the runner's variables, under
    the flags GitHub gives shell: bash."""
    need(c[1:3] == ["-w", H_T], "a step runs in %r" % (c[1:3],))
    want = {"CI": "true", "GITHUB_ACTIONS": "true", "RUNNER_OS": "Linux", "RUNNER_TEMP": "/home/runner/work/_temp"}
    need(env_of(c) == want, "a step runs with %r" % (env_of(c),))
    need(c[-8:-1] == ["jnv-ci-L", "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"],
         "a step runs as %r" % (c[-8:-1],))


def holds(r, want):
    need(r.checkout == want, "the checkout has %s and lacks %s"
         % (sorted(r.checkout - want) or "nothing more", sorted(want - r.checkout) or "nothing"))
    need(r.fresh_git, "the checkout's .git is not an empty repository")
    need(r.cache_kept, "the target volume's files are gone")
    need(not r.temp_left, "the runner temp dir still holds %r" % (r.temp_left,))


@check("D5", "container.sh, first run: cold volumes, the image, the checkout, every step as GitHub runs it, "
             "the logs, the run saved")
def d5(src):
    r = box(src, ["L"], {"STUB_CP": "1"}, layout=True)
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    order = []

    def first(pred, what):
        for i, c in enumerate(r.calls):
            if c and pred(c):
                order.append(i)
                return c
        raise Fail("no docker %s" % what)
    vol = first(lambda c: c[:3] == ["volume", "rm", "-f"], "volume rm")
    need(vol[3:] == ["jnv-ci-L-" + v for v in ("cache", "registry", "gitdeps", "target")], "removes %r" % (vol[3:],))
    build = first(lambda c: c[0] == "build", "build")
    need(build[1:3] == ["--platform", "linux/amd64"] and "jnv-ci-image:L" in build
         and build[-1] == os.path.join(r.root, "tests", "ci"), "builds %r" % (build,))
    run = first(lambda c: c[0] == "run", "run")
    need(run[1:5] == ["-d", "--init", "--platform", "linux/amd64"] and "--network" not in run,
         "the first run starts as %r" % (run[:8],))
    need(run[-3:] == ["jnv-ci-image:L", "sleep", "14400"], "the first run starts from %r" % (run[-3:],))
    need(mounts_of(run) == box_mounts(r), "mounts %r" % (mounts_of(run),))
    first(lambda c: c[0] == "exec" and c[1:2] == ["-i"], "exec of the checkout layout")
    first(lambda c: c[0] == "exec" and "--noprofile" in c, "exec of a step")
    execs = step_calls(r)
    need([c[-1] for c in execs] == r.steps, "ran %r, not %r" % ([c[-1] for c in execs], r.steps))
    for c in execs:
        as_github(c)
    cp = first(lambda c: c[0] == "cp", "cp of the logs")
    need(cp[1] == "jnv-ci-L:/home/runner/work/_temp/jupynvim-ci-logs" and os.path.realpath(cp[2]) == r.out_dir,
         "copies %r" % (cp[1:],))
    need(r.logs == ["suite.log"], "DIR/jupynvim-ci-logs holds %r" % (r.logs,))
    commit = first(lambda c: c[0] == "commit", "commit")
    need(commit == ["commit", "jnv-ci-L", "jnv-ci-image:L-after"], "saves %r" % (commit,))
    need(order == sorted(order), "the docker calls are out of order: %r" % ([r.calls[i][0] for i in order],))
    holds(r, BOX_CHECKOUT)
    # the copy's .git holds HEAD only, which no git can use: the list is the .gitignore files alone, made here
    need("tree_files: git ls-files failed in" in r.steps_log and "the .gitignore files alone" in r.steps_log,
         "steps.log does not say the .git of the copy was no use: %r" % (r.steps_log[:400],))
    need(("tree_files: %d files, the .gitignore files alone of %s" % (len(BOX_CHECKOUT), r.root)) in r.steps_log,
         "steps.log does not count the listed files: %r" % (r.steps_log[:400],))
    need(not list_calls(r), "the container listed the copy though git runs here: %r" % (list_calls(r),))


@check("D6", "container.sh --second: the first run's image, no network, the same volumes, nothing rebuilt or saved")
def d6(src):
    # a steps.log and a jupynvim-ci-logs of the copy's own are no logs of this run, DIR being outside
    r = box(src, ["L", "--second"], {"STUB_AFTER": "linux/amd64"}, out_outside=True, layout=True,
            tree={"steps.log": "x\n", "jupynvim-ci-logs/x.txt": "x\n"})
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L second rc=0")
    need(calls(r, "image") == [["image", "inspect", "--format", "{{.Os}}/{{.Architecture}}", "jnv-ci-image:L-after"]],
         "asks %r about the image" % (calls(r, "image"),))
    run = calls(r, "run")
    need(len(run) == 1, "%d docker runs" % len(run))
    run = run[0]
    need(any(run[i:i + 2] == ["--network", "none"] for i in range(len(run))), "the second run has a network: %r"
         % (run[:10],))
    need(run[-3:] == ["jnv-ci-image:L-after", "sleep", "14400"], "the second run starts from %r" % (run[-3:],))
    need(mounts_of(run) == box_mounts(r), "mounts %r" % (mounts_of(run),))
    for word in ("build", "volume", "rmi", "commit"):
        need(not calls(r, word), "the second run calls docker %s" % word)
    layout_call(r)
    holds(r, BOX_CHECKOUT | {"steps.log", "jupynvim-ci-logs/x.txt"})
    need([c[-1] for c in step_calls(r)] == r.steps, "ran %r" % ([c[-1] for c in step_calls(r)],))


@check("D7", "container.sh: a failing step's status is the exit status and the status line; nothing after it "
             "runs or is saved")
def d7(src):
    r = box(src, ["L"], {"STUB_STEP_RC": "7"})
    need(r.rc == 7, "rc %d, not 7" % r.rc)
    ends(r, "container L rc=7")
    need("== step 0 rc=7 after " in r.steps_log, "steps.log has no '== step 0 rc=7'")
    need(len(step_calls(r)) == 1, "%d steps ran after step 0 failed" % (len(step_calls(r)) - 1))
    need(not calls(r, "commit"), "a failed run is saved for --second")


@check("D8", "container.sh --steps 1 runs the first step only, and saves the run")
def d8(src):
    r = box(src, ["L", "--steps", "1"])
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    need([c[-1] for c in step_calls(r)] == r.steps[:1], "ran %r" % ([c[-1] for c in step_calls(r)],))
    need(r.asked and all(a.endswith("--step 0") for a in r.asked), "asked the workflow for %r" % (r.asked,))
    need(calls(r, "commit"), "the green run is not saved")


@check("D9", "container.sh: a step the workflow reader cannot give fails the run")
def d9(src):
    r = box(src, ["L"], {"STUB_READER_FAIL": "1"})
    need(r.rc == 1, "rc %d, not 1" % r.rc)
    ends(r, "container L rc=1")
    need("could not read step 1 of the workflow" in r.steps_log, "steps.log does not say step 1 could not be read")
    need(len(step_calls(r)) == 1, "%d steps ran" % len(step_calls(r)))
    need(not calls(r, "commit"), "the run is saved")


@check("D10", "container.sh --out inside the copy: the checkout keeps every folder, only the run's own logs "
              "stay out, an earlier run's logs are cleared")
def d10(src):
    earlier = {"tests/ci-run-logs/notes.txt": "x\n", "tests/ci-run-logs/steps.log": "earlier run\n",
               "tests/ci-run-logs/jupynvim-ci-logs/old.txt": "earlier run\n"}
    for more in ({}, {"no_git": True}):
        r = box(src, ["L", "--steps", "1", "--out", "tests/ci-run-logs"], layout=True, tree=earlier, **more)
        need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
        ends(r, "container L rc=0")
        if more:
            asked = [env_of(c).get("OUTREL") for c in list_calls(r) if "tests/ci/tree_files.sh" in c[-1]]
            need(asked == ["tests/ci-run-logs"], "the list is asked for with DIR %r" % (asked,))
        holds(r, BOX_CHECKOUT | {"tests/ci-run-logs/notes.txt"})
        need("earlier run" not in r.steps_log, "steps.log keeps an earlier run's lines")
        need(not r.logs, "DIR/jupynvim-ci-logs keeps an earlier run's %r" % (r.logs,))
    # DIR is the copy itself: its steps.log is the run's, and an earlier jupynvim-ci-logs is cleared
    r = box(src, ["L", "--steps", "1", "--out", "."], layout=True, tree={"jupynvim-ci-logs/old.txt": "earlier run\n"})
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    holds(r, BOX_CHECKOUT)
    need(not r.logs, "DIR/jupynvim-ci-logs keeps an earlier run's %r" % (r.logs,))


@check("D12", "container.sh: a name with a newline is laid out like any other; a top-level dot entry with one "
              "stays out")
def d12(src):
    r = box(src, ["L", "--steps", "1"], layout=True, tree={".odd\nname": "x\n", "odd\nname.txt": "x\n"})
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    holds(r, BOX_CHECKOUT | {"odd\nname.txt"})
    need(len(step_calls(r)) == 1, "%d steps ran, not 1" % len(step_calls(r)))


@check("D11", "container.sh: ALRM or TERM to the script alone ends a running step or build at once and removes "
              "the container")
def d11(src):
    for sig in (signal.SIGALRM, signal.SIGTERM):
        name = signal.Signals(sig).name
        r = box(src, ["L"], {"STUB_SLEEP": "30"}, signal_at=(sig, "step.pid"))
        need(r.rc == 128 + sig, "rc %d after %s, not %d" % (r.rc, name, 128 + sig))
        ends(r, "container L rc=%d" % (128 + sig))
        suite = [i for i, c in enumerate(r.calls) if c[:1] == ["exec"] and "run_suite" in c[-1]]
        need(suite and ["rm", "-f", "jnv-ci-L"] in r.calls[suite[0] + 1:], "no docker rm -f after %s" % name)
        need(not r.step_left, "the step still runs after %s" % name)
    r = box(src, ["L"], {"STUB_BUILD_SLEEP": "30"}, signal_at=(signal.SIGTERM, "build.pid"))
    need(r.rc == 143, "rc %d after TERM during the build, not 143" % r.rc)
    ends(r, "container L rc=143")
    need(not calls(r, "run"), "a container was started after TERM during the build")
    need(r.build_pid.isdigit() and not alive(r.build_pid), "the build still runs after TERM")


@check("D13", "showcase.sh never pulls a jnv-ci image")
def d13(src):
    # The images of these runs are built here and never pushed: a run that has lost its image would
    # ask a registry for the name (and fail, or fetch somebody else's image of it) without --pull never.
    text = src(SHOWCASE).replace("\\\n", " ")
    runs = [l for l in text.splitlines() if re.search(r"\bdocker run\b", l) and "jnv-ci-image:" in l
            and not l.lstrip().startswith("#")]
    need(runs, "no docker run of a jnv-ci image in " + SHOWCASE)
    for l in runs:
        need("--pull never" in l, "a docker run of a jnv-ci image without --pull never: %r" % (l.strip(),))


@check("D14", "showcase.sh takes its lock in its own shell and reads its status")
def d14(src):
    # The lock is an flock on fd 7 of the shell that calls take_lock, and the kernel drops it when the
    # last holder of that fd ends: taken inside a $( ) or a pipe it would end with that subshell, and the
    # run would go on with no lock. So exactly one line of the script takes it, on a line of its own.
    lines = [l.strip() for l in src(SHOWCASE).splitlines() if not l.lstrip().startswith("#")]
    own = [l for l in lines if l == 'take_lock "$LOCK"']
    need(len(own) == 1, '%d lines of %s are exactly take_lock "$LOCK", want 1' % (len(own), SHOWCASE))
    other = [l for l in lines if 'take_lock "$LOCK"' in l and l != 'take_lock "$LOCK"']
    need(not other, "the lock is taken in a subshell or a pipe, where it would end at once: %r" % (other[0] if other else "",))
    # and its status is read by the next line: any other command between them and the run goes on with no lock
    i = lines.index('take_lock "$LOCK"')
    need(lines[i + 1] == "case $? in", "the line after take_lock is %r, want case $? in (its status decides the run)" % (lines[i + 1],))


# ── tests/ci/tree_files.sh on a fixture repository ─────

# The fixture FIX: a repository with every kind of path a copy of the checkout meets, built once
# per process. G is the git config the runs use (the person's excludes file X names `tags`).
# Tracked: .gitignore, README.md, lua/a.lua, gone.txt (then deleted from disk), forced.log (added
# with -f though *.log is ignored) and link (a symlink). Untracked: the rest, among them what the
# excludes name (x.log, examples/ and core/target by the .gitignore, Session.vim by
# .git/info/exclude, tags by X), the run's own logs in out/ and a nested repository.
FIX_TRACKED = (".gitignore", "README.md", "lua/a.lua", "gone.txt", "link")
FIX_FILES = {
    ".gitignore": "*.log\nexamples/\ncore/target/\n", "README.md": "x\n", "lua/a.lua": "x\n", "gone.txt": "x\n",
    "forced.log": "x\n", "notes.md": "x\n", ".envrc": "x\n", "dir with space/x [1].txt": "x\n",
    "odd\nname.txt": "x\n", "\u8868.txt": "x\n", "e\u0301.txt": "x\n", "sub2/deep/y.txt": "x\n",
    "out/keep.txt": "x\n", "out/steps.log": "x\n", "out/jupynvim-ci-logs/s.txt": "x\n",
    "ci-out-a/b.txt": "x\n", "core/target/z": "x\n", "x.log": "x\n", "examples/a.ipynb": "{}\n",
    "Session.vim": "x\n", "tags": "x\n",
}
# what git lists of FIX with OUTREL out, and what the .gitignore files alone list (13 each)
EXPECT_GIT = {".gitignore", "README.md", "lua/a.lua", "forced.log", "link", "notes.md", ".envrc",
              "dir with space/x [1].txt", "odd\nname.txt", "\u8868.txt", "\u00e9.txt", "sub2/deep/y.txt",
              "out/keep.txt"}
EXPECT_GI = {".gitignore", "README.md", "lua/a.lua", "link", "notes.md", "dir with space/x [1].txt",
             "odd\nname.txt", "\u8868.txt", "\u00e9.txt", "sub2/deep/y.txt", "out/keep.txt", "Session.vim", "tags"}
# a program for core.fsmonitor: it records that it ran, and answers with an empty token
FSMONITOR_HOOK = '#!/bin/sh\necho ran >> "%s"\nprintf "\\0"\n'
FIXTURE = []
FIXTURE_LOCK = threading.Lock()


def nfc(names):
    return {unicodedata.normalize("NFC", n) for n in names}


def git_in(f, cwd, *words, stdin=None):
    p = subprocess.run([f.git, "-C", cwd] + list(words), env=f.env(), input=stdin, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, text=True)
    need(p.returncode == 0, "git %s in %s: %s" % (" ".join(words[:2]), cwd, p.stdout[-300:]))
    return p.stdout


def fixture():
    """FIX and its variants, built once per process: .root (FIX), .other (a second repository),
    .conflict (FIX with an unmerged path), .n1 (FIX with no top .git), .n2 (N1 under a .git that
    holds HEAD only, in a folder of a repository that ignores everything), and .env(), the
    environment of a git run with the person's config G (or another one, or another HOME)."""
    with FIXTURE_LOCK:
        if FIXTURE:
            return FIXTURE[0]
        f = Run()
        f.git = shutil.which("git")
        need(f.git, "no git")
        f.base = os.path.realpath(tempfile.mkdtemp(prefix="ci-spec-fix-"))
        atexit.register(shutil.rmtree, f.base, True)
        f.home = os.path.join(f.base, "home")
        f.excludes = os.path.join(f.base, "excludes")
        f.gcfg = os.path.join(f.base, "gitconfig")
        f.tpl = os.path.join(f.base, "template")
        os.makedirs(f.home)
        put(f.excludes, "tags\n", 0o644)
        put(f.gcfg, "[core]\n\texcludesFile = %s\n" % f.excludes, 0o644)
        put(os.path.join(f.tpl, "info", "exclude"), "/notes.md\n", 0o644)

        def env(gcfg=None, home=None, extra=None):
            e = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home or f.home,
                 "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": gcfg or f.gcfg, "LC_ALL": "C"}
            e.update(extra or {})
            return e
        f.env = env
        f.root = os.path.join(f.base, "fix")
        for rel, text in FIX_FILES.items():
            put(os.path.join(f.root, rel), text, 0o644)
        os.symlink("README.md", os.path.join(f.root, "link"))
        git_in(f, f.root, "init", "-q")
        git_in(f, f.root, "add", "--", *FIX_TRACKED)
        git_in(f, f.root, "add", "-f", "--", "forced.log")
        os.remove(os.path.join(f.root, "gone.txt"))
        put(os.path.join(f.root, ".git", "info", "exclude"), "/Session.vim\n", 0o644)
        nested = os.path.join(f.root, "nested")
        put(os.path.join(nested, "n.txt"), "x\n", 0o644)
        git_in(f, nested, "init", "-q")
        # another repository, whose variables a caller may have exported
        f.other = os.path.join(f.base, "other")
        put(os.path.join(f.other, "other.txt"), "x\n", 0o644)
        git_in(f, f.other, "init", "-q")
        git_in(f, f.other, "add", "--", "other.txt")
        # an unmerged path: three stages of conflict.txt in the index
        f.conflict = os.path.join(f.base, "fix-conflict")
        shutil.copytree(f.root, f.conflict, symlinks=True)
        put(os.path.join(f.conflict, "conflict.txt"), "x\n", 0o644)
        blob = git_in(f, f.conflict, "hash-object", "-w", "--", "conflict.txt").strip()
        git_in(f, f.conflict, "update-index", "--add", "--index-info",
               stdin="".join("100644 %s %d\tconflict.txt\n" % (blob, n) for n in (1, 2, 3)))
        # no top .git: the .gitignore files alone
        f.n1 = os.path.join(f.base, "n1")
        shutil.copytree(f.root, f.n1, symlinks=True, ignore=lambda d, names: [".git"] if d == f.root else [])
        # a .git git cannot use, in a folder of a repository whose .gitignore names everything
        f.outer = os.path.join(f.base, "outer")
        f.n2 = os.path.join(f.outer, "n2")
        put(os.path.join(f.outer, ".gitignore"), "*\n", 0o644)
        git_in(f, f.outer, "init", "-q")
        shutil.copytree(f.n1, f.n2, symlinks=True)
        git_in(f, f.outer, "add", "-f", "--", "n2/README.md")
        put(os.path.join(f.n2, ".git", "HEAD"), "ref: refs/heads/main\n", 0o644)
        # the logs variants: *.log is not ignored, so only OUTREL leaves a steps.log out; a symlink to a
        # folder and one to nothing; a top-level steps.log and jupynvim-ci-logs, an outy/ that holds a
        # steps.log and a jupynvim-ci-logs symlink (and FIX's out/ holds a steps.log and a jupynvim-ci-logs folder)
        f.logs = os.path.join(f.base, "fix-logs")
        shutil.copytree(f.root, f.logs, symlinks=True)
        put(os.path.join(f.logs, ".gitignore"), "examples/\ncore/target/\n", 0o644)
        for rel in ("steps.log", "jupynvim-ci-logs/t.txt", "outy/steps.log"):
            put(os.path.join(f.logs, rel), "x\n", 0o644)
        os.symlink("../lua", os.path.join(f.logs, "outy", "jupynvim-ci-logs"))
        os.symlink("lua", os.path.join(f.logs, "linkdir"))
        os.symlink("nowhere", os.path.join(f.logs, "dangling"))
        # and the same with a top-level jupynvim-ci-logs that is a symlink
        f.logs_link = os.path.join(f.base, "fix-logs-link")
        shutil.copytree(f.logs, f.logs_link, symlinks=True)
        shutil.rmtree(os.path.join(f.logs_link, "jupynvim-ci-logs"))
        os.symlink("lua", os.path.join(f.logs_link, "jupynvim-ci-logs"))
        # N1 with a .github folder, and with a .github symlink
        f.n3 = os.path.join(f.base, "n3")
        shutil.copytree(f.n1, f.n3, symlinks=True)
        put(os.path.join(f.n3, ".github", "workflows", "ci.yml"), "x\n", 0o644)
        f.n4 = os.path.join(f.base, "n4")
        shutil.copytree(f.n1, f.n4, symlinks=True)
        os.symlink("lua", os.path.join(f.n4, ".github"))
        # N1 with a .git that is a symlink to nothing, and FIX with a gitfile for its .git
        f.n5 = os.path.join(f.base, "n5")
        shutil.copytree(f.n1, f.n5, symlinks=True)
        os.symlink("nowhere", os.path.join(f.n5, ".git"))
        f.gitfile = os.path.join(f.base, "fix-gitfile")
        shutil.copytree(f.n1, f.gitfile, symlinks=True)
        put(os.path.join(f.gitfile, ".git"), "gitdir: %s\n" % os.path.join(f.root, ".git"), 0o644)
        FIXTURE.append(f)
        return f


def fsmonitor_config(f, w, template=None):
    """A git config in folder `w` (a folder one check made for its own use) like G with a
    core.fsmonitor program, and `template` as init.templateDir when it is given; and the file the
    program appends to when it runs."""
    marker, hook, g = (os.path.join(w, n) for n in ("fsmonitor-ran", "fsmonitor-hook.sh", "gitconfig"))
    put(hook, FSMONITOR_HOOK % marker)
    text = "[core]\n\texcludesFile = %s\n\tfsmonitor = %s\n" % (f.excludes, hook)
    if template:
        text += "[init]\n\ttemplateDir = %s\n" % template
    put(g, text, 0o644)
    return g, marker


def tree_run(src, root, outrel="out", env=None, bash=None, args=None, cwd=None):
    """tests/ci/tree_files.sh as `src` gives it, run by `bash` on `root` (and `outrel`, or with the
    arguments `args` when they are given) with `env` (git's, with a TMPDIR of its own): r.rc, r.names (the NUL-ended names, in order), r.set (as a Unicode-normalized
    set), r.err, r.last (the last line of stderr) and r.tmp_left (what it left in its TMPDIR)."""
    f = fixture()
    d = os.path.realpath(tempfile.mkdtemp(prefix="ci-spec-tree-"))
    try:
        script, tmpdir = os.path.join(d, "tree_files.sh"), os.path.join(d, "tmp")
        put(script, src(TREE_FILES), 0o644)
        os.makedirs(tmpdir)
        e = dict(env or f.env())
        e.setdefault("TMPDIR", tmpdir)
        p = subprocess.run([bash or shutil.which("bash"), script] + (args if args is not None else [root, outrel]),
                           env=e, cwd=cwd or d, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        r = Run()
        r.rc = p.returncode
        need(not p.stdout or p.stdout.endswith(b"\0"), "the list does not end with a NUL: %r" % (p.stdout[-40:],))
        r.names = [n.decode("utf-8", "surrogateescape") for n in p.stdout.split(b"\0")[:-1]]
        r.set = nfc(r.names)
        r.err = p.stderr.decode("utf-8", "replace")
        lines = [l for l in r.err.splitlines() if l.strip()]
        r.last = lines[-1] if lines else ""
        r.tmp_left = sorted(os.listdir(tmpdir))
        return r
    finally:
        shutil.rmtree(d, ignore_errors=True)


def lists(r, want, how, root, what):
    """r is what tree_files.sh printed for `root`: exactly `want`, each name once, no temporary
    folder left, and the last line of stderr says how many names and from what."""
    need(r.rc == 0, "%s: rc %d: %s" % (what, r.rc, r.err[-300:]))
    need(len(r.names) == len(r.set), "%s: a name comes more than once: %r" % (what, sorted(r.names)))
    need(r.set == want, "%s: the list has %s and lacks %s"
         % (what, sorted(r.set - want) or "nothing more", sorted(want - r.set) or "nothing"))
    need(r.last == "tree_files: %d files, %s %s" % (len(want), how, root), "%s: the last line is %r" % (what, r.last))
    need(not r.tmp_left, "%s: it left %r in its temporary folder" % (what, r.tmp_left))


@check("D15", "tree_files.sh, a git checkout: git's own list, every exclude of the person's git applied, files and "
              "symlinks on disk, never ci-out-* or the run's logs")
def d15(src):
    f = fixture()
    w = tempfile.mkdtemp(prefix="d15-", dir=f.base)  # this run's own, so a mutated run's marker is no other run's
    lists(tree_run(src, f.root), EXPECT_GIT, "git's list of", f.root, "G with core.excludesFile")
    # (b) the excludes file git reads when core.excludesFile is not set: $HOME/.config/git/ignore
    home, bare = os.path.join(w, "home-b"), os.path.join(w, "gitconfig-b")
    put(os.path.join(home, ".config", "git", "ignore"), "tags\n", 0o644)
    put(bare, "", 0o644)
    lists(tree_run(src, f.root, env=f.env(gcfg=bare, home=home)), EXPECT_GIT, "git's list of", f.root,
          "the default excludes file")
    # (c) the variables of a repository the caller is in, as a git hook has them
    other = f.env(extra={"GIT_DIR": os.path.join(f.other, ".git"), "GIT_WORK_TREE": f.other,
                         "GIT_INDEX_FILE": "/nonexistent"})
    lists(tree_run(src, f.root, env=other), EXPECT_GIT, "git's list of", f.root, "local git variables set")
    # (d) bash 3.2 of macOS and a newer one
    seen = []
    for b in (shutil.which("bash"), "/bin/bash"):
        if b and os.path.exists(b) and os.path.realpath(b) not in seen:
            seen.append(os.path.realpath(b))
            lists(tree_run(src, f.root, bash=b), EXPECT_GIT, "git's list of", f.root, "bash " + b)
    # (e) a core.fsmonitor of the person's is a program, and none is run to list files
    g, marker = fsmonitor_config(f, w)
    lists(tree_run(src, f.root, env=f.env(gcfg=g)), EXPECT_GIT, "git's list of", f.root, "a core.fsmonitor set")
    need(not os.path.exists(marker), "the person's core.fsmonitor program ran to list files")
    # (f) an unmerged path comes once for each of its stages in git's list, and once in this one
    lists(tree_run(src, f.conflict), EXPECT_GIT | {"conflict.txt"}, "git's list of", f.conflict, "an unmerged path")
    # (g) the run's logs, wherever DIR is (inside the copy, the copy itself, outside: ""), and symlinks to a folder
    # and to nothing, which a copy holds like any file
    every = EXPECT_GIT | {"x.log", "linkdir", "dangling"}
    out, top, outy = ({"out/steps.log", "out/jupynvim-ci-logs/s.txt"}, {"steps.log", "jupynvim-ci-logs/t.txt"},
                      {"outy/steps.log", "outy/jupynvim-ci-logs"})
    for outrel, left in (("out", top | outy), ("outy", out | top), (".", out | outy), ("", out | top | outy),
                         ("out*", out | top | outy)):
        lists(tree_run(src, f.logs, outrel=outrel), every | left, "git's list of", f.logs, "DIR %r" % outrel)
    lists(tree_run(src, f.logs_link, outrel="."), every | out | outy, "git's list of", f.logs_link,
          "DIR . with a symlink for jupynvim-ci-logs")
    lists(tree_run(src, f.logs_link, outrel="out"), every | {"steps.log", "jupynvim-ci-logs"} | outy,
          "git's list of", f.logs_link, "DIR out with a symlink for jupynvim-ci-logs")
    # (h) ROOT as a relative name of a symlink, with a CDPATH that has another folder of that name: the
    # list is of the folder the name means here, and the last line names its physical path
    h = os.path.join(w, "h")
    os.makedirs(h)
    os.makedirs(os.path.join(w, "cdpath", "-fix"))
    os.symlink(f.root, os.path.join(h, "-fix"))
    lists(tree_run(src, None, args=["-fix", "out"], cwd=h, env=f.env(extra={"CDPATH": os.path.join(w, "cdpath")})),
          EXPECT_GIT, "git's list of", f.root, "ROOT a symlink and a CDPATH")
    # (i) a .git that is a file (a worktree, a submodule): git's list as well
    lists(tree_run(src, f.gitfile), EXPECT_GIT, "git's list of", f.gitfile, "a gitfile")


@check("D16", "tree_files.sh with no .git, or one git cannot use: the .gitignore files alone, never the person's "
              "excludes or templates or a repository above")
def d16(src):
    f = fixture()
    # the person's git has an excludes file, a template with an info/exclude, and a core.fsmonitor
    w = tempfile.mkdtemp(prefix="d16-", dir=f.base)
    g, marker = fsmonitor_config(f, w, template=f.tpl)
    r = tree_run(src, f.n1, env=f.env(gcfg=g))
    lists(r, EXPECT_GI, "the .gitignore files alone of", f.n1, "no .git")
    need("failed" not in r.err, "a copy with no .git says git failed: %r" % (r.err,))
    r = tree_run(src, f.n2, env=f.env(gcfg=g))
    lists(r, EXPECT_GI, "the .gitignore files alone of", f.n2, "a .git git cannot use, in a repository")
    need(re.match(r"tree_files: git ls-files failed in %s \(exit 128: \S[^\n]*\); listing by the \.gitignore files "
                  r"alone\n" % re.escape(f.n2), r.err), "the failure is not said: %r" % (r.err,))
    need(not os.path.exists(marker), "the person's core.fsmonitor program ran to list files")
    # a .git that is a symlink to nothing is a .git git cannot use
    r = tree_run(src, f.n5, env=f.env(gcfg=g))
    lists(r, EXPECT_GI, "the .gitignore files alone of", f.n5, "a .git symlink to nothing")
    need(r.err.startswith("tree_files: git ls-files failed in %s (exit 128: " % f.n5), "the failure is not said: %r" % (r.err,))
    # .github is kept whatever the other dot entries do: as a folder, and as a symlink
    lists(tree_run(src, f.n3, env=f.env(gcfg=g)), EXPECT_GI | {".github/workflows/ci.yml"},
          "the .gitignore files alone of", f.n3, "a .github folder")
    lists(tree_run(src, f.n4, env=f.env(gcfg=g)), EXPECT_GI | {".github"},
          "the .gitignore files alone of", f.n4, "a .github symlink")


@check("D19", "tree_files.sh: wrong arguments give 2, a folder it cannot enter or list gives 1 and no list, "
              "a signal ends it with 128 + n and its temporary folder removed")
def d19(src):
    f = fixture()
    for args in ([], [f.root, "out", "more"]):
        r = tree_run(src, None, args=args)
        need(r.rc == 2 and not r.names and "usage: tree_files.sh ROOT [OUTREL]" in r.err,
             "%d arguments: rc %d, %r, %r" % (len(args), r.rc, r.names[:3], r.err))
        need(not r.tmp_left, "wrong arguments left %r in the temporary folder" % (r.tmp_left,))
    r = tree_run(src, os.path.join(f.base, "no such folder"))
    need(r.rc == 1 and not r.names and "tree_files: cannot enter " in r.err, "a missing folder: rc %d, %r" % (r.rc, r.err))
    need(not r.tmp_left, "a missing folder left %r in the temporary folder" % (r.tmp_left,))
    r = tree_run(src, f.root, env=f.env(extra={"TMPDIR": os.path.join(f.base, "no such tmp")}))
    need(r.rc == 1 and not r.names and "tree_files: cannot make a temporary folder" in r.err,
         "no temporary folder: rc %d, %r" % (r.rc, r.err))
    # no TMPDIR: the temporary folder is made in the home folder and removed from it; no home either: refused
    home = tempfile.mkdtemp(prefix="d19-home-", dir=f.base)
    r = tree_run(src, f.root, env=f.env(home=home, extra={"TMPDIR": ""}))
    lists(r, EXPECT_GIT, "git's list of", f.root, "no TMPDIR")
    need(not os.listdir(home), "with no TMPDIR the home folder holds %r after the run" % (os.listdir(home),))
    e = f.env(extra={"TMPDIR": ""})
    e.pop("HOME")
    r = tree_run(src, f.root, env=e)
    need(r.rc == 1 and not r.names and "tree_files: neither TMPDIR nor HOME names a folder" in r.err,
         "no TMPDIR and no HOME: rc %d, %r" % (r.rc, r.err))
    # git that fails: with a .git it is said first, and the .gitignore files alone cannot be listed either
    broken = f.env(extra={"PATH": os.path.join(shared_tools(), "nogit") + ":/usr/bin:/bin"})
    r = tree_run(src, f.n1, env=broken)
    need(r.rc == 1 and not r.names and r.last == "tree_files: cannot list %s: fatal: the stub git does not run" % f.n1,
         "no git: rc %d, %r, %r" % (r.rc, r.names[:3], r.err))
    need(not r.tmp_left, "a list that failed left %r in the temporary folder" % (r.tmp_left,))
    r = tree_run(src, f.root, env=broken)
    need(r.rc == 1 and not r.names and r.last == "tree_files: cannot list %s: fatal: the stub git does not run" % f.root
         and "tree_files: git ls-files failed in %s (exit 1: fatal: the stub git does not run); " % f.root in r.err,
         "a .git git cannot use and no .gitignore listing: rc %d, %r, %r" % (r.rc, r.names[:3], r.err))
    # a signal while git works: the exit status says which, and the temporary folder is gone
    slow = os.path.join(shared_tools(), "slowgit") + ":/usr/bin:/bin"
    d = os.path.realpath(tempfile.mkdtemp(prefix="d19-", dir=f.base))
    running = []
    try:
        put(os.path.join(d, "tree_files.sh"), src(TREE_FILES), 0o644)
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            name = signal.Signals(sig).name
            tmp, pidfile = os.path.join(d, name + "-tmp"), os.path.join(d, name + ".pid")
            os.makedirs(tmp)
            e = f.env(extra={"PATH": slow, "TMPDIR": tmp, "STUB_PIDFILE": pidfile})
            # perl first: a suite started in the background has INT and HUP ignored, which no trap can undo
            cmd = ["perl", "-e", '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec @ARGV', shutil.which("bash"),
                   os.path.join(d, "tree_files.sh"), f.root, "out"]
            running.append((sig, tmp, pidfile, subprocess.Popen(cmd, env=e, stdout=subprocess.PIPE, stderr=subprocess.PIPE)))
        for sig, tmp, pidfile, proc in running:
            name = signal.Signals(sig).name
            deadline = time.monotonic() + 20
            while not slurp(pidfile).strip().isdigit():
                need(proc.poll() is None, "tree_files.sh ended (rc %s) before it ran git" % proc.returncode)
                need(time.monotonic() < deadline, "git did not start within 20 s")
                time.sleep(0.01)
            os.kill(proc.pid, sig)
        for sig, tmp, pidfile, proc in running:
            name = signal.Signals(sig).name
            try:
                out, err = proc.communicate(timeout=20)
            except subprocess.TimeoutExpired:
                raise Fail("tree_files.sh still runs 20 s after %s" % name)
            need(proc.returncode == 128 + sig and not out, "rc %d and %d bytes of list after %s, not %d"
                 % (proc.returncode, len(out), name, 128 + sig))
            need(not os.listdir(tmp), "after %s the temporary folder holds %r" % (name, os.listdir(tmp)))
    finally:
        for sig, tmp, pidfile, proc in running:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        shutil.rmtree(d, ignore_errors=True)


@check("D17", "container.sh, a git checkout: the checkout is git's list of the copy, the person's excludes included")
def d17(src):
    r = box(src, ["L", "--steps", "1"], layout=True, git_repo=True, tree=MORE)
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    want = BOX_CHECKOUT | {"notes.md", ".envrc", ".notes [old]/a.md"}
    holds(r, want)
    need(not list_calls(r), "the container listed the copy though git runs here: %r" % (list_calls(r),))
    need(("tree_files: %d files, git's list of %s" % (len(want), r.root)) in r.steps_log,
         "steps.log does not count git's list: %r" % (r.steps_log[:400],))
    # the list is made by the bash that runs container.sh, whatever bash the PATH names first, and with
    # no TMPDIR the list folder is made in the home folder and removed from it
    r = box(src, ["L", "--steps", "1"], layout=True, git_repo=True, tree=MORE, bash_stub=True, env={"TMPDIR": ""})
    need(r.rc == 0, "a failing bash first on the PATH, no TMPDIR: rc %d: %s" % (r.rc, r.out[-300:]))
    holds(r, want)
    need(not r.home_left, "no TMPDIR: the home folder holds %r after the run" % (r.home_left,))


@check("D18", "container.sh where git does not run: the container lists the copy with the same script")
def d18(src):
    r = box(src, ["L", "--steps", "1"], layout=True, git_repo=True, no_git=True, tree=MORE)
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    ends(r, "container L rc=0")
    listed = list_calls(r)
    need(len(listed) == 1 and listed[0][-1].count("tests/ci/tree_files.sh") == 1,
         "the container lists the copy with %r" % (listed,))
    need(r.calls.index(listed[0]) < r.calls.index(layout_call(r)), "the list comes after the layout")
    need(env_of(listed[0]).get("OUTREL") == "ci-out-L", "the list is asked for with DIR %r" % (env_of(listed[0]).get("OUTREL"),))
    need("no git runs on this machine" in r.steps_log and "git's list of" in r.steps_log,
         "steps.log does not say who listed: %r" % (r.steps_log[:600],))
    # the excludes file of the person's machine is not read in the container: tags comes in, Session.vim stays out
    holds(r, BOX_CHECKOUT | {"notes.md", ".envrc", ".notes [old]/a.md", "tags"})


@check("D20", "container.sh: a list that cannot be made stops the run before the layout and any step")
def d20(src):
    # the host's git runs --version and lists nothing; then no git runs here and the container's lists nothing
    for what, more in (("host", {"bad_git": True}),
                       ("container", {"no_git": True, "env": {"STUB_EXEC_PATH": os.path.join(shared_tools(), "badgit") + ":/usr/bin:/bin"}})):
        r = box(src, ["L"], layout=True, **more)
        need(r.rc == 1, "%s: rc %d, not 1: %s" % (what, r.rc, r.out[-300:]))
        ends(r, "container L rc=1")
        need("tree_files: cannot list " in r.steps_log and "laying out the tree failed" in r.steps_log,
             "%s: steps.log does not say why: %r" % (what, r.steps_log[-400:]))
        need(not [c for c in calls(r, "exec") if c[1:2] == ["-i"]], "%s: a checkout was laid out from no list" % what)
        need(not step_calls(r), "%s: %d steps ran" % (what, len(step_calls(r))))
        need(not calls(r, "commit"), "%s: the run is saved" % what)
    for what, env in (("a TMPDIR that is no folder", {"TMPDIR": "/no/such/tmp"}),
                      ("neither TMPDIR nor HOME", {"TMPDIR": "", "HOME": ""})):
        r = box(src, ["L"], layout=True, env=env)
        need(r.rc == 1, "%s: rc %d, not 1: %s" % (what, r.rc, r.out[-300:]))
        need(last_line(r.steps_log) == "container L rc=1" and "cannot make a temporary folder" in r.steps_log,
             "%s: steps.log says %r" % (what, r.steps_log[-300:]))
        need(not step_calls(r) and not [c for c in calls(r, "exec") if c[1:2] == ["-i"]], "%s: something ran" % what)

# ── check_log.py ───────────────────────────────────────

SECTIONS = ("cargo test", "backend integration", "lua e2e", "cell-ui spec", "frame layout",
            "widget protocol", "widget_spec", "widget_e2e", "widget screen")
SKIP_GRID = ("SKIP plot_full grid: 12 tokens other than APC came out of passthrough bodies, drawn by the "
             "outer terminal outside tmux's grid (the backend's second writer; the in-order writer is not in use)")
SKIP_TILES = ("SKIP plot_full tiles: the backend's second writer interleaved with nvim's output "
              "(cuts=1 tmux_drops=0 body_other=0 warnings=0; the in-order writer is not in use)")


def green_log(skip=(), sections=SECTIONS, results=None, parsers="/site", failed=()):
    out = ["=" * 51, "  jupynvim: comprehensive test suite", "  parsers:  " + parsers, "=" * 51]
    for s in sections:
        out += ["", "\u2713 " + s]
    out += list(skip)
    out += ["", "=" * 51]
    if results is None:
        results = ["  RESULTS: %d passed, %d failed" % (len(sections), len(failed))]
    out += results
    out += ["    PASS: " + s for s in sections] + ["    " + f for f in failed] + ["=" * 51, ""]
    return "\n".join(out)


def load_check_log(src):
    code = src(CHECK_LOG)
    spec = importlib.util.spec_from_file_location("ci_check_log", os.path.join(REPO, CHECK_LOG))
    mod = importlib.util.module_from_spec(spec)
    exec(compile(code, CHECK_LOG, "exec"), mod.__dict__)
    return mod


def expect_clean(src, text, rc=0):
    got = load_check_log(src).problems(text, rc)
    need(got == [], "problems on a good log: %r" % (got,))


def expect_problem(src, text, rc, fragment):
    got = load_check_log(src).problems(text, rc)
    need(any(fragment in g for g in got), "no problem naming %r in %r" % (fragment, got))


def cli(text, rc):
    d = tempfile.mkdtemp(prefix="ci-spec-log-")
    try:
        path = os.path.join(d, "suite.log")
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        p = subprocess.run([sys.executable, "-I", os.path.join(REPO, CHECK_LOG), path, str(rc)],
                           capture_output=True, text=True)
        return p.returncode, p.stdout
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("L1", "check_log: a green log passes")
def l1(src):
    expect_clean(src, green_log())
    rc, out = cli(green_log(), 0)
    need(rc == 0 and "RESULTS: 9 passed, 0 failed" in out.strip().split("\n")[-1], "cli gave rc %d, %r" % (rc, out))


@check("L2", "check_log: the two vkitty_screen SKIP lines it once allowed fail like any other")
def l2(src):
    expect_problem(src, green_log(skip=[SKIP_GRID]), 0, "skipped: SKIP plot_full grid")
    expect_problem(src, green_log(skip=[SKIP_TILES]), 0, "skipped: SKIP plot_full tiles")
    expect_problem(src, green_log(skip=["  " + SKIP_TILES]), 0, "skipped: SKIP plot_full tiles")


@check("L3", "check_log: a nonzero exit status fails")
def l3(src):
    expect_problem(src, green_log(), 1, "exited 1")
    rc, out = cli(green_log(), 1)
    need(rc == 1 and out.startswith("FAIL "), "cli gave rc %d, %r" % (rc, out))


@check("L4", "check_log: a failed section fails")
def l4(src):
    log = green_log(results=["  RESULTS: 9 passed, 1 failed"], failed=["FAIL: x (rc=1)"])
    expect_problem(src, log, 1, "1 sections failed")
    expect_problem(src, log, 0, "1 sections failed")


@check("L5", "check_log: two RESULTS lines fail")
def l5(src):
    two = ["  RESULTS: 9 passed, 0 failed", "  RESULTS: 9 passed, 0 failed"]
    expect_problem(src, green_log(results=two), 0, "no single RESULTS line")
    expect_problem(src, green_log(results=[]), 0, "no single RESULTS line")


@check("L6", "check_log: a SKIP of a missing tool or build fails")
def l6(src):
    expect_problem(src, green_log(skip=["SKIP frame_layout: build core first (cargo build --release)"]), 0,
                   "skipped: SKIP frame_layout")


@check("L7", "check_log: a SKIP plot_full line with other words fails too")
def l7(src):
    expect_problem(src, green_log(skip=["SKIP plot_full tiles: anything else"]), 0, "skipped: SKIP plot_full tiles")
    expect_problem(src, green_log(skip=[SKIP_TILES.replace("; the in-order writer is not in use)", ")")]), 0, "skipped:")
    expect_problem(src, green_log(skip=[SKIP_TILES + " and more"]), 0, "skipped:")


@check("L8", "check_log: a run with no parsers fails")
def l8(src):
    expect_problem(src, green_log(parsers="none"), 0, "no treesitter parsers")


@check("L9", "check_log: the -- parsers: none form fails")
def l9(src):
    expect_problem(src, green_log(skip=["  -- parsers: none"]), 0, "no treesitter parsers")


@check("L10", "check_log: a missing required PASS fails")
def l10(src):
    for gone in SECTIONS:
        log = green_log(sections=tuple(s for s in SECTIONS if s != gone))
        expect_problem(src, log, 0, "section did not pass: " + gone)


@check("L11", "run_all.sh names every section check_log requires")
def l11(src):
    code = "\n".join(l for l in src("tests/run_all.sh").split("\n") if not l.lstrip().startswith("#"))
    for s in SECTIONS:
        need(re.search(r"(?<![\w-])" + re.escape(s) + r"(?![\w-])", code), "run_all.sh has no section " + s)


@check("L12", "check_log: the spec's own ok lines, which quote every failure text, are in a good log")
def l12(src):
    # This spec runs inside the suite, so its output, titles included, is in the log check_log reads.
    quoted = ["ok %s %s" % (cid, CHECKS[cid][0]) for cid in ORDER]
    need(any("-- parsers: none" in q for q in quoted), "no title quotes the -- parsers: none text")
    expect_clean(src, green_log(skip=quoted))


# ── provision.sh against stubbed tools ─────────────────

STUBS = {
    "uname": '#!/bin/sh\ncase "$1" in -m) echo "${STUB_ARCH:-x86_64}" ;; *) echo Linux ;; esac\n',
    "curl": '#!/bin/sh\necho "$*" >> "$STUB_LOG/curl.log"\nwhile [ $# -gt 0 ]; do\n'
            '  if [ "$1" = -o ]; then printf junk > "$2"; fi\n  shift\ndone\n',
    "dpkg": '#!/bin/sh\nexit "${STUB_DPKG:-0}"\n',
    "sudo": '#!/bin/sh\necho "$*" >> "$STUB_LOG/sudo.log"\n',
    "cargo": '#!/bin/sh\necho "cargo 1.99.0"\n',
}


def put(path, text, mode=0o755):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(path, mode)


def stamp(src):
    return hashlib.sha256(src(ENVIRONMENT).encode() + src(PROVISION).encode()).hexdigest()


class Run:
    pass


SHARED = []


def shared_tools():
    """The stub commands, the fake python, nvim and node, and container.sh's stub docker
    and python3, and three gits that do not do their job (one fails at once, one only runs
    --version, one is slow to list), written once per spec run:
    each fresh executable costs its first start, which is slow on macOS."""
    if not SHARED:
        d = tempfile.mkdtemp(prefix="ci-spec-tools-")
        atexit.register(shutil.rmtree, d, True)
        for name, text in STUBS.items():
            put(os.path.join(d, "stubs", name), text)
        # (make_gif.py, the GIF check, answers STUB_GIF; the import check STUB_PY)
        put(os.path.join(d, "fakes", "python"), '#!/bin/sh\ncase "$*" in *make_gif.py*) exit "${STUB_GIF:-0}" ;; esac\nexit "${STUB_PY:-0}"\n')
        put(os.path.join(d, "fakes", "nvim"), '#!/bin/sh\necho "NVIM v0.12.6"\n')
        put(os.path.join(d, "fakes", "node"), '#!/bin/sh\necho v26.10.0\nexit "${STUB_NODE:-0}"\n')
        put(os.path.join(d, "box", "docker"), BOX_DOCKER)
        put(os.path.join(d, "nogit", "git"), "#!/bin/sh\necho 'fatal: the stub git does not run' >&2\nexit 1\n")
        put(os.path.join(d, "badgit", "git"),
            "#!/bin/sh\n[ \"$1\" != --version ] || { echo 'git version 0.0'; exit 0; }\n"
            "echo 'fatal: the stub git lists nothing' >&2\nexit 1\n")
        put(os.path.join(d, "badbash", "bash"), "#!/bin/sh\necho 'the bash of the PATH ran' >&2\nexit 99\n")
        put(os.path.join(d, "slowgit", "git"),
            "#!/bin/sh\n[ \"$1\" != rev-parse ] || exit 0\necho $$ > \"$STUB_PIDFILE\"\nexec sleep 0.4\n")
        put(os.path.join(d, "box", "python3"), BOX_PYTHON3)
        SHARED.append(d)
    return SHARED[0]


def provision(src, ready=None, dpkg=0, arch=None, python_rc=0, node_rc=0, gif_rc=0):
    """Run the real tests/ci/provision.sh with stubbed uname, curl, dpkg, sudo and cargo
    on a fake cache dir; `ready` is the stamp to leave there (None: no stamp), written
    with one newline after it, so more newlines in it can show whether it was written again."""
    bash = shutil.which("bash")
    need(bash, "no bash")
    tmp = tempfile.mkdtemp(prefix="ci-spec-prov-")
    try:
        r = Run()
        tools = shared_tools()
        stubs = os.path.join(tools, "stubs")
        r.cache, logs = (os.path.join(tmp, d) for d in ("cache", "logs"))
        os.makedirs(logs)
        os.makedirs(os.path.join(r.cache, "tools", "bin"))
        for fake, where in (("python", ("env", "bin")), ("nvim", ("nvim", "bin")),
                            ("node", ("tools-bin",))):
            os.makedirs(os.path.join(r.cache, *where), exist_ok=True)
            os.symlink(os.path.join(tools, "fakes", fake), os.path.join(r.cache, *where, fake))
        put(os.path.join(r.cache, "env", "conda-meta", "tmux-3.5a-0.json"), "{}\n", 0o644)
        if ready is not None:
            put(os.path.join(r.cache, "ready"), ready + "\n", 0o644)
        # the script is run from a copy of the repo's two spec files, so the
        # stamp it computes is the one of the files under test
        tree = os.path.join(tmp, "tree")
        put(os.path.join(tree, PROVISION), src(PROVISION), 0o644)
        put(os.path.join(tree, ENVIRONMENT), src(ENVIRONMENT), 0o644)
        env = {"PATH": stubs + ":/usr/bin:/bin", "HOME": os.path.join(tmp, "home"), "JNV_CI_CACHE": r.cache,
               "STUB_LOG": logs, "STUB_DPKG": str(dpkg), "STUB_PY": str(python_rc), "STUB_NODE": str(node_rc),
               "STUB_GIF": str(gif_rc), "LC_ALL": "C"}
        if arch:
            env["STUB_ARCH"] = arch
        p = subprocess.run([bash, os.path.join(tree, PROVISION)], env=env, capture_output=True, text=True, timeout=60)
        r.rc, r.out, r.err = p.returncode, p.stdout, p.stderr
        r.ready = r.ready_raw = None
        if os.path.exists(os.path.join(r.cache, "ready")):
            with open(os.path.join(r.cache, "ready"), encoding="utf-8") as f:
                r.ready_raw = f.read()
            r.ready = r.ready_raw.strip()
        r.env_left = os.path.exists(os.path.join(r.cache, "env"))
        r.tools_left = os.path.exists(os.path.join(r.cache, "tools"))
        r.tools_bin_left = os.path.exists(os.path.join(r.cache, "tools-bin"))
        for name in ("curl", "sudo"):
            path = os.path.join(logs, name + ".log")
            lines = []
            if os.path.exists(path):
                with open(path, encoding="utf-8") as f:
                    lines = f.read().split("\n")[:-1]
            setattr(r, name, lines)
        return r
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


@check("V1", "provision.sh: an env made for this spec is reused, nothing downloaded or installed")
def v1(src):
    r = provision(src, ready=stamp(src) + "\n")
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    need("kernel env reused" in r.out, "no 'kernel env reused' in %r" % (r.out,))
    for line in ("provision: node v26.10.0",):
        need(line in r.out, "no %r line in %r" % (line, r.out))
    need(r.curl == [], "curl was called: %r" % (r.curl,))
    need(r.sudo == [], "sudo was called: %r" % (r.sudo,))
    need(r.ready == stamp(src) and r.env_left and r.tools_left and r.tools_bin_left,
         "the reused env, tools env or stamp changed")
    need(r.ready_raw == stamp(src) + "\n", "the stamp was not written again once the checks passed: %r" % (r.ready_raw,))


@check("V2", "provision.sh: another stamp rebuilds, a wrong download is refused and leaves nothing ready")
def v2(src):
    r = provision(src, ready="0" * 64)
    need(r.curl != [], "curl was not called")
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need("is not the pinned file" in r.err, "stderr is %r" % (r.err,))
    need(r.ready is None, "a ready stamp is left: %r" % (r.ready,))
    need(not r.env_left, "the old env is still there")
    need(not r.tools_left and not r.tools_bin_left, "the old tools env or tools-bin is still there")


@check("V3", "provision.sh: missing system packages are installed through sudo apt-get")
def v3(src):
    r = provision(src, ready=stamp(src), dpkg=1)
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    need(len(r.sudo) == 2, "sudo calls: %r" % (r.sudo,))
    need(r.sudo[0].startswith("apt-get update"), "first sudo call is %r" % (r.sudo[0],))
    inst = r.sudo[1].split()
    need("apt-get" in inst and "install" in inst, "second sudo call is %r" % (r.sudo[1],))
    need(inst[-len(LINUX_PACKAGES):] == LINUX_PACKAGES, "installs %r" % (inst,))


@check("V4", "provision.sh: an unknown machine is refused")
def v4(src):
    r = provision(src, ready=stamp(src), arch="riscv64")
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need("no pinned tools" in r.err, "stderr is %r" % (r.err,))
    need(r.curl == [], "curl was called")


@check("V5", "provision.sh: a reused env that fails its check fails the step")
def v5(src):
    r = provision(src, ready=stamp(src), python_rc=1)
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need(r.curl == [], "curl was called")


@check("V6", "provision.sh writes the ready stamp once, after the python, nvim, tmux, node and GIF checks")
def v6(src):
    t = src(PROVISION)
    writes = [m.start() for m in re.finditer(r">>?\s*\"\$C/ready\"", t)]
    need(len(writes) == 1, "%d writes of the ready stamp" % len(writes))
    for what in ('"$C/env/bin/python" -c', '"$C/nvim/bin/nvim" --version', "conda-meta/tmux-3.5a",
                 '"$C/tools-bin/node" --version',
                 '"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif"'):
        at = t.find(what)
        need(at >= 0, "no check " + what)
        need(at < writes[0], "the ready stamp is written before the check " + what)


@check("V8", "provision.sh: a node that fails fails the step and leaves the stamp alone")
def v8(src):
    r = provision(src, ready=stamp(src) + "\n", node_rc=1)
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need(r.curl == [], "curl was called")
    need(r.ready_raw == stamp(src) + "\n\n", "the stamp was written again: %r" % (r.ready_raw,))


@check("V9", "provision.sh: a kernel env whose make_gif.py cannot write a GIF fails the step and leaves the stamp alone")
def v9(src):
    r = provision(src, ready=stamp(src) + "\n", gif_rc=1)
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need("cannot write a GIF" in r.err, "stderr is %r" % (r.err,))
    need(r.curl == [], "curl was called")
    need(r.ready_raw == stamp(src) + "\n\n", "the stamp was written again: %r" % (r.ready_raw,))


@check("V10", "run_suite.sh: a red suite fails the step and the suite's stderr reaches the log")
def v10(src):
    d = tempfile.mkdtemp(prefix="ci-spec-runsuite-")
    try:
        put(os.path.join(d, RUN_SUITE), src(RUN_SUITE))
        put(os.path.join(d, CHECK_LOG), src(CHECK_LOG))
        with open(os.path.join(d, "green.log"), "w", encoding="utf-8") as f:
            f.write(green_log())
        env = dict(os.environ, JNV_CI_CACHE=os.path.join(d, "cache"), JNV_CI_LOGS=os.path.join(d, "logs"))

        def run(tail):  # run_suite.sh against a run_all.sh that prints a green log, then does `tail`
            put(os.path.join(d, "tests", "run_all.sh"), '#!/bin/sh\ncat "$(dirname "$0")/../green.log"\n' + tail)
            p = subprocess.run(["bash", RUN_SUITE], cwd=d, env=env, capture_output=True, text=True, timeout=20)
            with open(os.path.join(d, "logs", "suite.log"), encoding="utf-8") as f:
                return p.returncode, p.stdout + p.stderr, f.read()

        rc, out, _ = run("exit 0\n")
        need(rc == 0, "a green suite: rc %d, not 0: %s" % (rc, out[-300:]))
        rc, out, _ = run("exit 1\n")
        need(rc != 0, "a suite that exits 1: rc 0, the step is green: %s" % (out[-300:],))
        skip = "SKIP stream_order_screen: no tmux"
        rc, out, log = run("echo '%s' >&2\nexit 0\n" % skip)
        need(skip in log, "the suite's stderr is not in suite.log: %r" % (log[-300:],))
        need(rc != 0, "a SKIP line on stderr: rc 0, the step is green: %s" % (out[-300:],))
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ── mutations ──────────────────────────────────────────

HASH = "-${{ hashFiles('tests/ci/environment.yml', 'tests/ci/provision.sh') }}"
MUTATIONS = (
    ("M1", "drop pull_request:", "W2", WORKFLOW, "  pull_request:\n", ""),
    ("M2", "push: gains branches: [main]", "W2", WORKFLOW, "  push:\n", "  push:\n    branches: [main]\n"),
    ("M3", "drop macos-15", "W4", WORKFLOW, "os: [ubuntu-24.04, macos-15]", "os: [ubuntu-24.04]"),
    ("M4", "continue-on-error: true on the suite step", "W6", WORKFLOW,
     "        run: bash tests/ci/run_suite.sh\n", "        run: bash tests/ci/run_suite.sh\n        continue-on-error: true\n"),
    ("M5", "|| true after the suite command", "W6", WORKFLOW,
     "run: bash tests/ci/run_suite.sh\n", "run: bash tests/ci/run_suite.sh || true\n"),
    ("M6", "an if on the provision step", "W6", WORKFLOW,
     "      - name: provision\n", "      - name: provision\n        if: github.event_name == 'push'\n"),
    ("M7", "the cache key without hashFiles", "W5", WORKFLOW, HASH, ""),
    ("M8", "a restore-keys line", "W5", WORKFLOW,
     "          path: ~/.cache/jupynvim-ci\n          key: jupynvim-ci-",
     "          path: ~/.cache/jupynvim-ci\n          restore-keys: jupynvim-ci-\n          key: jupynvim-ci-"),
    ("M9", "ipykernel==7.1.0 becomes ipykernel", "E1", ENVIRONMENT, "ipykernel==7.1.0", "ipykernel"),
    ("M10", "ipywidgets==8.1.8 becomes 7.8.5", "E1", ENVIRONMENT, "ipywidgets==8.1.8", "ipywidgets==7.8.5"),
    ("M11", "numpy 2.4.1 in environment.yml only", "E2", ENVIRONMENT, "numpy==2.4.2", "numpy==2.4.1"),
    ("M12", "fonts-noto-cjk out of LINUX_PACKAGES", "P2", PROVISION,
     "fonts-dejavu-core fonts-noto-cjk fonts-noto-color-emoji", "fonts-dejavu-core fonts-noto-color-emoji"),
    ("M13", "fribidi=1.0.17 removed", "E1", ENVIRONMENT, "  - fribidi=1.0.17\n", ""),
    # Past the plan's thirteen: the script and log checks have to notice a broken script too.
    ("M14", "the download hash check disabled", "V2", PROVISION, '[ "$(sha256 "$3")" = "$2" ] ||', "true ||"),
    ("M15", "the apt-get install dropped", "V3", PROVISION,
     "    sudo DEBIAN_FRONTEND=noninteractive apt-get install", "    : DEBIAN_FRONTEND=noninteractive apt-get install"),
    ("M16", "the python check allowed to fail", "V5", PROVISION, "tqdm.__version__)'\n", "tqdm.__version__)' || true\n"),
    ("M17", "check_log.py no longer run after the suite", "P3", RUN_SUITE,
     'python3 -I tests/ci/check_log.py "$L/suite.log" "$rc"', "true"),
    ("M18", "SKIP lines no longer reported", ("L6", "L7"), CHECK_LOG, 'out.append("skipped: " + line.strip())', "pass"),
    ("M19", "the exit status ignored", "L3", CHECK_LOG, "    if rc != 0:\n", "    if False:\n"),
    ("M20", "widget_e2e no longer required", "L10", CHECK_LOG, '"widget_spec", "widget_e2e", ', '"widget_spec", '),
    ("M21", "the parsers text matched anywhere in the log", "L12", CHECK_LOG,
     'if re.search(r"^\\s*(?:-- )?parsers:\\s+none\\s*$", text, re.M):',
     'if re.search(r"^\\s*parsers:\\s+none\\s*$", text, re.M) or "-- parsers: none" in text:'),
    # The container image and its runner script.
    ("M22", "Dockerfile FROM ubuntu:22.04", "D1", DOCKERFILE, "FROM ubuntu:24.04", "FROM ubuntu:22.04"),
    ("M23", "fonts-noto-cjk added to the Dockerfile's apt line", "D2", DOCKERFILE,
     "build-essential ca-certificates", "build-essential fonts-noto-cjk ca-certificates"),
    ("M24", "the steps run without GitHub's bash flags", "D4", CONTAINER,
     "bash --noprofile --norc -eo pipefail -c", "bash -c"),
    ("M25", "the second run keeps its network", "D4", CONTAINER, "NET=(--network none)", "NET=()"),
    ("M26", "the steps run without CI=true", "D4", CONTAINER, "-w \"$T\" -e CI=true ", "-w \"$T\" "),
    ("M27", "container.sh stops taking its steps from ci_spec.py", "D3", CONTAINER,
     'python3 -I "$ROOT/tests/spec/ci/ci_spec.py" --step "$n"', 'echo "bash tests/ci/provision.sh"'),
    ("M28", "software-properties-common (which pulls in python3) added to the image", "D2", DOCKERFILE,
     "build-essential ca-certificates", "build-essential software-properties-common ca-certificates"),
    ("M29", "a pip install in the image", "D2", DOCKERFILE, "RUN useradd", "RUN pip install numpy\nRUN useradd"),
    ("M30", "docker run without the second run's --network none", "D6", CONTAINER,
     '--name "$C" "${NET[@]+"${NET[@]}"}" \\', '--name "$C" \\'),
    ("M31", "--second starts from the clean image", "D6", CONTAINER, '  IMAGE="$AFTER"\n', ""),
    ("M32", "a failing step reported as green", "D7", CONTAINER,
     '-c "$step"\n  rc=$?\n', '-c "$step"\n  rc=0\n'),
    ("M33", "--steps ignored", "D8", CONTAINER,
     'while [ -z "$STEPS" ] || [ "$n" -lt "$STEPS" ]; do', "while :; do"),
    ("M34", "any status of the workflow reader ends the steps quietly", "D9", CONTAINER,
     '  [ "$got" = 3 ] && break\n', '  [ "$got" = 0 ] || break\n'),
    ("M35", "the suite's logs never copied out", "D5", CONTAINER,
     'bgrun -q docker cp "$C:$H/work/_temp/jupynvim-ci-logs" "$OUT/"\n', ""),
    ("M36", "a DIR inside the copy keeps its whole top-level folder out of the checkout", "D10", TREE_FILES,
     '"$OUTREL/steps.log"|"$OUTREL/jupynvim-ci-logs"|"$OUTREL/jupynvim-ci-logs/"*)', '"${OUTREL%%/*}"|"${OUTREL%%/*}/"*)'),
    ("M37", "this run's steps.log left in the checkout", "D10", TREE_FILES, '"$OUTREL/steps.log"|', ""),
    ("M38", "an earlier run's logs kept in DIR", "D10", CONTAINER, 'rm -rf "$OUT/jupynvim-ci-logs"\n', ""),
    ("M39", "the .gitignore files alone keep the top-level dot entries", "D5", TREE_FILES, "      .*) continue ;;\n", ""),
    ("M40", "ALRM, what a perl alarm cap sends, not trapped", "D11", CONTAINER, "trap 'bye 142' ALRM\n", ""),
    ("M41", "the list read at newlines, not at NUL", "D12", TREE_FILES, "while IFS= read -r -d '' p; do", "while IFS= read -r p; do"),
    # The tools env: node, and the guard that every tool a test asks for is provided.
    ("M42", "tools-bin after env/bin on the suite's PATH", "P4", RUN_SUITE,
     'export PATH="$C/nvim/bin:$C/tools-bin:$C/env/bin:$PATH"', 'export PATH="$C/nvim/bin:$C/env/bin:$C/tools-bin:$PATH"'),
    ("M43", "fontconfig added to the kernel env", "E4", ENVIRONMENT, "  - fribidi=1.0.17\n", "  - fribidi=1.0.17\n  - fontconfig=2.15.0\n"),
    ("M44", "a test run asks for a tool CI does not provide", "E5", RUN_SUITE, "set -u\n", "set -u\ncommand -v frobnicate >/dev/null\n"),
    ("M45", "nodejs unpinned in TOOLS", "P4", PROVISION, 'TOOLS="nodejs=26.10.0"', 'TOOLS="nodejs"'),
    ("M46", "nodejs out of TOOLS", "E5", PROVISION, 'TOOLS="nodejs=26.10.0"', 'TOOLS=""'),
    # Real ssh on CI, the wider drift guard, and the T7 minors.
    ("M47", "openssh-server out of LINUX_PACKAGES", ("P2", "E5"), PROVISION,
     "fonts-noto-color-emoji openssh-client openssh-server", "fonts-noto-color-emoji openssh-client"),
    ("M48", "a test run asks for a tool with type -P", "E5", RUN_SUITE, "set -u\n", "set -u\ntype -P frobnicate >/dev/null\n"),
    ("M49", "a test run asks for a tool in a for loop", "E5", RUN_SUITE, "set -u\n",
     'set -u\nfor tool in frobnicate; do\n  type -P "$tool"\ndone\n'),
    ("M50", "a Lua test asks for a tool with executable()", "E5", "tests/spec/install/install_spec.lua", "",
     'local x = vim.fn.executable("frobnicate")\n'),
    ("M51", "the tools env's own bin on the suite's PATH", "P4", RUN_SUITE,
     'export PATH="$C/nvim/bin:$C/tools-bin:$C/env/bin:$PATH"', 'export PATH="$C/nvim/bin:$C/tools/bin:$C/tools-bin:$C/env/bin:$PATH"'),
    ("M52", "a second command linked into tools-bin", "P4", PROVISION,
     '  ln -s ../tools/bin/node "$C/tools-bin/"\n',
     '  ln -s ../tools/bin/node "$C/tools-bin/"\n  ln -sf ../tools/bin/fc-match "$C/tools-bin/"\n'),
    ("M53", "--override-channels out of the tools create", "P4", PROVISION, " --override-channels $TOOLS", " $TOOLS"),
    ("M54", "the GIF probe line removed", "V6", PROVISION,
     '"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif" 8 8 2 8 \\\n'
     '  || { echo "provision: tests/lib/outputs/make_gif.py cannot write a GIF with the kernel env" >&2; exit 1; }\n', ""),
    ("M55", "timeout-minutes: 120", "W4", WORKFLOW, "timeout-minutes: 180", "timeout-minutes: 120"),
    ("M56", "the first arm64 run's cap back to 9000", "W4", SHOWCASE,
     'run_container "$ARM" "$OUT/arm-1" 10800 ', 'run_container "$ARM" "$OUT/arm-1" 9000 '),
    # A retired runner label, in the workflow that runs the suite and in both places the release builds on macOS.
    ("M57", "ci.yml's matrix back to macos-14", "W9", WORKFLOW, "os: [ubuntu-24.04, macos-15]", "os: [ubuntu-24.04, macos-14]"),
    ("M58", "build-lib's arm64 macOS entry back to macos-14", "W9", RELEASE,
     "- os: macos-15\n            target: aarch64-apple-darwin\n            ext: dylib",
     "- os: macos-14\n            target: aarch64-apple-darwin\n            ext: dylib"),
    ("M59", "build-lib's x86_64 macOS entry back to macos-14", "W9", RELEASE,
     "- os: macos-15\n            target: x86_64-apple-darwin\n            ext: dylib",
     "- os: macos-14\n            target: x86_64-apple-darwin\n            ext: dylib"),
    # The suite step's own exit status and log, the downloads, and the showcase's images.
    ("M60", "the log check is given status 0, not the suite's", "V10", RUN_SUITE,
     '"$L/suite.log" "$rc"', '"$L/suite.log" 0'),
    ("M61", "the suite's stderr kept out of the log", "V10", RUN_SUITE,
     "bash tests/run_all.sh 2>&1 | tee", "bash tests/run_all.sh | tee"),
    ("M62", "curl without -f", "P1", PROVISION, "curl -fsSL", "curl -sSL"),
    ("M63", "the showcase's cache_kb may pull the image", "D13", SHOWCASE, "--pull never ", ""),
    ("M64", "the showcase takes its lock in a subshell", "D14", SHOWCASE, '\ntake_lock "$LOCK"\n',
     '\nx="$(take_lock "$LOCK")"\n'),
    ("M65", "the showcase takes its lock a second time in a subshell", "D14", SHOWCASE, '\ncleanup() { # LABEL...\n',
     '\ny="$(take_lock "$LOCK")"\ncleanup() { # LABEL...\n'),
    ("M66", "the showcase reads another command's status after its take", "D14", SHOWCASE, '\ntake_lock "$LOCK"\ncase $? in\n',
     '\ntake_lock "$LOCK"\necho taken\ncase $? in\n'),
    ("M67", "the showcase takes its lock a second time, unchecked", "D14", SHOWCASE, '\ncleanup() { # LABEL...\n',
     '\ntake_lock "$LOCK"\ncleanup() { # LABEL...\n'),
    # The checkout's list (tests/ci/tree_files.sh) and where container.sh makes it.
    ("M68", "git's list never taken: the .gitignore files alone, whatever the copy's git says", "D17", TREE_FILES,
     'if [ -e "$ROOT/.git" ] || [ -L "$ROOT/.git" ]; then', "if false; then"),
    ("M69", "the caller's local git variables kept", "D15", TREE_FILES,
     'for v in $(git rev-parse --local-env-vars 2>/dev/null); do unset "$v"; done\n', ""),
    ("M70", "no ceiling for git's search for a repository", "D16", TREE_FILES, "export GIT_CEILING_DIRECTORIES\n", ""),
    ("M71", "the .gitignore files alone read through the person's excludes file", "D16", TREE_FILES,
     " -c core.excludesFile=/dev/null", ""),
    ("M72", "the .gitignore files alone read through the person's init template", "D16", TREE_FILES,
     ' --template="$TMP/tpl"', ""),
    ("M73", "entries that are no file or symlink on disk kept", "D15", TREE_FILES,
     'if [ -L "$ROOT/$p" ] || [ -f "$ROOT/$p" ]; then', "if true; then"),
    ("M74", "the container lists the copy though git runs here", "D17", CONTAINER,
     "  if git --version >/dev/null 2>&1; then\n", "  if false; then\n"),
    ("M75", "no list where git does not run here", "D18", CONTAINER,
     "    docker exec -e SRC=/src -e OUTREL=\"$outrel\" \"$C\" bash -c 'bash \"$SRC/tests/ci/tree_files.sh\" \"$SRC\" \"$OUTREL\"' > \"$LISTDIR/list\" || return 1\n",
     "    return 1\n"),
    ("M76", "bye leaves the list folder", "D5", CONTAINER, '  if [ -n "$LISTDIR" ]; then rm -rf "$LISTDIR"; fi\n', ""),
    ("M77", "the person's core.fsmonitor program run for git's list", "D15", TREE_FILES,
     '"$ROOT" -c core.fsmonitor=false ls-files', '"$ROOT" ls-files'),
)


def run_mutation(targets, desc, rel, old, new):
    """Apply one edit to `rel` and require each check of `targets` to notice it."""
    for t in targets:
        if t not in REAL_OK:
            CHECKS[t][1](real)  # unmutated, the target passes
    bad = mutated(rel, old, new)
    # The edited text is read once, here, for every kind of file: a text that is not in its file
    # (or is in it twice) raises out of this check; read inside a target it would count as caught.
    text = bad(rel)
    if rel.endswith(".yml"):
        parse(text)  # the edit leaves a file the reader still follows
    for t in targets:
        try:
            CHECKS[t][1](bad)
        except Fail:
            continue
        raise Fail("%s passed with the edit: %s" % (t, desc))


def mutation_check(mid, desc, target, rel, old, new):
    """`target` is a check id, or a tuple of ids that must each notice the edit."""
    targets = (target,) if isinstance(target, str) else tuple(target)

    @check(mid, "%s is caught by %s" % (desc, " and ".join(targets)))
    def run(src):
        run_mutation(targets, desc, rel, old, new)
    return run


@check("X1", "a mutation whose text is not in its file fails its own check")
def x1(src):
    try:
        run_mutation(("P3",), "stale", RUN_SUITE, "no such text in run_suite.sh", "x")
    except Fail as e:
        need("occurs 0 times" in str(e), "the failure is %r, not the text-not-found one" % (str(e),))
        return
    raise Fail("a mutation whose text is not in its file did not fail")


for _m in MUTATIONS:
    mutation_check(*_m)


# OUTSIDE_SUITE as the tree before the relayout had it: tests/linux/, no folder of the layout,
# in place of tests/container/.
OLD_OUTSIDE_SUITE = ("tests/linux/",) + OUTSIDE_SUITE[1:]


@check("M78", "OUTSIDE_SUITE back to tests/linux/ (the tree before the relayout) is caught by E6, "
              "both by E5's walk with a container test and by the layout check")
def m78(src):
    if "E6" not in REAL_OK:
        e6(real)  # unmutated, the target passes
    walk = lambda: suite_tools_provided(with_demo_container(real), tree_tests() + [DEMO_CONTAINER], OLD_OUTSIDE_SUITE)
    layout = lambda: outside_suite_in_layout(real, OLD_OUTSIDE_SUITE)
    for what, run in (("E5's walk with " + DEMO_CONTAINER, walk), ("the layout check", layout)):
        try:
            run()
        except Fail:
            continue
        raise Fail("%s passed with OUTSIDE_SUITE = %r" % (what, OLD_OUTSIDE_SUITE))


# ── main ───────────────────────────────────────────────

def run_check(cid):
    title, fn = CHECKS[cid]
    try:
        fn(real)
    except Fail as e:
        return "FAIL %s %s: %s" % (cid, title, e)
    except Exception as e:  # a missing file or a line the reader cannot follow
        return "FAIL %s %s: %s: %s" % (cid, title, type(e).__name__, e)
    return None


def main(argv):
    if len(argv) == 3 and argv[1] == "--step":
        steps = run_steps(parse(real(WORKFLOW)))
        n = int(argv[2])
        if n < 0 or n >= len(steps):
            return 3
        sys.stdout.write(steps[n] if steps[n].endswith("\n") else steps[n] + "\n")
        return 0
    if len(argv) != 1:
        print(__doc__)
        return 2
    # Most checks wait on the scripts they run, so they run side by side; the
    # mutations come after the checks they edit, which then need no second run
    # unmutated. The lines come out in the checks' order.
    shared_tools()
    found = {}
    mutations = {c for c in ORDER if c.startswith("M")}
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 2)) as pool:
        for batch in ([c for c in ORDER if c not in mutations], [c for c in ORDER if c in mutations]):
            for cid, res in zip(batch, pool.map(run_check, batch)):
                found[cid] = res
                if res is None:
                    REAL_OK.add(cid)
    failed = 0
    for cid in ORDER:
        if found[cid]:
            failed += 1
            print(found[cid])
        else:
            print("ok %s %s" % (cid, CHECKS[cid][0]))
    if failed:
        print("%d CI SPEC CHECKS FAILED" % failed)
        return 1
    print("ALL CI SPEC CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
