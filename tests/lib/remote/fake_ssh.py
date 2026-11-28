#!/usr/bin/env python3
"""A stand-in for the ssh client, for specs that run a remote backend.

The last argument is the remote command, which sshd hands to the user's login
shell as `$SHELL -c <command>`. This runs it the same way (the shell is
JNV_FAKE_LOGIN_SHELL, default /bin/sh) with the caller's stdin, stdout and
stderr, and exits as the OpenSSH client does: with the command's exit status,
and with 255 when a signal ended the command, because sshd reports a signal
death as `exit-signal` and the client turns that into its own error status.

A spec builds the command with `require("jupynvim")._build_ssh_cmd(spec)` and
hands this script its last word, so the shell sees exactly the line a real
remote host would.

Environment, each read when the script starts:
  JNV_FAKE_LOGIN_SHELL  the login shell that runs the command (default /bin/sh)
  JNV_FAKE_SESSION=1    the command runs in a new session of its own, as an ssh
                        session does on the remote host: its process group is
                        the shell's pid, so a signal to the group (the OOM
                        killer taking the session scope, `kill -9 -- -<pgid>`)
                        reaches the whole session and nothing here. SIGUSR1 to
                        this script is then a dropped connection: the session's
                        shell gets the SIGHUP sshd sends it, and this exits 255
                        at once, as the ssh client does when the link dies
  JNV_FAKE_EXIT=<n>     exit n at once, without running the command: a host
                        that never answered (255), a missing ssh (127)
  JNV_FAKE_BANNER=<n>   print n banner lines on stderr first, as a login node
                        that prints a notice for every session does
  JNV_FAKE_HOME=<dir>   run the command with HOME set to dir and no
                        XDG_STATE_HOME, as a cluster account that sets neither
"""
import os
import signal
import subprocess
import sys


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: fake_ssh.py [ssh options] host command\n")
        return 2
    command = argv[-1]
    shell = os.environ.get("JNV_FAKE_LOGIN_SHELL") or "/bin/sh"
    for i in range(int(os.environ.get("JNV_FAKE_BANNER") or 0)):
        sys.stderr.write("fake-ssh banner line %d: authorized use only\n" % (i + 1))
    sys.stderr.flush()
    early = os.environ.get("JNV_FAKE_EXIT")
    if early:
        return int(early)
    env = dict(os.environ)
    home = env.pop("JNV_FAKE_HOME", "")
    if home:
        env["HOME"] = home
        env.pop("XDG_STATE_HOME", None)
    session = os.environ.get("JNV_FAKE_SESSION") == "1"
    proc = subprocess.Popen([shell, "-c", command], env=env, start_new_session=session)
    if session:
        def dropped(_signum, _frame):
            # the connection is gone: sshd hangs up the session's shell, and
            # the client reports a lost connection at once
            try:
                os.kill(proc.pid, signal.SIGHUP)
            except OSError:
                pass
            os._exit(255)
        signal.signal(signal.SIGUSR1, dropped)
    status = proc.wait()
    return 255 if status < 0 else status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
