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
import collections
import concurrent.futures
import fnmatch
import functools
import hashlib
import importlib.util
import os
import platform
import re
import shlex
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


# The suite's jobs on each system, in the order the matrix lists them: its parts N and the sections at a time in each
# part's job (JNV_JOBS; each job holds a runner of its own). Linux in four parts of two sections, so that a section
# shares a runner with one other at most; macOS in eight parts of one, as its runner (3 vCPUs at about utility QoS)
# spoils the timed checks of a section that runs beside another.
SUITE_SHAPE = (("ubuntu-24.04", 4, 2), ("macos-15", 8, 1))
SUITE_ROW_KEYS = ["os", "part", "parts", "jobs"]
SUITE_NAME = "suite ${{ matrix.os }}, part ${{ matrix.part }} of ${{ matrix.parts }}"
SUITE_JOB_ENV = {"JNV_SUITE_PART": "${{ matrix.part }}/${{ matrix.parts }}", "JNV_JOBS": "${{ matrix.jobs }}"}


@check("W4", "the job suite on ubuntu-24.04 and macos-15, a job for each row of its matrix's include list (os, part K, "
             "parts N, jobs) running part K/N of the suite at the row's JNV_JOBS, then the job whole")
def w4(src):
    d = ci(src)
    need(list(d["jobs"]) == ["suite", "whole"], "jobs are %r, not [suite, whole]" % (list(d["jobs"]),))
    j = d["jobs"]["suite"]
    need(j.get("runs-on") == "${{ matrix.os }}", "runs-on is %r" % (j.get("runs-on"),))
    st = j.get("strategy")
    need(isinstance(st, dict) and set(st) == {"fail-fast", "matrix"}, "strategy is %r" % (st,))
    need(st["fail-fast"] is False, "fail-fast is %r, not false" % (st["fail-fast"],))
    m = st["matrix"]
    need(isinstance(m, dict) and list(m) == ["include"], "the matrix is %r, not an include list" % (m,))
    need(j.get("name") == SUITE_NAME, "the job's name is %r, not %r" % (j.get("name"), SUITE_NAME))
    rows = m["include"]
    need(isinstance(rows, list) and rows and all(isinstance(r, dict) and list(r) == SUITE_ROW_KEYS
                                                 and all(isinstance(r[k], int) and not isinstance(r[k], bool)
                                                         for k in SUITE_ROW_KEYS[1:]) for r in rows),
         "the matrix's rows are %r, not each os, part, parts and jobs, the last three whole numbers" % (rows,))
    need(list(suite_runs(src)) == ["ubuntu-24.04", "macos-15"], "the matrix's systems are %r" % (list(suite_runs(src)),))
    # each job runs its own part of the suite (tests/run_all.sh reads JNV_SUITE_PART), every step of it, its row's
    # sections at a time (JNV_JOBS)
    need(j.get("env") == SUITE_JOB_ENV, "the job's env is %r, not %r" % (j.get("env"), SUITE_JOB_ENV))
    t = j.get("timeout-minutes")
    need(isinstance(t, int) and not isinstance(t, bool) and t >= 180,
         "timeout-minutes is %r, under the 180 each part's job needs" % (t,))
    need(j.get("defaults") == {"run": {"shell": "bash"}}, "defaults is %r" % (j.get("defaults"),))
    # The showcase's container runs of each part (a loop over its PARTS, a line for the first runs and one for the
    # second) are capped at the workflow's own limit, in seconds, and it runs as many parts as the workflow's Linux
    # jobs (its containers are Linux).
    caps = re.findall(r'^\s*run_container "\$ARM" "[^"]*" (\d+) ', src(SHOWCASE), re.M)
    need(len(caps) == 2, "%s has %d run_container \"$ARM\" lines with a cap, not 2" % (SHOWCASE, len(caps)))
    for cap in caps:
        need(int(cap) == t * 60, "a run_container \"$ARM\" cap in %s is %s s, not timeout-minutes (%d) times 60" % (SHOWCASE, cap, t))
    linux = linux_os(src)
    n = parts_of(src, linux)
    got = re.findall(r"^PARTS=(\d+)$", src(SHOWCASE), re.M)
    need(n and got == [str(n)], "%s has PARTS=%r, not the %d parts of the workflow's %s" % (SHOWCASE, got, n, linux))


@check("W12", "macos-15 runs the suite in eight parts of one section at a time (JNV_JOBS 1) and ubuntu-24.04 in four "
              "parts of two, each job named part K of N")
def w12(src):
    runs = suite_runs(src)
    need(list(runs) == [o for o, _, _ in SUITE_SHAPE], "the matrix's systems are %r" % (list(runs),))
    for os_, n, jobs in SUITE_SHAPE:
        want = [("suite %s, part %d of %d" % (os_, k, n), "%d/%d" % (k, n), str(jobs)) for k in range(1, n + 1)]
        need(runs[os_] == want, "the jobs of %s (name, JNV_SUITE_PART, JNV_JOBS) are %r, not its %d parts of %d at a "
             "time: %r" % (os_, runs[os_], n, jobs, want))


def suite_matrix(src):
    """Each job of the suite job's matrix, as the dict of its matrix values, in GitHub's order: the rows of an include
    list, or every combination of the matrix's lists. An include beside lists, or an exclude, is outside what this
    spec reads."""
    m = suite_job(src).get("strategy", {}).get("matrix")
    need(isinstance(m, dict) and m, "the suite job's matrix is %r" % (m,))
    need("exclude" not in m and ("include" not in m or list(m) == ["include"]),
         "the suite job's matrix %r mixes an include or exclude list with others, which this spec does not read" % (m,))
    if "include" in m:
        rows = m["include"]
        need(isinstance(rows, list) and rows and all(isinstance(r, dict) for r in rows),
             "the suite job's include list is %r" % (rows,))
        return rows
    need(all(isinstance(v, list) and v for v in m.values()), "the suite job's matrix is %r, not lists" % (m,))
    out = [{}]
    for k, vs in m.items():
        out = [dict(r, **{k: v}) for r in out for v in vs]
    return out


def suite_runs(src):
    """{os: [(name, JNV_SUITE_PART, JNV_JOBS) of each job on that system, in the matrix's order]}, the systems in the
    order the matrix first names them: the suite job's name and env with each job's matrix values put in."""
    j = suite_job(src)
    env = j.get("env") if isinstance(j.get("env"), dict) else {}
    out = {}
    for r in suite_matrix(src):
        put = lambda text: expand(str(text), **r)
        out.setdefault(str(r.get("os")), []).append((put(j.get("name")), put(env.get("JNV_SUITE_PART")),
                                                     put(env.get("JNV_JOBS"))))
    return out


def parts_of(src, os_):
    """N, when the jobs on system os_ run its parts 1/N to N/N, in order, all at one JNV_JOBS; 0 when they do not."""
    runs = suite_runs(src).get(os_) or []
    n = len(runs)
    if n and [p for _, p, _ in runs] == ["%d/%d" % (k, n) for k in range(1, n + 1)] and len({jb for _, _, jb in runs}) == 1:
        return n
    return 0


def jobs_of(src, os_):
    """The JNV_JOBS of every job on system os_ (parts_of holds them to one)."""
    return (suite_runs(src).get(os_) or [(None, None, None)])[0][2]


def linux_os(src):
    """The one ubuntu system of the suite job's matrix, whose jobs the Linux containers of tests/ci/container.sh and
    tests/ci/showcase.sh stand for."""
    rows = [o for o in suite_runs(src) if o.startswith("ubuntu-")]
    need(len(rows) == 1, "the suite job's matrix has %d ubuntu systems, not 1" % len(rows))
    return rows[0]


CACHE_PATH = "~/.cache/jupynvim-ci"
CACHE_KEY_PARTS = ("${{ runner.os }}", "${{ runner.arch }}",
                   "${{ hashFiles('tests/ci/environment.yml', 'tests/ci/provision.sh', 'tests/lib/lsp/provision.sh', "
                   "'tests/fixtures/lsp/**') }}")


@check("W5", "the steps, in order, with the keys the plan fixes")
def w5(src):
    steps = suite_job(src).get("steps")
    need(isinstance(steps, list), "steps is not a list")
    shape = [s.get("uses") or ("run" if "run" in s else "?") for s in steps]
    want = ["actions/checkout@v7", "dtolnay/rust-toolchain@stable", "Swatinem/rust-cache@v2",
            "actions/cache/restore@v6", "run", "actions/cache/save@v6", "run",
            "actions/upload-artifact@v7", "actions/upload-artifact@v7"]
    need(shape == want, "the steps are %r, want %r" % (shape, want))
    checkout, rust, cache, restore, provision, save, suite, part_log, upload = steps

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
    # (every part of a system restores and saves the one key: no matrix value of the job is in it)
    need("matrix." not in w["key"], "the cache key %r names a matrix value: the parts would not share it" % (w["key"],))
    keys(provision, "run")
    need(provision["run"] == "bash tests/ci/provision.sh", "provision runs %r" % (provision["run"],))
    keys(save, "if", "uses", "with")
    need("cache-hit" in str(save["if"]) and save["if"] == "steps.kenv.outputs.cache-hit != 'true'",
         "the save step runs when %r" % (save["if"],))
    need(save["with"] == {"path": CACHE_PATH, "key": "${{ steps.kenv.outputs.cache-primary-key }}"},
         "save with is %r" % (save["with"],))
    keys(suite, "run")
    need(suite["run"] == "bash tests/ci/run_suite.sh", "the suite step runs %r" % (suite["run"],))
    # the part's log and status, green or red, for the job whole
    keys(part_log, "if", "uses", "with")
    need(part_log["if"] == "always()", "the part's log is uploaded when %r, not always()" % (part_log["if"],))
    need(part_log["with"] == {"name": PART_LOG_NAME, "path": PART_LOG_PATH, "if-no-files-found": "ignore"},
         "the part's log upload is %r" % (part_log["with"],))
    keys(upload, "if", "uses", "with")
    need(upload["if"] == "failure()", "the upload runs when %r" % (upload["if"],))
    uw = upload["with"]
    need(uw.get("path") == "${{ runner.temp }}/jupynvim-ci-logs", "upload path is %r" % (uw.get("path"),))
    need(set(uw) <= {"name", "path", "if-no-files-found"}, "upload with keys are %r" % (sorted(uw),))
    # an artifact's name is the run's alone: each job of the matrix uploads under a name of its own
    need(all(v in str(uw.get("name")) for v in ("${{ matrix.os }}", "${{ matrix.part }}")),
         "the failed run's logs are named %r, which the other part's job uploads too" % (uw.get("name"),))


# The part's log (tests/ci/run_suite.sh: suite-partK.log and suite-partK.rc), uploaded always, and the
# job whole's download of both parts' of its system.
PART_LOG_NAME = "part-log-${{ matrix.os }}-${{ matrix.part }}"
PART_LOG_PATH = "${{ runner.temp }}/jupynvim-ci-logs/suite-part${{ matrix.part }}.*"
WHOLE_PATTERN = "part-log-${{ matrix.os }}-*"
WHOLE_DIR = "${{ runner.temp }}/suite-parts"
WHOLE_RUN = 'python3 -I tests/ci/check_log.py --dir "$RUNNER_TEMP/suite-parts"'


def expand(text, **values):
    """`text` with each ${{ matrix.KEY }} and ${{ runner.temp }} given its value."""
    for k, v in values.items():
        text = text.replace("${{ matrix.%s }}" % k, str(v))
    return text.replace("${{ runner.temp }}", "/T")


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
    for name, job in d["jobs"].items():
        # the job whole runs after both parts whatever they ended with: its check is what fails then
        if name == "whole":
            need(job.get("if") == "always()", "the job whole runs when %r, not always()" % (job.get("if"),))
        else:
            need("if" not in job, "the job %s has an if: %r" % (name, job.get("if")))
        for s in job.get("steps") or ():
            what = s.get("uses") or s.get("run")
            if "if" in s:
                need(str(s.get("uses", "")).startswith(("actions/cache/save@", "actions/upload-artifact@")),
                     "step %s has an if: %r" % (what, s["if"]))
            for pat in HIDING_RUN:
                need(not re.search(pat, s.get("run", "")), "run text %r matches %s" % (s.get("run"), pat))


@check("W10", "the job whole: after every part of each system, always, their logs fetched and checked as one run")
def w10(src):
    d = ci(src)
    j = d["jobs"].get("whole")
    need(isinstance(j, dict), "no job whole")
    need(j.get("needs") in ("suite", ["suite"]), "the job whole needs %r, not the job suite" % (j.get("needs"),))
    need(j.get("if") == "always()", "the job whole runs when %r, not always(): a red part would skip it" % (j.get("if"),))
    need(j.get("runs-on") == "${{ matrix.os }}", "the job whole runs on %r, not on each system: check_log.py "
         "allows what it allows on the system it runs on" % (j.get("runs-on"),))
    st = j.get("strategy")
    oses = list(suite_runs(src))
    need(st == {"fail-fast": False, "matrix": {"os": oses}}, "the job whole's strategy is %r, not fail-fast false on "
         "the suite's systems %r" % (st, oses))
    need(j.get("defaults") == {"run": {"shell": "bash"}}, "the job whole's defaults are %r" % (j.get("defaults"),))
    t = j.get("timeout-minutes")
    need(isinstance(t, int) and not isinstance(t, bool) and 0 < t <= 30, "the job whole's timeout-minutes is %r" % (t,))
    steps = j.get("steps")
    shape = [s.get("uses") or ("run" if "run" in s else "?") for s in steps or ()]
    need(shape == ["actions/checkout@v7", "actions/download-artifact@v8", "run"],
         "the job whole's steps are %r" % (shape,))
    checkout, fetch, check_run = steps
    need(set(checkout) - {"name"} == {"uses"}, "the checkout step is %r" % (checkout,))
    need(set(fetch) - {"name"} == {"uses", "with"} and fetch["with"] == {"pattern": WHOLE_PATTERN, "path": WHOLE_DIR},
         "the download step is %r" % (fetch,))
    need(set(check_run) - {"name"} == {"run"} and check_run["run"] == WHOLE_RUN, "the check step is %r" % (check_run,))
    # what the pattern takes, system by system: the log of every part of that system and nothing else
    upload = [s for s in suite_job(src)["steps"] if s.get("if") == "always()"]
    need(len(upload) == 1, "%d steps of the job suite upload always, not the one of the part's log" % len(upload))
    up = upload[0]["with"]
    failed = [s for s in suite_job(src)["steps"] if s.get("if") == "failure()"]
    # (each system's own number of parts: every part of each, 4 of Linux and 8 of macOS)
    n_of = {o: parts_of(src, o) for o in oses}
    need(all(n_of.values()), "the suite's jobs are not parts 1 to N of each system: %r" % (n_of,))
    for os_ in oses:
        pattern = expand(WHOLE_PATTERN, os=os_)
        for other in oses:
            for k in range(1, n_of[other] + 1):
                name = expand(up["name"], os=other, part=k)
                need(fnmatch.fnmatchcase(name, pattern) == (other == os_),
                     "the job whole of %s %s the part's log %s" % (os_, "takes" if other != os_ else "misses", name))
                for s in failed:
                    name = expand(s["with"]["name"], os=other, part=k)
                    need(not fnmatch.fnmatchcase(name, pattern), "the job whole of %s takes the logs %s" % (os_, name))
    # the upload takes the files run_suite.sh writes for part K, and --dir reads the folder the download fills
    for k in range(1, max(n_of.values()) + 1):
        for f in ("suite-part%d.log" % k, "suite-part%d.rc" % k):
            need(fnmatch.fnmatchcase("/T/jupynvim-ci-logs/" + f, expand(up["path"], part=k)),
                 "the part's upload %r does not take %s" % (up["path"], f))
    rs = src(RUN_SUITE)
    for line in ('[ -z "$PART" ] || LOG="$L/suite-part${PART%%/*}.log"', '[ -z "$PART" ] || echo "$rc" > "${LOG%.log}.rc"'):
        need(line in rs, "%s no longer has: %s" % (RUN_SUITE, line))
    need(WHOLE_RUN.endswith('"$RUNNER_TEMP/suite-parts"') and expand(WHOLE_DIR) == "/T/suite-parts",
         "the check reads another folder than the download fills")


# ── the split of the suite into parts ─────────────────

SECTIONS_LIB = "tests/lib/suite/sections.sh"
PROCTREE = "tests/lib/suite/proctree.sh"
# what every part runs: the build every later section needs, and the leftover check of the part's own run
SPLIT_EVERY = {"cargo build", "no leftover processes"}


def table_lines(text):
    """run_all.sh's jnv_sec_group, jnv_sec_add and jnv_sec_step lines, in order, a line a backslash continues joined."""
    out, cur = [], ""
    for line in text.split("\n"):
        if cur or re.match(r"^jnv_sec_(group|add|step)\s", line):
            if line.endswith("\\"):
                cur += line[:-1] + " "
                continue
            out.append(cur + line)
            cur = ""
    return out


def split_of(src, n):
    """(plan, table): run_all.sh's steps and sections split into n parts by tests/lib/suite/sections.sh (the rows of
    jnv_sec_parts: part or every, name, cost) and the names of its table as jnv_sec_list prints them. Only the table
    lines of run_all.sh run, beside the runner's library, each as `src` gives it."""
    d = tempfile.mkdtemp(prefix="ci-spec-split-")
    try:
        for rel in (SECTIONS_LIB, PROCTREE):
            put(os.path.join(d, rel), src(rel), 0o644)
        script = "set -u\nROOT=/nowhere\nsource %s\n%s\njnv_sec_parts %d\necho ---\njnv_sec_list\n" % (
            shlex.quote(os.path.join(d, SECTIONS_LIB)), "\n".join(table_lines(src(RUN_ALL))), n)
        p = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=60)
        need(p.returncode == 0, "the split into %d parts: rc %d, %s" % (n, p.returncode, p.stderr[-300:]))
        head, _, tail = p.stdout.partition("---\n")
        plan = [tuple(line.split("\t")) for line in head.split("\n") if line]
        table = [line.split("\t")[1] for line in tail.split("\n") if line]
        return plan, table
    finally:
        shutil.rmtree(d, ignore_errors=True)


def split_cost_problem(plan, n):
    """None when the n parts of `plan` (rows of part or every, name, cost) cost about the same, else what is wrong: no
    two parts differ by more than the costliest row (the split's own bound), and, on this suite, by more than 2% of
    the whole. A part that one row fills alone, which costs more than an nth of the whole, is outside the 2%: the
    split gives such a row a part of its own (web engine in 8 parts), and nothing could balance it."""
    cost, rows = collections.Counter(), collections.Counter()
    for p, name, c in plan:
        if p == "every":
            continue
        if not (p.isdigit() and 1 <= int(p) <= n and c.isdigit()):
            return "%s is in part %r of %d, cost %r" % (name, p, n, c)
        cost[int(p)] += int(c)
        rows[int(p)] += 1
    for k in range(1, n + 1):
        if cost[k] <= 0:
            return "part %d/%d runs nothing of its own" % (k, n)
    total = sum(cost.values())
    biggest = max(int(c) for p, _, c in plan if p != "every")
    alone = [k for k in range(1, n + 1) if rows[k] == 1 and cost[k] * n > total]
    rest = [cost[k] for k in range(1, n + 1) if k not in alone]
    costs = ", ".join("%d" % cost[k] for k in range(1, n + 1))
    if max(cost.values()) - min(cost.values()) > biggest:
        return "the %d parts cost %s: they differ by more than the costliest row, %d" % (n, costs, biggest)
    if len(rest) >= 2 and (max(rest) - min(rest)) * 50 > total:
        return "the %d parts cost %s: those that are not one row alone (%s) differ by over 2%% of the suite's %d" % (
            n, costs, ", ".join("%d" % c for c in rest), total)
    return None


@check("W11", "the split into the workflow's parts on each system: every step and section of run_all.sh in exactly one "
              "part or in every part (the build, the leftover check), the parts' costs within 2% of the suite's "
              "(but a part one step or section costlier than an Nth of the suite fills alone)")
def w11(src):
    # the cost rule on made-up splits: a row alone that outweighs an nth of the whole is let be, the rest is held to 2%
    mk = lambda *rows: [(str(p), "r%d" % i, str(c)) for i, (p, c) in enumerate(rows)]
    for plan, n, ok in ((mk((1, 500), (2, 300), (3, 296)), 3, True),
                        (mk((1, 500), (2, 300), (3, 250)), 3, False),
                        (mk((1, 300), (1, 200), (2, 300), (3, 296)), 3, False),
                        (mk((1, 100), (1, 100), (1, 100), (2, 50), (3, 50)), 3, False),
                        (mk((1, 900), (2, 800), (3, 300), (4, 296)), 4, True)):
        got = split_cost_problem(plan, n)
        need((got is None) == ok, "split_cost_problem(%r, %d) is %r" % (plan, n, got))
    oses = list(suite_runs(src))
    n_of = {o: parts_of(src, o) for o in oses}
    need(n_of and all(n >= 2 for n in n_of.values()), "the workflow's systems do not each run parts 1 to N of two or "
         "more: %r" % (n_of,))
    for n in sorted(set(n_of.values())):
        on = " and ".join(o for o in oses if n_of[o] == n)
        plan, table = split_of(src, n)
        need(plan and all(len(r) == 3 for r in plan), "the split into %d parts (%s) gives %r" % (n, on, plan[:3]))
        names = [r[1] for r in plan]
        twice = sorted({x for x in names if names.count(x) > 1})
        need(not twice, "in the split into %d parts more than once: %r" % (n, twice))
        # the steps the script's own shell reports (its `section "NAME" "$?"` lines) and the table are the whole suite
        code = "\n".join(line for line in src(RUN_ALL).split("\n") if not line.lstrip().startswith("#"))
        steps = re.findall(r'^\s*section "([^"]+)" "\$', code, re.M)
        need(len(steps) >= len(SPLIT_EVERY), "run_all.sh reports %r of its own steps" % (steps,))
        whole = set(table) | set(steps)
        need(set(names) == whole, "the split into %d parts lacks %r of the suite and has %r that it does not run"
             % (n, sorted(whole - set(names)), sorted(set(names) - whole)))
        every = {r[1] for r in plan if r[0] == "every"}
        need(every == SPLIT_EVERY, "every part of %d runs %r, not %r" % (n, sorted(every), sorted(SPLIT_EVERY)))
        problem = split_cost_problem(plan, n)
        need(problem is None, "%s: %s" % (on, problem))
        missing = [x for x in load_check_log(src).REQUIRED if x not in names]
        need(not missing, "check_log.py requires %r, which no part of %d runs" % (missing, n))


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
# own copies of those tools), environment.yml the kernel env, provision.sh what that script
# fetches or installs and run_suite.sh puts on the suite's PATH (PROVISION_PATH says where),
# "the runner" what a GitHub-hosted runner has before the workflow starts, "run_suite.sh" a
# tool a variable that script exports stands in for (RUN_SUITE_INSTEAD names it), "the Linux
# runner" one that GitHub's macOS runners lack (DARWIN_SKIP is the one SKIP line check_log
# allows there for it). Every row is one of these, each checked against its source: a tool
# "not provided" was how julia and R skipped on CI with this check green. A name asked for that
# has no row fails E5 and says where to add it.
SUITE_TOOLS = {
    "node": "TOOLS",
    "ssh": "LINUX_PACKAGES", "ssh-keygen": "LINUX_PACKAGES", "sshd": "LINUX_PACKAGES",
    "python3": "environment.yml", "nvim": "provision.sh",
    "cargo": "the runner", "chflags": "the runner",
    "cc": "the runner", "cp": "the runner", "curl": "the runner", "dash": "the runner",
    "mktemp": "the runner", "perl": "the runner", "ps": "the runner", "sha256sum": "the runner",
    "shasum": "the runner", "sleep": "the runner", "tr": "the runner",
    "conda": "run_suite.sh",
    "julia": "provision.sh", "R": "provision.sh", "Rscript": "provision.sh",
    "docker": "the Linux runner",
}
# provision.sh rows: the part of run_suite.sh's PATH that holds the tool, and a line of
# provision.sh that puts it there (R: Posit's build in /opt/R on Linux, whose folder the language
# servers' env records; CRAN's installer on macOS, which links R and Rscript into /usr/local/bin)
R_LINES = ('fetch "$R_URL" "$R_SHA" "$C/$RP"', 'apt-get install -y -qq --no-install-recommends ${r_deb:+"$r_deb"}',
           'sudo installer -pkg "$C/$RP" -target /')
PROVISION_PATH = {
    "nvim": ("$C/nvim/bin", ('tar -xzf "$C/nvim.tar.gz" --strip-components=1 -C "$C/nvim"',)),
    "julia": ("$C/julia/bin", ('tar -xzf "$C/julia.tar.gz" --strip-components=1 -C "$C/julia"',)),
    "R": ("$R_DIR", R_LINES),
    "Rscript": ("$R_DIR", R_LINES),
}
RUN_SUITE_INSTEAD = {"conda": "JUPYNVIM_TEST_KERNEL_PYTHON"}
DARWIN_SKIP = {"docker": "SKIP image_linux: no docker"}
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


RUN_ALL = "tests/run_all.sh"


def run_all_runs(src):
    """The files under tests/ that run_all.sh runs with `bash "$ROOT/tests/..."` (outside comments; a
    `bash -n` only parses one)."""
    code = "\n".join(l for l in src(RUN_ALL).split("\n") if not l.lstrip().startswith("#"))
    return set(re.findall(r'(?:^|\s)bash\s+"\$ROOT/(tests/[A-Za-z0-9_./-]+)"', code, re.M))


def test_files(paths, outside, ran=frozenset()):
    """Of `paths` (files under tests/), the *.sh and *.lua files the suite runs: none under `outside`
    but those run_all.sh runs itself (`ran`: tests/container/outputs/image_linux.sh is one)."""
    return [p for p in paths if p.endswith((".sh", ".lua")) and (not p.startswith(outside) or p in ran)]


@functools.lru_cache(maxsize=None)
def tools_asked(text):
    """The tool names one test file asks for. Kept by text: E5, E6 and their mutations read the same
    files, and the patterns cost more than the reads."""
    names = ASK_DIRECT.findall(text) + ASK_LUA.findall(text)
    for m in ASK_LOOP.finditer(text):
        names += m.group(2).split()
    return tuple(names)


def suite_tools_provided(src, paths, outside, SUITE_TOOLS=SUITE_TOOLS):
    """Every tool a test the suite runs (of `paths`, leaving out `outside` but what run_all.sh runs
    there) asks for has a SUITE_TOOLS row. Returns {tool: the first file that asks for it}."""
    asked = {}
    for rel in test_files(paths, outside, run_all_runs(src)):
        for name in tools_asked(src(rel)):
            asked.setdefault(name, rel)
    for name in sorted(asked):
        need(name in SUITE_TOOLS, "%s asks for %s: add it to TOOLS in tests/ci/provision.sh, environment.yml "
             "or LINUX_PACKAGES, then to SUITE_TOOLS" % (asked[name], name))
    return asked


# A folder a test needs is named by a variable, and the test prints a SKIP line that names the
# variable when it is not set (JUPYNVIM_TEST_LSP_ENV, JNV_NVIM_0115): every JNV_ or JUPYNVIM_ name on a
# line of a suite test that prints SKIP, or calls a skip helper with its reason, has a SUITE_ENV row.
# "run_suite.sh": that script exports it; "run_all.sh": the suite sets it for the run it makes;
# "a macOS host": only MAC_HOST_TEST asks for it, on a macOS host past docker (its cross build of the
# library), so the CI's macOS job, which has no docker, never comes to it (check_log allows that one
# SKIP line there, DARWIN_SKIP["docker"]).
SUITE_ENV = {
    "JUPYNVIM_TEST_LSP_ENV": "run_suite.sh", "JNV_NVIM_0115": "run_suite.sh",
    "JNV_ANSWERS_SERVERS": "run_all.sh",
    "JNV_NVIM_LINUX_ARM64": "a macOS host", "JNV_RUSTUP_CROSS": "a macOS host", "JNV_ZIG_VENV": "a macOS host",
}
MAC_HOST_TEST = "tests/container/outputs/image_linux.sh"
SKIP_LINE = re.compile(r"^.*(?:\bSKIP\b|\bskip\s+[\"']|\bskip\([\"']).*$", re.M)
ENV_NAME = re.compile(r"\b((?:JNV|JUPYNVIM)_[A-Z0-9_]+)\b")
# A docker image a test needs: `docker image inspect "$VAR"`, VAR="${SOME_VAR:-IMAGE}" in the same file.
ASK_IMAGE = re.compile(r'docker image inspect "\$(\w+)"')
DIGEST = re.compile(r"^[a-z0-9][a-z0-9._/-]*:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$")


@functools.lru_cache(maxsize=None)
def env_asked(text):
    """The JNV_ and JUPYNVIM_ names on the SKIP lines of one test file."""
    names = []
    for line in SKIP_LINE.findall(text):
        names += ENV_NAME.findall(line)
    return tuple(names)


def images_asked(text):
    """The default images of each `docker image inspect "$VAR"` of one test file (every VAR= line: a
    test may name one per system)."""
    out = []
    for var in sorted(set(ASK_IMAGE.findall(text))):
        found = re.findall(r'^\s*%s=(?:"\$\{\w+:-([^}]+)\}"|([^\s"$]+))$' % re.escape(var), text, re.M)
        need(found, "docker image inspect \"$%s\" with no %s=\"${VAR:-image}\" or %s=image line to read the image from"
             % (var, var, var))
        out += [a or b for a, b in found]
    return out


def run_suite_path(src):
    path = re.search(r'^export PATH="([^"]*)"$', src(RUN_SUITE), re.M)
    need(path, "no export PATH line in " + RUN_SUITE)
    return path.group(1)


def exported(src, name):
    """run_suite.sh exports `name` with a value."""
    return re.search(r"^export (?:[A-Z_][A-Z0-9_]*=\S+ )*%s=\S" % re.escape(name), src(RUN_SUITE), re.M) is not None


@check("E5", "every tool, folder variable and docker image a test the suite runs asks for is provided to the suite")
def e5(src):
    e5_with(src, SUITE_TOOLS, SUITE_ENV)


def e5_with(src, SUITE_TOOLS, SUITE_ENV):
    """E5 with these tables (E7 hands it others)."""
    tests = test_files(tree_tests(), OUTSIDE_SUITE, run_all_runs(src))
    need(MAC_HOST_TEST in tests, "%s, which run_all.sh runs, is not read as a test of the suite" % MAC_HOST_TEST)
    asked = suite_tools_provided(src, tree_tests(), OUTSIDE_SUITE, SUITE_TOOLS)
    prov, path = src(PROVISION), run_suite_path(src)
    for name, where in sorted(SUITE_TOOLS.items()):
        need(where in ("TOOLS", "LINUX_PACKAGES", "environment.yml", "provision.sh", "the runner", "run_suite.sh",
                       "the Linux runner"),
             "SUITE_TOOLS says %s is %r, which names no source this check can hold it to" % (name, where))
        if where == "provision.sh":
            part, lines = PROVISION_PATH[name]
            need(part in path, "SUITE_TOOLS takes %s from provision.sh, but %s is not on the PATH of %s: %s"
                 % (name, part, RUN_SUITE, path))
            for line in lines:
                need(line in prov, "SUITE_TOOLS takes %s from provision.sh, which has no %s" % (name, line))
        elif where == "run_suite.sh":
            need(exported(src, RUN_SUITE_INSTEAD[name]), "SUITE_TOOLS says %s is not needed as %s exports %s, which it does not"
                 % (name, RUN_SUITE, RUN_SUITE_INSTEAD[name]))
        elif where == "the Linux runner":
            allowed = getattr(load_check_log(src), "ALLOWED", {})
            line = DARWIN_SKIP[name]
            need(set(allowed) == {"Darwin"} and line in allowed["Darwin"],
                 "SUITE_TOOLS says only the Linux runner has %s, but %s does not allow %r on macOS alone: %r"
                 % (name, CHECK_LOG, line, allowed))
    # the tests that ask for docker: the one whose SKIP check_log allows on macOS, and provision.sh itself
    docker = sorted({rel for rel in tests if "docker" in tools_asked(src(rel))})
    need(docker == sorted({MAC_HOST_TEST, PROVISION}),
         "these suite tests ask for docker, which GitHub's macOS runners lack: %s (check_log allows %r for %s only)"
         % (", ".join(docker), DARWIN_SKIP["docker"], MAC_HOST_TEST))
    need('skip "no docker"' in src(MAC_HOST_TEST) and 'skip() { echo "SKIP image_linux: $1"' in src(MAC_HOST_TEST),
         "%s no longer prints %r when there is no docker" % (MAC_HOST_TEST, DARWIN_SKIP["docker"]))
    # the variables that name a folder a test needs
    envs = {}
    for rel in tests:
        for name in env_asked(src(rel)):
            envs.setdefault(name, set()).add(rel)
    need("JUPYNVIM_TEST_LSP_ENV" in envs and "JNV_NVIM_0115" in envs,
         "the SKIP lines no longer show the variables of the language servers' env and of Neovim 0.11.5: %r" % sorted(envs))
    for name in sorted(envs):
        where = SUITE_ENV.get(name)
        need(where is not None, "%s prints a SKIP line that names %s: export it in %s (from what %s makes), then add "
             "it to SUITE_ENV" % (sorted(envs[name])[0], name, RUN_SUITE, PROVISION))
        if where == "run_suite.sh":
            need(exported(src, name), "SUITE_ENV takes %s from %s, which does not export it (%s asks for it)"
                 % (name, RUN_SUITE, sorted(envs[name])[0]))
        elif where == "run_all.sh":
            code = "\n".join(l for l in src(RUN_ALL).split("\n") if not l.lstrip().startswith("#"))
            need(re.search(r"\b%s=" % name, code), "SUITE_ENV says run_all.sh sets %s, which it does not" % name)
        else:
            need(where == "a macOS host", "SUITE_ENV says %s is %r, which names no source" % (name, where))
            need(envs[name] == {MAC_HOST_TEST}, "%s is asked for by %s, not by %s alone"
                 % (name, ", ".join(sorted(envs[name])), MAC_HOST_TEST))
    # the docker images: each pinned by its digest; provision.sh pulls the one a Linux machine's
    # test asks for, and any other is a macOS host's (MAC_HOST_TEST's cross-built case)
    pin = re.search(r"^LINUX_IMAGE=(\S+)$", prov, re.M)
    need(pin and DIGEST.match(pin.group(1)), "provision.sh pins no LINUX_IMAGE by its digest")
    need('docker pull -q "$LINUX_IMAGE"' in prov, "provision.sh does not pull $LINUX_IMAGE")
    images = {}
    for rel in tests:
        if rel == PROVISION:
            continue
        for image in images_asked(src(rel)):
            need(DIGEST.match(image), "%s asks for the image %s, which no digest pins" % (rel, image))
            images.setdefault(image, set()).add(rel)
    need(pin.group(1) in images, "provision.sh pulls %s, which no test asks for (they ask for %s)"
         % (pin.group(1), ", ".join(sorted(images)) or "none"))
    for image, rels in sorted(images.items()):
        need(image == pin.group(1) or rels == {MAC_HOST_TEST},
             "%s ask for the image %s, which provision.sh does not pull" % (", ".join(sorted(rels)), image))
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


# A made-up test where tests/README.md puts container tests, asking for a tool CI never provides
# (zig: the release build's cross toolchain).
DEMO_CONTAINER = "tests/container/demo/x_container.sh"
DEMO_CONTAINER_TEXT = "#!/usr/bin/env bash\ncommand -v zig >/dev/null || exit 2\n"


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


@check("E6", "a test under tests/container/<area>/ that run_all.sh does not run asks for zig and E5 leaves it out, "
             "one it runs is read; OUTSIDE_SUITE names only folders and files the layout has")
def e6(src):
    suite_tools_provided(with_demo_container(src), tree_tests() + [DEMO_CONTAINER], OUTSIDE_SUITE)
    ran = run_all_runs(src)
    need(MAC_HOST_TEST in ran and "tests/container/remote/remote_container.sh" not in ran,
         "run_all.sh's runs are read as %r: it runs %s and only parses remote_container.sh" % (sorted(ran), MAC_HOST_TEST))
    outside_suite_in_layout(src, OUTSIDE_SUITE)


# The rows the CI's own run disproved: julia and R "not provided" (the suite ran with
# JUPYNVIM_TEST_LSP_ENV unset, and its real-server sections printed SKIP), and a folder variable
# with no source.
OLD_ROWS = (
    ("tools", "julia", "not provided, only tests/lib/lsp/provision.sh asks for it and no suite run calls that script"),
    ("tools", "R", "not provided, only tests/lib/lsp/provision.sh asks for it and no suite run calls that script"),
    ("env", "JNV_NVIM_0115", "a release run's own"),
    ("env", "JUPYNVIM_TEST_LSP_ENV", None),
)


@check("E7", "E5 fails a tool or a folder variable whose row names no source it can check ('not provided', the rows "
             "julia and R had), and one with no row")
def e7(src):
    for kind, name, row in OLD_ROWS:
        tools, envs = dict(SUITE_TOOLS), dict(SUITE_ENV)
        table = tools if kind == "tools" else envs
        if row is None:
            del table[name]
        else:
            table[name] = row
        try:
            e5_with(src, tools, envs)
        except Fail:
            continue
        raise Fail("E5 passed with the %s row %s = %r" % (kind, name, row))


# ── provision.sh and run_suite.sh ──────────────────────

SHA = r"[0-9a-f]{64}"
PLATFORMS = ("Linux-x86_64", "Linux-aarch64", "Darwin-arm64")
LINUX_PACKAGES = ["fontconfig", "fonts-dejavu-core", "fonts-noto-cjk", "fonts-noto-color-emoji",
                  "openssh-client", "openssh-server", "lsof"]
# what the R packages of the language servers' env load beside R (xml2, fs)
R_SYSTEM = ["libxml2", "libuv1t64"]
# WebKitGTK of the web sections, its display (xvfb-run), its sandbox and Mesa's drivers
WEB_PACKAGES = ["libwebkit2gtk-4.1-0", "xvfb", "xauth", "bubblewrap", "libegl-mesa0", "libgl1-mesa-dri"]
USERNS = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
USERNS_LIFT = "sysctl -w kernel.apparmor_restrict_unprivileged_userns=0"


@check("P1", "provision.sh pins every download for the three platforms")
def p1(src):
    t = src(PROVISION)
    for plat in PLATFORMS:
        m = re.search(r"^\s*" + re.escape(plat) + r"\)(.*?);;", t, re.M | re.S)
        need(m, "no case arm for " + plat)
        for var in ("MM_SHA", "NV_SHA", "NV_OLD_SHA", "JL_SHA", "UV_SHA", "R_SHA"):
            need(re.search(r"(?:^|\s)" + var + "=" + SHA + r"(?![0-9A-Za-z])", m.group(1)),
                 "%s has no 64 hex %s" % (plat, var))
    need(re.search(r"^NVIM_VERSION=v0\.12\.\d+$", t, re.M), "NVIM_VERSION is not a pinned v0.12.x")
    # the oldest Neovim the plugin supports, and the language servers' tools
    need(re.search(r"^NVIM_OLD_VERSION=v0\.11\.5$", t, re.M), "NVIM_OLD_VERSION is not v0.11.5")
    for var in ("UV_VERSION", "JULIA_VERSION", "R_VERSION"):
        need(re.search(r"^%s=\d+\.\d+\.\d+$" % var, t, re.M), "%s is not a pinned x.y.z" % var)
    need(re.search(r"^LINUX_IMAGE=\S+@sha256:[0-9a-f]{64}$", t, re.M), "LINUX_IMAGE is not pinned by its digest")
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
    for var, want in (("LINUX_PACKAGES", LINUX_PACKAGES), ("R_SYSTEM_PACKAGES", R_SYSTEM), ("WEB_PACKAGES", WEB_PACKAGES)):
        m = re.search(r'^%s="([^"]*)"$' % var, src(PROVISION), re.M)
        need(m, "no %s line" % var)
        need(m.group(1).split() == want, "%s is %r" % (var, m.group(1)))


@check("P3", "run_suite.sh runs the suite and then the log check")
def p3(src):
    t = src(RUN_SUITE)
    a, b = t.find("tests/run_all.sh"), t.find("tests/ci/check_log.py")
    need(a >= 0, "run_suite.sh does not call tests/run_all.sh")
    need(b > a, "run_suite.sh does not call tests/ci/check_log.py after the suite")


@check("P5", "provision.sh runs CRAN's R installer on macOS only on a runner, only when the pinned R is not there, "
             "and only after its download is checked")
def p5(src):
    t = src(PROVISION)
    m = re.search(r'^elif ! r_is "\$R_BIN/R"; then\n(.*?)^fi$', t, re.M | re.S)
    need(m, "no `elif ! r_is \"$R_BIN/R\"; then` arm for macOS's R in " + PROVISION)
    body = m.group(1)
    guard = body.find('  if [ -n "$RUNNER" ]; then\n')
    got = body.find('fetch "$R_URL" "$R_SHA" "$C/$RP"')
    inst = body.find('sudo installer -pkg "$C/$RP" -target /')
    other = body.find("  else\n    HAVE_R=\"\"")
    need(guard >= 0, "the macOS R arm does not stop where this is no runner: a Mac's own R would be replaced")
    need(0 <= guard < got < inst < other, "the macOS R arm does not check the runner, then fetch and check, then install, "
         "and else leave the R part out")
    need(re.search(r'^RUNNER=""\n\[ "\$\{GITHUB_ACTIONS:-\}" = true \] && RUNNER=1$', t, re.M),
         "RUNNER is not set from GITHUB_ACTIONS=true alone")


def runner_blocks(t):
    """The line spans of provision.sh's `if [ -n "$RUNNER" ]; then` blocks (to the fi at that indent, else
    included)."""
    lines = t.split("\n")
    spans = []
    for i, l in enumerate(lines):
        m = re.match(r'^(\s*)if \[ -n "\$RUNNER" \]; then$', l)
        if not m:
            continue
        ind = m.group(1)
        for j in range(i + 1, len(lines)):
            if lines[j] == ind + "else":
                spans.append((i, j))
                break
            if lines[j] == ind + "fi":
                spans.append((i, j))
                break
    return lines, spans


@check("P6", "provision.sh runs sudo (apt-get, sysctl, installer) inside an `if [ -n \"$RUNNER\" ]` block alone, before its else")
def p6(src):
    lines, spans = runner_blocks(src(PROVISION))
    sudo = [i for i, l in enumerate(lines) if re.search(r"(^|\s)sudo\s", l) and not l.lstrip().startswith("#")]
    need(sudo, "no sudo line in " + PROVISION)
    for i in sudo:
        need(any(a < i < b for a, b in spans), "line %d runs sudo outside a runner's block: %s" % (i + 1, lines[i].strip()))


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
    rows = [linux_os(src)]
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
    exact = set()
    for var in ("LINUX_PACKAGES", "R_SYSTEM_PACKAGES", "WEB_PACKAGES"):
        m = re.search(r'^%s="([^"]*)"$' % var, src(PROVISION), re.M)
        need(m and m.group(1).split(), "no %s in provision.sh" % var)
        exact |= set(m.group(1).split())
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
# info answers STUB_INFO (the engine's OperatingSystem) when it is set.
{ printf '%s\037' "$@"; printf '\036'; } >> "$STUB_LOG/docker.log"
case "$1" in
  info)
    [ -n "${STUB_INFO:-}" ] || exit 1
    echo "$STUB_INFO"; exit 0 ;;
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

SANDBOX_OPTS = ["--security-opt", "seccomp=unconfined", "--security-opt", "systempaths=unconfined",
                "--security-opt", "apparmor=unconfined"]


@check("D21", "container.sh gives the container what WebKit's sandbox needs on Docker Desktop's VM only, "
             "Docker's defaults on any other engine")
def d21(src):
    for info, want in (("Docker Desktop", True), ("Ubuntu 24.04.3 LTS", False), ("", False)):
        what = "engine %r" % (info or "unknown")
        r = box(src, ["L"], {"STUB_INFO": info} if info else None)
        need(r.rc == 0, "%s: rc %d: %s" % (what, r.rc, r.out[-300:]))
        need(calls(r, "info") == [["info", "--format", "{{.OperatingSystem}}"]], "%s: asks %r" % (what, calls(r, "info")))
        run = calls(r, "run")
        need(len(run) == 1, "%s: %d docker runs" % (what, len(run)))
        got = [run[0][i + 1] for i, w in enumerate(run[0][:-1]) if w == "--security-opt"]
        need(got == (SANDBOX_OPTS[1::2] if want else []), "%s: the run's security options are %r" % (what, got))
        say = "gets what WebKit's sandbox needs" if want else "Docker's default security"
        need(say in r.steps_log, "%s: steps.log does not say %r: %r" % (what, say, r.steps_log[:300]))


@check("D22", "container.sh --part K/N gives every step JNV_SUITE_PART=K/N and the JNV_JOBS of the workflow's Linux "
              "jobs (its container is Linux), as the workflow's job of part K gives its steps; a part that is not K/N "
              "is refused before docker runs")
def d22(src):
    linux = linux_os(src)
    need(parts_of(src, linux) >= 2, "the workflow's %s jobs are %r, not its parts K/N" % (linux, suite_runs(src)[linux]))
    jobs = jobs_of(src, linux)
    r = box(src, ["L", "--part", "2/2"])
    need(r.rc == 0, "rc %d: %s" % (r.rc, r.out[-300:]))
    execs = step_calls(r)
    need([c[-1] for c in execs] == r.steps, "ran %r, not %r" % ([c[-1] for c in execs], r.steps))
    runner = {"CI": "true", "GITHUB_ACTIONS": "true", "RUNNER_OS": "Linux", "RUNNER_TEMP": "/home/runner/work/_temp"}
    for c in execs:
        need(env_of(c) == dict(runner, JNV_SUITE_PART="2/2", JNV_JOBS=jobs),
             "a step of part 2/2 runs with %r, not the workflow's JNV_JOBS %s" % (env_of(c), jobs))
        need(c[-8:-1] == ["jnv-ci-L", "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"], "a step runs as %r" % (c[-8:-1],))
    for bad in ("3/2", "0/2", "2"):
        r = box(src, ["L", "--part", bad])
        need(r.rc == 2 and not r.calls, "--part %s: rc %d, %d docker calls" % (bad, r.rc, len(r.calls)))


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


MAC_SKIP = "SKIP image_linux: no docker"


def expect_problem_on(src, text, system, fragment):
    got = load_check_log(src).problems(text, 0, system)
    need(any(fragment in g for g in got), "on %s, no problem naming %r in %r" % (system, fragment, got))


@check("L13", "check_log: image_linux's no-docker SKIP passes on macOS alone, once, and is named as allowed")
def l13(src):
    mod = load_check_log(src)
    log = green_log(skip=[MAC_SKIP])
    got = mod.problems(log, 0, "Darwin")
    need(got == [], "on macOS the allowed SKIP gives %r" % (got,))
    seen = mod.allowed_seen(log, "Darwin")
    need(len(seen) == 1 and seen[0][0] == MAC_SKIP and "macOS runners cannot run docker" in seen[0][1],
         "the allowed SKIP is named as %r" % (seen,))
    for system in ("Linux", "FreeBSD"):
        expect_problem_on(src, log, system, "skipped: " + MAC_SKIP)
    need(set(mod.ALLOWED) == {"Darwin"} and list(mod.ALLOWED["Darwin"]) == [MAC_SKIP],
         "check_log allows %r, not that one line on macOS" % (mod.ALLOWED,))


@check("L14", "check_log: on macOS every other SKIP still fails, image_linux's others and a second no-docker line too")
def l14(src):
    for line in ("SKIP image_linux: docker does not answer", MAC_SKIP + " here", "  SKIP image_linux: no Neovim 0.11.5",
                 "SKIP frame_layout: no docker"):
        expect_problem_on(src, green_log(skip=[line]), "Darwin", "skipped: " + line.strip())
    expect_problem_on(src, green_log(skip=[MAC_SKIP, MAC_SKIP]), "Darwin", "skipped: " + MAC_SKIP)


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


# ── check_log.py on the logs of a suite in parts ───────

# A made-up plan of a run in 2 parts (None: every part), with every REQUIRED section, in print order.
PLAN = ((1, "cargo test"), (None, "cargo build"), (2, "backend integration"), (1, "lua e2e"), (2, "cell-ui spec"),
        (1, "frame layout"), (2, "widget protocol"), (1, "widget_spec"), (2, "widget_e2e"), (1, "widget screen"),
        (2, "styler screen"), (None, "no leftover processes"))


def part_log(k, n=2, plan=PLAN, ran=None, skip=(), results=None):
    """The log tests/run_all.sh leaves of part k of n whose plan is `plan`: green, each step and section of part k and
    of every part run once (`ran`: (PASS or FAIL, name) in its place), its summary as tests/lib/suite/sections.sh
    ends it (jnv_sec_plan_lines)."""
    if ran is None:
        ran = [("PASS", x) for p, x in plan if p is None or p == k]
    passed = sum(1 for s, _ in ran if s == "PASS")
    out = ["=" * 51, "  jupynvim: comprehensive test suite", "  parsers:  /site", "=" * 51]
    for s, x in ran:
        out += ["", ("✓ " if s == "PASS" else "✗ ") + x]
    out += list(skip) + ["", "=" * 51]
    out += [results or "  RESULTS: %d passed, %d failed" % (passed, len(ran) - passed)]
    out += ["    PASS: " + x if s == "PASS" else "    FAIL: %s (rc=1)" % x for s, x in ran]
    out += ["  PART %d/%d of the suite (JNV_SUITE_PART): where each of its %d steps and sections runs" % (k, n, len(plan))]
    out += ["    in every part: " + x if p is None else "    in part %d/%d: %s" % (p, n, x) for p, x in plan]
    return "\n".join(out + ["=" * 51, ""])


def both(one=None, two=None, rc1=0, rc2=0):
    return [("part1.log", one if one is not None else part_log(1), rc1),
            ("part2.log", two if two is not None else part_log(2), rc2)]


def run_found(src, logs, system="Linux"):
    return load_check_log(src).run_problems(logs, system)


def expect_run_problem(src, logs, fragment, system="Linux"):
    got = run_found(src, logs, system)
    need(any(fragment in g for g in got), "no problem naming %r in %r" % (fragment, got))


def ran_of(k, drop=(), add=()):
    """part k's own steps and sections of PLAN, but `drop`, and `add` after them, all passed"""
    return [("PASS", x) for p, x in PLAN if (p is None or p == k) and x not in drop] + [("PASS", x) for x in add]


def cli_dir(src, files, *args):
    """check_log.py, as `src` gives it, --dir on a folder of `files` {relative path: text}; (rc, stdout)"""
    d = tempfile.mkdtemp(prefix="ci-spec-parts-")
    try:
        put(os.path.join(d, "bin", "check_log.py"), src(CHECK_LOG), 0o644)
        for rel, text in files.items():
            put(os.path.join(d, "logs", rel), text, 0o644)
        p = subprocess.run([sys.executable, "-I", os.path.join(d, "bin", "check_log.py")] + list(args)
                           + ["--dir", os.path.join(d, "logs")], capture_output=True, text=True)
        return p.returncode, p.stdout
    finally:
        shutil.rmtree(d, ignore_errors=True)


def cli_logs(src, texts_rcs, *args):
    """check_log.py, as `src` gives it, LOG RC ... on the logs `texts_rcs` [(text, rc)]; (rc, stdout)"""
    d = tempfile.mkdtemp(prefix="ci-spec-parts-")
    try:
        put(os.path.join(d, "check_log.py"), src(CHECK_LOG), 0o644)
        words = []
        for i, (text, rc) in enumerate(texts_rcs):
            put(os.path.join(d, "suite-part%d.log" % (i + 1)), text, 0o644)
            words += [os.path.join(d, "suite-part%d.log" % (i + 1)), str(rc)]
        p = subprocess.run([sys.executable, "-I", os.path.join(d, "check_log.py")] + list(args) + words,
                           capture_output=True, text=True)
        return p.returncode, p.stdout
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("L15", "check_log: the logs of both parts of a green run pass as one run, as LOG RC pairs and with --dir, "
              "and a part's log alone passes as that part")
def l15(src):
    got = run_found(src, both())
    need(got == [], "two green parts give %r" % (got,))
    got = run_found(src, list(reversed(both())))
    need(got == [], "two green parts in the other order give %r" % (got,))
    rc, out = cli_logs(src, [(part_log(1), 0), (part_log(2), 0)])
    last = out.strip().split("\n")[-1]
    need(rc == 0 and last.startswith("the suite ran whole in 2 parts: ") and "(part 1/2)" in last and "(part 2/2)" in last,
         "two parts through the cli: rc %d, %r" % (rc, out))
    rc, out = cli_dir(src, {"a/suite-part1.log": part_log(1), "a/suite-part1.rc": "0\n",
                       "b/suite-part2.log": part_log(2), "b/suite-part2.rc": "0\n"})
    need(rc == 0 and out.strip().split("\n")[-1].startswith("the suite ran whole in 2 parts: "),
         "--dir on both parts: rc %d, %r" % (rc, out))
    rc, out = cli_logs(src, [(part_log(2), 0)])
    need(rc == 0 and out.strip().split("\n")[-1].startswith("part 2/2 of the suite ran whole: RESULTS: 7 passed, 0 failed"),
         "part 2's log alone: rc %d, %r" % (rc, out))
    rc, out = cli_dir(src, {"x.txt": "x\n"})
    need(rc == 1 and out.startswith("FAIL no suite-partK.log"), "--dir with no part's log: rc %d, %r" % (rc, out))


@check("L16", "check_log: a step or section of the plan that ran in no part, or in two, fails the run")
def l16(src):
    two = part_log(2, ran=ran_of(2, drop=("styler screen",)))
    expect_run_problem(src, both(two=two), "styler screen is in part 2/2's plan and did not run")
    expect_run_problem(src, both(two=two), "styler screen ran 0 times in the run, not 1")
    one = part_log(1, ran=ran_of(1, add=("styler screen",)))
    expect_run_problem(src, both(one=one), "styler screen ran in part 1/2 and the plan puts it in part 2/2")
    expect_run_problem(src, both(one=one), "styler screen ran 2 times in the run, not 1")
    one = part_log(1, ran=ran_of(1, add=("frame layout",)))
    expect_run_problem(src, both(one=one), "frame layout ran 2 times in part 1/2")
    one = part_log(1, ran=ran_of(1, drop=("cargo build",)))
    expect_run_problem(src, both(one=one), "cargo build ran 1 times in the run, not 2 (every part)")
    one = part_log(1, ran=ran_of(1, add=("new screen",)))
    expect_run_problem(src, both(one=one), "new screen ran in part 1/2 and is in no part of the plan")


@check("L17", "check_log: the parts give one plan of the whole suite, each step and section in it once")
def l17(src):
    short = tuple(e for e in PLAN if e[1] != "styler screen")
    expect_run_problem(src, both(one=part_log(1, plan=short)), "the parts give 2 plans of the whole suite, not one")
    doubled = PLAN + ((1, "frame layout"),)
    expect_run_problem(src, both(one=part_log(1, plan=doubled), two=part_log(2, plan=doubled)),
                       "frame layout is in the plan 2 times")
    wrong = PLAN[:-1] + ((3, "no leftover processes"),)
    expect_run_problem(src, both(one=part_log(1, plan=wrong)), "which is no part of 2")


@check("L18", "check_log: every part 1 to N has one log, all of one run in N parts, each a part")
def l18(src):
    expect_run_problem(src, both()[:1], "part 2/2 has no log")
    expect_run_problem(src, both()[:1] + both()[:1], "part 1/2 has 2 logs")
    three = (1, "cargo test"), (None, "cargo build")
    expect_run_problem(src, both()[:1] + [("p3.log", part_log(2, n=3, plan=three, ran=[("PASS", "cargo build")]), 0)],
                       "the logs are parts of runs in 2 and 3 parts")
    expect_run_problem(src, both()[:1] + [("whole.log", green_log(), 0)], "whole.log: no PART line")


@check("L19", "check_log: each part's exit status, RESULTS line and summary; a status --dir does not find fails")
def l19(src):
    expect_run_problem(src, both(rc2=1), "part2.log: run_all.sh exited 1")
    expect_run_problem(src, both(rc1=None), "part1.log: no exit status of run_all.sh was kept")
    ran = ran_of(2, drop=("cell-ui spec",)) + [("FAIL", "cell-ui spec")]
    expect_run_problem(src, both(two=part_log(2, ran=ran)), "part2.log: 1 sections failed")
    two = part_log(2, results="  RESULTS: 9 passed, 0 failed")
    expect_run_problem(src, both(two=two), "its summary lists 7 passed and 0 failed, its RESULTS line 9 and 0")
    rc, out = cli_dir(src, {"suite-part1.log": part_log(1), "suite-part1.rc": "0\n", "suite-part2.log": part_log(2),
                       "suite-part2.rc": "1\n"})
    need(rc == 1 and "suite-part2.log: run_all.sh exited 1" in out, "--dir with part 2's status 1: rc %d, %r" % (rc, out))
    rc, out = cli_dir(src, {"suite-part1.log": part_log(1), "suite-part1.rc": "0\n", "suite-part2.log": part_log(2)})
    need(rc == 1 and "suite-part2.log: no exit status" in out, "--dir with no status of part 2: rc %d, %r" % (rc, out))


@check("L20", "check_log: a REQUIRED section passes in one of the parts; one that passes in none fails the run")
def l20(src):
    plan = tuple(e for e in PLAN if e[1] != "widget screen")
    expect_run_problem(src, both(one=part_log(1, plan=plan), two=part_log(2, plan=plan)),
                       "section did not pass: widget screen")
    ran = ran_of(2, drop=("widget_e2e",)) + [("FAIL", "widget_e2e")]
    expect_run_problem(src, both(two=part_log(2, ran=ran)), "section did not pass: widget_e2e")
    # a part alone is not held to the sections of the other part
    rc, out = cli_logs(src, [(part_log(1), 0)])
    need(rc == 0, "part 1 alone, without part 2's REQUIRED sections: rc %d, %r" % (rc, out))


@check("L21", "check_log: the no-docker SKIP is allowed once in the whole run on macOS, in either part, and twice fails")
def l21(src):
    one = part_log(1, skip=[MAC_SKIP])
    got = run_found(src, both(one=one), "Darwin")
    need(got == [], "on macOS the allowed SKIP in part 1 gives %r" % (got,))
    got = run_found(src, both(two=part_log(2, skip=[MAC_SKIP])), "Darwin")
    need(got == [], "on macOS the allowed SKIP in part 2 gives %r" % (got,))
    expect_run_problem(src, both(one=one, two=part_log(2, skip=[MAC_SKIP])), "skipped: " + MAC_SKIP, "Darwin")
    expect_run_problem(src, both(one=one), "skipped: " + MAC_SKIP, "Linux")
    rc, out = cli_logs(src, [(one, 0), (part_log(2), 0)], "--system", "Darwin")
    need(rc == 0 and ("allowed on Darwin: " + MAC_SKIP) in out, "--system Darwin: rc %d, %r" % (rc, out))
    rc, out = cli_logs(src, [(one, 0), (part_log(2), 0)], "--system", "Linux")
    need(rc == 1, "--system Linux took the macOS SKIP: rc %d, %r" % (rc, out))


@check("L22", "check_log: a part's log alone fails on its own rules, the plan against what it ran")
def l22(src):
    for text, frag in ((part_log(1, ran=ran_of(1, drop=("lua e2e",))), "lua e2e is in part 1/2's plan and did not run"),
                       (part_log(1, ran=ran_of(1, add=("styler screen",))), "the plan puts it in part 2/2"),
                       (part_log(1, skip=["SKIP frame_layout: no tmux"]), "skipped: SKIP frame_layout: no tmux"),
                       (part_log(1).replace("  parsers:  /site", "  parsers:  none"), "no treesitter parsers")):
        rc, out = cli_logs(src, [(text, 0)])
        need(rc == 1 and frag in out, "part 1 alone with a fault: rc %d, %r (want %r)" % (rc, out, frag))


# the line the runner rule prints (tests/lib/suite/machine_factor.lua M.report) for a measurement over its limit on a
# GitHub runner, within 3 times it
RUNNER_REPORT = ("REPORT B1 the boundary check: 12.7 ms over its limit 8.2 ms (x4.10 for this machine), within 3 times "
                 "it on a GitHub runner: reported, not failed")


@check("L23", "check_log: a REPORT line of the runner rule is listed once after the problems and is no problem, "
              "in a whole log and in the parts of a run")
def l23(src):
    body = [RUNNER_REPORT, "  lv-launch " + RUNNER_REPORT, "  ok R1 a REPORT line is printed when one is due"]
    expect_clean(src, green_log(skip=body))
    rc, out = cli_logs(src, [(green_log(skip=body), 0)])
    lines = out.strip().split("\n")
    need(rc == 0 and "RESULTS: 9 passed, 0 failed" in lines[-1], "a green log with a REPORT line: rc %d, %r" % (rc, out))
    need(sum(1 for x in lines if x.endswith(": " + RUNNER_REPORT)) == 1, "the REPORT line is not listed once: %r" % (out,))
    need(any(x.startswith("1 measurement over its limit on the runner") for x in lines), "no count of it: %r" % (out,))
    need("when one is due" not in out, "a line that only quotes the word is listed: %r" % (out,))
    rc, out = cli_logs(src, [(part_log(1), 0), (part_log(2, skip=[RUNNER_REPORT]), 0)])
    need(rc == 0 and ("suite-part2.log: " + RUNNER_REPORT) in out, "the parts of a run: rc %d, %r" % (rc, out))
    rc, out = cli_logs(src, [(green_log(skip=[RUNNER_REPORT], parsers="none"), 0)])
    need(rc == 1 and RUNNER_REPORT in out and "no treesitter parsers" in out, "a failing log: rc %d, %r" % (rc, out))
    rc, out = cli_logs(src, [(green_log(), 0)])
    need(rc == 0 and "REPORT" not in out, "a log with no REPORT line lists one: %r" % (out,))


FLAKY = "FLAKY: %s failed beside other sections and passed alone"
FAIL_AGAIN = "FAIL: %s failed beside other sections and again alone"


def with_rerun_lines(text, k, lines):
    """the log `text` of part k with `lines` at the end of its list of sections, as jnv_sec_rerun_lines puts them"""
    at = "\n  PART %d/" % k
    need(text.count(at) == 1, "no single PART line in the made-up log of part %d" % k)
    return text.replace(at, "".join("\n    " + x for x in lines) + at)


@check("L24", "check_log: a FLAKY line of a summary (a section that failed beside others on a runner and passed alone) "
              "is listed once after the problems and is no failure; one outside a summary is not listed; the FAIL line "
              "of one that failed again alone is no second run of it, and its FAIL verdict fails the run")
def l24(src):
    flaky_two = with_rerun_lines(part_log(2), 2, [FLAKY % "widget_e2e"])
    quoted = part_log(1, skip=["  ok RERUN (1) the summary says '" + FLAKY % "lua e2e" + "'", "  " + FLAKY % "frame layout"])
    rc, out = cli_logs(src, [(quoted, 0), (flaky_two, 0)])
    lines = out.strip().split("\n")
    need(rc == 0 and lines[-1].startswith("the suite ran whole in 2 parts: "), "a green run with a FLAKY line: rc %d, %r" % (rc, out))
    need(sum(1 for x in lines if x.endswith("suite-part2.log: " + FLAKY % "widget_e2e")) == 1,
         "the FLAKY line is not listed once, with its log: %r" % (out,))
    need(any(x.startswith("1 section failed beside other sections and passed alone: flaky, not failed") for x in lines),
         "no count of the FLAKY lines: %r" % (out,))
    need("lua e2e failed beside" not in out and "frame layout failed beside" not in out,
         "a FLAKY line outside the summary is listed: %r" % (out,))
    rc, out = cli_logs(src, [(flaky_two, 0)])
    need(rc == 0 and (".log: " + FLAKY % "widget_e2e") in out and out.strip().split("\n")[-1].startswith(
         "part 2/2 of the suite ran whole: "), "a part's own log with a FLAKY line: rc %d, %r" % (rc, out))
    # a section that failed again alone: its FAIL verdict, counted once, fails the run; no "ran 2 times"
    ran = [("FAIL" if x == "widget_e2e" else "PASS", x) for p, x in PLAN if p is None or p == 2]
    again = with_rerun_lines(part_log(2, ran=ran), 2, [FAIL_AGAIN % "widget_e2e"])
    got = run_found(src, both(two=again, rc2=1))
    need(got and all("ran 2 times" not in g and "times in the run" not in g for g in got)
         and any("1 sections failed" in g for g in got) and any("section did not pass: widget_e2e" in g for g in got),
         "a section that failed again alone: %r" % (got,))
    rc, out = cli_logs(src, [(part_log(1), 0), (part_log(2), 0)])
    need(rc == 0 and "FLAKY" not in out and "flaky" not in out, "a run with no FLAKY line lists one: %r" % (out,))


FLAKY_ONE = "FLAKY: %s failed and passed when run again"
FAIL_ONE = "FAIL: %s failed and again when run again"


@check("L24e", "check_log: one section at a time (the macOS jobs), the FLAKY line of a section that failed and passed "
               "when run again is listed and counted and is no failure; the FAIL line of one that failed again is no "
               "second run of it, and its FAIL verdict fails the run")
def l24e(src):
    flaky_two = with_rerun_lines(part_log(2), 2, [FLAKY_ONE % "widget_e2e"])
    rc, out = cli_logs(src, [(part_log(1), 0), (flaky_two, 0)])
    lines = out.strip().split("\n")
    need(rc == 0 and lines[-1].startswith("the suite ran whole in 2 parts: "), "a green run with a FLAKY line: rc %d, %r" % (rc, out))
    need(sum(1 for x in lines if x.endswith("suite-part2.log: " + FLAKY_ONE % "widget_e2e")) == 1,
         "the FLAKY line is not listed once, with its log: %r" % (out,))
    need(any(x.startswith("1 section failed and passed when run again: flaky, not failed") for x in lines)
         and not any("beside other sections and passed alone: flaky" in x for x in lines),
         "no count of the FLAKY line, or one of the wrong kind: %r" % (out,))
    ran = [("FAIL" if x == "widget_e2e" else "PASS", x) for p, x in PLAN if p is None or p == 2]
    again = with_rerun_lines(part_log(2, ran=ran), 2, [FAIL_ONE % "widget_e2e"])
    got = run_found(src, both(two=again, rc2=1))
    need(got and all("ran 2 times" not in g and "times in the run" not in g for g in got)
         and any("1 sections failed" in g for g in got) and any("section did not pass: widget_e2e" in g for g in got),
         "a section that failed again when run again: %r" % (got,))


CASE_FLAKY_LINE = "FLAKY CASE: image_measure open_time_160 missed a limit on a quiet host and met it when run again (GitHub runner)"


@check("L24f", "check_log: the FLAKY CASE line of a timed case of the image measure that missed a limit and met it when "
               "run once more on a runner (tests/lib/outputs/im_tries.sh) is listed once with its log and counted, and is "
               "no failure; a line that only quotes it is not listed")
def l24f(src):
    flaky_case = part_log(2, skip=[CASE_FLAKY_LINE])
    quoted = part_log(1, skip=["  ok im_tries: says '" + CASE_FLAKY_LINE + "'"])
    rc, out = cli_logs(src, [(quoted, 0), (flaky_case, 0)])
    lines = out.strip().split("\n")
    need(rc == 0 and lines[-1].startswith("the suite ran whole in 2 parts: "), "a green run with a FLAKY CASE line: rc %d, %r" % (rc, out))
    need(sum(1 for x in lines if x.endswith("suite-part2.log: " + CASE_FLAKY_LINE)) == 1 and out.count("FLAKY CASE: ") == 1,
         "the FLAKY CASE line is not listed once, with its log: %r" % (out,))
    need(any(x.startswith("1 timed case missed a limit and met it when run again: flaky, not failed") for x in lines),
         "no count of the FLAKY CASE line: %r" % (out,))
    rc, out = cli_logs(src, [(part_log(1), 0), (part_log(2), 0)])
    need(rc == 0 and "FLAKY CASE" not in out and "timed case" not in out, "a run with no FLAKY CASE line lists one: %r" % (out,))


WEB_FLAKY = "FLAKY: web engine case %s failed beside other cases and passed alone"
RUST_FLAKY = "FLAKY: cargo test %s failed beside other tests and passed alone"


@check("L24b", "check_log: the FLAKY lines of the two steps that run a failed part again alone on a runner (a web engine "
               "case, tests/spec/web/web_engines.sh; a Rust test, tests/lib/suite/cargo_rerun.py) are listed like a "
               "section's, each kind counted on its own line, and are no failure; one outside a summary is not listed")
def l24b(src):
    one = with_rerun_lines(part_log(1), 1, [WEB_FLAKY % "chrome::e18_javascript_false_runs_no_page_script",
                                            RUST_FLAKY % "image_perf image_budgets"])
    two = with_rerun_lines(part_log(2, skip=["  " + WEB_FLAKY % "fake::e01_quoted"]), 2,
                           [FLAKY % "widget_e2e", WEB_FLAKY % "wkwebview::e34_e"])
    rc, out = cli_logs(src, [(one, 0), (two, 0)])
    lines = out.strip().split("\n")
    need(rc == 0 and lines[-1].startswith("the suite ran whole in 2 parts: "), "a green run with step FLAKY lines: rc %d, %r" % (rc, out))
    for log, line in (("suite-part1.log", WEB_FLAKY % "chrome::e18_javascript_false_runs_no_page_script"),
                      ("suite-part1.log", RUST_FLAKY % "image_perf image_budgets"),
                      ("suite-part2.log", WEB_FLAKY % "wkwebview::e34_e"), ("suite-part2.log", FLAKY % "widget_e2e")):
        need(sum(1 for x in lines if x.endswith(log + ": " + line)) == 1, "%r is not listed once, with its log: %r" % (line, out))
    for count in ("1 section failed beside other sections and passed alone: flaky, not failed",
                  "2 web engine cases failed beside other cases and passed alone: flaky, not failed",
                  "1 Rust test failed beside other tests and passed alone: flaky, not failed"):
        need(sum(1 for x in lines if x.startswith(count)) == 1, "no single count %r: %r" % (count, out))
    need("fake::e01_quoted" not in out, "a FLAKY line outside the summary is listed: %r" % (out,))


CARGO_RERUN = "tests/lib/suite/cargo_rerun.py"

# A stand-in for cargo: `test ... --no-run --message-format=json` names the three test executables in $FAKE/deps and
# their package directory $FAKE/pkg; `test ...` prints the output of a run in which the executables in $FAKE/fail
# failed (alpha: a::flaky and a::broken failed, beside a::one), records its arguments, and ends 101 (0 with no fail file).
# nh has no test harness (harness = false, as no_stderr and worker_env): a line of its own and no "test result:" line,
# and cargo's "error: test failed" line after it when $FAKE/nh_fail is there, as after alpha when it failed.
FAKE_CARGO = r"""#!/bin/sh
echo "$*" >> "$FAKE/cargo.args"
case " $* " in
  *" --no-run "*)
    for b in alpha two nh; do
      printf '{"reason":"compiler-artifact","executable":"%s/deps/%s-0123456789abcdef","profile":{"test":true},"manifest_path":"%s/pkg/Cargo.toml"}\n' "$FAKE" "$b" "$FAKE"
    done
    exit 0 ;;
esac
[ -f "$FAKE/build_error" ] && { echo "error[E0425]: cannot find value"; exit 101; }
echo "     Running unittests src/main.rs ($FAKE/deps/alpha-0123456789abcdef)"
echo "running 3 tests"
echo "test a::one ... ok"
if [ -s "$FAKE/fail" ]; then
  while read -r t; do echo "test $t ... FAILED"; done < "$FAKE/fail"
  echo "test result: FAILED. 1 passed; 2 failed; 0 ignored"
  echo "error: test failed, to rerun pass \`--bin alpha\`"
else
  echo "test result: ok. 3 passed; 0 failed; 0 ignored"
fi
echo "     Running tests/two.rs ($FAKE/deps/two-0123456789abcdef)"
echo "test b ... ok"
echo "test result: ok. 1 passed; 0 failed; 0 ignored"
echo "     Running tests/nh.rs ($FAKE/deps/nh-0123456789abcdef)"
echo "nh prints a line of its own"
[ -f "$FAKE/nh_fail" ] && echo "error: test failed, to rerun pass \`--test nh\`"
if [ -s "$FAKE/fail" ] || [ -f "$FAKE/nh_fail" ]; then echo "error: 1 target failed:"; exit 101; fi
exit 0
"""
# a test executable: records its arguments and directory; a test in $FAKE/again fails when run again
FAKE_TEST_BIN = r"""#!/bin/sh
echo "$PWD $*" >> "$FAKE/bin.args"
rc=0
for a in "$@"; do
  case "$a" in --*) continue ;; esac
  if grep -qxF "$a" "$FAKE/again" 2>/dev/null; then echo "test $a ... FAILED"; rc=101; else echo "test $a ... ok"; fi
done
[ "$rc" = 0 ] && echo "test result: ok." || echo "test result: FAILED."
exit $rc
"""


def cargo_rerun(src, fail=(), again=(), build_error=False, nh_fail=False):
    """cargo_rerun.py, as `src` gives it, on the fake cargo: (rc, stdout, the JNV_STEP_RERUNS file, the cargo calls,
    the test executable's calls)."""
    d = tempfile.mkdtemp(prefix="ci-spec-cargo-")
    try:
        put(os.path.join(d, "cargo_rerun.py"), src(CARGO_RERUN), 0o644)
        put(os.path.join(d, "cargo"), FAKE_CARGO, 0o755)
        os.makedirs(os.path.join(d, "deps"))
        os.makedirs(os.path.join(d, "pkg"))
        for b in ("alpha", "two", "nh"):
            put(os.path.join(d, "deps", b + "-0123456789abcdef"), FAKE_TEST_BIN, 0o755)
        if nh_fail:
            put(os.path.join(d, "nh_fail"), "", 0o644)
        put(os.path.join(d, "fail"), "".join(t + "\n" for t in fail), 0o644)
        put(os.path.join(d, "again"), "".join(t + "\n" for t in again), 0o644)
        if build_error:
            put(os.path.join(d, "build_error"), "", 0o644)
        reruns = os.path.join(d, "step_reruns")
        put(reruns, "", 0o644)
        env = dict(os.environ, FAKE=d, JNV_STEP_RERUNS=reruns)
        p = subprocess.run([sys.executable, "-I", os.path.join(d, "cargo_rerun.py"), os.path.join(d, "cargo"), "test",
                            "--release", "--workspace"], capture_output=True, text=True, env=env, cwd=d, timeout=120)

        def read(name):
            path = os.path.join(d, name)
            return open(path, encoding="utf-8").read() if os.path.exists(path) else ""
        return p.returncode, p.stdout, read("step_reruns"), read("cargo.args"), read("bin.args")
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("L24c", "cargo_rerun.py (the runner's cargo test): every executable runs (--no-fail-fast); a failed one's failed "
               "tests run once more alone (--exact, --test-threads=1, from the package's directory) and decide: FLAKY "
               "and rc 0 when they pass, FAIL and the run's status when one fails again, each line in JNV_STEP_RERUNS "
               "too; a green run and a build that failed run nothing again")
def l24c(src):
    rc, out, reruns, calls, bins = cargo_rerun(src, fail=["a::flaky", "a::broken"])
    need("--no-fail-fast" in calls.split("\n")[0], "the run is not --no-fail-fast: %r" % calls)
    need(rc == 0, "two tests that pass alone: rc %d, %r" % (rc, out))
    for t in ("a::flaky", "a::broken"):
        line = RUST_FLAKY % ("alpha " + t)
        need(line in out.split("\n") and line in reruns.split("\n"), "no %r in the output and the file: %r %r" % (line, out, reruns))
    need(bins.count("\n") == 1 and bins.endswith("/pkg --exact a::flaky a::broken --test-threads=1\n"),
         "not one run again alone of the two from the package's directory: %r" % bins)
    need("two" not in bins and "a::one" not in bins, "a test that passed ran again: %r" % bins)
    need("cargo test: nh is run again" not in out and "cargo test nh" not in reruns,
         "an executable without the test harness (no result line) that passed ran again: %r %r" % (out, reruns))
    rc, out, reruns, calls, bins = cargo_rerun(src, nh_fail=True)
    need(rc == 0 and reruns == RUST_FLAKY % "nh" + "\n" and bins.count("\n") == 1
         and bins.endswith("/pkg --test-threads=1\n"),
         "an executable without the test harness that failed (cargo's error line) does not run again whole and "
         "decide: rc %d, %r %r" % (rc, reruns, bins))
    rc, out, reruns, calls, bins = cargo_rerun(src, fail=["a::flaky", "a::broken"], again=["a::broken"])
    need(rc == 101, "a test that fails again alone: rc %d, %r" % (rc, out))
    need(RUST_FLAKY % "alpha a::flaky" in reruns.split("\n")
         and "FAIL: cargo test alpha a::broken failed beside other tests and again alone" in reruns.split("\n"),
         "the lines of a FLAKY and a FAIL test: %r" % reruns)
    rc, out, reruns, calls, bins = cargo_rerun(src)
    need(rc == 0 and reruns == "" and bins == "" and calls.count("\n") == 1, "a green run: rc %d, %r %r %r" % (rc, reruns, bins, calls))
    rc, out, reruns, calls, bins = cargo_rerun(src, build_error=True)
    need(rc == 101 and reruns == "" and bins == "", "a build that failed: rc %d, %r %r" % (rc, reruns, bins))


# ── provision.sh against stubbed tools ─────────────────

STUBS = {
    "uname": '#!/bin/sh\ncase "$1" in -m) echo "${STUB_ARCH:-x86_64}" ;; *) echo Linux ;; esac\n',
    "curl": '#!/bin/sh\necho "$*" >> "$STUB_LOG/curl.log"\nwhile [ $# -gt 0 ]; do\n'
            '  if [ "$1" = -o ]; then printf junk > "$2"; fi\n  shift\ndone\n',
    # R's own package (r-<version>) answers STUB_DPKG_R, every other STUB_DPKG
    "dpkg": '#!/bin/sh\ncase " $* " in *" r-"[0-9]*) exit "${STUB_DPKG_R:-0}" ;; esac\nexit "${STUB_DPKG:-0}"\n',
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
        put(os.path.join(d, "fakes", "nvim-old"), '#!/bin/sh\necho "${STUB_NVIM_OLD:-NVIM v0.11.5}"\n')
        put(os.path.join(d, "fakes", "fd"), '#!/bin/sh\necho "${STUB_FD:-fd 10.5.2}"\n')
        # (provision.sh's load check of the package caches, the run of julia whose script asks isprecompiled, fails
        # with STUB_JL_STALE set, as a cache built for another CPU does, and notes its JULIA_CPU_TARGET)
        put(os.path.join(d, "fakes", "julia"),
            '#!/bin/sh\ncase "$*" in *isprecompiled*) echo "load ${JULIA_CPU_TARGET-unset}" >> "$STUB_LOG/jlload.log"\n'
            '  [ -z "${STUB_JL_STALE:-}" ] || { echo "provision: LanguageServer has no cache in x that Julia loads on '
            'this CPU (generic): every run would compile it again" >&2; exit 1; } ;; esac\n'
            'echo "julia version $STUB_JULIA_V"\n')
        put(os.path.join(d, "fakes", "uv"), '#!/bin/sh\necho "uv $STUB_UV_V (stub)"\n')
        # docker with an image store of one: pull and image inspect, each logged
        put(os.path.join(d, "dockerstub", "docker"),
            '#!/bin/sh\necho "$*" >> "$STUB_LOG/docker.log"\n'
            'case "$1 $2" in "image inspect") echo "${STUB_IMAGE_ARCH:-amd64}" ;; esac\nexit 0\n')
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
        # the system's own commands provision.sh runs, linked one by one: a PATH of this and the stubs
        # reaches no docker, sudo or apt of the machine the spec runs on (GitHub's Ubuntu image has
        # /usr/bin/docker)
        os.makedirs(os.path.join(d, "sysbin"))
        for name in SYS_TOOLS:
            real = shutil.which(name, path="/usr/bin:/bin")
            if real:
                os.symlink(real, os.path.join(d, "sysbin", name))
        SHARED.append(d)
    return SHARED[0]


# The commands of the system provision.sh and the stubs run (the rest are bash builtins, or
# STUBS): provision() puts links to these alone on the PATH, never /usr/bin itself.
SYS_TOOLS = ("bash", "sh", "cat", "cut", "chmod", "mkdir", "mktemp", "find", "rm", "grep", "head", "dirname", "sha256sum",
             "shasum", "perl", "env", "sleep", "tar", "gzip", "cp", "ln", "tr", "sed")

# tests/lib/lsp/provision.sh in the tree provision() runs: it logs its argument, PATH,
# UV_PYTHON_PREFERENCE, JNV_PROV_ONLY and JULIA_CPU_TARGET, exits STUB_LSP when that is set, else leaves a ready stamp and the
# versions file of a language servers' env made with STUB_LSP_JULIA and STUB_LSP_R.
LSP_STUB = (
    '#!/bin/sh\necho "$1|$PATH|${UV_PYTHON_PREFERENCE:-}|${JNV_PROV_ONLY:-}|${JULIA_CPU_TARGET-unset}" >> "$STUB_LOG/lsp.log"\n'
    '[ -z "${STUB_LSP:-}" ] || exit "$STUB_LSP"\nmkdir -p "$1"\n'
    'printf "julia %s\\nR %s\\n" "$STUB_LSP_JULIA" "$STUB_LSP_R" > "$1/versions.txt"\necho stamp > "$1/ready"\n'
)
LSP_PROVISION = "tests/lib/lsp/provision.sh"
# What provision.sh removes from the cache before it is saved (it holds nothing the suite reads).
PRUNED = ("micromamba", "tools/lib/node_modules", "julia/share/doc", "julia/share/julia/test", "lsp/uv-cache",
          "lsp/home", "lsp/cache", "lsp/tmp")


def pinned(src, var):
    """The value of the `VAR=value` line of provision.sh."""
    m = re.search(r"^%s=(\S+)$" % var, src(PROVISION), re.M)
    need(m, "no %s= line in %s" % (var, PROVISION))
    return m.group(1)


def jl_cpu(src, plat):
    """The JL_CPU (Julia's CPU target for the package caches) of the case arm of `plat` in provision.sh."""
    m = re.search(r"^\s*" + re.escape(plat) + r"\)(.*?);;", src(PROVISION), re.M | re.S)
    need(m, "no case arm for " + plat)
    v = re.findall(r"^\s*JL_CPU='([^']*)'\s*$", m.group(1), re.M)
    need(len(v) == 1, "%s sets JL_CPU %d times, not once, as a quoted word" % (plat, len(v)))
    return v[0]


def provision(src, ready=None, dpkg=0, arch=None, python_rc=0, node_rc=0, gif_rc=0, dpkg_r=0, docker=True,
              lsp_rc=None, lsp_julia=None, nvim_old=None, runner=True, jl_stale=False):
    """Run the real tests/ci/provision.sh with stubbed uname, curl, dpkg, sudo, cargo and docker
    (left out with docker=False), and LSP_STUB for tests/lib/lsp/provision.sh, on a fake cache dir;
    `ready` is the stamp to leave there (None: no stamp), written with one newline after it, so
    more newlines in it can show whether it was written again. dpkg_r is what dpkg answers for R."""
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
        for fake, where, name in (("python", ("env", "bin"), "python"), ("nvim", ("nvim", "bin"), "nvim"),
                                  ("node", ("tools-bin",), "node"), ("nvim-old", ("nvim-0.11.5", "bin"), "nvim"),
                                  ("julia", ("julia", "bin"), "julia"), ("uv", ("uv",), "uv"),
                                  ("fd", ("tools-bin",), "fd")):
            os.makedirs(os.path.join(r.cache, *where), exist_ok=True)
            os.symlink(os.path.join(tools, "fakes", fake), os.path.join(r.cache, *where, name))
        put(os.path.join(r.cache, "env", "conda-meta", "tmux-3.5a-0.json"), "{}\n", 0o644)
        # a language servers' env of an earlier run, which a rebuild removes
        put(os.path.join(r.cache, "lsp", "earlier"), "x\n", 0o644)
        # what the suite never reads, which goes before the cache is saved
        for rel in PRUNED:
            put(os.path.join(r.cache, rel, "x"), "x\n", 0o644)
        if ready is not None:
            put(os.path.join(r.cache, "ready"), ready + "\n", 0o644)
        # the script is run from a copy of the repo's two spec files, so the
        # stamp it computes is the one of the files under test
        tree = os.path.join(tmp, "tree")
        put(os.path.join(tree, PROVISION), src(PROVISION), 0o644)
        put(os.path.join(tree, ENVIRONMENT), src(ENVIRONMENT), 0o644)
        put(os.path.join(tree, LSP_PROVISION), LSP_STUB, 0o755)
        path = stubs + (":" + os.path.join(tools, "dockerstub") if docker else "") + ":" + os.path.join(tools, "sysbin")
        env = {"PATH": path, "HOME": os.path.join(tmp, "home"), "JNV_CI_CACHE": r.cache,
               "STUB_LOG": logs, "STUB_DPKG": str(dpkg), "STUB_DPKG_R": str(dpkg_r), "STUB_PY": str(python_rc),
               "STUB_NODE": str(node_rc), "STUB_GIF": str(gif_rc), "LC_ALL": "C",
               "STUB_JULIA_V": pinned(src, "JULIA_VERSION"), "STUB_UV_V": pinned(src, "UV_VERSION"),
               "STUB_LSP_JULIA": lsp_julia or pinned(src, "JULIA_VERSION"), "STUB_LSP_R": pinned(src, "R_VERSION")}
        if lsp_rc is not None:
            env["STUB_LSP"] = str(lsp_rc)
        if jl_stale:
            env["STUB_JL_STALE"] = "1"
        if runner:
            env["GITHUB_ACTIONS"] = "true"
        if nvim_old is not None:
            env["STUB_NVIM_OLD"] = nvim_old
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
        r.lsp_left = os.path.exists(os.path.join(r.cache, "lsp"))
        r.pruned_left = [rel for rel in PRUNED if os.path.exists(os.path.join(r.cache, rel))]
        for name in ("curl", "sudo", "lsp", "docker", "jlload"):
            path = os.path.join(logs, name + ".log")
            lines = []
            if os.path.exists(path):
                with open(path, encoding="utf-8") as f:
                    lines = f.read().split("\n")[:-1]
            setattr(r, name, lines)
        # the lift of the user namespace limit depends on the machine the spec runs on, not on
        # the stubs: it is kept apart (V14 checks it)
        r.userns = [l for l in r.sudo if l == USERNS_LIFT]
        r.sudo = [l for l in r.sudo if l != USERNS_LIFT]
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
    # the language servers' env is made or checked by its own script, once, in the cache, with the
    # pinned Julia, uv and R first on its PATH and uv's own Pythons only
    need(len(r.lsp) == 1, "tests/lib/lsp/provision.sh ran %d times: %r" % (len(r.lsp), r.lsp))
    arg, path, pref, only, cpu = r.lsp[0].split("|")
    # Julia's package caches built for every CPU of the arch (the machine's arm's JL_CPU), not this one's alone, and
    # loaded once in a fresh process with no target of its own, as a run loads them
    need(cpu == jl_cpu(src, "Linux-x86_64"), "the language servers' env was made with JULIA_CPU_TARGET=%r, not %r"
         % (cpu, jl_cpu(src, "Linux-x86_64")))
    need(r.jlload == ["load unset", "load unset"], "the load check of Julia's caches ran as %r" % (r.jlload,))
    need(only == "", "a runner's language servers' env is made in part: JNV_PROV_ONLY=%r" % (only,))
    c = r.cache
    need(arg == c + "/lsp", "tests/lib/lsp/provision.sh made %r, not %s/lsp" % (arg, c))
    need(path.split(":")[:4] == [c + "/julia/bin", c + "/uv", "/opt/R/" + pinned(src, "R_VERSION") + "/bin", c + "/env/bin"],
         "its PATH starts %r" % (path.split(":")[:4],))
    need(pref == "only-managed", "UV_PYTHON_PREFERENCE is %r, not only-managed" % (pref,))
    need(r.pruned_left == [], "left in the cache to be saved: %r" % (r.pruned_left,))
    need("provision: the oldest supported Neovim, NVIM v0.11.5" in r.out, "no Neovim 0.11.5 line in %r" % (r.out,))
    need(r.docker == ["pull -q " + pinned(src, "LINUX_IMAGE"),
                      "image inspect %s --format {{.Architecture}}" % pinned(src, "LINUX_IMAGE")],
         "docker was asked %r" % (r.docker,))


@check("V2", "provision.sh: another stamp rebuilds, a wrong download is refused and leaves nothing ready")
def v2(src):
    r = provision(src, ready="0" * 64)
    need(r.curl != [], "curl was not called")
    need(r.rc == 1, "rc %d, not 1" % (r.rc,))
    need("is not the pinned file" in r.err, "stderr is %r" % (r.err,))
    need(r.ready is None, "a ready stamp is left: %r" % (r.ready,))
    need(not r.env_left, "the old env is still there")
    need(not r.tools_left and not r.tools_bin_left, "the old tools env or tools-bin is still there")
    need(not r.lsp_left, "the old language servers' env is still there (it was made with the old pins)")


@check("V3", "provision.sh: missing system packages are installed through sudo apt-get")
def v3(src):
    r = provision(src, ready=stamp(src), dpkg=1)
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    need(len(r.sudo) == 2, "sudo calls: %r" % (r.sudo,))
    need(r.sudo[0].startswith("apt-get update"), "first sudo call is %r" % (r.sudo[0],))
    inst = r.sudo[1].split()
    need("apt-get" in inst and "install" in inst, "second sudo call is %r" % (r.sudo[1],))
    need(inst[-len(LINUX_PACKAGES):] == LINUX_PACKAGES, "installs %r" % (inst,))
    need(inst[-len(LINUX_PACKAGES) - len(R_SYSTEM):-len(LINUX_PACKAGES)] == R_SYSTEM,
         "installs %r, not the libraries the language servers' R packages load (%s) before them" % (inst, " ".join(R_SYSTEM)))
    k = len(LINUX_PACKAGES) + len(R_SYSTEM)
    need(inst[-k - len(WEB_PACKAGES):-k] == WEB_PACKAGES,
         "installs %r, not the web sections' packages (%s) before them" % (inst, " ".join(WEB_PACKAGES)))
    need(not [w for w in inst if w.endswith(".deb")], "R is installed again though dpkg has it: %r" % (inst,))
    need(r.curl == [], "curl was called: %r" % (r.curl,))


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
                 '"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif"',
                 '"$C/nvim-0.11.5/bin/nvim" --version', 'bash "$ROOT/tests/lib/lsp/provision.sh" "$C/lsp"',
                 '"$C/lsp/versions.txt"', "S.available(vim.env.JNV_LSP)", '"$C/julia/bin/julia" --version',
                 "Base.isprecompiled(pkg)",
                 '"$C/uv/uv" --version', 'docker image inspect "$LINUX_IMAGE"'):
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


@check("V11", "provision.sh: an R that is not installed on Linux is fetched from the pinned deb, which is refused "
              "when it is not the pinned file, and nothing is installed or marked ready")
def v11(src):
    r = provision(src, ready=stamp(src) + "\n", dpkg_r=1)
    need(r.rc == 1 and "is not the pinned file" in r.err, "rc %d, stderr %r" % (r.rc, r.err))
    want = "https://cdn.posit.co/r/ubuntu-2404/pkgs/r-%s_1_amd64.deb" % pinned(src, "R_VERSION")
    need(len(r.curl) == 1 and r.curl[0].endswith(" " + want), "curl was asked %r, not for %s" % (r.curl, want))
    need(r.sudo == [], "sudo was called: %r" % (r.sudo,))
    need(r.lsp == [], "the language servers' env was made without its R")
    need(r.ready_raw == stamp(src) + "\n\n", "the stamp was written again: %r" % (r.ready_raw,))


@check("V12", "provision.sh with no docker on Linux says so and goes on; image_linux's SKIP is left to the log check")
def v12(src):
    sysbin = os.path.join(shared_tools(), "sysbin")
    need(not os.path.exists(os.path.join(sysbin, "docker")) and not os.path.exists(os.path.join(shared_tools(), "stubs", "docker")),
         "the stubbed PATH holds a docker")
    r = provision(src, ready=stamp(src) + "\n", docker=False)
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    need("no docker here" in r.out, "nothing says there is no docker: %r" % (r.out,))
    need(r.docker == [], "docker was asked %r" % (r.docker,))


@check("V13", "provision.sh: a language servers' env that cannot be made, or was made with another Julia, fails "
              "the step and leaves the stamp alone; so does a Neovim 0.11.5 that is not 0.11.5")
def v13(src):
    for what, kw, msg in (("its script fails", {"lsp_rc": 3}, ""),
                          ("another Julia", {"lsp_julia": "1.11.0"}, "was not made with julia"),
                          ("a Neovim 0.11.5 that is another", {"nvim_old": "NVIM v0.11.4"}, "not NVIM v0.11.5")):
        r = provision(src, ready=stamp(src) + "\n", **kw)
        need(r.rc != 0, "%s: rc 0" % what)
        need(msg in r.err, "%s: stderr %r has no %r" % (what, r.err, msg))
        need(r.ready_raw == stamp(src) + "\n\n", "%s: the stamp was written again: %r" % (what, r.ready_raw))


def host_userns():
    """The user namespace limit of the machine the spec runs on: its /proc value on Linux, 0 elsewhere."""
    try:
        with open(USERNS, encoding="utf-8") as f:
            return f.read().strip() or "0"
    except OSError:
        return "0"


@check("V14", "provision.sh on a Linux runner lifts the user namespace limit WebKit's sandbox needs when it is set, "
              "once, leaves a machine without it alone, and never lifts it on a machine that is no runner")
def v14(src):
    r = provision(src, ready=stamp(src) + "\n")
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    want = [] if host_userns() == "0" else [USERNS_LIFT]
    need(r.userns == want, "with %s at %s, sudo ran %r" % (USERNS, host_userns(), r.userns))
    r = provision(src, ready=stamp(src) + "\n", runner=False)
    need(r.rc == 0 and r.userns == [], "no runner: rc %d, sudo ran %r" % (r.rc, r.userns))
    if host_userns() != "0":
        need("WebKit's sandbox cannot start" in r.out, "no runner: the limit is not said: %r" % (r.out,))
    t = src(PROVISION)
    at = t.find('sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 \\\n        || { echo "provision: ')
    need(at >= 0, "the lift does not fail the step when it cannot be made")
    need(t.find('userns="$(cat %s 2>/dev/null || echo 0)"' % USERNS) >= 0 and t.find('    if [ "$userns" != 0 ]; then\n      sudo sysctl') >= 0,
         "the lift is not made only when %s is set" % USERNS)


@check("V16", "provision.sh on a machine that is no runner changes nothing of the system: no sudo, no R download, "
              "the missing packages, R and user namespace limit said, the language servers' env made without its R part")
def v16(src):
    r = provision(src, ready=stamp(src) + "\n", dpkg=1, dpkg_r=1, runner=False)
    need(r.rc == 0, "rc %d, stderr %r" % (r.rc, r.err))
    need(r.sudo == [] and r.userns == [], "sudo was called: %r" % (r.sudo + r.userns,))
    need(r.curl == [], "curl was called: %r" % (r.curl,))
    need("R %s is not installed here" % pinned(src, "R_VERSION") in r.out, "nothing says R is missing: %r" % (r.out,))
    need("not installed here: " + " ".join(WEB_PACKAGES + R_SYSTEM + LINUX_PACKAGES) in r.out,
         "the missing packages are not named: %r" % (r.out,))
    need(len(r.lsp) == 1 and r.lsp[0].split("|")[3] == "py julia plugins",
         "the language servers' env was not made without its R part: %r" % (r.lsp,))
    # and on macOS with no R in place, the same: said, nothing installed (the stub uname says Darwin)
    t = src(PROVISION)
    need('HAVE_R=""\n    echo "provision: R $R_VERSION is not in $R_BIN' in t, "macOS with no R does not say it and go on")


@check("V18", "provision.sh builds Julia's package caches for every CPU of the arch (JL_CPU: generic first, on Linux one "
              "more target that clones every function, on macOS none), and caches Julia would compile again on this "
              "machine's CPU fail the step and leave the stamp alone")
def v18(src):
    for plat in PLATFORMS:
        targets = jl_cpu(src, plat).split(";")
        want = 2 if plat.startswith("Linux-") else 1
        need(len(targets) == want and targets[0] == "generic"
             and all(x.split(",")[0] not in ("", "generic", "native") and x.split(",")[-1] == "clone_all" for x in targets[1:]),
             "%s's JL_CPU is %r, not generic%s" % (plat, jl_cpu(src, plat), " and one target that clones every function"
                                                   if want == 2 else " alone"))
    for arch, plat in (("aarch64", "Linux-aarch64"), ("x86_64", "Linux-x86_64")):
        r = provision(src, ready=stamp(src) + "\n", arch=arch)
        need(r.rc == 0 and r.lsp and r.lsp[0].split("|")[4] == jl_cpu(src, plat),
             "%s: rc %d, the language servers' env made with %r" % (plat, r.rc, r.lsp))
    r = provision(src, ready=stamp(src) + "\n", jl_stale=True)
    need(r.rc == 1 and "every run would compile it again" in r.err, "stale caches: rc %d, stderr %r" % (r.rc, r.err))
    need(r.ready_raw == stamp(src) + "\n\n", "stale caches: the stamp was written again: %r" % (r.ready_raw,))


# What run_suite.sh reads of its caller's env beyond HOME and PATH: the part (JNV_SUITE_PART, which each
# job of .github/workflows/ci.yml sets), whether it runs on a GitHub runner (GITHUB_ACTIONS), the runner's temp
# folder and the cache and logs folders. The
# harness of V10 and V15 starts from the caller's env without them, so the spec run inside a CI job of
# one part tests run_suite.sh as it is, not as that job's settings make it (V17).
RUN_SUITE_READS = ("JNV_SUITE_PART", "RUNNER_TEMP", "JNV_CI_CACHE", "JNV_CI_LOGS", "GITHUB_ACTIONS")


def run_suite_env(caller, **given):
    """`caller` (os.environ when None) without RUN_SUITE_READS, then `given`."""
    env = {k: v for k, v in (os.environ if caller is None else caller).items() if k not in RUN_SUITE_READS}
    env.update(given)
    return env


@check("V10", "run_suite.sh: a red suite fails the step and the suite's stderr reaches the log")
def v10(src, caller=None):
    d = tempfile.mkdtemp(prefix="ci-spec-runsuite-")
    try:
        put(os.path.join(d, RUN_SUITE), src(RUN_SUITE))
        put(os.path.join(d, CHECK_LOG), src(CHECK_LOG))
        with open(os.path.join(d, "green.log"), "w", encoding="utf-8") as f:
            f.write(green_log())
        env = run_suite_env(caller, JNV_CI_CACHE=os.path.join(d, "cache"), JNV_CI_LOGS=os.path.join(d, "logs"))
        # the R the language servers' env recorded (run_suite.sh puts its folder on a Linux PATH)
        put(os.path.join(d, "cache", "lsp", "r", "R"), "/opt/R/9.9.9/bin/R\n", 0o644)
        # xvfb-run, which a Linux run is started under (the first folder of the suite's PATH): it
        # notes that it ran and runs its command as it is, its stderr its own (the real one sends
        # the command's stderr to its stdout, which would hide a suite step that drops it)
        put(os.path.join(d, "cache", "nvim", "bin", "xvfb-run"),
            '#!/bin/sh\necho "$*" >> "$JNV_CI_LOGS/xvfb-run.log"\n[ "$1" != -a ] || shift\nexec "$@"\n')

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
        # what the suite is given: the language servers' env, the oldest Neovim, the Julia (and on Linux the R)
        rc, out, log = run('echo "given $JUPYNVIM_TEST_LSP_ENV|$JNV_NVIM_0115|$PATH"\nexit 0\n')
        c = os.path.join(d, "cache")
        given = re.search(r"^given (.*)$", log, re.M)
        need(given, "the suite printed nothing of what it was given: %r" % (log[-300:],))
        lsp, old, path = given.group(1).split("|", 2)
        need(lsp == c + "/lsp" and old == c + "/nvim-0.11.5/bin", "the suite was given %r and %r" % (lsp, old))
        parts = path.split(":")
        need(c + "/julia/bin" in parts, "the suite's PATH has no %s/julia/bin: %s" % (c, path))
        need((platform.system() == "Linux") == ("/opt/R/9.9.9/bin" in parts),
             "on %s the suite's PATH %s the recorded R's folder: %s"
             % (platform.system(), "lacks" if platform.system() == "Linux" else "has", path))
        xvfb = slurp(os.path.join(d, "logs", "xvfb-run.log"))
        need((platform.system() == "Linux") == xvfb.startswith("-a bash tests/run_all.sh"),
             "on %s the suite %s under xvfb-run -a: %r" % (platform.system(),
             "did not run" if platform.system() == "Linux" else "ran", xvfb))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("V15", "run_suite.sh with JNV_SUITE_PART=K/N: the suite gets the part, its log is suite-partK.log with run_all.sh's "
              "status in suite-partK.rc, and the part's own check decides the step")
def v15(src, caller=None):
    d = tempfile.mkdtemp(prefix="ci-spec-runsuite-")
    try:
        put(os.path.join(d, RUN_SUITE), src(RUN_SUITE))
        put(os.path.join(d, CHECK_LOG), src(CHECK_LOG))
        logs = os.path.join(d, "logs")
        env = run_suite_env(caller, JNV_CI_CACHE=os.path.join(d, "cache"), JNV_CI_LOGS=logs, JNV_SUITE_PART="2/2")
        put(os.path.join(d, "cache", "lsp", "r", "R"), "/opt/R/9.9.9/bin/R\n", 0o644)
        put(os.path.join(d, "cache", "nvim", "bin", "xvfb-run"), '#!/bin/sh\n[ "$1" != -a ] || shift\nexec "$@"\n')

        def run(log, tail):  # run_suite.sh against a run_all.sh that prints `log` and the part it was given, then `tail`
            with open(os.path.join(d, "part.log"), "w", encoding="utf-8") as f:
                f.write(log)
            put(os.path.join(d, "tests", "run_all.sh"),
                '#!/bin/sh\ncat "$(dirname "$0")/../part.log"\necho "given ${JNV_SUITE_PART-none}"\n' + tail)
            shutil.rmtree(logs, ignore_errors=True)
            p = subprocess.run(["bash", RUN_SUITE], cwd=d, env=env, capture_output=True, text=True, timeout=20)
            return p.returncode, p.stdout + p.stderr, sorted(os.listdir(logs)) if os.path.isdir(logs) else []

        rc, out, files = run(part_log(2), "exit 0\n")
        need(rc == 0 and out.strip().split("\n")[-1].startswith("part 2/2 of the suite ran whole: "),
             "a green part 2: rc %d, %s" % (rc, out[-300:]))
        need(files == ["suite-part2.log", "suite-part2.rc"], "the logs folder holds %r" % (files,))
        need(slurp(os.path.join(logs, "suite-part2.rc")) == "0\n", "the status kept is %r"
             % (slurp(os.path.join(logs, "suite-part2.rc")),))
        need("given 2/2" in slurp(os.path.join(logs, "suite-part2.log")), "the suite was not given JNV_SUITE_PART=2/2")
        rc, out, files = run(part_log(2), "exit 3\n")
        need(rc != 0 and slurp(os.path.join(logs, "suite-part2.rc")) == "3\n",
             "a part that exits 3: rc %d, kept %r" % (rc, slurp(os.path.join(logs, "suite-part2.rc"))))
        rc, out, files = run(part_log(2, ran=ran_of(2, drop=("widget_e2e",))), "exit 0\n")
        need(rc != 0 and "widget_e2e is in part 2/2's plan and did not run" in out,
             "a part that left out a section of its own: rc %d, %s" % (rc, out[-300:]))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("V19", "run_suite.sh on a GitHub runner (GITHUB_ACTIONS=true) gives the suite JNV_SUITE_RERUN=1, so a section "
              "that fails beside the others runs again alone; anywhere else none, a caller's own dropped")
def v19(src, caller=None):
    d = tempfile.mkdtemp(prefix="ci-spec-runsuite-")
    try:
        put(os.path.join(d, RUN_SUITE), src(RUN_SUITE))
        put(os.path.join(d, CHECK_LOG), src(CHECK_LOG))
        put(os.path.join(d, "green.log"), green_log(), 0o644)
        put(os.path.join(d, "cache", "lsp", "r", "R"), "/opt/R/9.9.9/bin/R\n", 0o644)
        put(os.path.join(d, "cache", "nvim", "bin", "xvfb-run"), '#!/bin/sh\n[ "$1" != -a ] || shift\nexec "$@"\n')
        put(os.path.join(d, "tests", "run_all.sh"),
            '#!/bin/sh\ncat "$(dirname "$0")/../green.log"\necho "rerun ${JNV_SUITE_RERUN-unset}"\n')
        for given, want in (({"GITHUB_ACTIONS": "true"}, "1"), ({}, "unset"), ({"GITHUB_ACTIONS": "false"}, "unset"),
                            ({"JNV_SUITE_RERUN": "1"}, "unset"), ({"GITHUB_ACTIONS": "true", "JNV_SUITE_RERUN": "0"}, "1")):
            env = run_suite_env(caller, JNV_CI_CACHE=os.path.join(d, "cache"), JNV_CI_LOGS=os.path.join(d, "logs"), **given)
            env.pop("JNV_SUITE_RERUN", None)
            env.update(given)
            p = subprocess.run(["bash", RUN_SUITE], cwd=d, env=env, capture_output=True, text=True, timeout=20)
            got = re.findall(r"^rerun (.*)$", slurp(os.path.join(d, "logs", "suite.log")), re.M)
            need(p.returncode == 0 and got == [want], "with %r the suite was given JNV_SUITE_RERUN %r, not %r (rc %d)"
                 % (given, got, want, p.returncode))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@check("V17", "V10 and V15 hold run inside a CI job of one part: the job's JNV_SUITE_PART, GITHUB_ACTIONS, RUNNER_TEMP, "
              "JNV_CI_CACHE and JNV_CI_LOGS do not reach the run_suite.sh they run, and those are all it reads")
def v17(src):
    d = tempfile.mkdtemp(prefix="ci-spec-jobenv-")
    try:
        job = dict(os.environ, JNV_SUITE_PART="1/2", GITHUB_ACTIONS="true", RUNNER_TEMP=os.path.join(d, "runner"),
                   JNV_CI_CACHE=os.path.join(d, "cache"), JNV_CI_LOGS=os.path.join(d, "logs"))
        for name, fn in (("V10", v10), ("V15", v15)):
            try:
                fn(src, caller=job)
            except Fail as e:
                raise Fail("%s in a job of part 1/2: %s" % (name, e))
            except OSError as e:  # the log it reads is not where the job's env put it
                raise Fail("%s in a job of part 1/2: %s: %s" % (name, type(e).__name__, e))
        left = sorted(os.listdir(d))
        need(left == [], "the job's own folders got files: %r" % (left,))
        # every variable run_suite.sh reads with a default or a test (${NAME:-...}, ${NAME-...}) is one the harness drops
        reads = set(re.findall(r"\$\{([A-Za-z_]\w*):?[-+=?]", src(RUN_SUITE)))
        need(reads <= set(RUN_SUITE_READS), "run_suite.sh reads %s, which the harness passes on from its caller"
             % ", ".join(sorted(reads - set(RUN_SUITE_READS))))
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ── mutations ──────────────────────────────────────────

def suite_rows_text(os_, n, jobs):
    """The text of ci.yml's include rows of system os_ in n parts at `jobs` sections at a time, as it writes them."""
    return "".join("          - os: %s\n            part: %d\n            parts: %d\n            jobs: %d\n" % (os_, k, n, jobs)
                   for k in range(1, n + 1))


SUITE_ROWS = {os_: suite_rows_text(os_, n, jobs) for os_, n, jobs in SUITE_SHAPE}
HASH = "-${{ hashFiles('tests/ci/environment.yml', 'tests/ci/provision.sh', 'tests/lib/lsp/provision.sh', 'tests/fixtures/lsp/**') }}"
MUTATIONS = (
    ("M1", "drop pull_request:", "W2", WORKFLOW, "  pull_request:\n", ""),
    ("M2", "push: gains branches: [main]", "W2", WORKFLOW, "  push:\n", "  push:\n    branches: [main]\n"),
    ("M3", "drop macos-15", ("W4", "W12"), WORKFLOW, SUITE_ROWS["macos-15"], ""),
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
     'python3 -I tests/ci/check_log.py "$LOG" "$rc"', "true"),
    ("M18", "SKIP lines no longer reported", ("L6", "L7"), CHECK_LOG, 'out.append("skipped: " + line)', "pass"),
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
     'export PATH="$C/nvim/bin:$C/tools-bin:$C/env/bin:', 'export PATH="$C/nvim/bin:$C/env/bin:$C/tools-bin:'),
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
     'export PATH="$C/nvim/bin:$C/tools-bin:', 'export PATH="$C/nvim/bin:$C/tools/bin:$C/tools-bin:'),
    ("M52", "a second command linked into tools-bin", "P4", PROVISION,
     '  ln -s ../tools/bin/node "$C/tools-bin/"\n',
     '  ln -s ../tools/bin/node "$C/tools-bin/"\n  ln -sf ../tools/bin/fc-match "$C/tools-bin/"\n'),
    ("M53", "--override-channels out of the tools create", "P4", PROVISION, " --override-channels $TOOLS", " $TOOLS"),
    ("M54", "the GIF probe line removed", "V6", PROVISION,
     '"$C/env/bin/python" -I "$ROOT/tests/lib/outputs/make_gif.py" "$C/probe.gif" 8 8 2 8 \\\n'
     '  || { echo "provision: tests/lib/outputs/make_gif.py cannot write a GIF with the kernel env" >&2; exit 1; }\n', ""),
    ("M55", "timeout-minutes: 120", "W4", WORKFLOW, "timeout-minutes: 180", "timeout-minutes: 120"),
    ("M56", "the first arm64 run's cap back to 9000", "W4", SHOWCASE,
     'run_container "$ARM" "$OUT/arm-1/part$k" 10800 ', 'run_container "$ARM" "$OUT/arm-1/part$k" 9000 '),
    # A retired runner label, in the workflow that runs the suite and in both places the release builds on macOS.
    ("M57", "ci.yml's matrix back to macos-14", "W9", WORKFLOW, "          - os: macos-15\n            part: 1\n",
     "          - os: macos-14\n            part: 1\n"),
    ("M58", "build-lib's arm64 macOS entry back to macos-14", "W9", RELEASE,
     "- os: macos-15\n            target: aarch64-apple-darwin\n            ext: dylib",
     "- os: macos-14\n            target: aarch64-apple-darwin\n            ext: dylib"),
    ("M59", "build-lib's x86_64 macOS entry back to macos-14", "W9", RELEASE,
     "- os: macos-15\n            target: x86_64-apple-darwin\n            ext: dylib",
     "- os: macos-14\n            target: x86_64-apple-darwin\n            ext: dylib"),
    # The suite step's own exit status and log, the downloads, and the showcase's images.
    ("M60", "the log check is given status 0, not the suite's", "V10", RUN_SUITE,
     '"$LOG" "$rc"', '"$LOG" 0'),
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
    # What the CI runners lack: the language servers' env, the oldest Neovim, image_linux's image,
    # and the one SKIP the macOS job cannot help.
    ("M79", "run_suite.sh no longer names the language servers' env", ("E5", "V10"), RUN_SUITE,
     ' JUPYNVIM_TEST_LSP_ENV="$C/lsp"', ""),
    ("M80", "run_suite.sh no longer names Neovim 0.11.5", ("E5", "V10"), RUN_SUITE,
     'export JNV_NVIM_0115="$C/nvim-0.11.5/bin" ', "export "),
    ("M81", "provision.sh pulls no image", ("E5", "V1"), PROVISION, 'docker pull -q "$LINUX_IMAGE" >/dev/null', "true"),
    ("M82", "image_linux.sh asks for macOS's image by its tag alone", "E5", "tests/container/outputs/image_linux.sh",
     "debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc}", "debian:bookworm-slim}"),
    ("M96", "image_linux.sh asks a Linux machine for an image provision.sh does not pull", "E5",
     "tests/container/outputs/image_linux.sh",
     "ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b}",
     "debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc}"),
    ("M83", "the pinned Julia off the suite's PATH", ("E5", "V10"), RUN_SUITE,
     '$C/env/bin:$C/julia/bin:$R_DIR$PATH', '$C/env/bin:$R_DIR$PATH'),
    ("M84", "check_log allows the no-docker SKIP on Linux too", ("L13", "E5"), CHECK_LOG,
     '    "Darwin": {\n', '    "Linux": {"SKIP image_linux: no docker": "x"},\n    "Darwin": {\n'),
    ("M85", "check_log allows the no-docker SKIP any number of times", "L14", CHECK_LOG,
     "if line in allowed and line not in seen:", "if line in allowed:"),
    ("M86", "the Neovim 0.11.5 download of Linux x86_64 unchecked", "P1", PROVISION,
     "NV_OLD_SHA=b2f91117be5b5ea39edd7297156dc2a4a8df4add6c95a90809a8df19e7ab6f52", "NV_OLD_SHA="),
    ("M87", "the language servers' env taken whatever Julia made it", "V13", PROVISION,
     'grep -qx "$want" "$C/lsp/versions.txt"', "true"),
    ("M88", "the cache key without the language servers' script", "W5", WORKFLOW, ", 'tests/lib/lsp/provision.sh'", ""),
    ("M89", "a rebuild keeps the language servers' env of the old pins", "V2", PROVISION,
     '"$C/uv" "$C/lsp" "$C/site"', '"$C/uv" "$C/site"'),
    ("M90", "the libraries the language servers' R packages load left out", "V3", PROVISION,
     '${r_deb:+"$r_deb"} $WEB_PACKAGES $R_SYSTEM_PACKAGES $LINUX_PACKAGES', '${r_deb:+"$r_deb"} $WEB_PACKAGES $LINUX_PACKAGES'),
    ("M93", "the web sections' packages left out", "V3", PROVISION,
     '${r_deb:+"$r_deb"} $WEB_PACKAGES $R_SYSTEM_PACKAGES', '${r_deb:+"$r_deb"} $R_SYSTEM_PACKAGES'),
    ("M94", "xvfb out of the web sections' packages", ("P2", "V3"), PROVISION, ' xvfb xauth ', ' xauth '),
    ("M95", "the user namespace limit lifted whatever it is", "V14", PROVISION,
     '    if [ "$userns" != 0 ]; then\n      sudo sysctl', '    if true; then\n      sudo sysctl'),
    ("M91", "a Mac's own R replaced", "P5", PROVISION,
     '  # A Mac\'s own R is never replaced: only a runner gets CRAN\'s installer.\n  if [ -n "$RUNNER" ]; then\n',
     '  # A Mac\'s own R is never replaced: only a runner gets CRAN\'s installer.\n  if true; then\n'),
    ("M123", "the leftovers saved with the cache", "V1", PROVISION, '"$C/lsp/uv-cache" "$C/lsp/home" "$C/lsp/cache" "$C/lsp/tmp"',
     '"$C/lsp/home" "$C/lsp/cache" "$C/lsp/tmp"'),
    ("M121", "a developer's Linux machine gets apt-get installs and its R", ("V16", "P6"), PROVISION,
     '  if [ -n "$RUNNER" ]; then\n    r_deb=""\n', '  if true; then\n    r_deb=""\n'),
    ("M122", "RUNNER set on any machine", "V16", PROVISION, '[ "${GITHUB_ACTIONS:-}" = true ] && RUNNER=1\n', "RUNNER=1\n"),
    ("M92", "R installed again though dpkg has it", "V3", PROVISION, '  dpkg -s "r-$R_VERSION" >/dev/null 2>&1 || r_missing=1\n',
     '  r_missing=1\n'),
    ("M97", "the sandbox's options on every engine", "D21", CONTAINER,
     'if [ "$ENGINE" = "Docker Desktop" ]; then', 'if true; then'),
    ("M98", "the sandbox's options on no engine", "D21", CONTAINER,
     '"${SANDBOX[@]+"${SANDBOX[@]}"}" \\\n', '\\\n'),
    # The suite in parts: the workflow's matrix and jobs, the split, the logs of the parts and their check.
    ("M99", "the part's log uploaded only when it failed", "W5", WORKFLOW,
     "        if: always()\n        uses: actions/upload-artifact@v7", "        if: failure()\n        uses: actions/upload-artifact@v7"),
    ("M100", "the job whole skipped when a part is red", ("W6", "W10"), WORKFLOW, "    needs: suite\n    if: always()\n", "    needs: suite\n"),
    ("M101", "the suite in one part on Linux", "W12", WORKFLOW, SUITE_ROWS["ubuntu-24.04"], suite_rows_text("ubuntu-24.04", 1, 2)),
    ("M102", "each job told it is a part of 3", ("W4", "W12"), WORKFLOW, "JNV_SUITE_PART: ${{ matrix.part }}/${{ matrix.parts }}",
     "JNV_SUITE_PART: ${{ matrix.part }}/3"),
    ("M103", "the job whole fetches the logs of a failed run", "W10", WORKFLOW,
     "pattern: part-log-${{ matrix.os }}-*", "pattern: suite-logs-${{ matrix.os }}-*"),
    ("M104", "the job whole on Linux alone", "W10", WORKFLOW,
     "    if: always()\n    runs-on: ${{ matrix.os }}\n", "    if: always()\n    runs-on: ubuntu-24.04\n"),
    ("M105", "the failed run's logs of both parts under one name", "W5", WORKFLOW,
     "name: suite-logs-${{ matrix.os }}-part${{ matrix.part }}", "name: suite-logs-${{ matrix.os }}"),
    ("M106", "a step left out of the split", "W11", RUN_ALL, 'jnv_sec_step "web timing" 515\n', ""),
    ("M107", "the build in one part only", "W11", RUN_ALL, 'jnv_sec_step "cargo build" every\n', 'jnv_sec_step "cargo build" 60\n'),
    ("M108", "the split puts each step and section in the last part", "W11", SECTIONS_LIB,
     'if [ "${_JP_COST[$k]}" -lt "${_JP_COST[$best]}" ]; then best="$k"; fi', 'best="$k"'),
    ("M109", "the showcase runs another number of parts", "W4", SHOWCASE, "\nPARTS=4\n", "\nPARTS=3\n"),
    ("M139", "the showcase's Linux containers run as many parts as macOS", "W4", SHOWCASE, "\nPARTS=4\n", "\nPARTS=8\n"),
    ("M110", "a part's log kept as suite.log", ("V15", "W10"), RUN_SUITE,
     '[ -z "$PART" ] || LOG="$L/suite-part${PART%%/*}.log"\n', ""),
    ("M111", "a part's status not kept", ("V15", "W10"), RUN_SUITE, '[ -z "$PART" ] || echo "$rc" > "${LOG%.log}.rc"\n', ""),
    ("M112", "the steps of a part not told the part", "D22", CONTAINER,
     '"${PART_ENV[@]+"${PART_ENV[@]}"}" "$C" bash', '"$C" bash'),
    ("M113", "the whole run's count of each step and section dropped", "L16", CHECK_LOG,
     "        if ran[name] != want:\n", "        if False:\n"),
    ("M114", "a REQUIRED section that passed in no part", "L20", CHECK_LOG,
     '            out.append("section did not pass: " + name)\n    return out\n', "            pass\n    return out\n"),
    ("M115", "the allowed SKIP once in each part, not in the run", "L21", CHECK_LOG,
     "    seen = set()\n    for text in texts:\n", "    for text in texts:\n        seen = set()\n"),
    ("M116", "a part's exit status not read", "L19", CHECK_LOG, "        out += status_problems(text, rc)\n",
     "        out += status_problems(text, 0)\n"),
    ("M117", "the parts' plans not compared", "L17", CHECK_LOG, "    if len(plans) > 1:\n", "    if False:\n"),
    ("M118", "a missing part not named", "L18", CHECK_LOG, '            out.append("part %d/%d has no log" % (k, n))\n',
     "            pass\n"),
    ("M119", "--dir takes every status as 0", "L19", CHECK_LOG, 'status_in(path[:-len(".log")] + ".rc")', "0"),
    ("M120", "a part's own sections not held to its plan", ("L16", "L22"), CHECK_LOG,
     "        if (p is None or p[0] == k) and ran[name] == 0:\n", "        if False:\n"),
    # The parts and the sections at a time on each system, the run again alone of a section that failed beside others on a
    # runner, and Julia's package caches for every CPU of the arch.
    ("M124", "macOS back in four parts", "W12", WORKFLOW, SUITE_ROWS["macos-15"], suite_rows_text("macos-15", 4, 1)),
    ("M125", "each job runs four sections at a time", ("W4", "W12", "D22"), WORKFLOW, "      JNV_JOBS: ${{ matrix.jobs }}\n",
     "      JNV_JOBS: 4\n"),
    # One section at a time on macOS in eight parts, two at a time on Linux in four, each job named for its part of N.
    ("M140", "macOS back to two sections at a time", "W12", WORKFLOW, SUITE_ROWS["macos-15"], suite_rows_text("macos-15", 8, 2)),
    ("M141", "Linux at one section at a time", ("W12", "D22"), WORKFLOW, SUITE_ROWS["ubuntu-24.04"],
     suite_rows_text("ubuntu-24.04", 4, 1)),
    ("M142", "every job named a part of 4", "W12", WORKFLOW, "part ${{ matrix.part }} of ${{ matrix.parts }}\n",
     "part ${{ matrix.part }} of 4\n"),
    ("M143", "container.sh's steps at macOS's one section at a time", "D22", CONTAINER, "\nJOBS=2\n", "\nJOBS=1\n"),
    ("M144", "a macOS part twice and its part 1 in none", "W12", WORKFLOW, "          - os: macos-15\n            part: 1\n",
     "          - os: macos-15\n            part: 2\n"),
    ("M126", "the steps of a part not told the job's JNV_JOBS", "D22", CONTAINER,
     ' -e "JNV_JOBS=$JOBS")\n', ")\n"),
    ("M127", "the FLAKY lines not listed", "L24", CHECK_LOG, "    fl = flaky(logs)\n", "    fl = []\n"),
    ("M128", "a FLAKY line read anywhere in a log", "L24", CHECK_LOG,
     "        for line in summary(text) or ():\n            m = FLAKY_LINE.match(line)\n",
     "        for line in text.split(\"\\n\"):\n            m = FLAKY_LINE.match(line)\n"),
    ("M129", "the run again alone asked for off a runner too", "V19", RUN_SUITE,
     '[ "${GITHUB_ACTIONS:-}" != true ] || export JNV_SUITE_RERUN=1\n', "export JNV_SUITE_RERUN=1\n"),
    ("M130", "the run again alone never asked for", "V19", RUN_SUITE,
     '[ "${GITHUB_ACTIONS:-}" != true ] || export JNV_SUITE_RERUN=1\n', ""),
    ("M131", "a caller's JNV_SUITE_RERUN kept off a runner", "V19", RUN_SUITE, "unset JNV_SUITE_RERUN\n", ""),
    ("M132", "Julia's package caches built for this machine's CPU alone", ("V1", "V18"), PROVISION,
     ' JULIA_CPU_TARGET="$JL_CPU" \\\n', " \\\n"),
    ("M133", "caches Julia would compile again let through", "V18", PROVISION,
     '"$C/lsp/julia/${jl_what% *}" "${jl_what#* }" || { rm -rf "$jl_load"; exit 1; }\n',
     '"$C/lsp/julia/${jl_what% *}" "${jl_what#* }" || true\n'),
    ("M134", "the Mac's caches for the M1 alone, with no generic code", "V18", PROVISION,
     "    JL_CPU='generic'\n", "    JL_CPU='apple-m1'\n"),
    ("M136", "Linux on ARM's caches for its own CPU", "V18", PROVISION,
     "    JL_CPU='generic;neoverse-n1,clone_all'\n", "    JL_CPU='native'\n"),
    ("M135", "the load check of Julia's caches given a CPU target", "V1", PROVISION,
     "  env -u JULIA_CPU_TARGET -u JULIA_PROJECT", '  env JULIA_CPU_TARGET="$JL_CPU" -u JULIA_PROJECT'),
    ("M137", "an executable with no result line taken as failed (no_stderr and worker_env, which have no test "
             "harness, run again and named FLAKY whenever any Rust test failed)", "L24c", CARGO_RERUN,
     'sec["crashed"] or sec["cargo_failed"]\n', 'sec["crashed"] or sec["cargo_failed"] or sec["result"] is None\n'),
    ("M138", "cargo's error line after a failed executable not read", "L24c", CARGO_RERUN,
     '            cur["cargo_failed"] = True\n', "            pass\n"),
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
