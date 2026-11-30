"""A Jupyter kernel that records how its requests reach it, for the one-run-at-a-time rule.

ipykernel 7 can stop reading its shell socket for good when an execute_request reaches it while the run
before it is still running or before that run's idle status. The backend therefore writes a kernel's next
run only once the run before it is over (core/src/kernel/gate.rs). This kernel checks that from the
kernel's side, and measures how long the backend takes:

  python queuekernel.py -f CONNECTION_FILE

It speaks the protocol on the ports of the connection file (shell ROUTER, iopub PUB), signed with its key,
and reads one shell message at a time: status busy, the work, a drain, the reply, status idle. The drain of
an execute_request reads every message already waiting in the shell socket into a backlog (read in order,
handled before the socket is read again); each execute_request found there is one that reached the kernel
while the run before it was not over, and counts as an overlap. The drain comes before the reply: once the
reply is out the backend may count the run as over (its idle status lost, the next run goes one second
after the reply), and a host that holds this process a moment after the reply would make that next run
one the drain finds. A request that is no run (kernel_info_request, complete_request, inspect_request) is
answered with no drain: the backend writes those at once, and a run written behind one (the notebook's
setup run right after the kernel_info_request that tells the backend the kernel is up, or a run behind
the kernel_info_request the backend sends to a kernel that seems to have stopped reading) reached the
kernel while no run was going.

It keeps three records:
  order     the msg_type of every message it handled, in the order handled
  overlaps  the execute_requests the drain found waiting
  gaps      milliseconds from the idle status of a run to the moment the kernel read the next
            execute_request from its socket (a gap of 1000 or more is not kept); the requests that
            read a record (overlaps, gaps, order, reset) neither end a gap nor start one

Execute codes (each non-silent one first publishes execute_input, the count rising by one):
  sleep:S    busy for S seconds (it reads nothing meanwhile, as a kernel running a long cell), then
             prints "slept S"
  raw:TEXT   after 0.3 s writes TEXT and a newline straight to the process's stdout (fd 1), as a
             subprocess of a "!cmd" does, and publishes no stream
  noidle     prints "noidle", replies, and never publishes idle
  idlefirst:S  prints "idlefirst S", publishes idle, and S seconds later sends the reply, as ipykernel 7
             does when its shell thread is slow (the reply of a run can come after its idle status);
             a request that reaches the kernel meanwhile is an overlap
  overlaps   the overlaps count, as an execute_result (text/plain)
  gaps       the gaps, a JSON list, as an execute_result
  order      the order, a JSON list without this request itself, as an execute_result
  reset      zeroes overlaps, gaps and order (this request is not recorded)
  anything else is printed as it is
A silent request publishes no input, no stream and no result, and does not count; one whose code
mentions matplotlib (the notebook's own setup run after its start) is busy for 0.3 s, as a kernel
importing it is.

kernel_info_reply names the language python. complete_request gets the match "queue", inspect_request
found false; any other message is only answered with busy and idle. A kernelspec for it must hold
{"jupynvim": {"ports": "reserved"}} in its metadata.
"""

import json
import os
import sys
import threading
import time

import zmq
from jupyter_client.session import Session


def arg(name, default=None):
    if name in sys.argv:
        i = sys.argv.index(name)
        return sys.argv[i + 1] if i + 1 < len(sys.argv) else default
    return default


conn = json.load(open(arg("-f")))

ctx = zmq.Context()
shell = ctx.socket(zmq.ROUTER)
iopub = ctx.socket(zmq.PUB)
addr = f"{conn['transport']}://{conn['ip']}"
shell.bind(f"{addr}:{conn['shell_port']}")
iopub.bind(f"{addr}:{conn['iopub_port']}")
# the backend waits until all five ports answer before it counts a kernel as started
stdin_sock = ctx.socket(zmq.ROUTER)
stdin_sock.bind(f"{addr}:{conn['stdin_port']}")
control = ctx.socket(zmq.ROUTER)
control.bind(f"{addr}:{conn['control_port']}")
hb = ctx.socket(zmq.REP)
hb.bind(f"{addr}:{conn['hb_port']}")


def heartbeat():
    while True:
        try:
            hb.send(hb.recv())
        except zmq.ZMQError:
            return


threading.Thread(target=heartbeat, daemon=True).start()
sess = Session(key=conn["key"].encode(), signature_scheme=conn.get("signature_scheme", "hmac-sha256"))

count = 0
order = []
overlaps = 0
gaps = []
idle_at = None   # when the last execute's idle status went out, until the next execute is read
backlog = []
MEASURE = ("overlaps", "gaps", "order", "reset")   # the codes that read or clear a record


def publish(msg_type, content, parent):
    sess.send(iopub, msg_type, content, parent=parent, ident=[msg_type.encode()])


def status(state, parent):
    publish("status", {"execution_state": state}, parent)


def stream(text, parent):
    publish("stream", {"name": "stdout", "text": text}, parent)


def result(text, parent):
    publish("execute_result", {"execution_count": count, "data": {"text/plain": text}, "metadata": {}}, parent)


def drain():
    """Reads every message already waiting in the shell socket, in order."""
    global overlaps
    while shell.poll(0):
        idents, rest = sess.feed_identities(shell.recv_multipart())
        msg = sess.deserialize(rest)
        backlog.append((idents, msg))
        if msg["header"]["msg_type"] == "execute_request":
            overlaps += 1


def run(code, silent, msg):
    """The work of one execute_request. Returns False for a run that never goes idle."""
    global overlaps, gaps, order
    if silent and "matplotlib" in code:
        time.sleep(0.3)
    elif code.startswith("sleep:"):
        secs = code[len("sleep:"):]
        time.sleep(float(secs))
        if not silent:
            stream(f"slept {secs}\n", msg)
    elif code.startswith("raw:"):
        time.sleep(0.3)
        os.write(1, (code[len("raw:"):] + "\n").encode())
        time.sleep(0.05)   # the backend reads its pipe a moment after the write
    elif code == "overlaps":
        if not silent:
            result(str(overlaps), msg)
    elif code == "gaps":
        if not silent:
            result(json.dumps(gaps), msg)
    elif code == "order":
        if not silent:
            result(json.dumps(order[:-1]), msg)
    elif code == "reset":
        overlaps, gaps, order = 0, [], []
    elif code == "noidle":
        if not silent:
            stream("noidle\n", msg)
        return False
    elif not silent:
        stream(code + "\n", msg)
    return True


def handle(idents, msg):
    """Reads one request as the kernel does: busy, the work, the drain (an execute_request's), the reply, idle."""
    global count, idle_at
    mt = msg["header"]["msg_type"]
    order.append(mt)
    status("busy", msg)
    goes_idle = True
    if mt == "kernel_info_request":
        sess.send(shell, "kernel_info_reply", {
            "status": "ok", "protocol_version": "5.3", "implementation": "queuekernel",
            "implementation_version": "1.0", "banner": "queuekernel",
            "language_info": {"name": "python", "version": "3.12", "mimetype": "text/x-python",
                              "file_extension": ".py"},
            "help_links": [],
        }, parent=msg, ident=idents)
    elif mt == "execute_request":
        code = msg["content"].get("code", "")
        silent = bool(msg["content"].get("silent", False))
        if not silent:
            count += 1
            publish("execute_input", {"code": code, "execution_count": count}, msg)
        if code.startswith("idlefirst:"):
            # idle first, the reply S seconds later
            secs = code[len("idlefirst:"):]
            if not silent:
                stream(f"idlefirst {secs}\n", msg)
            status("idle", msg)
            idle_at = time.perf_counter()
            time.sleep(float(secs))
            # the drain before the reply: once it is sent the run is over, and the next request may come at
            # once (a drain after it, the process held a moment by a busy host, counted that one as an overlap)
            drain()
            sess.send(shell, "execute_reply", {"status": "ok", "execution_count": count, "payload": [],
                                               "user_expressions": {}}, parent=msg, ident=idents)
            return
        goes_idle = run(code, silent, msg)
        drain()
        sess.send(shell, "execute_reply", {"status": "ok", "execution_count": count, "payload": [],
                                           "user_expressions": {}}, parent=msg, ident=idents)
    elif mt == "complete_request":
        pos = msg["content"].get("cursor_pos", 0)
        sess.send(shell, "complete_reply", {"status": "ok", "matches": ["queue"], "cursor_start": 0,
                                            "cursor_end": pos, "metadata": {}}, parent=msg, ident=idents)
    elif mt == "inspect_request":
        sess.send(shell, "inspect_reply", {"status": "ok", "found": False, "data": {}, "metadata": {}},
                  parent=msg, ident=idents)
    if goes_idle:
        status("idle", msg)
    if mt == "execute_request":
        measuring = msg["content"].get("code", "") in MEASURE
        idle_at = time.perf_counter() if goes_idle and not measuring else None


status("starting", None)
while True:
    if backlog:
        idents, msg = backlog.pop(0)
    else:
        if not shell.poll(50):
            continue
        woke = time.perf_counter()
        idents, rest = sess.feed_identities(shell.recv_multipart())
        msg = sess.deserialize(rest)
        if msg["header"]["msg_type"] == "execute_request":
            if idle_at is not None and msg["content"].get("code", "") not in MEASURE:
                gap = (woke - idle_at) * 1000
                if gap < 1000:
                    gaps.append(round(gap, 3))
            idle_at = None
    handle(idents, msg)
