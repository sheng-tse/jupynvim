#!/usr/bin/env python3
"""A stand-in backend that speaks the plugin's wire format and misbehaves on request.

The editor talks to jupynvim-core over stdin and stdout: every message is a
4-byte big-endian length and a msgpack value. A request is [0, id, method,
[params]], a response is [1, id, error, result] and a notification is [2,
method, [params]]. This helper reads requests and answers them with Python's
standard library only (no msgpack module), after the delays and faults the
command line asks for, so a test can time how the editor's client waits.

  ping        answered with "pong" after --delay MS
  any other   answered with "ok" at once (see --coalesce)

Options (milliseconds unless said otherwise):
  --delay MS       a ping is answered MS after it was read
  --stall MS       read nothing from stdin for MS at start, so a request in
                   flight backs up in the pipe
  --exit-after MS  exit MS after the first request was read, without answering
                   what is still waiting
  --stamp FILE     write the wall clock time (seconds, as text) just before
                   exiting for --exit-after
  --coalesce       hold the answer to every other method and send it in the same
                   write as the answer to the next ping, so one read of the
                   editor's end holds both
  --notify         write the notification ["tick", [{n = N}]] right before each
                   ping's answer, in the same write
  --flood BYTES    at start, before any read, write that many bytes of
                   notifications ["flood", [{pad = ...}]] to stdout, so a client
                   that does not read stdout makes this process wait there
  --stderr BYTES   at start, before any read, write that many bytes of lines to
                   stderr, so a client that does not read stderr makes this
                   process wait there
  --split MS       write each ping's answer in two parts, the second MS after
                   the first, so the client reads one frame in two reads
  --tail MS        after each ping's answer write the first half of a
                   notification ["tail", [{pad = 40 "t"}]] and the rest MS
                   later, so the client has a frame half read when its call
                   returns (not together with --split)

Run it as the backend command: python3 -I slow_core.py --delay 300.
"""
import argparse
import os
import select
import struct
import sys
import time


def unpack(b, i=0):
    """Decode one msgpack value at b[i]; return (value, next index)."""
    t = b[i]
    i += 1
    if t <= 0x7F:
        return t, i
    if t >= 0xE0:
        return t - 0x100, i
    if 0x80 <= t <= 0x8F:
        return _map(b, i, t & 0x0F)
    if 0x90 <= t <= 0x9F:
        return _arr(b, i, t & 0x0F)
    if 0xA0 <= t <= 0xBF:
        n = t & 0x1F
        return bytes(b[i:i + n]).decode("utf-8", "replace"), i + n
    if t == 0xC0:
        return None, i
    if t == 0xC2:
        return False, i
    if t == 0xC3:
        return True, i
    if t in (0xC4, 0xC5, 0xC6):
        w = {0xC4: 1, 0xC5: 2, 0xC6: 4}[t]
        n = int.from_bytes(b[i:i + w], "big")
        i += w
        return bytes(b[i:i + n]), i + n
    if t in (0xD9, 0xDA, 0xDB):
        w = {0xD9: 1, 0xDA: 2, 0xDB: 4}[t]
        n = int.from_bytes(b[i:i + w], "big")
        i += w
        return bytes(b[i:i + n]).decode("utf-8", "replace"), i + n
    if t == 0xCA:
        return struct.unpack(">f", b[i:i + 4])[0], i + 4
    if t == 0xCB:
        return struct.unpack(">d", b[i:i + 8])[0], i + 8
    if 0xCC <= t <= 0xCF:
        w = 1 << (t - 0xCC)
        return int.from_bytes(b[i:i + w], "big"), i + w
    if 0xD0 <= t <= 0xD3:
        w = 1 << (t - 0xD0)
        return int.from_bytes(b[i:i + w], "big", signed=True), i + w
    if t in (0xDC, 0xDD):
        w = 2 if t == 0xDC else 4
        return _arr(b, i + w, int.from_bytes(b[i:i + w], "big"))
    if t in (0xDE, 0xDF):
        w = 2 if t == 0xDE else 4
        return _map(b, i + w, int.from_bytes(b[i:i + w], "big"))
    raise ValueError("unsupported msgpack type 0x%02x" % t)


def _arr(b, i, n):
    out = []
    for _ in range(n):
        v, i = unpack(b, i)
        out.append(v)
    return out, i


def _map(b, i, n):
    out = {}
    for _ in range(n):
        k, i = unpack(b, i)
        v, i = unpack(b, i)
        out[k if not isinstance(k, list) else tuple(k)] = v
    return out, i


def pack(v):
    """Encode None, bool, int, str, list and dict."""
    if v is None:
        return b"\xc0"
    if v is True:
        return b"\xc3"
    if v is False:
        return b"\xc2"
    if isinstance(v, int):
        if 0 <= v <= 0x7F:
            return bytes([v])
        if 0 <= v < 1 << 32:
            return b"\xce" + struct.pack(">I", v)
        return b"\xd3" + struct.pack(">q", v)
    if isinstance(v, str):
        s = v.encode("utf-8")
        n = len(s)
        if n <= 31:
            return bytes([0xA0 | n]) + s
        if n < 1 << 16:
            return b"\xda" + struct.pack(">H", n) + s
        return b"\xdb" + struct.pack(">I", n) + s
    if isinstance(v, list):
        return b"\xdd" + struct.pack(">I", len(v)) + b"".join(pack(x) for x in v)
    if isinstance(v, dict):
        return b"\xdf" + struct.pack(">I", len(v)) + b"".join(pack(k) + pack(x) for k, x in v.items())
    raise TypeError(type(v))


def frame(v):
    p = pack(v)
    return struct.pack(">I", len(p)) + p


def write_all(fd, data):
    view = memoryview(data)
    while len(view):
        n = os.write(fd, view)
        view = view[n:]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--delay", type=int, default=0)
    ap.add_argument("--stall", type=int, default=0)
    ap.add_argument("--exit-after", type=int, default=None)
    ap.add_argument("--stamp", default=None)
    ap.add_argument("--coalesce", action="store_true")
    ap.add_argument("--notify", action="store_true")
    ap.add_argument("--flood", type=int, default=0)
    ap.add_argument("--stderr", type=int, default=0)
    ap.add_argument("--split", type=int, default=0)
    ap.add_argument("--tail", type=int, default=0)
    a = ap.parse_args()
    if a.split and a.tail:
        ap.error("--split and --tail are exclusive")

    out = sys.stdout.fileno()
    inp = sys.stdin.fileno()

    left = a.stderr
    n = 0
    while left > 0:
        n += 1
        line = ("core noise line %d " % n + "e" * 60 + "\n").encode()
        write_all(2, line)
        left -= len(line)

    # one frame, written again and again, so the writer is never the slow end
    left = a.flood
    whole = frame([2, "flood", [{"pad": "x" * 60000}]])
    while left > 0:
        if left >= len(whole):
            write_all(out, whole)
            left -= len(whole)
        else:
            write_all(out, frame([2, "flood", [{"pad": "x" * max(1, left)}]]))
            left = 0

    if a.stall > 0:
        time.sleep(a.stall / 1000.0)

    buf = b""
    held = []          # answers kept for the next ping (--coalesce)
    due = []           # (time, id) of pings still to answer
    later = []         # (time, bytes) of the second part of a split write
    exit_at = None
    ticks = 0
    while True:
        now = time.monotonic()
        wake = [t for t, _ in due] + [t for t, _ in later]
        if exit_at is not None:
            wake.append(exit_at)
        timeout = max(0.0, min(wake) - now) if wake else None
        r, _, _ = select.select([inp], [], [], timeout)
        now = time.monotonic()
        if r:
            chunk = os.read(inp, 65536)
            if not chunk:
                return 0
            buf += chunk
            reply = b""
            while len(buf) >= 4:
                n = struct.unpack(">I", buf[:4])[0]
                if len(buf) < 4 + n:
                    break
                msg, _ = unpack(buf, 4)
                buf = buf[4 + n:]
                if exit_at is None and a.exit_after is not None:
                    exit_at = now + a.exit_after / 1000.0
                if not isinstance(msg, list) or len(msg) < 4 or msg[0] != 0:
                    continue
                mid, method = msg[1], msg[2]
                if method == "ping":
                    due.append((now + a.delay / 1000.0, mid))
                elif a.coalesce:
                    held.append(frame([1, mid, None, "ok"]))
                else:
                    reply += frame([1, mid, None, "ok"])
            if reply:
                write_all(out, reply)
        now = time.monotonic()
        if exit_at is not None and now >= exit_at:
            if a.stamp:
                with open(a.stamp, "w") as f:
                    f.write(repr(time.time()))
            os._exit(0)
        rest = [x for x in later if x[0] <= now]
        if rest:
            later = [x for x in later if x[0] > now]
            write_all(out, b"".join(x[1] for x in rest))
        ready = [d for d in due if d[0] <= now]
        if ready:
            due = [d for d in due if d[0] > now]
            reply = b"".join(held)
            held = []
            for _, mid in ready:
                if a.notify:
                    ticks += 1
                    reply += frame([2, "tick", [{"n": ticks}]])
                pong = frame([1, mid, None, "pong"])
                if a.split:
                    k = len(pong) // 2
                    reply += pong[:k]
                    later.append((now + a.split / 1000.0, pong[k:]))
                else:
                    reply += pong
                if a.tail:
                    note = frame([2, "tail", [{"pad": "t" * 40}]])
                    k = len(note) // 2
                    reply += note[:k]
                    later.append((now + a.tail / 1000.0, note[k:]))
            write_all(out, reply)


if __name__ == "__main__":
    sys.exit(main())
