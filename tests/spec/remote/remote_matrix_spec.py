#!/usr/bin/env python3
"""What tests/container/remote/remote_matrix.sh keeps true without a container (the matrix itself needs docker, a
cross-built library and the network, so it is a release check): its case list, its exit when docker is not usable,
tests/lib/remote/ssh_tee.py, and every check of tests/lib/remote/matrix_check.py on streams, recordings and captures the
spec makes itself, each passing a right input and failing a wrong one (a check that cannot tell is no check). Run with the
harness python (numpy, Pillow with raqm, fontTools: tests/lib/vkitty/python.sh), with -I.

    python3 -I tests/spec/remote/remote_matrix_spec.py
"""
import base64
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MATRIX = os.path.join(REPO, "tests", "container", "remote", "remote_matrix.sh")
TEE = os.path.join(REPO, "tests", "lib", "remote", "ssh_tee.py")
CHECK = os.path.join(REPO, "tests", "lib", "remote", "matrix_check.py")
sys.path.insert(0, os.path.join(REPO, "tests", "lib"))

FAILS = []
TMP = tempfile.mkdtemp(prefix="remote-matrix-spec-")


def ok(what):
    print("ok %s" % what)


def bad(what):
    FAILS.append(what)
    print("FAIL %s" % what)


def check(cond, what):
    if cond:
        ok(what)
    else:
        bad(what)


def run(argv, **kw):
    kw.setdefault("stdout", subprocess.PIPE)
    kw.setdefault("stderr", subprocess.PIPE)
    kw.setdefault("timeout", 120)
    return subprocess.run(argv, **kw)


def matrix_check(*args):
    p = run([sys.executable, "-I", "-B", CHECK] + [str(a) for a in args])
    return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")


def passes(what, *args):
    rc, out, err = matrix_check(*args)
    check(rc == 0 and out.rstrip().endswith("ok " + args[0]), "%s (rc %d %s)" % (what, rc, err.strip()[:200]))


def fails(what, needle, *args):
    rc, out, err = matrix_check(*args)
    check(rc == 1 and needle in err, "%s (rc %d, stderr: %s)" % (what, rc, err.strip()[:200]))


# ---------------------------------------------------------------- the script ---

def spec_script():
    p = run(["bash", "-n", MATRIX])
    check(p.returncode == 0, "remote_matrix.sh parses (%s)" % p.stderr.decode()[:200])
    p = run(["bash", MATRIX, "--list"])
    lines = [ln.split("\t") for ln in p.stdout.decode().splitlines() if ln.strip()]
    names = [ln[0] for ln in lines]
    check(p.returncode == 0 and names == ["screens", "ssh_nvim", "remote_mode", "mosh", "hosts", "rows"],
          "--list names the six cases in their order: %s" % names)
    rows = " ".join(ln[1] for ln in lines if len(ln) > 1)
    for want in ("RM-01", "RM-02", "RM-03", "RM-04", "RM-05", "RM-06", "RM-07", "RM-08", "RM-11", "RM-12", "LB-02"):
        check(want in rows.split(), "--list: a case decides %s" % want)
    # no docker usable: one line, exit 2, and nothing else runs (a docker that says it is not running)
    fake = os.path.join(TMP, "fakebin")
    os.makedirs(fake)
    with open(os.path.join(fake, "docker"), "w") as fh:
        fh.write("#!/bin/sh\necho 'Cannot connect to the Docker daemon' >&2\nexit 1\n")
    os.chmod(os.path.join(fake, "docker"), 0o755)
    env = dict(os.environ, PATH=fake + os.pathsep + os.environ.get("PATH", ""))
    p = run(["bash", MATRIX], env=env)
    out = p.stdout.decode().strip().splitlines()
    check(p.returncode == 2 and len(out) == 1 and "docker" in out[0], "no docker: exit 2 and one line (rc %d: %s)" % (p.returncode, out))
    p = run(["bash", MATRIX, "nonesuch"], env=env)
    check(p.returncode == 2, "an unknown case name is a usage error (rc %d)" % p.returncode)


# ------------------------------------------------------------------ ssh_tee ---

def spec_tee():
    d = os.path.join(TMP, "tee")
    os.makedirs(d)
    fin, fout, fst = (os.path.join(d, n) for n in ("in", "out", "status"))
    payload = bytes(range(256)) * 4000       # 1 MB of every byte value, more than a pipe holds
    p = run([sys.executable, "-I", TEE, "--in", fin, "--out", fout, "--status", fst, "--", "sh", "-c", "cat; printf end; exit 7"],
            input=payload)
    check(p.returncode == 7, "ssh_tee exits with the command's status (rc %d)" % p.returncode)
    check(p.stdout == payload + b"end", "ssh_tee passes the command's output through, byte for byte")
    check(open(fin, "rb").read() == payload, "ssh_tee --in holds what the editor sent")
    check(open(fout, "rb").read() == payload + b"end", "ssh_tee --out holds what the command wrote")
    check(open(fst).read() == "exit 7\n", "ssh_tee --status says how the command ended")
    p = run([sys.executable, "-I", TEE, "--in", fin, "--out", fout, "--", "sh", "-c", "kill -9 $$"])
    check(p.returncode == 137, "ssh_tee exits 128 + n when a signal ended the command (rc %d)" % p.returncode)
    p = run([sys.executable, "-I", TEE, "--in", fin, "--out", fout, "--", os.path.join(d, "no-such-command")])
    check(p.returncode == 127, "ssh_tee exits 127 for a command that cannot start (rc %d)" % p.returncode)
    # a stop signal reaches the command (the editor stopping its job stops ssh)
    proc = subprocess.Popen([sys.executable, "-I", TEE, "--in", fin, "--out", fout, "--", "sh", "-c", "echo up; exec sleep 30"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    proc.stdout.readline()
    proc.send_signal(signal.SIGTERM)
    try:
        rc = proc.wait(timeout=20)
    except subprocess.TimeoutExpired:
        proc.kill()
        rc = None
    check(rc == 143, "SIGTERM to ssh_tee ends the command with it (rc %s)" % rc)


# ----------------------------------------------------------------- msgpack ---

def pack(o):
    if o is None:
        return b"\xc0"
    if o is True:
        return b"\xc3"
    if o is False:
        return b"\xc2"
    if isinstance(o, int):
        if 0 <= o <= 0x7f:
            return bytes([o])
        if -32 <= o < 0:
            return struct.pack("b", o)
        return b"\xce" + struct.pack(">I", o) if o >= 0 else b"\xd2" + struct.pack(">i", o)
    if isinstance(o, str):
        b = o.encode()
        return b"\xdb" + struct.pack(">I", len(b)) + b
    if isinstance(o, bytes):
        return b"\xc6" + struct.pack(">I", len(o)) + o
    if isinstance(o, list):
        return b"\xdd" + struct.pack(">I", len(o)) + b"".join(pack(x) for x in o)
    if isinstance(o, dict):
        return b"\xdf" + struct.pack(">I", len(o)) + b"".join(pack(k) + pack(v) for k, v in o.items())
    raise TypeError(o)


def png(path, w, h, seed):
    """A PNG with enough variation that its decoded pixels have no long runs."""
    from PIL import Image
    import random
    rnd = random.Random(seed)
    im = Image.new("RGBA", (w, h))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256), 255) for _ in range(w * h)])
    im.save(path)
    return open(path, "rb").read()


def spec_rpc():
    d = os.path.join(TMP, "rpc")
    os.makedirs(d)
    pa, pb = os.path.join(d, "a.png"), os.path.join(d, "b.png")
    raw_a, raw_b = png(pa, 40, 30, 1), png(pb, 50, 20, 2)
    b64a, b64b = base64.b64encode(raw_a).decode(), base64.b64encode(raw_b).decode()
    req = pack([0, 1, "open", ["/home/u/nb.ipynb"]]) + pack([2, "stop", []])

    def reply(*pics):
        cells = [{"outputs": [{"data": {"image/png": p}}]} for p in pics]
        return pack([1, 1, None, {"cells": cells}])

    def write(name, data_in, data_out):
        a, b = os.path.join(d, name + "_in"), os.path.join(d, name + "_out")
        open(a, "wb").write(data_in)
        open(b, "wb").write(data_out)
        return a, b

    a, b = write("good", req, reply(b64a, b64b))
    passes("rpc: a stream with each picture once, no escape, no kitty_ method passes", "rpc", a, b, pa, pb)
    a, b = write("twice", req, reply(b64a, b64a, b64b))
    fails("rpc: a picture's encoded bytes crossing twice fail", "crossed the link 2 times", "rpc", a, b, pa, pb)
    a, b = write("esc", req, reply(b64a, b64b) + b"\x1b_Ga=q,i=1;\x1b\\")
    fails("rpc: a Kitty graphics escape in the backend's stream fails", "Kitty graphics escapes", "rpc", a, b, pa, pb)
    a, b = write("esc_in", req + b"\x1b_Gm=1;AAAA\x1b\\", reply(b64a, b64b))
    fails("rpc: a Kitty graphics escape in the editor's stream fails", "Kitty graphics escapes", "rpc", a, b, pa, pb)
    a, b = write("kitty", req + pack([2, "kitty_upload", [1]]), reply(b64a, b64b))
    fails("rpc: a kitty_ method fails", "kitty_upload", "rpc", a, b, pa, pb)
    a, b = write("place", req + pack([2, "kitty_place", [{"id": 1}]]), reply(b64a, b64b))
    fails("rpc: kitty_place, which places an image, fails", "kitty_place", "rpc", a, b, pa, pb)
    # the editor does tell a backend on another host not to write to a terminal it cannot reach: no image in that call
    a, b = write("attach_remote", req + pack([0, 2, "kitty_attach", [{"remote": True}]]), reply(b64a, b64b))
    passes("rpc: kitty_attach {remote = true}, which carries no image, passes", "rpc", a, b, pa, pb)
    a, b = write("attach_tty", req + pack([0, 2, "kitty_attach", [{"tty": "/dev/tty"}]]), reply(b64a, b64b))
    fails("rpc: kitty_attach with a tty (the backend would write to a terminal) fails", "kitty_attach", "rpc", a, b, pa, pb)
    pixels = open(pa, "rb").read()
    from PIL import Image
    px = Image.open(pa).convert("RGBA").tobytes()
    a, b = write("pixels", req, reply(b64a, b64b) + pack([2, "pixels", [px]]))
    fails("rpc: decoded pixels crossing the link fail", "decoded pixels", "rpc", a, b, pa, pb)
    a, b = write("empty", b"", reply(b64a, b64b))
    fails("rpc: an empty direction (nothing recorded) fails", "nothing was recorded", "rpc", a, b, pa, pb)
    # a stream cut inside its last message (the editor was stopped) still passes
    a, b = write("cut", req, reply(b64a, b64b)[:-1000])
    rc, out, err = matrix_check("rpc", a, b, pa)
    check(rc in (0, 1) and "Traceback" not in err, "rpc: a stream cut inside a message does not crash the check (rc %d)" % rc)


# ----------------------------------------------------------------- queries ---

def spec_queries():
    from vkitty.recording import RecordingWriter
    meta = {"cols": 20, "rows": 4, "cell": [13, 33], "pad": 4, "profile": "ghostty-1.4.0", "hop": "none", "tmpdir": TMP,
            "t": 0.0}

    def q(medium, i):
        return b"\x1b_Gi=%d,s=1,v=1,a=q,t=%s,f=24;AAAA\x1b\\" % (i, medium.encode())

    def rec(name, parts):
        path = os.path.join(TMP, "q_" + name)
        w = RecordingWriter(path, meta)
        t = 0.1
        for part in parts:
            w.data("tui", part, t)
            t += 0.1
        w.close(0, t)
        return path

    xtv = b"\x1b[>0q"
    delete = b"\x1b_Ga=d,d=A\x1b\\"
    one = rec("one", [delete + xtv + q("s", 1) + q("t", 2) + q("d", 3)])
    passes("queries: the three questions in order in one write pass", "queries", one, "s,t,d")
    # ssh and mosh cut the stream where they like: the same questions in three reads pass
    cut = rec("cut", [delete + xtv + q("s", 1), q("t", 2) + b"\x1b[", b">0q" + q("d", 3)])
    passes("queries: the same questions cut into several writes pass", "queries", cut, "s,t,d")
    p = run([sys.executable, "-I", "-B", os.path.join(REPO, "tests", "lib", "vkitty", "checks.py"), "remote", cut, "--queries", "s,t,d"])
    out = (p.stdout + p.stderr).decode("utf-8", "replace")
    check(p.returncode != 0 and "not in one write" in out,
          "queries: checks.py remote --queries asks for one write, which a link may cut (rc %d: %s)"
          % (p.returncode, out.strip().replace("\n", " | ")[:160]))
    order = rec("order", [delete + xtv + q("t", 2) + q("s", 1) + q("d", 3)])
    fails("queries: another order fails", "in that order expected", "queries", order, "s,t,d")
    few = rec("few", [delete + xtv + q("s", 1) + q("t", 2)])
    fails("queries: a missing question fails", "in that order expected", "queries", few, "s,t,d")
    among = rec("among", [delete + q("s", 1) + b"\x1b[5n" + q("t", 2) + q("d", 3)])
    fails("queries: a status request among the questions fails", "among the questions", "queries", among, "s,t,d")
    late = rec("late", [delete + b"\x1b_Gi=9,a=T,t=d,f=100;AAAA\x1b\\" + q("s", 1) + q("t", 2) + q("d", 3)])
    fails("queries: a transmission before the questions fails", "in that order expected", "queries", late, "s,t,d")


# ----------------------------------------------------------------- answers ---

def spec_answers():
    from vkitty.recording import RecordingWriter
    meta = {"cols": 20, "rows": 4, "cell": [13, 33], "pad": 4, "profile": "ghostty-1.4.0", "hop": "none", "tmpdir": TMP,
            "t": 0.0}

    def rec(name, answers):
        path = os.path.join(TMP, "ans_" + name)
        w = RecordingWriter(path, meta)
        t = 0.1
        for i, msg in enumerate(answers, 1):
            data = b"\x1b_Gi=%d;%s\x1b\\" % (i, msg.encode())
            w.event({"e": "resp", "b64": base64.b64encode(data).decode("ascii"), "t": t})
            t += 0.1
        w.close(0, t)
        return path

    passes("answers: error, error, OK passes", "answers", rec("good", ["EINVAL: invalid data", "ENOENT: no file", "OK"]))
    fails("answers: shared memory answered OK fails", "t=s was answered 'OK'", "answers", rec("shm", ["OK", "EINVAL: x", "OK"]))
    fails("answers: the file question answered OK fails", "t=t was answered 'OK'", "answers", rec("file", ["EINVAL: x", "OK", "OK"]))
    fails("answers: the direct question refused fails", "t=d was answered", "answers", rec("direct", ["EINVAL: x", "EINVAL: y", "EINVAL: z"]))
    fails("answers: fewer than three answers fail", "three questions expected", "answers", rec("few", ["EINVAL: x"]))


# -------------------------------------------------------------------- rows ---

def spec_rows():
    ph, half = "\U0010eeee", "▀"
    cap = os.path.join(TMP, "cap.txt")
    rows_json = os.path.join(TMP, "rows.json")
    lines = ["text"] * 12
    for r in (3, 4, 5, 9):
        lines[r - 1] = "a%sb" % ph
    open(cap, "w", encoding="utf-8").write("\n".join(lines))
    d = {"win_row": 1, "win_height": 12, "win_col": 1, "win_width": 80, "topline": 1,
         "blocks": [{"line": 2, "n": 3, "rows": [3, 4, 5], "above": False}, {"line": 8, "n": 1, "rows": [9], "above": False},
                    {"line": 40, "n": 2, "rows": [], "above": False}]}
    json.dump(d, open(rows_json, "w"))
    passes("rows: placeholder rows equal the rows the lines give", "rows", cap, rows_json)
    d2 = json.loads(json.dumps(d))
    d2["blocks"][0]["rows"] = [4, 5, 6]
    json.dump(d2, open(rows_json, "w"))
    fails("rows: rows one lower than the lines give fail", "extra [3]", "rows", cap, rows_json)
    json.dump(d, open(rows_json, "w"))
    fails("rows: half blocks asked for, placeholders on the screen, fail", "capture-pane has []", "rows", cap, rows_json, "text")
    open(cap, "w", encoding="utf-8").write("\n".join(l.replace(ph, half) for l in lines))
    passes("rows: half-block rows equal the rows the lines give (text)", "rows", cap, rows_json, "text")
    fails("rows: placeholders asked for, half blocks on the screen, fail", "capture-pane has []", "rows", cap, rows_json)


# ------------------------------------------------------------------ events ---

def spec_events():
    log = os.path.join(TMP, "events.log")
    open(log, "w").write("question 1000\ngraphics false nil 2500\n")
    passes("events: the decision 1500 ms after the first question passes", "events", log, "false", 1200, 1800)
    open(log, "w").write("question 1000\ngraphics false nil 2100\n")
    fails("events: a decision at 1100 ms is not within 1200 to 1800", "1100 ms after the first question", "events", log, "false", 1200, 1800)
    open(log, "w").write("question 1000\ngraphics true s 1040\n")
    fails("events: graphics true where false was expected fails", "no decision `graphics false`", "events", log, "false", 1200, 1800)
    open(log, "w").write("graphics false nil 2500\n")
    fails("events: no question fails", "never asked", "events", log, "false", 1200, 1800)


# --------------------------------------------------------------- composite ---

def spec_composite():
    from vkitty.recording import RecordingWriter
    meta = {"cols": 60, "rows": 12, "cell": [13, 33], "pad": 4, "profile": "ghostty-1.4.0", "hop": "none", "tmpdir": TMP,
            "t": 0.0}

    def rec(name, rows):
        path = os.path.join(TMP, "comp_" + name)
        w = RecordingWriter(path, meta)
        w.data("tui", ("\r\n".join(rows)).encode(), 0.1)
        w.event({"e": "mark", "name": "open", "t": 0.2})
        w.close(0, 0.3)
        return path

    base = ["row %02d: the quick brown fox jumps over the lazy dog" % i for i in range(11)]
    a, b = rec("a", base), rec("b", base)
    passes("composite: the same screen twice passes", "composite", a, "open", b, "open")
    # one row of text changed to another: the band of that row falls under 0.93
    other = list(base)
    other[5] = "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
    c = rec("c", other)
    fails("composite: a row that differs fails its band", "bands score under", "composite", a, "open", c, "open", "--full", "0.5")
    # every row changed: the whole screen falls under 0.97
    d = rec("d", ["%02d ~~~~ #### @@@@ %%%% &&&& ~~~~ #### @@@@ %%%% &&&&" % i for i in range(11)])
    fails("composite: a different screen fails as a whole", "the whole screen scores", "composite", a, "open", d, "open")
    # a small difference (one letter of a path in a row) stays inside the tolerance
    near = list(base)
    near[2] = near[2].replace("quick", "quack")
    e = rec("e", near)
    passes("composite: a one-letter difference stays inside 0.97 and 0.93", "composite", a, "open", e, "open")


def main():
    try:
        for fn in (spec_script, spec_tee, spec_rpc, spec_queries, spec_answers, spec_rows, spec_events, spec_composite):
            try:
                fn()
            except Exception as exc:        # a broken spec is a failure with its reason, not a crash
                import traceback
                traceback.print_exc()
                bad("%s raised %s" % (fn.__name__, exc))
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
    if FAILS:
        print("REMOTE MATRIX SPEC: %d FAILED" % len(FAILS))
        return 1
    print("ALL REMOTE MATRIX SPEC CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
