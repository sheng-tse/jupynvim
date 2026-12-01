#!/usr/bin/env python3
"""Did the suite in these logs really run, whole, on this machine?

    python3 -I tests/ci/check_log.py [--system NAME] LOG RC
    python3 -I tests/ci/check_log.py [--system NAME] LOG RC LOG RC ...
    python3 -I tests/ci/check_log.py [--system NAME] --dir DIR

A green exit status is not enough on CI: tests/lib/screen/tmux.sh and the screen tests
print SKIP and exit 0 when a tool or the build is missing, and the isolation
spec passes over its parser checks when there is no parser. No SKIP line of the
suite is allowed: tests/ci/provision.sh makes every tool the sections ask for.
The one exception is a line that cannot be helped on one system, named in
ALLOWED below with the reason, word for word: it is allowed there only, once,
and printed as allowed. A spec's own lower case skip goes to that spec's log
and is not read here. RC is run_all.sh's exit status. Prints each problem and
exits 1, or prints a last line that says how many sections passed and exits 0.
The rules are this machine's system's (platform.system()), or NAME's.

A suite in parts (tests/run_all.sh with JNV_SUITE_PART=K/N, a CI job for each
part) leaves a log for each part, whose summary ends with its PART line and the
plan: the part of every step and section of the whole suite ("in part J/N:
NAME", "in every part: NAME"). One such log alone is checked as that part: its
RESULTS line and status, its SKIP lines and parsers, and what it ran against its
plan (each step and section of its own part and of every part once, nothing
else). Several logs, or every suite-partK.log under DIR with the status
tests/ci/run_suite.sh wrote beside it (suite-partK.rc), are the parts of one
run: each part's own rules, parts 1 to N each with one log and the same plan,
every step and section of that plan run exactly once in the whole run (one of
every part once in each part), each REQUIRED section passing in one of the
parts, and an ALLOWED line at most once in the whole run. A log of the whole
suite (no PART line) alone is checked as it always was.

A measurement over its limit on a GitHub runner but within 3 times it prints a
REPORT line and passes (tests/lib/suite/machine_factor.lua, the runner rule):
every such line of the logs is printed after the problems, with the log it is
in, and none is a problem.

On a GitHub runner a section that failed beside the other sections runs once
more alone, and that run decides (tests/lib/suite/sections.sh, JNV_SUITE_RERUN):
a summary then holds "FLAKY: NAME failed beside other sections and passed
alone" (its PASS line is the verdict) or "FAIL: NAME failed beside other
sections and again alone" (beside its FAIL line, which is the verdict). Two
steps do the same for their own parts (tests/spec/web/web_engines.sh, each web
engine case: "FLAKY: web engine case NAME failed beside other cases and passed
alone"; tests/lib/suite/cargo_rerun.py, each Rust test: "FLAKY: cargo test
BINARY TEST failed beside other tests and passed alone"), their lines in the
summary too. Every FLAKY line of the summaries is printed after the REPORT
lines, with the log it is in, and none is a failure; RESULTS and the PASS and
FAIL lines count each section once, by its last run. With one section at a
time (the macOS jobs) a section that failed runs once more right away, and the
summary holds "FLAKY: NAME failed and passed when run again" or "FAIL: NAME
failed and again when run again", read the same way. A timed case of the
image measure that missed a limit runs once more there too
(tests/lib/outputs/im_tries.sh): each "FLAKY CASE:" line of a log is printed
after them, with its log, and none is a failure. Stdlib only.
"""
import collections
import os
import platform
import re
import sys

# One section of each kind the workflow promises to run, and every widget
# section: a run without one of these did not test what CI claims.
REQUIRED = (
    "cargo test", "backend integration", "lua e2e", "cell-ui spec", "frame layout",
    "widget protocol", "widget_spec", "widget_e2e", "widget screen",
)

# system (platform.system()) -> {the whole SKIP line: why it cannot be helped there}
ALLOWED = {
    "Darwin": {
        "SKIP image_linux: no docker":
            "GitHub's macOS runners cannot run docker; the Linux job runs tests/container/outputs/image_linux.sh",
    },
}

RESULTS = re.compile(r"^\s*RESULTS: (\d+) passed, (\d+) failed\s*$", re.M)
# the summary of a run in parts (tests/lib/suite/sections.sh, jnv_sec_plan_lines)
PART_LINE = re.compile(r"^\s*PART (\d+)/(\d+) of the suite\b")
IN_PART = re.compile(r"^\s*in part (\d+)/(\d+): (.+?)\s*$")
IN_EVERY = re.compile(r"^\s*in every part: (.+?)\s*$")
PASS_LINE = re.compile(r"^\s*PASS: (.+?)\s*$")
FAIL_LINE = re.compile(r"^\s*FAIL: (.+?) \(rc=\d+\)\s*$")
# the line of the runner rule (machine_factor.lua M.report and its kin), at the start of a line or after one word
# that tags a section's lines (fast_open_screen.sh's "lv-launch"); a line that only quotes the word is none
REPORT_LINE = re.compile(r"^\s*(?:[\w.-]+ )?(REPORT \S.*?: .+ over its limit .+, within \d+ times it on a GitHub runner: "
                         r"reported, not failed)\s*$", re.M)
# the cells perfclock prints its verdict at the end of its own figure line instead (PC.report in
# tests/lib/cells/perfclock.lua): "NAME: cpu X (p50, ...), limit Y  REPORTED: over its limit, within 3 times it
# on a GitHub runner"
REPORTED_LINE = re.compile(r"^\s*(\S.*?:.*  REPORTED: over its limit, within \d+ times it on a GitHub runner)\s*$", re.M)
# a section that failed beside the others on a runner and passed when it ran again alone (jnv_sec_rerun_lines), or a web
# engine case or a Rust test of a step that did (beside other cases, other tests), read in a summary alone: a spec's own
# output may quote it
FLAKY_LINE = re.compile(r"^\s*(FLAKY: .+? (?:failed beside other (sections|cases|tests) and passed alone|failed and passed when run again))\s*$")


def status_problems(text, rc):
    """The exit status and the RESULTS line of a log."""
    out = []
    if rc != 0:
        out.append("run_all.sh exited " + str(rc))
    results = RESULTS.findall(text)
    if len(results) != 1:
        out.append("no single RESULTS line")
    elif results[0][1] != "0":
        out.append(results[0][1] + " sections failed")
    return out


def skip_problems(texts, system=None):
    """The SKIP lines of the logs `texts` of one run, each ALLOWED line of `system` allowed once in all of them."""
    allowed = ALLOWED.get(platform.system() if system is None else system, {})
    out = []
    seen = set()
    for text in texts:
        for line in re.findall(r"^\s*SKIP\b.*$", text, re.M):
            line = line.strip()
            if line in allowed and line not in seen:
                seen.add(line)
                continue
            out.append("skipped: " + line)
    return out


def parsers_problems(text):
    # Whole lines (the header's "parsers:  none", tests/spec/suite/isolation_spec.sh's
    # "-- parsers: none"): the log also holds specs' own output, which may
    # quote these words.
    if re.search(r"^\s*(?:-- )?parsers:\s+none\s*$", text, re.M):
        return ["the suite ran with no treesitter parsers"]
    return []


def problems(text, rc, system=None):
    """What is wrong with the log `text` of a run that exited `rc`, on `system` (this one's by default)."""
    out = status_problems(text, rc)
    passed = set(re.findall(r"^\s*PASS: (.+?)\s*$", text, re.M))
    for name in REQUIRED:
        if name not in passed:
            out.append("section did not pass: " + name)
    out += skip_problems([text], system)
    out += parsers_problems(text)
    return out


def allowed_seen(text, system=None):
    """The ALLOWED lines of `system` that are in `text`, with their reasons."""
    allowed = ALLOWED.get(platform.system() if system is None else system, {})
    lines = {l.strip() for l in re.findall(r"^\s*SKIP\b.*$", text, re.M)}
    return [(l, why) for l, why in sorted(allowed.items()) if l in lines]


def summary(text):
    """The lines of the summary of a log: those after its one RESULTS line up to the line of = that
    closes it. None when the log has no single RESULTS line."""
    lines = text.split("\n")
    at = [i for i, line in enumerate(lines) if RESULTS.match(line)]
    if len(at) != 1:
        return None
    out = []
    for line in lines[at[0] + 1:]:
        if re.match(r"^\s*=+\s*$", line):
            break
        out.append(line)
    return out


def read_part(text):
    """What the summary of a log says: {"part": (K, N) or None, "plan": [((J, N) or None for every part, NAME)],
    "ran": [("PASS" or "FAIL", NAME)], "bad": [what does not add up]}."""
    got = {"part": None, "plan": [], "ran": [], "bad": []}
    lines = summary(text)
    if lines is None:
        return got
    parts = []
    for line in lines:
        m = PART_LINE.match(line)
        if m:
            parts.append((int(m.group(1)), int(m.group(2))))
            continue
        m = IN_PART.match(line)
        if m:
            got["plan"].append(((int(m.group(1)), int(m.group(2))), m.group(3)))
            continue
        m = IN_EVERY.match(line)
        if m:
            got["plan"].append((None, m.group(1)))
            continue
        m = FAIL_LINE.match(line)
        if m:
            got["ran"].append(("FAIL", m.group(1)))
            continue
        m = PASS_LINE.match(line)
        if m:
            got["ran"].append(("PASS", m.group(1)))
    if len(parts) > 1:
        got["bad"].append("%d PART lines in its summary" % len(parts))
    if parts:
        got["part"] = parts[0]
    return got


def part_problems(text, rc):
    """What is wrong with the log `text` of part K of N (its PART line says which) that exited `rc` (None:
    no status was kept), the rules of that part alone: its status and RESULTS line, its parsers, and what
    it ran against its plan. Its SKIP lines are the caller's, who knows the logs of the whole run."""
    out = []
    if rc is None:
        out.append("no exit status of run_all.sh was kept")
        out += status_problems(text, 0)
    else:
        out += status_problems(text, rc)
    out += parsers_problems(text)
    got = read_part(text)
    out += got["bad"]
    if got["part"] is None:
        out.append("no PART line: this is no log of a part of the suite (JNV_SUITE_PART)")
        return out
    k, n = got["part"]
    if not 1 <= k <= n:
        out.append("PART %d/%d is no part" % (k, n))
        return out
    if not got["plan"]:
        out.append("part %d/%d gives no plan of the whole suite" % (k, n))
    names = collections.Counter(name for _, name in got["plan"])
    for name in sorted(x for x, c in names.items() if c > 1):
        out.append("%s is in the plan %d times" % (name, names[name]))
    where = {}
    for p, name in got["plan"]:
        if p is not None and (p[1] != n or not 1 <= p[0] <= p[1]):
            out.append("the plan puts %s in part %d/%d, which is no part of %d" % (name, p[0], p[1], n))
        where.setdefault(name, p)
    ran = collections.Counter(name for _, name in got["ran"])
    for name, p in where.items():
        if (p is None or p[0] == k) and ran[name] == 0:
            out.append("%s is in part %d/%d's plan and did not run" % (name, k, n))
    for name in sorted(ran):
        if ran[name] > 1:
            out.append("%s ran %d times in part %d/%d" % (name, ran[name], k, n))
        if name not in where:
            out.append("%s ran in part %d/%d and is in no part of the plan" % (name, k, n))
        elif where[name] is not None and where[name][0] != k:
            out.append("%s ran in part %d/%d and the plan puts it in part %d/%d" % ((name, k, n) + where[name]))
    results = RESULTS.findall(text)
    if len(results) == 1:
        passed = sum(1 for s, _ in got["ran"] if s == "PASS")
        failed = len(got["ran"]) - passed
        if (passed, failed) != (int(results[0][0]), int(results[0][1])):
            out.append("its summary lists %d passed and %d failed, its RESULTS line %s and %s"
                       % ((passed, failed) + results[0]))
    return out


def run_problems(logs, system=None):
    """What is wrong with the logs of the parts of one run: `logs` is a list of (label, text, rc)."""
    if not logs:
        return ["no log of a part of the suite"]
    out = []
    parts = []
    for label, text, rc in logs:
        out += ["%s: %s" % (label, p) for p in part_problems(text, rc)]
        parts.append((label, read_part(text)))
    out += skip_problems([text for _, text, _ in logs], system)
    if any(got["part"] is None for _, got in parts):
        return out
    ns = sorted({got["part"][1] for _, got in parts})
    if len(ns) != 1:
        return out + ["the logs are parts of runs in %s parts, not of one run" % " and ".join(map(str, ns))]
    n = ns[0]
    of = collections.defaultdict(list)
    for label, got in parts:
        of[got["part"][0]].append(label)
    for k in range(1, n + 1):
        if not of[k]:
            out.append("part %d/%d has no log" % (k, n))
        elif len(of[k]) > 1:
            out.append("part %d/%d has %d logs: %s" % (k, n, len(of[k]), ", ".join(of[k])))
    plans = collections.OrderedDict()
    for label, got in parts:
        plans.setdefault(tuple(got["plan"]), []).append(label)
    if len(plans) > 1:
        out.append("the parts give %d plans of the whole suite, not one: %s"
                   % (len(plans), "; ".join(", ".join(v) for v in plans.values())))
        return out
    plan = parts[0][1]["plan"]
    ran = collections.Counter(name for _, got in parts for _, name in got["ran"])
    for p, name in plan:
        want = n if p is None else 1
        if ran[name] != want:
            out.append("%s ran %d times in the run, not %d (%s)"
                       % (name, ran[name], want, "every part" if p is None else "part %d/%d" % p))
    passed = {name for _, got in parts for s, name in got["ran"] if s == "PASS"}
    for name in REQUIRED:
        if name not in passed:
            out.append("section did not pass: " + name)
    return out


def reports(logs):
    """The REPORT lines of `logs` (a list of (label, text, rc)) as (label, line), each once a log, in order."""
    out = []
    for label, text, _rc in logs:
        found = [(m.start(), m.group(1)) for rx in (REPORT_LINE, REPORTED_LINE) for m in rx.finditer(text)]
        for _at, line in sorted(found):
            if (label, line) not in out:
                out.append((label, line))
    return out


def flaky(logs):
    """The FLAKY lines of the summaries of `logs` (a list of (label, text, rc)) as (label, line), in order."""
    out = []
    for label, text, _rc in logs:
        for line in summary(text) or ():
            m = FLAKY_LINE.match(line)
            if m:
                out.append((label, m.group(1)))
    return out


# a case of tests/spec/outputs/image_measure.sh that missed a limit on a quiet host and met it when run once more on a
# GitHub runner (tests/lib/outputs/im_tries.sh), anywhere in a log
CASE_FLAKY = re.compile(r"^\s*(FLAKY CASE: \S.*? missed a limit on a quiet host and met it when run again \(GitHub runner\))\s*$", re.M)


def case_flaky(logs):
    """The FLAKY CASE lines of `logs` (a list of (label, text, rc)) as (label, line), in order."""
    return [(label, m.group(1)) for label, text, _rc in logs for m in CASE_FLAKY.finditer(text)]


def flaky_counts(fl):
    """The count lines of the FLAKY lines `fl` ((label, line) as flaky gives them), one per kind in the order
    sections, cases, tests: "1 section failed beside other sections and passed alone: flaky, not failed (...)"."""
    out = []
    for kind in ("sections", "cases", "tests"):
        n = sum(1 for _where, line in fl if FLAKY_LINE.match(line).group(2) == kind)
        if n:
            one = {"sections": "section", "cases": "web engine case", "tests": "Rust test"}[kind]
            out.append("%d %s%s failed beside other %s and passed alone: flaky, not failed (the FLAKY lines above)"
                       % (n, one, "" if n == 1 else "s", kind))
    # one section at a time (the macOS runner): a failed section ran again right away
    n = sum(1 for _where, line in fl if FLAKY_LINE.match(line).group(2) is None)
    if n:
        out.append("%d section%s failed and passed when run again: flaky, not failed (the FLAKY lines above)"
                   % (n, "" if n == 1 else "s"))
    return out


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def status_in(path):
    """The exit status run_suite.sh kept in `path` (one line of digits), or None."""
    try:
        line = read(path).split("\n")[0].strip()
    except OSError:
        return None
    return int(line) if line.isdigit() else None


def logs_in(top):
    """(label, text, rc) for every suite-partK.log under `top`, its status from suite-partK.rc beside it."""
    found = []
    for d, dirs, files in os.walk(top):
        dirs.sort()
        for f in sorted(files):
            if re.match(r"^suite-part[0-9]+\.log$", f):
                path = os.path.join(d, f)
                found.append((os.path.relpath(path, top), read(path), status_in(path[:-len(".log")] + ".rc")))
    return found


def main(argv):
    args = argv[1:]
    system = None
    if args[:1] == ["--system"] and len(args) >= 2:
        system, args = args[1], args[2:]
    if len(args) == 2 and args[0] == "--dir":
        logs = logs_in(args[1])
        if not logs:
            print("FAIL no suite-partK.log under " + args[1])
            return 1
        several = True
    elif len(args) >= 2 and len(args) % 2 == 0 and all(re.match(r"^-?[0-9]+$", rc) for rc in args[1::2]):
        logs = [(args[i], read(args[i]), int(args[i + 1])) for i in range(0, len(args), 2)]
        several = len(logs) > 1
    else:
        print(__doc__)
        return 2
    label, text, rc = logs[0]
    part = read_part(text)["part"]
    if several:
        found = run_problems(logs, system)
    elif part is None:
        found = problems(text, rc, system)
    else:
        found = part_problems(text, rc) + skip_problems([text], system)
    for p in found:
        print("FAIL " + p)
    seen = reports(logs)
    for where, line in seen:
        print("%s: %s" % (where, line))
    if seen:
        print("%d measurement%s over %s limit on the runner, within 3 times it: reported, not failed (the REPORT lines above)"
              % (len(seen), "" if len(seen) == 1 else "s", "its" if len(seen) == 1 else "their"))
    fl = flaky(logs)
    for where, line in fl:
        print("%s: %s" % (where, line))
    for line in flaky_counts(fl):
        print(line)
    cf = case_flaky(logs)
    for where, line in cf:
        print("%s: %s" % (where, line))
    if cf:
        print("%d timed case%s missed a limit and met it when run again: flaky, not failed (the FLAKY CASE lines above)"
              % (len(cf), "" if len(cf) == 1 else "s"))
    if found:
        return 1
    name = platform.system() if system is None else system
    for line, why in allowed_seen("\n".join(t for _, t, _ in logs), system):
        print("allowed on %s: %s (%s)" % (name, line, why))
    results = [RESULTS.search(t).group(0).strip() for _, t, _ in logs]
    if several:
        n = read_part(text)["part"][1]
        each = sorted((read_part(t)["part"][0], r) for (_, t, _), r in zip(logs, results))
        print("the suite ran whole in %d parts: %s" % (n, "; ".join("%s (part %d/%d)" % (r, k, n) for k, r in each)))
    elif part is None:
        print("the suite ran whole: " + results[0])
    else:
        print("part %d/%d of the suite ran whole: %s (the whole run is checked with every part's log)"
              % (part + (results[0],)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
