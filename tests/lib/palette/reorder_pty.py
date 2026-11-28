#!/usr/bin/env python3
"""A terminal chain that answers out of order, or late, for the real-screen tests.

Runs a command on a pty of its own between the real terminal and the command and
hands the command what the terminal says with one change: every complete OSC 11
answer (the terminal's background color) is held back DELAY_MS behind everything
else, so the answer to a DSR written after the OSC 11 question arrives first.
DELAY_MS 0 passes everything through unchanged.

  python3 -I tests/lib/palette/reorder_pty.py DELAY_MS [--out FILE] [--slow-after MS]
      [--hold-osc UNTIL | --hold-all UNTIL] -- command [args...]

--slow-after MS: a slow link instead. What the terminal says in the first MS ms
(the answers to the command's own start-up questions) is passed on at once;
from then on every chunk is passed on DELAY_MS late, in order (nothing is
reordered). The command's output goes to the terminal as it is (and, with
--out, is also appended to FILE as it comes, byte for byte: what was drawn, and
in which order). The exit status is the command's.

--hold-osc UNTIL, --hold-all UNTIL (DELAY_MS 0 only, one of them, not with
--slow-after): a terminal answer that comes late at a moment of the test's
choosing, the one thing a delay in ms cannot make on every machine, such as
Neovim's own start-up answer arriving after the config, or after the question
of a plugin. --hold-osc holds every complete OSC 11 answer and passes all else
on; --hold-all holds everything the terminal says. What is held keeps its
order and is written to the command at the release, before anything newer;
after the release nothing is held. UNTIL is the release:

  ms:N       N ms after the start
  file:PATH  PATH exists (looked at every few ms while anything can be held)
  query:N    the Nth OSC 11 question (ESC ] 11 ; ?) the command writes: the held
             data reaches the command before that question reaches the terminal

Whatever is still held when the command ends is dropped.
"""
import errno
import fcntl
import os
import pty
import re
import select
import signal
import sys
import termios
import time
import tty

# a complete OSC 11 answer, ended by BEL or ST
OSC11 = re.compile(rb"\x1b\]11;[^\x07\x1b]*(?:\x07|\x1b\\)")
# a started answer that does not end within this long is not one: it is passed on
PARTIAL_MS = 500
# an OSC 11 question; one byte shorter is what a chunk can end in
OSC11_QUERY = b"\x1b]11;?"
# how often a file named by --hold-* ... file:PATH is looked for (s)
FILE_POLL = 0.005


def parse_until(text):
    """('ms', seconds), ('file', path) or ('query', n) for a --hold-* argument, else None."""
    kind, _, value = text.partition(":")
    try:
        if kind == "ms" and float(value) >= 0:
            return ("ms", float(value) / 1000.0)
        if kind == "file" and value:
            return ("file", value)
        if kind == "query" and int(value) >= 1:
            return ("query", int(value))
    except ValueError:
        pass
    return None


def main():
    args = sys.argv[1:]
    out_path, slow_after = None, None
    hold, until = None, None  # hold: "osc" or "all"
    while len(args) >= 3 and args[1] in ("--out", "--slow-after", "--hold-osc", "--hold-all"):
        if args[1] == "--out":
            out_path = args[2]
        elif args[1] == "--slow-after":
            slow_after = float(args[2]) / 1000.0
        else:
            if hold is not None:
                sys.stderr.write(__doc__)
                return 2
            hold, until = args[1][len("--hold-"):], parse_until(args[2])
            if until is None:
                sys.stderr.write(__doc__)
                return 2
        del args[1:3]
    if len(args) < 3 or args[1] != "--":
        sys.stderr.write(__doc__)
        return 2
    delay = float(args[0]) / 1000.0
    if hold is not None and (delay != 0 or slow_after is not None):
        sys.stderr.write(__doc__)
        return 2
    cmd = args[2:]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.execvp(cmd[0], cmd)
        finally:
            os._exit(127)
    out_log = open(out_path, "ab", buffering=0) if out_path else None

    def winsz(*_):
        try:
            size = fcntl.ioctl(0, termios.TIOCGWINSZ, b"\0" * 8)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, size)
        except OSError:
            pass

    winsz()
    signal.signal(signal.SIGWINCH, winsz)
    saved = termios.tcgetattr(0) if os.isatty(0) else None
    if saved is not None:
        tty.setraw(0)
    pending = b""  # terminal input not passed on yet: a started OSC 11 answer
    pending_since = 0.0
    held = []  # [due, bytes]: complete OSC 11 answers waiting (a slow link: every chunk)
    hold_buf = []  # what --hold-* keeps until the release, in the order it came
    released = hold is None
    queries, carry = 0, b""
    t0 = time.time()

    def release():
        nonlocal released
        released = True
        if hold_buf:
            os.write(fd, b"".join(hold_buf))
            del hold_buf[:]

    try:
        while True:
            now = time.time()
            if not released:
                if (until[0] == "ms" and now - t0 >= until[1]) or (
                    until[0] == "file" and os.path.exists(until[1])
                ):
                    release()
            while held and held[0][0] <= now:
                os.write(fd, held.pop(0)[1])
            timeout = 0.5
            if not released:
                if until[0] == "ms":
                    timeout = min(timeout, max(0.0, t0 + until[1] - now))
                elif until[0] == "file":
                    timeout = min(timeout, FILE_POLL)
            if held:
                timeout = min(timeout, max(0.0, held[0][0] - now))
            if pending:
                timeout = min(timeout, max(0.0, pending_since + PARTIAL_MS / 1000.0 - now))
            try:
                ready, _, _ = select.select([0, fd], [], [], timeout)
            except InterruptedError:
                continue
            if fd in ready:
                try:
                    data = os.read(fd, 65536)
                except OSError as e:
                    if e.errno in (errno.EIO, errno.EBADF):
                        break
                    raise
                if not data:
                    break
                if not released and until[0] == "query":
                    queries += (carry + data).count(OSC11_QUERY)
                    carry = (carry + data)[-(len(OSC11_QUERY) - 1):]
                    if queries >= until[1]:
                        release()
                os.write(1, data)
                if out_log is not None:
                    out_log.write(data)
            if 0 in ready:
                data = os.read(0, 65536)
                if not data:
                    break
                if hold == "all" and not released:
                    hold_buf.append(data)
                    continue
                if slow_after is not None:
                    if time.time() - t0 >= slow_after:
                        held.append([time.time() + delay, data])
                    else:
                        os.write(fd, data)
                    continue
                if not pending:
                    pending_since = time.time()
                pending += data
            elif pending and time.time() - pending_since > PARTIAL_MS / 1000.0:
                os.write(fd, pending)
                pending = b""
                continue
            if not pending:
                continue
            if delay <= 0 and not (hold == "osc" and not released):
                os.write(fd, pending)
                pending = b""
                continue
            out = b""
            while True:
                start = pending.find(b"\x1b]11;")
                m = OSC11.search(pending)
                if m and m.start() == start:
                    out += pending[: m.start()]
                    if delay > 0:
                        held.append([time.time() + delay, m.group(0)])
                    elif released:
                        out += m.group(0)
                    else:
                        hold_buf.append(m.group(0))
                    pending = pending[m.end():]
                    continue
                if start >= 0:
                    # a started answer that is not complete: what is before it goes on
                    out += pending[:start]
                    pending = pending[start:]
                else:
                    out += pending
                    pending = b""
                break
            if out:
                os.write(fd, out)
    finally:
        if saved is not None:
            termios.tcsetattr(0, termios.TCSADRAIN, saved)
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    try:
        _, status = os.waitpid(pid, 0)
    except OSError:
        return 0
    return os.waitstatus_to_exitcode(status)


if __name__ == "__main__":
    sys.exit(main())
