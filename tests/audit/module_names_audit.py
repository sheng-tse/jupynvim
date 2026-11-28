#!/usr/bin/env python3
"""Module names audit: a name of the plugin's module table is defined in one file.

    python3 -I tests/audit/module_names_audit.py [REPO]
    python3 -I tests/audit/module_names_audit.py --self-test

lua/jupynvim/init.lua builds the module table M and hands it to the modules it
installs, `require("jupynvim.backend.connect").install(M)` and the like; each
of them writes its functions onto that one table, so `require("jupynvim").x`
reaches them all. Two files that define the same name do not clash anywhere a
file is read: whichever installs last silently replaces the other, and every
caller of the one that lost gets the other's arguments. This audit finds those
names. It reads init.lua's `require("<module>").install(M)` lines, so a module
added later is checked without a change here, and takes the files init.lua and
each installed module.

A definition of a name `n` of M is, in any of those files:
  function M.n(                                   at any indent
  M.n = function                                  at any indent
  M.n = <name>                                    where <name> is a function the file defines
  M.n = <anything>                                at the start of a line (the module's own
                                                  level, not a state assignment inside a function)
Comments and long strings are not read. The audit fails naming every name
defined in two files, each with its file, line and form. It is static and
takes a few milliseconds; the rules run on made-up trees first, so it can
never pass by having gone blind. REPO defaults to the folder two above this
file's folder. The last line is `ALL MODULE NAMES AUDIT CHECKS PASSED` (exit 0)
or `N MODULE NAME VIOLATIONS` (exit 1); exit 2 is a usage error.
"""
import os
import re
import sys
import tempfile

INIT = "lua/jupynvim/init.lua"
INSTALL = re.compile(r'require\(\s*["\']([A-Za-z0-9_.]+)["\']\s*\)\s*\.\s*install\(\s*M\s*\)')
FUNC_DEF = re.compile(r"^\s*function\s+M\.([A-Za-z_]\w*)\s*\(")
FUNC_VAL = re.compile(r"^\s*M\.([A-Za-z_]\w*)\s*=\s*function\b")
ALIAS = re.compile(r"^\s*M\.([A-Za-z_]\w*)\s*=\s*([A-Za-z_]\w*)\s*$")
TOP = re.compile(r"^M\.([A-Za-z_]\w*)\s*=[^=]")
LOCAL_FUNC = re.compile(r"^\s*(?:local\s+)?function\s+([A-Za-z_]\w*)\s*\(")
LOCAL_VAL = re.compile(r"^\s*(?:local\s+)?([A-Za-z_]\w*)\s*=\s*function\b")


LONG_OPEN = re.compile(r"\[(=*)\[")


def strip(text):
    """The Lua source with comments and the contents of strings blanked (newlines kept, so
    line numbers hold). A character class such as "[[0-?]" inside a quoted string is no
    long bracket, which is why this reads quotes, comments and long brackets in order."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            m = LONG_OPEN.match(text, i + 2)
            if m:
                end = text.find("]" + m.group(1) + "]", m.end())
                j = n if end < 0 else end + len(m.group(1)) + 2
            else:
                j = text.find("\n", i)
                j = n if j < 0 else j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
        elif c == "[" and LONG_OPEN.match(text, i):
            m = LONG_OPEN.match(text, i)
            end = text.find("]" + m.group(1) + "]", m.end())
            j = n if end < 0 else end + len(m.group(1)) + 2
        else:
            out.append(c)
            i += 1
            continue
        out.append("".join("\n" if ch == "\n" else " " for ch in text[i:j]))
        i = j
    return "".join(out)


def code_lines(text):
    return strip(text).split("\n")


def installed_files(root):
    """init.lua and every module it installs onto M, as paths relative to root."""
    init = os.path.join(root, INIT)
    if not os.path.isfile(init):
        raise SystemExit("module names audit: %s not found" % init)
    with open(init, encoding="utf-8") as fh:
        raw = fh.read()
    files = [INIT]
    # the module name sits inside quotes, which strip() blanks, so each call is found in
    # the raw text and kept when its `require` is code (not in a comment or a string)
    code = strip(raw)
    for m in INSTALL.finditer(raw):
        if code[m.start():m.start() + 7] != "require":
            continue
        mod = m.group(1)
        rel = "lua/" + mod.replace(".", "/")
        for cand in (rel + ".lua", rel + "/init.lua"):
            if os.path.isfile(os.path.join(root, cand)):
                if cand not in files:
                    files.append(cand)
                break
        else:
            raise SystemExit("module names audit: init.lua installs %s, which is no file" % mod)
    return files


def definitions(root, files):
    """name -> list of (file, line, form)."""
    found = {}
    for rel in files:
        with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as fh:
            lines = code_lines(fh.read())
        local_funcs = set()
        for line in lines:
            m = LOCAL_FUNC.match(line) or LOCAL_VAL.match(line)
            if m:
                local_funcs.add(m.group(1))
        for n, line in enumerate(lines, 1):
            m = FUNC_DEF.match(line)
            if m:
                found.setdefault(m.group(1), []).append((rel, n, "function M.%s(" % m.group(1)))
                continue
            m = FUNC_VAL.match(line)
            if m:
                found.setdefault(m.group(1), []).append((rel, n, "M.%s = function" % m.group(1)))
                continue
            m = ALIAS.match(line)
            if m and m.group(2) in local_funcs:
                found.setdefault(m.group(1), []).append((rel, n, "M.%s = %s (a function of the file)" % (m.group(1), m.group(2))))
                continue
            m = TOP.match(line)
            if m:
                found.setdefault(m.group(1), []).append((rel, n, "M.%s = ... at the module's level" % m.group(1)))
    return found


def violations(root):
    found = definitions(root, installed_files(root))
    out = []
    for name in sorted(found):
        defs = found[name]
        if len({d[0] for d in defs}) > 1:
            out.append((name, defs))
    return out


def report(root):
    bad = violations(root)
    for name, defs in bad:
        print("DUP %s is defined in %d files:" % (name, len({d[0] for d in defs})))
        for rel, n, form in defs:
            print("      %s:%d  %s" % (rel, n, form))
    return len(bad)


def write(root, rel, text):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(text)


INIT_TEXT = '''local M = {}
function M.own() end
require("jupynvim.backend.a").install(M)
-- require("jupynvim.backend.never").install(M)
require("jupynvim.backend.b").install(M)
return M
'''


def made_up(files):
    """A made-up tree: init.lua as INIT_TEXT and the given modules."""
    tmp = tempfile.TemporaryDirectory(prefix="jnv-names-audit-")
    write(tmp.name, INIT, INIT_TEXT)
    for rel, text in files.items():
        write(tmp.name, rel, text)
    return tmp


def self_test():
    cases = [
        ("clean: each name once", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.one() end\nM.two = {}\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nfunction M.three() end\nend\nreturn B\n",
        }, []),
        ("a function and a function in two modules", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.dup(x) end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nM.dup = function(y) end\nend\nreturn B\n",
        }, ["dup"]),
        ("a function and a table", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.forms(a, b) end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nM.forms = {\n  x = 1,\n}\nend\nreturn B\n",
        }, ["forms"]),
        ("init.lua and a module", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.own(x) end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nend\nreturn B\n",
        }, ["own"]),
        ("a state assignment inside a function is no definition", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.start()\n  M.client = 1\nend\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nfunction M.other()\n  M.client = 2\n  M.client = nil\nend\nend\nreturn B\n",
        }, []),
        ("comments, long strings and an installed-in-a-comment module are not read", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.real() end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\n-- function M.real() end\nlocal s = [[\nfunction M.real() end\nM.real = 1\n]]\n--[==[ M.real = function() end ]==]\nend\nreturn B\n",
            "lua/jupynvim/backend/never.lua": "function M.real() end\n",
        }, []),
        ("an alias of a function of the file, indented, and a function elsewhere", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.k() end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nlocal function k() end\n  M.k = k\nend\nreturn B\n",
        }, ["k"]),
        ("an alias of something that is no function of the file is no definition", {
            "lua/jupynvim/backend/a.lua": "local A = {}\nfunction A.install(M)\nfunction M.k() end\nend\nreturn A\n",
            "lua/jupynvim/backend/b.lua": "local B = {}\nfunction B.install(M)\nlocal shared = {}\n  M.k = shared\nend\nreturn B\n",
        }, []),
    ]
    failed = 0
    for title, files, want in cases:
        with made_up(files) as tmp:
            got = [name for name, _ in violations(tmp)]
        ok = got == want
        print("%s self-test: %s (found %s)" % ("ok  " if ok else "FAIL", title, got or "nothing"))
        failed += 0 if ok else 1
    return failed


def main(argv):
    args = argv[1:]
    if args == ["--self-test"]:
        return 1 if self_test() else 0
    if len(args) > 1 or (args and args[0].startswith("-")):
        print(__doc__.split("\n\n")[0])
        return 2
    root = os.path.abspath(args[0]) if args else os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    if self_test():
        print("MODULE NAMES AUDIT SELF-TEST FAILED")
        return 1
    bad = report(root)
    if bad:
        print("%d MODULE NAME VIOLATIONS" % bad)
        return 1
    print("ALL MODULE NAMES AUDIT CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
