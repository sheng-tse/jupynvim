"""Drives tests/fixtures/kernels/queuekernel.py straight over ZMQ, with no backend, to check what it counts.

  python queue_drive.py FIXTURE DIR

Starts the fixture on free ports (its connection file in DIR, the kernel under a 60 s alarm), then:
  kinfo  a kernel_info_request and an execute_request written together: the run waits behind a request
         that is no run, so it reached the kernel while no run was going (no overlap)
  busy   an execute_request ("sleep:0.3") and another one written together: the second reached the
         kernel while the first was running (one overlap)
and prints "kinfo N" and "busy N", N the fixture's overlaps count after the case (it is reset between
them), or "error TEXT". The fixture is stopped at the end.
"""

import json
import os
import socket
import subprocess
import sys
import time
import uuid

import zmq
from jupyter_client.session import Session


def free_ports(n):
    socks, ports = [], []
    for _ in range(n):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        socks.append(s)
        ports.append(s.getsockname()[1])
    for s in socks:
        s.close()
    return ports


def main():
    fixture, work = sys.argv[1], sys.argv[2]
    shell_port, iopub_port, stdin_port, control_port, hb_port = free_ports(5)
    key = uuid.uuid4().hex
    conn = {"transport": "tcp", "ip": "127.0.0.1", "shell_port": shell_port, "iopub_port": iopub_port,
            "stdin_port": stdin_port, "control_port": control_port, "hb_port": hb_port,
            "key": key, "signature_scheme": "hmac-sha256"}
    path = os.path.join(work, "queue_drive.json")
    with open(path, "w") as f:
        json.dump(conn, f)
    kp = subprocess.Popen(["perl", "-e", "alarm 60; exec @ARGV", sys.executable, fixture, "-f", path],
                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ctx = zmq.Context()
    sh = ctx.socket(zmq.DEALER)
    sh.setsockopt(zmq.LINGER, 0)
    sh.connect("tcp://127.0.0.1:%d" % shell_port)
    io = ctx.socket(zmq.SUB)
    io.setsockopt(zmq.LINGER, 0)
    io.setsockopt(zmq.SUBSCRIBE, b"")
    io.connect("tcp://127.0.0.1:%d" % iopub_port)
    sess = Session(key=key.encode(), signature_scheme="hmac-sha256")
    results = {}

    def send(msg_type, content):
        return sess.send(sh, msg_type, content)["header"]["msg_id"]

    def execute(code):
        return send("execute_request", {"code": code, "silent": False, "store_history": True,
                                        "user_expressions": {}, "allow_stdin": False, "stop_on_error": False})

    def pump(timeout):
        poller = zmq.Poller()
        poller.register(sh, zmq.POLLIN)
        poller.register(io, zmq.POLLIN)
        got = []
        for s, _ in poller.poll(int(timeout * 1000)):
            _, rest = sess.feed_identities(s.recv_multipart())
            msg = sess.deserialize(rest)
            parent = msg.get("parent_header", {}).get("msg_id")
            if s is io and msg["header"]["msg_type"] == "execute_result":
                results[parent] = msg["content"]["data"]["text/plain"]
            got.append((s is sh, msg["header"]["msg_type"], parent))
        return got

    def replies(ids, limit=20):
        want, end = set(ids), time.time() + limit
        while want and time.time() < end:
            for on_shell, _, parent in pump(0.2):
                if on_shell:
                    want.discard(parent)
        return not want

    def overlaps():
        for _ in range(20):
            i = execute("overlaps")
            if not replies([i]):
                return None
            end = time.time() + 1
            while i not in results and time.time() < end:
                pump(0.05)
            if i in results:
                return results[i]
        return None

    try:
        # the kernel is up once it answers a kernel_info_request (sent again until one is answered)
        up = False
        for _ in range(100):
            if replies([send("kernel_info_request", {})], 0.5):
                up = True
                break
        if not up:
            print("error the fixture never answered a kernel_info_request")
            return 1
        # (an overlaps query first: once one has its result, iopub is subscribed)
        if overlaps() is None:
            print("error the fixture's iopub gave no result")
            return 1
        replies([execute("reset")])
        a = send("kernel_info_request", {})
        b = execute("x")
        if not replies([a, b]):
            print("error the kinfo case got no replies")
            return 1
        print("kinfo %s" % overlaps())
        replies([execute("reset")])
        a = execute("sleep:0.3")
        b = execute("x")
        if not replies([a, b]):
            print("error the busy case got no replies")
            return 1
        print("busy %s" % overlaps())
        return 0
    finally:
        sh.close()
        io.close()
        ctx.term()
        kp.kill()
        kp.wait()


if __name__ == "__main__":
    sys.exit(main())
