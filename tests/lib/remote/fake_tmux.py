#!/usr/bin/env python3
"""A stand-in for the tmux program, for specs of lua/jupynvim/notebook/image_tmux.lua.

usage: fake_tmux.py STATE_DIR tmux-arguments...

It answers the few commands the editor sends, from STATE_DIR/state.json, which a spec writes and changes
between steps (a scripted tmux):

  display-message -p -t TARGET FORMAT   the format with every #{name} replaced from state["format"]
  list-clients -t TARGET -F FORMAT      the format once for each of state["clients"] (a list of tables of
                                        format values)
  show-hooks [-g | -gw | -t SESSION] [HOOK]   the entries as tmux prints them (hook[N] command), and, for
                                        the global tables, the names of hooks with no entry; -g lists the hooks
                                        of a session and -gw those of a window (state["window_hooks"], tmux keeps
                                        them in a table of their own); state["no_gw"] makes -gw an error, as in
                                        a tmux before 3.2
  set-hook [-g] [-t SESSION] [-a | -u] HOOK[N] [COMMAND]   appends (-a), sets, or removes (-u) an entry;
                                        a hook that is not in state["hooks_known"] is an error, as in tmux

Commands joined by ";" (a word of its own) run in order and the first that fails ends the list with its
message on stderr and status 1, as tmux does. Every call is appended to STATE_DIR/calls.log (one JSON list of
its arguments, and a time), and state["fail"] (a string) makes every call fail with that message;
state["fail_cmds"] (a list of command names) makes each of those commands fail, the rest answer.
Entries are kept in STATE_DIR/hooks.json: {"-g": [...], SESSION: [...]}, each a list of [name, index, command].
"""
import json
import os
import re
import sys
import time


def load(d):
    with open(os.path.join(d, "state.json")) as fh:
        st = json.load(fh)
    # the hook tables are a file of their own: this program writes them, a spec writes the state, and neither
    # overwrites the other's
    try:
        with open(os.path.join(d, "hooks.json")) as fh:
            st["hooks"] = json.load(fh)
    except FileNotFoundError:
        st["hooks"] = {}
    if not isinstance(st["hooks"], dict):
        st["hooks"] = {}
    return st


def save(d, st):
    path = os.path.join(d, "hooks.json")
    with open(path + ".tmp", "w") as fh:
        json.dump(st.get("hooks", {}), fh)
    os.rename(path + ".tmp", path)


def expand(fmt, values):
    return re.sub(r"#\{([^}]*)\}", lambda m: str(values.get(m.group(1), "")), fmt)


class Fail(Exception):
    pass


def scope_of(args):
    """The table a hook command works on: "-g", or the session after -t."""
    if "-g" in args or "-gw" in args:
        return "-g"
    if "-t" in args:
        return args[args.index("-t") + 1]
    raise Fail("no scope")


def entries(st, scope):
    return st.setdefault("hooks", {}).setdefault(scope, [])


def run(st, cmd):
    name, args = cmd[0], cmd[1:]
    out = []
    if name in st.get("fail_cmds", []):
        raise Fail("%s failed (fail_cmds)" % name)
    if name == "display-message":
        fmt = [a for a in args if not a.startswith("-")][-1]
        out.append(expand(fmt, st.get("format", {})))
    elif name == "list-clients":
        fmt = args[args.index("-F") + 1]
        for client in st.get("clients", []):
            out.append(expand(fmt, client))
    elif name == "show-hooks":
        windows = "-gw" in args
        if windows and st.get("no_gw"):
            raise Fail("unknown flag -w")
        scope = scope_of(args)
        skip_target = args[args.index("-t") + 1] if "-t" in args else None
        want = [a for a in args if not a.startswith("-") and a != skip_target]
        known = st.get("hooks_known", [])
        wnames = set(st.get("window_hooks", []))
        listed = {}
        for hook, idx, command in entries(st, scope):
            if scope == "-g" and (hook in wnames) != windows:
                continue
            listed.setdefault(hook, []).append((idx, command))
        if scope == "-g":
            bare = {h for h in known if (h in wnames) == windows}
            names = sorted(set(listed) | bare)
        else:
            names = sorted(listed)
        for hook in names:
            if want and hook not in want:
                continue
            if hook in listed:
                for idx, command in sorted(listed[hook]):
                    out.append("%s[%d] %s" % (hook, idx, command))
            else:
                out.append(hook)
    elif name == "set-hook":
        scope = scope_of(args)
        words = []
        skip = False
        for i, a in enumerate(args):
            if skip:
                skip = False
            elif a == "-t":
                skip = True
            elif not a.startswith("-"):
                words.append(a)
        flags = [a for a in args if a.startswith("-") and a != "-t"]
        target = words[0]
        m = re.fullmatch(r"([A-Za-z-]+)(?:\[(\d+)\])?", target)
        hook, idx = m.group(1), m.group(2)
        if hook not in st.get("hooks_known", []):
            raise Fail("invalid option: %s" % hook)
        table = entries(st, scope)
        if "-u" in flags:
            if idx is None:
                table[:] = [e for e in table if e[0] != hook]
            else:
                before = len(table)
                table[:] = [e for e in table if not (e[0] == hook and e[1] == int(idx))]
                if len(table) == before:
                    raise Fail("unknown option: %s" % target)
        else:
            command = words[1]
            if "-a" in flags:
                used = [e[1] for e in table if e[0] == hook]
                idx = (max(used) + 1) if used else 0
            else:
                idx = int(idx or 0)
                table[:] = [e for e in table if not (e[0] == hook and e[1] == idx)]
            table.append([hook, int(idx), command])
    else:
        raise Fail("unknown command: %s" % name)
    return out


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: fake_tmux.py STATE_DIR args...\n")
        return 2
    d, args = argv[0], argv[1:]
    with open(os.path.join(d, "calls.log"), "a") as fh:
        fh.write(json.dumps({"t": time.time(), "args": args}) + "\n")
    st = load(d)
    delay = st.get("delay")
    if delay:
        time.sleep(float(delay))
    if st.get("fail"):
        sys.stderr.write(st["fail"] + "\n")
        return 1
    cmds, cur = [], []
    for a in args:
        if a == ";":
            cmds.append(cur)
            cur = []
        else:
            cur.append(a)
    cmds.append(cur)
    lines = []
    try:
        for cmd in cmds:
            if cmd:
                lines += run(st, cmd)
    except Fail as exc:
        save(d, st)
        sys.stdout.write("".join(l + "\n" for l in lines))
        sys.stderr.write(str(exc) + "\n")
        return 1
    save(d, st)
    sys.stdout.write("".join(l + "\n" for l in lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
