#!/usr/bin/env python3
"""A release host that never stops sending, for the installer's size cap.

    python3 chunked_server.py [BYTES_PER_SECOND]

Listens on 127.0.0.1 at a port the system picks, prints that port on a line
of its own, and answers every GET with 200 and a body sent with
Transfer-Encoding: chunked: no Content-Length, and no last chunk, so the
reply has no length and no end. A curl before 8.4 does not stop such a
reply at --max-filesize; the installer's own watch of the file has to.

BYTES_PER_SECOND paces each reply (0 or absent: as fast as the socket
takes it). The server stops itself once it has sent 512 MiB in all or has
run for 60 seconds, whichever comes first, so a test that dies leaves
nothing running for long. It uses the standard library only and touches no
file.
"""
import os
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

LIMIT_BYTES = 512 * 1024 * 1024
LIMIT_SECONDS = 60
CHUNK = 65536

rate = int(sys.argv[1]) if len(sys.argv) > 1 else 0
sent = 0
sent_lock = threading.Lock()


class Endless(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        global sent
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        block = b"x" * CHUNK
        frame = b"%x\r\n" % CHUNK + block + b"\r\n"
        pause = CHUNK / rate if rate > 0 else 0
        try:
            while True:
                self.wfile.write(frame)
                self.wfile.flush()
                with sent_lock:
                    sent += CHUNK
                    if sent >= LIMIT_BYTES:
                        os._exit(0)
                if pause:
                    time.sleep(pause)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def log_message(self, *args):
        pass


class Server(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True


def main():
    server = Server(("127.0.0.1", 0), Endless)
    threading.Timer(LIMIT_SECONDS, lambda: os._exit(0)).start()
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
