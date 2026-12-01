"""Run a command on its own pty and relay its output at a bounded rate.

usage: python3 -I tests/lib/stream/tty_relay.py [--read BYTES] [--delay-ms MS] [--stall-ms MS]
       [--pause PERIOD_MS:PAUSE_MS] [--answer-delay-ms MS [--answer-gap-ms MS]] [--out-rate KBPS]
       [--hold-answers-ms MS [--hold-until-frame-request | --hold-from-marker] [--hold-log FILE]]
       [--drop-xtversion] [--confirm-direct] -- cmd args...

Stands in for a terminal that does not drain the pty instantly (Ghostty
parses kitty graphics and decodes each PNG on its I/O thread before it reads
on). The child gets the pty as its controlling terminal (pty.fork does
setsid + TIOCSCTTY), so /dev/tty in the child and its children is this pty,
exactly as under a real terminal. Every read is at most --read bytes and is
followed by a --delay-ms pause; that lets the kernel's tty output queue
(hiwat about 2 KB on macOS) fill, so writers block or write partially, as
they do under a busy terminal. Input and window size pass straight through,
unless --answer-delay-ms holds input back: then what the terminal sends (its
answers to the program's requests, and keys) reaches the child that much
later, split before each ESC and, with --answer-gap-ms, that much apart, as
from a terminal on a slow link that answers each request on its own. With
--hold-answers-ms everything the terminal sends in the first MS of the run (the
answers to the program's start queries) is held and passed on together at MS,
so a program that is busy writing reads them late, as over a slow link. With
--hold-until-frame-request as well, they are passed on 1 s after the relay
passed on to the terminal the first status request (ESC [ 5 n) that follows
a graphics command (ESC _ G) in the program's output, if that comes before
MS: the terminal's answer to that request is held with the others and they
reach the program in one write. With --hold-from-marker instead, MS counts
from when the relay passed on to the terminal the program's first XTVERSION
request (ESC [ > q, the marker jupynvim sends before its first frame), not
from the start, so the hold outlasts a limit the program counts from that
request however long the program took to start; everything is held until
then, and if no such request has gone out MS + 60 s after the start, the
held input is passed on then. --hold-log FILE gets one line when they are
passed on (ms since the start, bytes, and why: request, marker or time;
with --hold-from-marker also when the request went out and how long after it
the input was passed on, in ms). With
--out-rate the output is instead read as soon as the program writes it and
passed on at that rate from a buffer of any size, as over a link with large
buffers (SSH): the program's writes finish at once, and the terminal gets
them seconds later. The rate is passed in bursts of 20 ms, one a turn of the relay's loop, so on a
busy host whose loop turns late (a GitHub runner: a 5 ms sleep takes 20 ms) the link passes less than its rate;
with --steady-rate a turn that comes late passes what the time since the last one allows (at most 1 s of it), and
the link keeps its rate. With --confirm-direct the relay answers the program's
graphics questions (a=q) as a terminal behind an ssh link does: the shared
memory and file questions are refused (EINVAL) and the direct one is
confirmed (OK), so the program has a medium at once instead of waiting
1500 ms for the answer of a terminal that gives none (no answer within the
timeout means text mode); a question that asks for no answer (q=2) gets none. As a
terminal's answers do, they come in order: an answer waits behind the answer to an
XTVERSION request the terminal was sent before the question (at most 0.5 s).
With --pace-log FILE the relay writes one line there when it ends, the pace it
kept: "pace full=N bytes=B s=S read=R delay_ms=D", N the reads that took a whole
--read (output was waiting: the link was full), B their bytes and S the seconds the
relay took for them (from the read before each to it, its waits for output left
out), so S / B is the seconds a byte took on this host in this run, against the set
D / R: a busy host makes the relay's sleeps and its own work longer.
With --drop-xtversion the terminal's answers to an
XTVERSION request (ESC P > | name ESC \\) never reach the program, standing
in for a terminal that answers status requests but not that (tmux before 3.2,
Apple Terminal).
With --stall-after-input TEXT:MS the relay stops reading the program's output
for MS once it has passed on input that holds TEXT and then a carriage return
(a command the user typed and its Enter), once: a terminal busy at that moment
(decoding a picture), or a host that gives the terminal no CPU then. The tty's
output queue (1 KB on macOS) is full meanwhile, so what the program writes then
blocks or is cut short, as under a GitHub runner's starved terminal. Input and
the output already read still pass on.
"""
import argparse, fcntl, os, pty, select, signal, sys, termios, time, tty

ap = argparse.ArgumentParser()
ap.add_argument("--read", type=int, default=16384)
ap.add_argument("--delay-ms", type=float, default=1.0)
ap.add_argument("--stall-ms", type=float, default=0.0,
                help="extra pause after a read that completes a kitty transmit (m=0), "
                     "standing in for the terminal decoding the PNG before it reads on")
ap.add_argument("--pause", default="",
                help="PERIOD_MS:PAUSE_MS - stop reading for PAUSE_MS every PERIOD_MS, standing in "
                     "for the terminal's renderer holding the screen lock once per frame")
ap.add_argument("--answer-delay-ms", type=float, default=0.0,
                help="hold what comes from the terminal this long before it reaches the child")
ap.add_argument("--answer-gap-ms", type=float, default=0.0,
                help="with --answer-delay-ms: at least this long between the pieces of input, "
                     "split before each ESC (one answer or key each)")
ap.add_argument("--hold-answers-ms", type=float, default=0.0,
                help="hold what comes from the terminal in the first MS of the run until MS, then pass it on together")
ap.add_argument("--hold-until-frame-request", action="store_true",
                help="with --hold-answers-ms: pass the held input on 1 s after the first ESC [ 5 n that follows "
                     "an ESC _ G in the output went to the terminal, if that is sooner")
ap.add_argument("--hold-from-marker", action="store_true",
                help="with --hold-answers-ms: count MS from the first ESC [ > q passed on to the terminal, "
                     "not from the start (held until then; passed on at MS + 60 s if none goes out)")
ap.add_argument("--hold-log", default="",
                help="with --hold-answers-ms: append one line here when the held input is passed on")
ap.add_argument("--drop-xtversion", action="store_true",
                help="drop the terminal's answers to XTVERSION (ESC P > | ... ESC \\) before they reach the child")
ap.add_argument("--confirm-direct", action="store_true",
                help="answer the program's a=q questions: t=s and t=t refused, t=d confirmed")
ap.add_argument("--out-rate", type=float, default=0.0,
                help="KB/s: read the program's output at once and pass it on at this rate")
ap.add_argument("--steady-rate", action="store_true",
                help="with --out-rate: a loop turn that comes late passes what the time since the last allows "
                     "(at most 1 s of it), not only a 20 ms burst, so a busy host keeps the rate")
ap.add_argument("--pace-log", default="",
                help="write one line here at the end: the pace the relay kept (see the top of this file)")
ap.add_argument("--stall-after-input", default="",
                help="TEXT:MS - once input holding TEXT and then a carriage return was passed on, read none of the "
                     "program's output for MS (once)")
ap.add_argument("cmd", nargs=argparse.REMAINDER)
a = ap.parse_args()
cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd
if a.hold_from_marker and a.hold_until_frame_request:
    ap.error("--hold-from-marker and --hold-until-frame-request do not go together")

def winsz(fd):
    return fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8)

pid, master = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)

fcntl.ioctl(master, termios.TIOCSWINSZ, winsz(0))
def on_winch(*_):
    try:
        fcntl.ioctl(master, termios.TIOCSWINSZ, winsz(0))
        os.kill(pid, signal.SIGWINCH)
    except OSError:
        pass
signal.signal(signal.SIGWINCH, on_winch)
period = pause = 0.0
if a.pause:
    period, pause = [float(x) / 1000.0 for x in a.pause.split(":")]
# --stall-after-input: what to look for in the input, the stall's length, the input's last bytes, when the stall ends
stall_text, stall_s = b"", 0.0
if a.stall_after_input:
    t, _, ms = a.stall_after_input.rpartition(":")
    stall_text, stall_s = t.encode() + b"\r", float(ms) / 1000.0
stall_tail, stall_until = b"", None
def watch_stall(d):
    # the input just passed on holds the text and its Enter: the stall starts now
    global stall_tail, stall_until, stall_text
    if not stall_text:
        return
    buf = stall_tail + d
    stall_tail = buf[-len(stall_text):]
    if stall_text in buf:
        stall_until, stall_text = time.monotonic() + stall_s, b""
def stalled():
    return stall_until is not None and time.monotonic() < stall_until
last_pause = time.monotonic()
held = []  # input held back, oldest first: [time it is due, bytes]
t_start = time.monotonic()
hold_until = t_start + a.hold_answers_ms / 1000.0
if a.hold_from_marker:
    hold_until += 60.0  # until a marker request goes out (see watch_marker)
hold_done = a.hold_answers_ms <= 0  # the held input has been passed on
seen_apc, out_tail = False, b""  # a graphics command went out; the last bytes passed on
def watch_out(d):
    # with --hold-until-frame-request: the first status request after a
    # graphics command moves the release to 1 s from now
    global seen_apc, out_tail, hold_until
    if hold_done or not a.hold_until_frame_request:
        return
    buf = out_tail + d
    out_tail = buf[-8:]
    if not seen_apc:
        i = buf.find(b"\x1b_G")
        if i < 0:
            return
        seen_apc, buf = True, buf[i:]
    if b"\x1b[5n" in buf:
        hold_until = min(hold_until, time.monotonic() + 1.0)
        a.hold_until_frame_request = False
        hold_why[0] = "request"
hold_why = ["time"]
MARKER = b"\x1b[>q"
marker_at, marker_tail = None, b""  # when the first marker request went out; the last bytes passed on
def watch_marker(d):
    # with --hold-from-marker: the first marker request passed on to the
    # terminal moves the release to MS from now
    global marker_at, marker_tail, hold_until
    if hold_done or not a.hold_from_marker or marker_at is not None:
        return
    buf = marker_tail + d
    marker_tail = buf[-(len(MARKER) - 1):]
    if MARKER in buf:
        marker_at = time.monotonic()
        hold_until = marker_at + a.hold_answers_ms / 1000.0
        hold_why[0] = "marker"
def release_held():
    # pass on everything held, in one write
    global hold_done
    data = b"".join(x[1] for x in held)
    del held[:]
    if data:
        os.write(master, data)
    hold_done = True
    if a.hold_log:
        now = time.monotonic()
        line = "release ms=%d bytes=%d why=%s" % ((now - t_start) * 1000, len(data), hold_why[0])
        if a.hold_from_marker:
            line += " marker_ms=%s held_ms=%s" % (
                "none" if marker_at is None else "%d" % ((marker_at - t_start) * 1000),
                "none" if marker_at is None else "%d" % round((now - marker_at) * 1000))
        with open(a.hold_log, "a") as f:
            f.write(line + "\n")
def hold_input(d):
    # split before each ESC that starts an answer, not before the ESC of a
    # string terminator (ESC \, which ends a DCS or OSC answer and belongs to
    # it); a piece that starts with no ESC (the rest of a sequence a read
    # cut, or keys) goes with the piece held before it
    pieces, start = [], 0
    for i in range(1, len(d)):
        if d[i] == 0x1B and d[i + 1:i + 2] != b"\\":
            pieces.append(d[start:i])
            start = i
    pieces.append(d[start:])
    now = time.monotonic()
    for x in pieces:
        if held and (not x.startswith(b"\x1b") or x.startswith(b"\x1b\\")):
            held[-1][1] += x
            continue
        due = now + a.answer_delay_ms / 1000.0
        if not hold_done:
            due = max(due, hold_until)
        if held and x.startswith(b"\x1b"):
            due = max(due, held[-1][0] + a.answer_gap_ms / 1000.0)
        held.append([due, x])
xt_in, xt_hold = False, b""  # --drop-xtversion: inside an answer being dropped; a possible start/end cut by a read
def drop_xtversion(d):
    # the input without the XTVERSION answers; a piece cut at the end of a read waits for the next
    global xt_in, xt_hold
    data, xt_hold, out_b, i = xt_hold + d, b"", bytearray(), 0
    start = b"\x1bP>|"
    while i < len(data):
        if xt_in:
            j = data.find(b"\x1b\\", i)
            if j < 0:
                if data.endswith(b"\x1b"):
                    xt_hold = b"\x1b"
                return bytes(out_b)
            i, xt_in = j + 2, False
            continue
        j = data.find(b"\x1b", i)
        if j < 0:
            out_b += data[i:]
            break
        out_b += data[i:j]
        if data.startswith(start, j):
            i, xt_in = j + len(start), True
        elif len(data) - j < len(start) and start.startswith(data[j:]):
            xt_hold = data[j:]
            break
        else:
            out_b.append(0x1b)
            i = j + 1
    return bytes(out_b)
import re
QUERY_RE = re.compile(rb"\x1b_Ga=q,([^;\x1b]*);[A-Za-z0-9+/=]*\x1b\\")
XTV_REQ = rb"\x1b\[>0?q"
q_tail = b""  # --confirm-direct: the end of the output, a question may be cut by a read
xt_pending = 0  # XTVERSION requests passed on to the terminal that no answer has come back for
confirm_q = []  # answers to the program's questions: [time asked, bytes], oldest first
def confirm_direct(d):
    # queue an answer to each a=q question in the output (also one wrapped for tmux: its doubled ESCs are undone for
    # the look), and count the XTVERSION requests the terminal was sent (their answers come first)
    global q_tail, xt_pending
    buf = (q_tail + d).replace(b"\x1b\x1b", b"\x1b")
    end = 0
    for m in re.finditer(XTV_REQ + b"|" + QUERY_RE.pattern, buf):
        end = m.end()
        if m.group(0).startswith(b"\x1b[>"):
            xt_pending += 1
            continue
        q = QUERY_RE.match(m.group(0))
        keys = dict(p.split(b"=", 1) for p in q.group(1).split(b",") if b"=" in p)
        if keys.get(b"q") == b"2" or b"i" not in keys:
            continue
        ans = b"OK" if keys.get(b"t") == b"d" else b"EINVAL:cannot read"
        confirm_q.append([time.monotonic(), b"\x1b_Gi=" + keys[b"i"] + b";" + ans + b"\x1b\\"])
    q_tail = buf[end:][-600:]
def flush_confirms():
    # the answers whose turn it is: none is waiting behind an XTVERSION answer still to come (or 0.5 s went by)
    while confirm_q and (xt_pending <= 0 or time.monotonic() - confirm_q[0][0] > 0.5):
        os.write(master, confirm_q.pop(0)[1])
out = bytearray()  # with --out-rate: output read, not passed on yet
rate = a.out_rate * 1024.0
tokens, last_t = 0.0, time.monotonic()
def pass_out(final=False):
    # pass on what the rate allows since the last call (bursts of 20 ms; --steady-rate: of the time since it, up to 1 s)
    global tokens, last_t
    while out:
        now = time.monotonic()
        burst = max(0.02, min(now - last_t, 1.0)) if a.steady_rate else 0.02
        tokens = min(tokens + (now - last_t) * rate, rate * burst)
        last_t = now
        k = min(len(out), int(tokens))
        if k > 0:
            watch_out(bytes(out[:k]))
            watch_marker(bytes(out[:k]))
            v = memoryview(bytes(out[:k]))
            while v:
                n = os.write(1, v)
                v = v[n:]
            if a.confirm_direct:
                confirm_direct(bytes(out[:k]))
            del out[:k]
            tokens -= k
        if not final:
            return
        time.sleep(0.005)
# --pace-log: the whole reads, their bytes and seconds; the read before; the seconds waited for output since
pace_full, pace_bytes, pace_s, pace_prev, pace_wait = 0, 0, 0.0, None, 0.0
old = termios.tcgetattr(0)
tty.setraw(0)
try:
    while True:
        if not hold_done and time.monotonic() >= hold_until:
            release_held()
        while held and held[0][0] <= time.monotonic():
            os.write(master, held.pop(0)[1])
        if confirm_q:
            flush_confirms()
        if out:
            pass_out()
        else:
            tokens, last_t = 0.0, time.monotonic()
        wait = max(0.0, held[0][0] - time.monotonic()) if held else None
        if not hold_done:
            w = max(0.0, hold_until - time.monotonic())
            wait = w if wait is None else min(wait, w)
        if out or confirm_q:
            wait = 0.005 if wait is None else min(wait, 0.005)
        # (--stall-after-input: the program's output is not read until the stall ends)
        rlist = [0, master]
        if stalled():
            rlist = [0]
            w = max(0.0, stall_until - time.monotonic())
            wait = w if wait is None else min(wait, w)
        t_sel = time.monotonic()
        try:
            r, _, _ = select.select(rlist, [], [], wait)
        except InterruptedError:
            pace_wait += time.monotonic() - t_sel
            continue
        pace_wait += time.monotonic() - t_sel
        if 0 in r:
            d = os.read(0, 4096)
            if not d:
                break
            if a.confirm_direct:
                xt_pending = max(0, xt_pending - d.count(b"\x1bP>|"))
            if a.drop_xtversion:
                d = drop_xtversion(d)
                if not d:
                    continue
            if a.answer_delay_ms > 0 or not hold_done:
                hold_input(d)
            else:
                os.write(master, d)
            watch_stall(d)
        if period > 0 and time.monotonic() - last_pause >= period:
            time.sleep(pause)
            last_pause = time.monotonic()
        if master in r:
            try:
                d = os.read(master, 65536 if rate > 0 else a.read)
            except OSError:
                break
            if not d:
                break
            if rate > 0:
                out += d
                continue
            t_read = time.monotonic()
            if pace_prev is not None and len(d) == a.read:
                pace_full, pace_bytes = pace_full + 1, pace_bytes + len(d)
                pace_s += max(0.0, t_read - pace_prev - pace_wait)
            pace_prev, pace_wait = t_read, 0.0
            watch_out(d)
            watch_marker(d)
            v = memoryview(d)
            while v:
                n = os.write(1, v)
                v = v[n:]
            if a.confirm_direct:
                confirm_direct(d)
            if a.delay_ms > 0:
                time.sleep(a.delay_ms / 1000.0)
            if a.stall_ms > 0 and (b"m=0;" in d or b"m=0,q=2;" in d):
                time.sleep(a.stall_ms / 1000.0)
finally:
    try:
        pass_out(final=True)
    except OSError:
        pass
    if a.pace_log:
        try:
            with open(a.pace_log, "a") as fh:
                fh.write("pace full=%d bytes=%d s=%.6f read=%d delay_ms=%g\n"
                         % (pace_full, pace_bytes, pace_s, a.read, a.delay_ms))
        except OSError:
            pass
    termios.tcsetattr(0, termios.TCSADRAIN, old)
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        pass
