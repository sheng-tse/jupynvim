#!/usr/bin/env python3
"""Did the suite in this log really run, whole, on this machine?

    python3 -I tests/ci/check_log.py LOG RC

A green exit status is not enough on CI: tests/lib/screen/tmux.sh and the screen tests
print SKIP and exit 0 when a tool or the build is missing, and the isolation
spec passes over its parser checks when there is no parser. No SKIP line of the
suite is allowed: tests/ci/provision.sh makes every tool the sections ask for. A
spec's own lower case skip goes to that spec's log and is not read here. RC is
run_all.sh's exit status. Prints each problem and exits 1, or prints a last
line that says how many sections passed and exits 0. Stdlib only.
"""
import re
import sys

# One section of each kind the workflow promises to run, and every widget
# section: a run without one of these did not test what CI claims.
REQUIRED = (
    "cargo test", "backend integration", "lua e2e", "cell-ui spec", "frame layout",
    "widget protocol", "widget_spec", "widget_e2e", "widget screen",
)


def problems(text, rc):
    out = []
    if rc != 0:
        out.append("run_all.sh exited " + str(rc))
    results = re.findall(r"^\s*RESULTS: (\d+) passed, (\d+) failed\s*$", text, re.M)
    if len(results) != 1:
        out.append("no single RESULTS line")
    elif results[0][1] != "0":
        out.append(results[0][1] + " sections failed")
    passed = set(re.findall(r"^\s*PASS: (.+?)\s*$", text, re.M))
    for name in REQUIRED:
        if name not in passed:
            out.append("section did not pass: " + name)
    for line in re.findall(r"^\s*SKIP\b.*$", text, re.M):
        out.append("skipped: " + line.strip())
    # Whole lines (the header's "parsers:  none", tests/spec/suite/isolation_spec.sh's
    # "-- parsers: none"): the log also holds specs' own output, which may
    # quote these words.
    if re.search(r"^\s*(?:-- )?parsers:\s+none\s*$", text, re.M):
        out.append("the suite ran with no treesitter parsers")
    return out


def main(argv):
    if len(argv) != 3:
        print(__doc__)
        return 2
    with open(argv[1], encoding="utf-8", errors="replace") as f:
        text = f.read()
    found = problems(text, int(argv[2]))
    for p in found:
        print("FAIL " + p)
    if found:
        return 1
    print("the suite ran whole: " + re.search(r"RESULTS: \d+ passed, 0 failed", text).group(0))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
