#!/usr/bin/env python3
"""Runs a command with its stdin and stdout copied to two files (the transport of a remote profile under test).

    ssh_tee.py --in FILE --out FILE [--status FILE] -- COMMAND [ARGS...]

The command is what a profile's `transport_cmd` would be (ssh to a host and the backend there): the editor writes the
requests to this process's stdin and reads the answers from its stdout, so the two files hold the RPC both ways, byte for
byte. --in is what the editor sent, --out what came back; both are appended to and written at once (no buffering), so a
reader sees each chunk as soon as it passed. The command's stderr is this process's stderr. The exit status is the
command's (128 + n when a signal n ended it); SIGTERM, SIGINT and SIGHUP are passed on to the command, so that the
editor stopping its job stops the command. A command that cannot start exits 127, as a shell says.

--status FILE writes one line when the command has ended, `exit N`, for a test that wants to know.

Standard library only (a test of the suite runs it with the system's python3).
"""
import argparse
import os
import signal
import subprocess
import sys
import threading

CHUNK = 65536


def _pump(src_fd, dst_fd, copy_fd, close_dst=None):
    """Copy src_fd to dst_fd and to copy_fd until the source ends; then call close_dst when given (the command's
    stdin sees the end of the editor's input as its own)."""
    try:
        while True:
            data = os.read(src_fd, CHUNK)
            if not data:
                break
            os.write(copy_fd, data)
            view = memoryview(data)
            while view:
                n = os.write(dst_fd, view)
                view = view[n:]
    except OSError:
        pass
    finally:
        if close_dst:
            try:
                close_dst()
            except OSError:
                pass


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--in", dest="inp", required=True, help="the file that gets what the command is sent")
    parser.add_argument("--out", required=True, help="the file that gets what the command writes")
    parser.add_argument("--status", default=None, help="a file that gets `exit N` when the command ended")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    cmd = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not cmd:
        parser.error("no command")
    fin = os.open(args.inp, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    fout = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        child = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, close_fds=True)
    except OSError as exc:
        sys.stderr.write("ssh_tee: cannot run %s: %s\n" % (cmd[0], exc))
        return 127

    def forward(signum, _frame):
        try:
            child.send_signal(signum)
        except OSError:
            pass

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, forward)
    up = threading.Thread(target=_pump, args=(0, child.stdin.fileno(), fin, child.stdin.close), daemon=True)
    down = threading.Thread(target=_pump, args=(child.stdout.fileno(), 1, fout), daemon=True)
    up.start()
    down.start()
    rc = child.wait()
    # what the command wrote before it ended is still in the pipe: copy it out before the status is told
    down.join(10)
    code = 128 - rc if rc < 0 else rc
    if args.status:
        with open(args.status, "w", encoding="ascii") as fh:
            fh.write("exit %d\n" % code)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
