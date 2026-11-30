#!/usr/bin/env python3
"""The suite's cargo test on a GitHub runner: a failed test runs once more alone, and that run decides.

    python3 -I tests/lib/suite/cargo_rerun.py cargo test --release --workspace --exclude jupynvim-web

tests/run_all.sh runs it, from core/, in place of its plain cargo test when JNV_SUITE_RERUN=1 (tests/ci/run_suite.sh
gives that on a GitHub runner, and nothing else does); anywhere else the step is the plain cargo test, unchanged.

The command runs with --no-fail-fast (every test executable runs, so every failure is known) and its whole output is
kept; its last 20 lines are printed, as the plain step prints them. Each test executable that failed then runs once
more, from its package's directory as cargo runs it, with its failed tests alone (--exact NAMES, --test-threads=1: one
test at a time, nothing beside it), or whole with --test-threads=1 when it failed without naming a test (it ended on a
signal); its last 40 lines are printed. Each failed test gets one line, in this output and in the file
$JNV_STEP_RERUNS names (the suite's summary prints them, tests/lib/suite/sections.sh jnv_sec_rerun_lines):

    FLAKY: cargo test BINARY TEST failed beside other tests and passed alone
    FAIL: cargo test BINARY TEST failed beside other tests and again alone

(BINARY is the executable's name without cargo's hash: jupynvim_core, image_perf; with no TEST for a whole
executable). The exit status is 0 when the command passed, or when every executable that failed was run again and
passed; else the command's own status (a build that failed, a doc test that failed: nothing to run again).
tests/ci/check_log.py lists the FLAKY lines of a run's summaries and counts none as a failure. Stdlib only.
"""
import json
import os
import re
import subprocess
import sys
import tempfile

RUNNING = re.compile(r"^\s+Running (.+?) \((.+)\)\s*$")
DOCTESTS = re.compile(r"^\s+Doc-tests \S+\s*$")
FAILED_TEST = re.compile(r"^test (\S.*?) \.\.\. FAILED\s*$")
RESULT = re.compile(r"^test result: (ok|FAILED)\.")
CRASHED = re.compile(r"process didn't exit successfully: `(.+?)`")
# cargo's own line after each executable that failed (--no-fail-fast); an executable without the test harness
# (harness = false: no_stderr, worker_env) prints no "test result:" line, so only this line says it failed
CARGO_FAILED = re.compile(r"^error: (?:test|doctest) failed, to rerun pass ")
# with --no-fail-fast cargo ends with a list of the targets that failed ("error: 1 target failed:" then
# "    `-p libjupynvim --test palette_rules`"); a target that died without a test line is named only there
TARGETS_FAILED = re.compile(r"^error: \d+ targets? failed:\s*$")
TARGET = re.compile(r"^\s+`(-p \S+ (?:--test \S+|--lib|--bin \S+|--doc))`\s*$")
# what is shown of the first run besides its tail: the lines that say what failed
SAYS = re.compile(r"panicked at|\.\.\. FAILED|^error|^failures:|process didn't exit successfully")
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
TAIL, RERUN_TAIL = 20, 40


def failed_targets(text):
    """The cargo target arguments cargo's closing list names, in order: ["-p libjupynvim --test palette_rules"]."""
    out, inside = [], False
    for line in text.split("\n"):
        if TARGETS_FAILED.match(line):
            inside = True
            continue
        if inside:
            m = TARGET.match(line)
            if not m:
                inside = False
                continue
            if m.group(1) not in out:
                out.append(m.group(1))
    return out


def sections(text):
    """The test executables of a cargo test output, in order: [{"path", "failed": [names], "result": ok, FAILED or
    None, "crashed": bool, "cargo_failed": bool}]; a doc test section has "path" None."""
    out, cur = [], None
    for line in text.split("\n"):
        m = RUNNING.match(line)
        if m:
            cur = {"path": m.group(2), "failed": [], "result": None, "crashed": False, "cargo_failed": False}
            out.append(cur)
            continue
        if DOCTESTS.match(line):
            cur = {"path": None, "failed": [], "result": None, "crashed": False, "cargo_failed": False}
            out.append(cur)
            continue
        if cur is None:
            continue
        m = FAILED_TEST.match(line)
        if m and m.group(1) not in cur["failed"]:
            cur["failed"].append(m.group(1))
            continue
        m = RESULT.match(line)
        if m:
            cur["result"] = m.group(1)
            continue
        if CARGO_FAILED.match(line):
            cur["cargo_failed"] = True
            continue
        if CRASHED.search(line):
            cur["crashed"] = True
    return out


def failed(sec):
    """Did this executable fail? Not "no result line": an executable without the test harness never prints one."""
    return bool(sec["failed"]) or sec["result"] == "FAILED" or sec["crashed"] or sec["cargo_failed"]


def binary_name(path):
    """jupynvim_core from target/release/deps/jupynvim_core-0b1c2d3e4f5a6b7c."""
    base = os.path.basename(path)
    return re.sub(r"-[0-9a-f]{16}$", "", base)


def package_dirs(cmd):
    """{realpath of a test executable: its package's directory}, from the same command with --no-run and cargo's JSON
    messages (nothing is built that the run did not build)."""
    no_run = list(cmd) + ["--no-run", "--message-format=json"]
    try:
        p = subprocess.run(no_run, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=1800)
    except (OSError, subprocess.SubprocessError):
        return {}
    out = {}
    for line in p.stdout.split("\n"):
        try:
            m = json.loads(line)
        except ValueError:
            continue
        if m.get("reason") == "compiler-artifact" and m.get("executable") and m.get("profile", {}).get("test"):
            out[os.path.realpath(m["executable"])] = os.path.dirname(m["manifest_path"])
    return out


def tail(text, n):
    lines = text.rstrip("\n").split("\n")
    return "\n".join(lines[-n:])


def main(argv):
    cmd = argv[1:]
    if not cmd:
        print("usage: cargo_rerun.py cargo test ARGS...", file=sys.stderr)
        return 2
    run_cmd = cmd + ["--no-fail-fast"]
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as fh:
        rc = subprocess.run(run_cmd, stdout=fh, stderr=subprocess.STDOUT).returncode
        fh.seek(0)
        # cargo colors its own lines on a runner (CARGO_TERM_COLOR=always): "\x1b[1m\x1b[92m     Running\x1b[0m"
        # matched no pattern, so no failed executable was found and nothing ran again
        text = ANSI.sub("", fh.read())
    print(tail(text, TAIL), flush=True)
    if rc == 0:
        return 0
    says = [line for line in text.split("\n") if SAYS.search(line)]
    if says:
        print("run_all: cargo test: what failed:\n" + "\n".join(says[:60]), flush=True)
    secs = [s for s in sections(text) if failed(s)]
    named = {binary_name(s["path"]) for s in secs if s["path"]}
    # targets cargo names as failed that no executable's own output did (a crash with no test line)
    left = [t for t in failed_targets(text) if not (t.split()[-2] == "--test" and t.split()[-1] in named)]
    if any(s["path"] is None for s in secs) or any(t.endswith("--doc") for t in left) or (not secs and not left):
        # a build that failed, or a doc test: nothing that runs again alone
        return rc
    dirs = package_dirs(cmd)
    lines, ok = [], True
    for sec in secs:
        exe = os.path.realpath(sec["path"])
        name = binary_name(sec["path"])
        whole = not sec["failed"]
        args = [exe] + ([] if whole else ["--exact"] + sec["failed"]) + ["--test-threads=1"]
        cwd = dirs.get(exe)
        what = "the whole executable" if whole else "%d test(s): %s" % (len(sec["failed"]), ", ".join(sec["failed"]))
        print("run_all: cargo test: %s is run again alone (--test-threads=1), %s, failed beside other tests"
              % (name, what), flush=True)
        if cwd is None:
            print("run_all: cargo test: no package directory for %s (cargo test --no-run named no such executable)" % exe)
            ok = False
            for t in sec["failed"] or [""]:
                lines.append("FAIL: cargo test %s%s failed beside other tests and again alone" % (name, " " + t if t else ""))
            continue
        env = dict(os.environ, CARGO_MANIFEST_DIR=cwd)
        try:
            p = subprocess.run(args, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                               errors="replace", timeout=1800)
            again_rc, again = p.returncode, ANSI.sub("", p.stdout or "")
        except subprocess.TimeoutExpired as e:
            again_rc, again = 124, (e.stdout or "") if isinstance(e.stdout, str) else ""
        print(tail(again, RERUN_TAIL), flush=True)
        # a run that ended with its result line names what failed in it; one that did not (a signal) passed nothing
        ended = bool(re.search(r"^test result: ", again, re.M))
        still = set(failed_names(again))
        for t in sec["failed"] or [""]:
            passed = again_rc == 0 or (bool(t) and ended and t not in still)
            label = "%s%s" % (name, " " + t if t else "")
            if passed:
                lines.append("FLAKY: cargo test %s failed beside other tests and passed alone" % label)
            else:
                ok = False
                lines.append("FAIL: cargo test %s failed beside other tests and again alone" % label)
    base = [a for a in cmd if a not in ("--workspace", "--no-fail-fast")]
    base = [a for i, a in enumerate(base) if a != "--exclude" and (i == 0 or base[i - 1] != "--exclude")]
    for t in left:
        args = base + t.split() + ["--", "--test-threads=1"]
        print("run_all: cargo test: %s is run again alone (--test-threads=1): cargo named it failed" % t, flush=True)
        try:
            p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
                               timeout=1800)
            again_rc, again = p.returncode, ANSI.sub("", p.stdout or "")
        except subprocess.TimeoutExpired:
            again_rc, again = 124, ""
        print(tail(again, RERUN_TAIL), flush=True)
        if again_rc == 0:
            lines.append("FLAKY: cargo test %s failed beside other tests and passed alone" % t)
        else:
            ok = False
            lines.append("FAIL: cargo test %s failed beside other tests and again alone" % t)
    for line in lines:
        print(line)
    path = os.environ.get("JNV_STEP_RERUNS", "")
    if path:
        try:
            with open(path, "a", encoding="utf-8") as out:
                out.write("".join(line + "\n" for line in lines))
        except OSError as e:
            print("run_all: cargo test: could not write %s: %s" % (path, e))
    return 0 if ok else rc


def failed_names(text):
    """The names of the tests a test executable's own output says failed."""
    return [m.group(1) for m in (FAILED_TEST.match(line) for line in text.split("\n")) if m]


if __name__ == "__main__":
    sys.exit(main(sys.argv))
