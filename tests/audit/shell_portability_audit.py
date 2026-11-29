#!/usr/bin/env python3
"""Shell portability audit: the tree's shell scripts against the oldest shells the suite meets.

    python3 -I tests/audit/shell_portability_audit.py [REPO]
    python3 -I tests/audit/shell_portability_audit.py --self-test

The suite also runs where /bin/bash is bash 3.2 (macOS, the GitHub runner macos-15 too: run_all.sh starts
each section with the bash on PATH, and there that is /bin/bash) and where /bin/sh is dash (Debian, Ubuntu).
A script a newer bash reads fine can fail there before it runs a single case:

  S1 parse  every shell script git lists (a *.sh or *.bash file, or a file whose first line is a sh or bash
            #! line) parses (-n) with /bin/bash when that is a bash before 4, and a script whose #! line
            names sh also parses with dash. bash 3.2 reads the quotes of a here-document inside a command
            substitution, so an apostrophe in such a body leaves the whole script unparsed ("unexpected EOF
            while looking for matching"). A shell the machine does not have is skipped with a note line
  S2 plain  no plain array expansion: under set -u a bash before 4.4 calls an empty array unbound, so
            "${a[@]}" and "${a[*]}" stop the script ("a[@]: unbound variable"). Every ${a[@]} and ${a[*]}
            closed at once is written in its guarded form, ${a[@]+"${a[@]}"} or ${a[*]+"${a[*]}"}
            (a "${a[*]}" of its own keeps its quotes: "${a[*]+"${a[*]}"}"), which is the same expansion
            for an array with elements and gives what bash 4.4 gives for an empty one. Counts (${#a[@]}),
            elements (${a[i]}) and the other forms (${a[@]:1}, ${a[@]#x}, ${!a[@]}) are not plain. The
            rule holds on every line but a whole-line comment, inside $( ), quotes and here-documents
            alike, with no exceptions: it reads no flow, so it never has to guess whether an array can
            be empty

The rules run on a made-up tree first, so the audit cannot pass by having gone blind (S1 there with the
shells the machine has); --self-test stops there. Every violation prints as `RULE path[:line]: text`; the
last line is `ALL SHELL PORTABILITY AUDIT CHECKS PASSED` (exit 0) or `N SHELL PORTABILITY VIOLATIONS`
(exit 1). Exit 2 is a usage error. REPO defaults to the folder two above this file's folder; the files are
the ones tests/audit/layout_audit.py lists (git's list, or the .gitignore files' where there is no git).
"""
import concurrent.futures
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SHEBANG = re.compile(rb"#!\s*(?:/usr/bin/env\s+(?:-S\s+)?)?(?:/usr/local/bin/|/usr/bin/|/bin/)?(bash|sh)(?:\s|$)")
NAME = r"[A-Za-z_][A-Za-z0-9_]*"
PLAIN = re.compile(r"\$\{(" + NAME + r")\[([@*])\]\}")
GUARDED = re.compile(r"\$\{(" + NAME + r")\[([@*])\]\+\"\$\{\1\[\2\]\}\"\}")
TIMEOUT = 120


def _layout_audit():
    spec = importlib.util.spec_from_file_location("layout_audit", os.path.join(HERE, "layout_audit.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _run(cmd, cwd=None):
    env = {k: v for k, v in os.environ.items() if k not in ("BASH_ENV", "ENV")}
    try:
        r = subprocess.run(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError) as e:
        return None, f"{type(e).__name__}: {e}"
    return r.returncode, (r.stdout + r.stderr).decode("utf-8", "replace")


def find_shells():
    """The old shells of this machine, {"bash3": (path, version), "dash": (path, "dash")}, and notes on the missing."""
    shells, notes = {}, []
    if os.access("/bin/bash", os.X_OK):
        rc, out = _run(["/bin/bash", "-c", 'echo "${BASH_VERSINFO[0]} ${BASH_VERSION}"'])
        major, _, version = (out or "").strip().partition(" ")
        if rc == 0 and major.isdigit() and int(major) < 4:
            shells["bash3"] = ("/bin/bash", "bash " + version)
        else:
            notes.append(f"no bash before 4 here (/bin/bash is {version or 'unreadable'}): S1 does not parse with one")
    else:
        notes.append("no /bin/bash here: S1 does not parse with a bash before 4")
    dash = next((p for p in ("/bin/dash", "/usr/bin/dash") if os.access(p, os.X_OK)), None) or shutil.which("dash")
    if dash:
        shells["dash"] = (dash, "dash")
    else:
        notes.append("no dash here: S1 does not parse the sh scripts with it")
    return shells, notes


def shell_kind(root, rel):
    """'sh' or 'bash' for a shell script, None for any other file."""
    try:
        with open(os.path.join(root, rel), "rb") as fh:
            head = fh.read(256)
    except OSError:
        return None
    if head.startswith(b"#!"):
        m = SHEBANG.match(head.split(b"\n", 1)[0])
        return m.group(1).decode() if m else None  # None: a #! line of another interpreter
    # a sourced helper has no #! line; the suite's are bash (# shellcheck shell=bash)
    return "bash" if rel.endswith((".sh", ".bash")) else None


def parse_check(root, scripts, shells):
    """S1: [(rule, path, line, text)] for each script a shell of the machine cannot parse."""
    jobs = []
    for rel, kind in scripts:
        if "bash3" in shells:
            jobs.append((rel, shells["bash3"]))
        if kind == "sh" and "dash" in shells:
            jobs.append((rel, shells["dash"]))

    def one(job):
        rel, (path, label) = job
        rc, text = _run([path, "-n", rel], cwd=root)
        if rc == 0:
            return None
        first = " | ".join(l.strip() for l in (text or "").strip().splitlines()[:2]) or f"exit {rc}"
        return ("S1", rel, None, f"does not parse with {path} ({label}): {first}")

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        return [v for v in pool.map(one, jobs) if v]


def plain_check(root, scripts):
    """S2: [(rule, path, line, text)] for each plain ${a[@]} or ${a[*]} outside a whole-line comment."""
    out = []
    for rel, _ in scripts:
        try:
            with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as fh:
                lines = fh.read().split("\n")
        except OSError:
            continue
        for n, line in enumerate(lines, 1):
            if line.lstrip().startswith("#"):
                continue
            for m in PLAIN.finditer(GUARDED.sub("", line)):
                x = m.group(1) + "[" + m.group(2) + "]"
                out.append(("S2", rel, n, f"${{{x}}} is unbound under set -u in a bash before 4.4 when "
                                          f"{m.group(1)} is empty: write ${{{x}+\"${{{x}}}\"}}"))
    return out


def audit_files(root, files, shells):
    scripts = [(rel, kind) for rel in files for kind in [shell_kind(root, rel)] if kind]
    return parse_check(root, scripts, shells) + plain_check(root, scripts), len(scripts)


def _fmt(v):
    rule, rel, line, text = v
    return f"{rule} {rel}{'' if line is None else ':' + str(line)}: {text}"


def _lines(*lines):
    return "\n".join(lines) + "\n"


# The made-up tree: each file with the violations it must give, as (rule, line, shell) (shell for S1: the
# key of find_shells that must find it).
SELF_TEST_TREE = {
    "a/heredoc.sh": (_lines("#!/usr/bin/env bash",
                            "x=\"$(cat <<'EOF'",
                            "the next cell's picture",
                            "EOF",
                            ")\"",
                            'echo "$x"'),
                     [("S1", None, "bash3")]),
    "a/fine.sh": (_lines("#!/usr/bin/env bash",
                         "x=\"$(cat <<'EOF'",
                         "a body with no quote",
                         "EOF",
                         ')"'),
                  []),
    "a/posix.sh": (_lines("#!/bin/sh", "a=(1 2)"), [("S1", None, "dash")]),
    "a/posix_ok.sh": (_lines("#!/bin/sh", "set -u", '[ -n "${1:-}" ] && echo "$1"'), []),
    "b/plain.sh": (_lines('#!/usr/bin/env bash',
                          'set -u',
                          'a=(x)',
                          'f "${a[@]}"',                                         # 4
                          'f "${a[*]}"',                                         # 5
                          'echo "runs: ${a[*]} done"',                           # 6: inside a string
                          'x="$(f "${a[@]}")"',                                  # 7: inside $( )
                          'f ${a[@]}',                                           # 8: unquoted
                          'f ${a[@]+"${a[@]}"} "${a[*]+"${a[*]}"}" "x ${a[*]+"${a[*]}"} y"',
                          'x="$(f ${a[@]+"${a[@]}"})"',
                          'f "${#a[@]}" "${a[0]}" "${a[$i]}" "${a[@]:1}" "${a[@]#x}" "${!a[@]}"',
                          '  # f "${a[@]}" in a comment',
                          'f one \\',
                          '  "${a[@]}" \\',                                      # 14: a continued line
                          '  ${a[@]+"${a[@]}"}',
                          'f ${a[@]+"${b[@]}"}',                                 # 16: the guard of another array
                          'f ${a[@]-"${a[@]}"}',                                 # 17: - is no guard
                          "holds 'eval me' 'f \"${a[@]}\"'",                     # 18: in a string to be run
                          "cat > s.sh <<'SH'",
                          'f "${a[@]}"',                                         # 20: in a script written out
                          'SH'),
                   [("S2", n, None) for n in (4, 5, 6, 7, 8, 14, 16, 17, 18, 20)]),
    "b/noext": (_lines("#!/usr/bin/env bash", "z=(x)", 'echo "${z[@]}"'), [("S2", 3, None)]),
    "b/lib.sh": (_lines("# shellcheck shell=bash", "y=(x)", 'echo "${y[@]}"'), [("S2", 3, None)]),
    "b/posix_arr.sh": (_lines("#!/bin/sh", 'y=""', 'echo "${y[@]}"'), [("S2", 3, None)]),
    "c/notes.txt": ('y=()\necho "${y[@]}"\n', []),
    "c/tool.py": ("#!/usr/bin/env python3\nprint('${y[@]}')\n", []),
}
SELF_TEST_KINDS = {"a/heredoc.sh": "bash", "a/fine.sh": "bash", "a/posix.sh": "sh", "a/posix_ok.sh": "sh",
                   "b/plain.sh": "bash", "b/noext": "bash", "b/lib.sh": "bash", "b/posix_arr.sh": "sh",
                   "c/notes.txt": None, "c/tool.py": None}


def self_test(shells):
    """The rules on the made-up tree, as violation lines of their own when one is wrong."""
    bad = []
    with tempfile.TemporaryDirectory(prefix="shell_portability_audit.") as root:
        for rel, (text, _) in SELF_TEST_TREE.items():
            os.makedirs(os.path.join(root, os.path.dirname(rel)), exist_ok=True)
            with open(os.path.join(root, rel), "w", encoding="utf-8") as fh:
                fh.write(text)
        kinds = {rel: shell_kind(root, rel) for rel in SELF_TEST_TREE}
        if kinds != SELF_TEST_KINDS:
            bad.append(f"SELF-TEST shell kinds: got {kinds}, want {SELF_TEST_KINDS}")
        got, _ = audit_files(root, sorted(SELF_TEST_TREE), shells)

    def order(v):
        return v[0], v[1], -1 if v[2] is None else v[2]

    want = sorted([(rule, rel, line) for rel, (_, vs) in SELF_TEST_TREE.items()
                   for rule, line, shell in vs if shell is None or shell in shells], key=order)
    got_keys = sorted(((rule, rel, line) for rule, rel, line, _ in got), key=order)
    if got_keys != want:
        bad.append(f"SELF-TEST violations on the made-up tree: missing {[v for v in want if v not in got_keys]}, "
                   f"extra {[v for v in got_keys if v not in want]}")
        bad += ["SELF-TEST   " + _fmt(v) for v in got]
    for rule, rel, line, text in got:
        if rule == "S1" and "unexpected" not in text.lower() and "syntax error" not in text.lower():
            bad.append(f"SELF-TEST {rel}: the S1 line does not carry the shell's own error: {text}")
    return bad


def audit(repo, shells):
    files = _layout_audit().list_files(repo)
    got, n = audit_files(repo, files, shells)
    return [_fmt(v) for v in got], n


def main(argv):
    args = argv[1:]
    sys.stdout.reconfigure(errors="backslashreplace")
    self_only = args == ["--self-test"]
    if not self_only and (len(args) > 1 or (args and args[0].startswith("-"))):
        print("usage: shell_portability_audit.py [REPO] | --self-test", file=sys.stderr)
        return 2
    repo = os.path.abspath(args[0]) if args and not self_only else os.path.dirname(os.path.dirname(HERE))
    if not self_only and not os.path.isdir(os.path.join(repo, "tests")):
        print(f"shell portability audit: no tests/ under {repo}", file=sys.stderr)
        return 2
    shells, notes = find_shells()
    for note in notes:
        print("note: " + note)
    print("shells: " + (", ".join(f"{p} ({label})" for p, label in shells.values()) or "none of the old ones"))
    lines = self_test(shells)
    if not self_only:
        found, n = audit(repo, shells)
        print(f"{n} shell scripts")
        lines += found
    for line in lines:
        print(line)
    if lines:
        print(f"{len(lines)} SHELL PORTABILITY VIOLATIONS")
        return 1
    print("ALL SHELL PORTABILITY AUDIT CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
