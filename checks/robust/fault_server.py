#!/usr/bin/env python3
"""Fault-injection server for the robustness checks:
fault_server.py [PORT [AGENT]] (default 8787, "robust-check/1 ocaml-openapi/").

Paths end with a per-run id, so that runs do not share counters:
  /flaky/ID      503, 503, then 200
  /ratelimit/ID  429 with Retry-After: 1, then 200
  /always503/ID  always 503
  /bad/ID        400 with an error body
  /slow/ID       200 after 3 s
  /retrydate/ID  503 with Retry-After as an HTTP date 2 s ahead, then 200
  /ua/ID         200 if the User-Agent starts with AGENT, else 400
  /big/ID        200 with a 64 MiB body
  /stall/ID      200, then 10 bytes of a 1,000-byte body, then nothing for 30 s
  /stallerr/ID   503, then 10 bytes of a 1,000-byte body, then nothing for 30 s
  PUT /upload/ID reads the body (Content-Length or chunked); 200 with
                 {"hits": number of bytes received}
  PUT /early/ID  401 at once, without reading the body, then closes
Successful responses are {"hits": N}, N being the number of requests seen
on that path; errors are {"error": {"type": T, "message": M}}."""
import json, sys, threading, time
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

hits = {}
lock = threading.Lock()

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body, headers=()):
        data = json.dumps(body).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            for k, v in headers:
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def partial(self, status, content_type):
        # The head and the start of a body, then a stall.
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b"0123456789")
            self.wfile.flush()
            time.sleep(30)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def big(self):
        chunk = b"x" * 65536
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(1024 * len(chunk)))
            self.end_headers()
            for _ in range(1024):
                self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def read_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            n = 0
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return n
                n += len(self.rfile.read(size))
                self.rfile.readline()
        return len(self.rfile.read(int(self.headers.get("Content-Length", "0"))))

    def do_PUT(self):
        if self.path.strip("/").split("/")[0] == "early":
            self.close_connection = True
            self.reply(401, {"error": {"type": "authentication_error", "message": "Authentication error"}},
                       [("Connection", "close")])
            return
        try:
            n = self.read_body()
        except (BrokenPipeError, ConnectionResetError, ValueError):
            return
        self.reply(200, {"hits": n})

    def do_GET(self):
        with lock:
            n = hits[self.path] = hits.get(self.path, 0) + 1
        kind = self.path.strip("/").split("/")[0]
        ok = {"hits": n}
        fail = lambda kind, msg: {"error": {"type": kind, "message": msg}}
        if kind == "flaky" and n <= 2:
            self.reply(503, fail("unavailable", "flaky"))
        elif kind == "ratelimit" and n == 1:
            self.reply(429, fail("rate_limited", "rate limited"), [("Retry-After", "1")])
        elif kind == "always503":
            self.reply(503, fail("unavailable", "unavailable"))
        elif kind == "bad":
            self.reply(400, fail("invalid_request", "bad request"))
        elif kind == "retrydate" and n == 1:
            self.reply(503, fail("unavailable", "retry later"), [("Retry-After", formatdate(time.time() + 2, usegmt=True))])
        elif kind == "ua" and not self.headers.get("User-Agent", "").startswith(AGENT):
            self.reply(400, fail("invalid_request", "User-Agent: " + self.headers.get("User-Agent", "")))
        elif kind == "big":
            self.big()
        elif kind == "stall":
            self.partial(200, "application/octet-stream")
        elif kind == "stallerr":
            self.partial(503, "application/json")
        elif kind == "slow":
            time.sleep(3)
            self.reply(200, ok)
        else:
            self.reply(200, ok)

    def log_message(self, *args):
        pass

port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
AGENT = sys.argv[2] if len(sys.argv) > 2 else "robust-check/1 ocaml-openapi/"
ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
