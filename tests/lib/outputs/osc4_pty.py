#!/usr/bin/env python3
"""A terminal that answers OSC 4 color questions, for the real-screen tests.

Runs a command on a pty of its own between the real terminal (a tmux pane) and
the command. Everything the command writes goes on to the terminal and
everything the terminal says goes on to the command, with one change: every
complete OSC 4 question the command writes, ESC ] 4 ; N ; ? ended by BEL or
ST, is taken out of what goes to the terminal and answered into the command's
input from a palette file, the way a terminal that knows its 16 colors does.

  python3 -I tests/lib/outputs/osc4_pty.py --palette FILE [--no-index] [--log FILE] -- command [args...]

--palette FILE   the colors, one per line: `N #rrggbb` (N 0 to 255, blank lines and
                 lines starting with # are skipped). A question for a color the
                 file does not set is taken out and not answered.
--no-index       tmux 3.5a's form of the answer, which leaves the color's number
                 out: ESC ] 4 ; rgb:RRRR/GGGG/BBBB BEL, for the colors the file sets
                 (and nothing for the others). Without it, Ghostty's form:
                 ESC ] 4 ; N ; rgb:RRRR/GGGG/BBBB ESC \\ .
--log FILE       one line appended per question: `<ms since start> <N>`.

A question split across two reads is held until it is complete; one that does not
complete within 500 ms is passed on as it is. Anything that is not a complete OSC 4
question (other OSC strings, a question for a color above 255, a query with a value
instead of `?`) goes to the terminal unchanged, byte for byte. The exit status is the
command's (128 plus the signal when it was killed by one).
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

# a complete question: ESC ] 4 ; N ; ? then BEL or ST (split_output takes out only N 0 to 255)
QUESTION = re.compile(rb"\x1b\]4;(\d{1,3});\?(?:\x07|\x1b\\)")
# the start of a question that the end of a read may have cut
PREFIX = re.compile(rb"\x1b(?:\](?:4(?:;(?:\d{1,3}(?:;(?:\?(?:\x1b)?)?)?)?)?)?)?$")
# a started question that does not end within this long is not one: it is passed on
PARTIAL_MS = 500


def read_palette(path):
    colors = {}
    with open(path, "r", encoding="ascii") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            n, hexa = line.split()
            if not re.fullmatch(r"#[0-9a-fA-F]{6}", hexa) or not 0 <= int(n) <= 255:
                raise ValueError("bad palette line: %r" % raw)
            colors[int(n)] = tuple(int(hexa[i:i + 2], 16) for i in (1, 3, 5))
    return colors


def rgb_text(rgb):
    # 16 bits per channel, the byte repeated (ff -> ffff), as terminals answer
    return "rgb:%s/%s/%s" % tuple("%02x%02x" % (c, c) for c in rgb)


def answer(n, rgb, no_index):
    if no_index:
        return ("\x1b]4;%s\x07" % rgb_text(rgb)).encode("ascii")
    return ("\x1b]4;%d;%s\x1b\\" % (n, rgb_text(rgb))).encode("ascii")


def write_all(fd, data):
    """os.write until every byte is written; False when the other side is gone."""
    view = memoryview(data)
    while view:
        try:
            n = os.write(fd, view)
        except OSError as e:
            if e.errno in (errno.EIO, errno.EPIPE, errno.EBADF):
                return False
            if e.errno in (errno.EAGAIN, errno.EINTR):
                select.select([], [fd], [], 0.1)
                continue
            raise
        view = view[n:]
    return True


def split_output(data):
    """data as (bytes for the terminal, [question numbers], bytes still held back). A question for
    a color above 255 is not one a terminal answers: it stays in the bytes for the terminal."""
    out, asked, pos = [], [], 0
    for m in QUESTION.finditer(data):
        if int(m.group(1)) > 255:
            continue
        out.append(data[pos:m.start()])
        asked.append(int(m.group(1)))
        pos = m.end()
    rest = data[pos:]
    held = b""
    m = PREFIX.search(rest)
    if m:
        held = rest[m.start():]
        rest = rest[:m.start()]
    out.append(rest)
    return b"".join(out), asked, held


def main():
    args = sys.argv[1:]
    palette_path, no_index, log_path = None, False, None
    while args and args[0] != "--":
        flag = args.pop(0)
        if flag == "--palette" and args:
            palette_path = args.pop(0)
        elif flag == "--log" and args:
            log_path = args.pop(0)
        elif flag == "--no-index":
            no_index = True
        else:
            sys.stderr.write(__doc__)
            return 2
    if not args or args[0] != "--" or len(args) < 2 or palette_path is None:
        sys.stderr.write(__doc__)
        return 2
    cmd = args[1:]
    colors = read_palette(palette_path)
    log = open(log_path, "a", buffering=1) if log_path else None
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.execvp(cmd[0], cmd)
        finally:
            os._exit(127)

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
    t0 = time.time()
    held = b""  # the start of a question the last read cut
    held_since = 0.0
    try:
        while True:
            timeout = 0.5
            if held:
                timeout = min(timeout, max(0.0, held_since + PARTIAL_MS / 1000.0 - time.time()))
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
                if held:
                    data = held + data
                    held = b""
                out, asked, tail = split_output(data)
                if tail:
                    held, held_since = tail, time.time()
                if out:
                    write_all(1, out)
                for n in asked:
                    if log is not None:
                        log.write("%d %d\n" % (int((time.time() - t0) * 1000), n))
                    rgb = colors.get(n)
                    if rgb is not None:
                        write_all(fd, answer(n, rgb, no_index))
            elif held and time.time() - held_since > PARTIAL_MS / 1000.0:
                write_all(1, held)
                held = b""
            if 0 in ready:
                data = os.read(0, 65536)
                if not data:
                    break
                write_all(fd, data)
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
    code = os.waitstatus_to_exitcode(status)
    return 128 - code if code < 0 else code


if __name__ == "__main__":
    sys.exit(main())
