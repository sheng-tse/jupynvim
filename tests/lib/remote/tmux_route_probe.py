#!/usr/bin/env python3
"""Which pane does tmux hand the outer terminal's answers to, on the tmux that is first on PATH?

A pane writes a request for the terminal wrapped for tmux's passthrough (a graphics query, a=q with t=d, and a
status request, CSI 5 n); this script plays the terminal behind the tmux client and answers both once it sees them.
Two cases, each on a server of its own (a private -L label, killed at the end):

  alone    one pane, the asker: it must read both answers
  sibling  a second pane is split off and has the focus when the asker asks: the asker must read none and the
           sibling both (tmux gives the terminal's answer to the active pane, never to the pane that asked)

That is the rule the paced uploads rest on (lua/jupynvim/notebook/image.lua, up.wrap_pace and image_tmux's
answers_of): the wrapped status request is answered to the editor's pane while the pane is the active one, and to
the pane that has the focus otherwise. tests/container/remote/tmux_versions.sh runs it on tmux 3.2a and 3.3a.

The first line on stdout says what `tmux -V` printed (a container script checks the version it runs on there), then one
line per case; exit 0 only when both cases hold, 1 when one does not, 2 when tmux cannot be run.
Standard library only.

  python3 -I tests/lib/remote/tmux_route_probe.py [WORKDIR]
"""
import os
import pty
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time

# what each pane runs: raw mode, wait, (the asker) write the two wrapped requests, then collect what the terminal
# sends the pane for `secs` seconds and write it to a file
READER = r'''
import os, select, sys, time, tty
tty.setraw(0)
def wrap(q):
    return b"\x1bPtmux;" + q.replace(b"\x1b", b"\x1b\x1b") + b"\x1b\\"
out, ask, delay, secs = sys.argv[1], sys.argv[2] == "ask", float(sys.argv[3]), float(sys.argv[4])
time.sleep(delay)
if ask:
    os.write(1, wrap(b"\x1b_Gi=41,a=q,s=1,v=1,t=d,f=24;AAAA\x1b\\") + wrap(b"\x1b[5n"))
buf, t0 = b"", time.time()
while time.time() - t0 < secs:
    r, _, _ = select.select([0], [], [], 0.1)
    if r:
        buf += os.read(0, 4096)
with open(out + ".tmp", "wb") as f:
    f.write(buf)
os.rename(out + ".tmp", out)
'''

ANSWER_Q = b"\x1b_Gi=41;OK\x1b\\"
ANSWER_DSR = b"\x1b[0n"
ASK_DELAY = 2.5   # the asker waits for the sibling to be split off and to have the focus
READ_SECS = 3.0
SIBLING_AT = 0.8  # when the sibling is split off (the case's own clock)
LIMIT = 15.0      # a case's whole time at most


def tmux_version():
    try:
        out = subprocess.run(["tmux", "-V"], capture_output=True, text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None, None
    m = re.search(r"(\d+)\.(\d+)", out)
    return (out, (int(m.group(1)), int(m.group(2)))) if m else (out, None)


def reads(buf):
    """Which answers a pane read, as a list of names."""
    got = []
    if ANSWER_Q in buf:
        got.append("a=q")
    if ANSWER_DSR in buf:
        got.append("dsr")
    return got


def run_case(case, work, conf, reader, ver):
    # (short: a socket path is at most 104 bytes on macOS, and the caller's TMUX_TMPDIR may be long)
    label = "jr%d%s" % (os.getpid(), case[0])
    asker_out = os.path.join(work, case + "-asker.bin")
    sib_out = os.path.join(work, case + "-sibling.bin")
    env = dict(os.environ, TERM="xterm-256color")
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    asker_cmd = "python3 -I %s %s ask %s %s" % (reader, asker_out, ASK_DELAY, READ_SECS)
    pid, master = pty.fork()
    if pid == 0:
        try:
            os.execvpe("tmux", ["tmux", "-L", label, "-f", conf, "new-session", "-x", "100", "-y", "30", asker_cmd], env)
        finally:
            os._exit(127)
    seen, done, split = b"", set(), False
    t0 = time.time()
    try:
        while time.time() - t0 < LIMIT:
            if case == "sibling" and not split and time.time() - t0 > SIBLING_AT:
                # (read until the asker has asked and been answered: the asker's clock started a moment before)
                sib_cmd = "python3 -I %s %s listen 0 %s" % (reader, sib_out, ASK_DELAY + READ_SECS)
                subprocess.run(["tmux", "-L", label, "split-window", "-h", sib_cmd], capture_output=True, env=env)
                split = True
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    d = os.read(master, 65536)
                except OSError:
                    break
                if not d:
                    break
                seen += d
                flat = seen.replace(b"\x1b\x1b", b"\x1b")
                if "q" not in done and b"\x1b_Gi=41" in flat:
                    os.write(master, ANSWER_Q)
                    done.add("q")
                if "dsr" not in done and b"\x1b[5n" in flat:
                    os.write(master, ANSWER_DSR)
                    done.add("dsr")
            if os.path.exists(asker_out) and (case != "sibling" or os.path.exists(sib_out)):
                break
        panes = subprocess.run(["tmux", "-L", label, "list-panes", "-F", "#{pane_index}:#{pane_active}"],
                               capture_output=True, text=True, env=env).stdout.split()
    finally:
        subprocess.run(["tmux", "-L", label, "kill-server"], capture_output=True, env=env)
        try:
            os.close(master)
        except OSError:
            pass
        for _ in range(50):
            try:
                if os.waitpid(pid, os.WNOHANG)[0]:
                    break
            except ChildProcessError:
                break
            time.sleep(0.1)
        else:
            try:
                os.kill(pid, 9)
                os.waitpid(pid, 0)
            except OSError:
                pass

    def got(path):
        try:
            with open(path, "rb") as f:
                return reads(f.read())
        except OSError:
            return None

    asker, sibling = got(asker_out), got(sib_out)
    reached = "request %s, status request %s" % (
        "reached the terminal" if b"\x1b_Gi=41" in seen.replace(b"\x1b\x1b", b"\x1b") else "did NOT reach the terminal",
        "reached it" if b"\x1b[5n" in seen.replace(b"\x1b\x1b", b"\x1b") else "did NOT reach it")
    if case == "alone":
        ok = asker is not None and sorted(asker) == ["a=q", "dsr"]
        what = "the asker alone reads %s" % (",".join(asker) if asker else "none" if asker is not None else "nothing (no file)")
        want = "both answers"
    else:
        ok = asker is not None and asker == [] and sibling is not None and sorted(sibling) == ["a=q", "dsr"]
        what = "with the sibling focused the asker reads %s and the sibling %s" % (
            ",".join(asker) if asker else "none" if asker is not None else "nothing (no file)",
            ",".join(sibling) if sibling else "none" if sibling is not None else "nothing (no file)")
        want = "none and the sibling both"
    print("tmux %s route %s: %s (%s; panes %s) %s" % (ver, case, what, reached, " ".join(panes) or "-",
                                                      "ok" if ok else "FAIL, expected: " + want))
    sys.stdout.flush()
    return ok


def main():
    out, nums = tmux_version()
    if not out or nums is None:
        print("tmux_route_probe: no tmux that answers -V (%r)" % out)
        return 2
    ver = out.split()[-1]
    print("tmux -V: %s" % out)
    work = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp(prefix="jnv-route-")
    os.makedirs(work, exist_ok=True)
    try:
        conf = os.path.join(work, "tmux.conf")
        with open(conf, "w") as f:
            f.write("set -g status off\n")
            if nums >= (3, 3):
                f.write("set -g allow-passthrough on\n")
        reader = os.path.join(work, "reader.py")
        with open(reader, "w") as f:
            f.write(READER)
        results = [run_case(c, work, conf, reader, ver) for c in ("alone", "sibling")]
    finally:
        if len(sys.argv) < 2:
            shutil.rmtree(work, ignore_errors=True)
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
