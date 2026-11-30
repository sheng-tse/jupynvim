"""A Jupyter kernel that stops reading its shell socket, the way ipykernel 7 does.

ipykernel 7 (measured with 7.1.0 and 7.3.0 on macOS, pyzmq 27, libzmq 4.3.5) sometimes does not read a shell
request that reached it while it was still answering the one before: the request stays in the socket, with
every request that follows on the same connection, until a message arrives from another connection. Then
all of them are read, in order. This kernel does that on purpose and every time, so the backend's answer to
it can be tested:

  python stallkernel.py -f CONNECTION_FILE [--log FILE] [--mute] [--late SECONDS] [--deaf-iopub N]

It speaks the protocol on the ports of the connection file (shell ROUTER, iopub PUB), signed with its key.
The first connection that sends anything is the backend's. Then:

  execute_request whose code starts with "#stall"   is held, with everything the backend sends after it,
                                                    until another connection sends a message
  execute_request whose code starts with "sleep:N"  keeps the kernel busy for N seconds (it reads nothing
                                                    meanwhile, as a kernel running a long cell)
  any other execute_request                         prints its code to stdout
  kernel_info_request, comm_msg, others             answered or just reported busy and idle
  --mute                                            another connection never releases what is held
  --late SECONDS                                    reads nothing for that long after its sockets are bound
                                                    (a kernel slow to read its first request, as IRkernel
                                                    and IJulia are: the iopub subscription is in by then)
  --deaf-iopub N                                    publishes nothing on iopub while it answers the first N
                                                    requests it reads: what a client sees of a PUB socket
                                                    that has not taken its subscription in yet (it drops
                                                    what it publishes until then)

With --log every message read is appended to FILE as "<epoch seconds> peer=<hex of the connection's
identity> <msg_type> <msg_id> primary|other", so a test can count the connections that were made.

A kernelspec for it must hold {"jupynvim": {"ports": "reserved"}} in its metadata.
"""

import json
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
log_path = arg("--log")
mute = "--mute" in sys.argv
late = float(arg("--late", "0"))
deaf_iopub = int(arg("--deaf-iopub", "0"))
log = open(log_path, "a", buffering=1) if log_path else None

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
primary = None
held = []
handled = 0


def publish(msg_type, content, parent):
    if deaf_iopub and handled <= deaf_iopub:
        return
    sess.send(iopub, msg_type, content, parent=parent, ident=[msg_type.encode()])


def status(state, parent):
    publish("status", {"execution_state": state}, parent)


def handle(idents, msg):
    """Reads one request as the kernel does: busy, the work, the reply, idle."""
    global count, handled
    handled += 1
    mt = msg["header"]["msg_type"]
    status("busy", msg)
    if mt == "kernel_info_request":
        sess.send(shell, "kernel_info_reply", {
            "status": "ok", "protocol_version": "5.3", "implementation": "stallkernel",
            "implementation_version": "1.0", "banner": "stallkernel",
            "language_info": {"name": "python", "version": "3.12", "mimetype": "text/x-python",
                              "file_extension": ".py"},
            "help_links": [],
        }, parent=msg, ident=idents)
    elif mt == "execute_request":
        code = msg["content"].get("code", "")
        count += 1
        publish("execute_input", {"code": code, "execution_count": count}, msg)
        if code.startswith("sleep:"):
            time.sleep(float(code[len("sleep:"):]))
        else:
            publish("stream", {"name": "stdout", "text": code + "\n"}, msg)
        sess.send(shell, "execute_reply", {"status": "ok", "execution_count": count, "payload": [],
                                           "user_expressions": {}}, parent=msg, ident=idents)
    elif mt == "complete_request":
        sess.send(shell, "complete_reply", {"status": "ok", "matches": [], "cursor_start": 0,
                                            "cursor_end": 0, "metadata": {}}, parent=msg, ident=idents)
    elif mt == "inspect_request":
        sess.send(shell, "inspect_reply", {"status": "ok", "found": False, "data": {}, "metadata": {}},
                  parent=msg, ident=idents)
    status("idle", msg)


status("starting", None)
time.sleep(late)
while True:
    if not shell.poll(100):
        continue
    idents, rest = sess.feed_identities(shell.recv_multipart())
    msg = sess.deserialize(rest)
    peer = bytes(idents[0])
    if primary is None:
        primary = peer
    mt = msg["header"]["msg_type"]
    if log:
        log.write(f"{time.time():.3f} peer={peer.hex()} {mt} {msg['header']['msg_id']} "
                  f"{'primary' if peer == primary else 'other'}\n")
    if peer != primary:
        # a message from another connection wakes the kernel: it reads what it held, in order
        handle(idents, msg)
        if not mute:
            while held:
                handle(*held.pop(0))
        continue
    stalls = mt == "execute_request" and msg["content"].get("code", "").startswith("#stall")
    if stalls or held:
        held.append((idents, msg))
        continue
    handle(idents, msg)
