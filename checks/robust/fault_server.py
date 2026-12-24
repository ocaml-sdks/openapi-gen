#!/usr/bin/env python3
"""Fault-injection server for the robustness checks:
fault_server.py [PORT [AGENT]] (default 8787, "robust-check/1 ocaml-openapi/").
It also listens on PORT+1: another origin, for redirects.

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
  /stallbig/ID   400, then 70,000 bytes of a 1,000,000-byte body, then nothing
                 for 30 s
  /stall302/ID   302 to /x/ID, then 10 bytes of a 1,000-byte body, then
                 nothing for 30 s
  /primary/ID    403 with x-ratelimit-remaining: 0 and x-ratelimit-reset 2 s
                 ahead (GitHub's primary limit) until then, then 200
  /primaryfar/ID 403, x-ratelimit-remaining: 0, reset in an hour
  /secondary/ID  403 with a secondary-limit message and Retry-After: 1,
                 then 200
  /secondarymin/ID 403 with a secondary-limit message, no Retry-After, then
                 200 if the next request comes at least 0.9 s later, else
                 403 for good (retried too early)
  /conflict/ID   409, then 200
  /x/ID          200, with x-ratelimit-remaining: 59 and a request id
  PUT /upload/ID reads the body (Content-Length or chunked); 200 with
                 {"hits": number of bytes received}
  PUT /range/ID  as /upload, with a Content-Range header (bytes A-B/T): 200
                 if B-A+1 bytes were received, else 400
  PUT /early/ID  401 at once, without reading the body, then closes
  POST /post503/ID   503, then 200
  POST /postlimit/ID 429 with Retry-After: 1, then 200
  POST /idem/ID      needs an Idempotency-Key: 503, then 200 if the key is
                     the first request's, else 400
  POST /idemfixed/ID as /idem, the key being "caller-key"
Redirects:
  /r301/ID       301 to /creds/yes/ID (same origin)
  /r302x/ID      302 to /creds/no/ID on PORT+1 (another origin)
  /creds/yes/ID  200 with an Authorization header, else 401
  /creds/no/ID   200 without an Authorization header, else 400
  POST /r303/ID  303 to ../seeget/ID; GET /seeget/ID: 200 without a body
  POST /r307/ID  307 to /echo/ID; POST /echo/ID: 200 if it has 1234 bytes
  PUT /r307/ID   reads the body, then 307 to /echo/ID
  /loop/ID       302 to itself
  /moved/ID, /dl302/ID  302 to /x/ID
  /away/ID       302 to http://not-local.invalid/x/ID, plain http to a
                 host that is not local
Truncated bodies (the connection closed early):
  /truncchunked/ID  200, chunked: one 1000-byte chunk, no last chunk
  /truncshort/ID    200, Content-Length: 2000, 1000 bytes
  /trunconce/ID     as /truncchunked, then 200 with the whole body
  POST /truncchunked/ID  as GET, after reading the request body
Review fixes:
  /tofile/ID     302 to file://CWD/checks/robust/outcomes.expected
  /links/ID      ?page=1 (or none): [1], with two Link headers, rel="prev"
                 then REL="NEXT" (to ?page=2, with a fragment); ?page=2: [2]
GitHub:
  /etag/ID       200 {"hits": N} with ETag "v-PATH" and X-Poll-Interval: 60;
                 304 (with a Content-Length, no body) if If-None-Match is it
  /etagauth/ID   the same, the ETag naming the request's token; a
                 validator from another token is a 400
  /accept/ID     200 if Accept is application/vnd.github.raw, else 415
  /target/...    200, the request target as received (text); / too
  /whoami/ID     200, the Authorization and X-Client headers (text: "A; X")
  /fresh/ID      (GET, POST, PUT) 200 {"hits": N} if Authorization is
                 "Bearer fresh", else 401 (an expired token)
  /gzip/ID       200, 100,000 bytes, compressed with gzip if the request
                 accepts it (Content-Length the compressed size), the
                 encoding in X-Encoded
Pacing:
  /inflight/ID   200 after 0.3 s, with {"hits": the most requests in flight
                 at once on that path so far}
Successful responses are {"hits": N}, N being the number of requests seen
on that path; errors are {"error": {"type": T, "message": M}} (GitHub's
{"message": M} for rate limits)."""
import gzip, json, os, sys, threading, time
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

hits = {}
state = {}
inflight = {}
lock = threading.Lock()
SECONDARY = "You have exceeded a secondary rate limit. Please wait a few minutes before you try again."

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

    def partial(self, status, content_type, sent=10, length=1000, headers=()):
        # The head and the start of a body, then a stall.
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(length))
            for k, v in headers:
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write((b"0123456789" * (sent // 10 + 1))[:sent])
            self.wfile.flush()
            time.sleep(30)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def truncated(self, chunked):
        # 1000 bytes of a body, then the connection closed.
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            if chunked:
                self.send_header("Transfer-Encoding", "chunked")
            else:
                self.send_header("Content-Length", "2000")
            self.send_header("Connection", "close")
            self.end_headers()
            data = b"t" * 1000
            if chunked:
                self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
            else:
                self.wfile.write(data)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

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

    def count(self):
        with lock:
            n = hits[self.path] = hits.get(self.path, 0) + 1
        return n

    def fresh(self, n):
        if self.headers.get("Authorization") == "Bearer fresh":
            self.reply(200, {"hits": n})
        else:
            self.reply(401, {"error": {"type": "authentication_error", "message": "token expired"}})

    def redirect(self, status, location):
        self.reply(status, {"redirect": location}, [("Location", location)])

    def do_POST(self):
        n = self.count()
        kind = self.path.strip("/").split("/")[0]
        rest = self.path.strip("/").split("/", 1)[1] if "/" in self.path.strip("/") else ""
        try:
            size = self.read_body()
        except (BrokenPipeError, ConnectionResetError, ValueError):
            return
        if kind == "truncchunked":
            self.truncated(True)
            return
        if kind == "r303":
            self.redirect(303, "../seeget/" + rest)
            return
        if kind == "r307":
            self.redirect(307, "/echo/" + rest)
            return
        if kind == "echo":
            if size == 1234:
                self.reply(200, {"hits": size})
            else:
                self.reply(400, {"error": {"type": "invalid_request", "message": "%d bytes" % size}})
            return
        if kind == "seeget":
            self.reply(405, {"error": {"type": "invalid_request", "message": "POST after a 303"}})
            return
        if kind == "fresh":
            self.fresh(n)
            return
        fail = lambda kind, msg: {"error": {"type": kind, "message": msg}}
        key = self.headers.get("Idempotency-Key")
        if kind == "post503" and n == 1:
            self.reply(503, fail("unavailable", "try again"))
        elif kind == "postlimit" and n == 1:
            self.reply(429, fail("rate_limited", "rate limited"), [("Retry-After", "1")])
        elif kind in ("idem", "idemfixed"):
            with lock:
                first = state.setdefault(self.path, key)
            if not key or (kind == "idemfixed" and key != "caller-key"):
                self.reply(400, fail("invalid_request", "Idempotency-Key: " + str(key)))
            elif n == 1:
                self.reply(503, fail("unavailable", "try again"))
            elif key != first:
                self.reply(400, fail("invalid_request", "another Idempotency-Key: " + key))
            else:
                self.reply(200, {"hits": n})
        else:
            self.reply(200, {"hits": n})

    def do_PUT(self):
        if self.path.strip("/").split("/")[0] == "range":
            try:
                n = self.read_body()
            except (BrokenPipeError, ConnectionResetError, ValueError):
                return
            a, b = self.headers.get("Content-Range", "bytes 0-0/1").split(" ")[1].split("/")[0].split("-")
            expected = int(b) - int(a) + 1
            if n == expected:
                self.reply(200, {"hits": n})
            else:
                self.reply(400, {"error": {"type": "invalid_request",
                                           "message": "%d bytes received, %d expected" % (n, expected)}})
            return
        if self.path.strip("/").split("/")[0] == "fresh":
            try:
                self.read_body()
            except (BrokenPipeError, ConnectionResetError, ValueError):
                return
            self.fresh(self.count())
            return
        if self.path.strip("/").split("/")[0] == "r307":
            try:
                self.read_body()
            except (BrokenPipeError, ConnectionResetError, ValueError):
                return
            self.redirect(307, "/echo/" + self.path.strip("/").split("/", 1)[1])
            return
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
        n = self.count()
        now = time.time()
        kind = self.path.strip("/").split("/")[0]
        if kind in ("target", ""):
            data = self.path.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if kind == "fresh":
            self.fresh(n)
            return
        if kind == "gzip":
            data, encoding = b"z" * 100000, "identity"
            if "gzip" in self.headers.get("Accept-Encoding", ""):
                data, encoding = gzip.compress(data), "gzip"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(data)))
            if encoding == "gzip":
                self.send_header("Content-Encoding", "gzip")
            self.send_header("X-Encoded", encoding)
            self.end_headers()
            self.wfile.write(data)
            return
        if kind == "whoami":
            data = ("%s; %s" % (self.headers.get("Authorization"), self.headers.get("X-Client"))).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if kind in ("etag", "etagauth"):
            token = (self.headers.get("Authorization") or "").split(" ")[-1]
            tag = '"v-%s%s"' % (self.path, "-" + token if kind == "etagauth" else "")
            inm = self.headers.get("If-None-Match")
            if inm is not None and inm != tag:
                return self.reply(400, {"error": {"type": "invalid_request", "message": "If-None-Match " + inm}})
            if inm == tag:
                try:
                    self.send_response(304)
                    self.send_header("ETag", tag)
                    self.send_header("X-Poll-Interval", "60")
                    self.send_header("Content-Length", "11")
                    self.end_headers()
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            return self.reply(200, {"hits": n}, [("ETag", tag), ("X-Poll-Interval", "60")])
        if kind == "accept":
            if self.headers.get("Accept") == "application/vnd.github.raw":
                return self.reply(200, {"hits": n})
            return self.reply(415, {"error": {"type": "invalid_request", "message": "Accept: " + str(self.headers.get("Accept"))}})
        if kind == "tofile":
            return self.redirect(302, "file://" + os.getcwd() + "/checks/robust/outcomes.expected")
        if kind == "links":
            base, _, query = self.path.partition("?")
            page = 2 if "page=2" in query else 1
            if page == 2:
                return self.reply(200, [2])
            data = json.dumps([1]).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Link", '<http://127.0.0.1:%d%s?page=0>; rel="prev"' % (port, base))
            self.send_header("Link", '<http://127.0.0.1:%d%s?per_page=1&page=2#frag>; REL="NEXT"' % (port, base))
            self.end_headers()
            self.wfile.write(data)
            return
        rest = self.path.strip("/").split("/", 1)[1] if "/" in self.path.strip("/") else ""
        auth = self.headers.get("Authorization")
        if kind == "r301":
            return self.redirect(301, "/creds/yes/" + rest)
        if kind == "r302x":
            return self.redirect(302, "http://127.0.0.1:%d/creds/no/%s" % (port + 1, rest))
        if kind == "creds":
            want = rest.split("/")[0]
            if (want == "yes") == (auth is not None):
                return self.reply(200, {"hits": n})
            return self.reply(401 if want == "yes" else 400,
                              {"error": {"type": "credentials", "message": "Authorization: " + str(auth)}})
        if kind == "seeget":
            body = self.headers.get("Content-Length", "0")
            if body in ("", "0") and "Transfer-Encoding" not in self.headers:
                return self.reply(200, {"hits": n})
            return self.reply(400, {"error": {"type": "invalid_request", "message": "a body after a 303"}})
        if kind == "loop":
            return self.redirect(302, self.path)
        if kind in ("moved", "dl302"):
            return self.redirect(302, "/x/" + rest)
        if kind == "away":
            return self.redirect(302, "http://not-local.invalid/x/" + rest)
        if kind == "inflight":
            with lock:
                cur = inflight[self.path] = inflight.get(self.path, 0) + 1
                peak = state[self.path] = max(state.get(self.path, 0), cur)
            time.sleep(0.3)
            with lock:
                inflight[self.path] -= 1
                peak = state[self.path]
            return self.reply(200, {"hits": peak})
        limited = lambda msg, headers: self.reply(403, {"message": msg, "documentation_url": "https://docs.github.com/rest"},
                                                  headers + [("X-GitHub-Request-Id", "C0DE:%d" % n)])
        ok = {"hits": n}
        fail = lambda kind, msg: {"error": {"type": kind, "message": msg}}
        if kind == "flaky" and n <= 2:
            self.reply(503, fail("unavailable", "flaky"))
        elif kind == "ratelimit" and n == 1:
            self.reply(429, fail("rate_limited", "rate limited"), [("Retry-After", "1")])
        elif kind in ("primary", "primaryfar"):
            with lock:
                reset = state.setdefault(self.path, int(now) + (2 if kind == "primary" else 3600))
            if now < reset:
                limited("API rate limit exceeded for 127.0.0.1.",
                        [("X-RateLimit-Limit", "60"), ("X-RateLimit-Remaining", "0"), ("X-RateLimit-Reset", str(reset))])
            else:
                self.reply(200, ok)
        elif kind == "secondary" and n == 1:
            limited(SECONDARY, [("X-RateLimit-Remaining", "4999"), ("Retry-After", "1")])
        elif kind == "secondarymin":
            with lock:
                last = state.get(self.path)
                state[self.path] = now
                banned = state.get(self.path + "/banned", False)
                if n == 2 and now - last < 0.9:
                    banned = state[self.path + "/banned"] = True
            if n == 1 or banned:
                limited(SECONDARY, [("X-RateLimit-Remaining", "4999")])
            else:
                self.reply(200, ok)
        elif kind == "conflict" and n == 1:
            self.reply(409, fail("conflict", "conflict"))
        elif kind == "x":
            self.reply(200, ok, [("X-RateLimit-Remaining", "59"), ("X-GitHub-Request-Id", "C0DE:%d" % n),
                                 ("Set-Cookie", "session=secret")])
        elif kind == "always503":
            self.reply(503, fail("unavailable", "unavailable"))
        elif kind == "bad":
            self.reply(400, fail("invalid_request", "bad request"))
        elif kind == "retrydate" and n == 1:
            self.reply(503, fail("unavailable", "retry later"), [("Retry-After", formatdate(time.time() + 2, usegmt=True))])
        elif kind == "ua" and not self.headers.get("User-Agent", "").startswith(AGENT):
            self.reply(400, fail("invalid_request", "User-Agent: " + self.headers.get("User-Agent", "")))
        elif kind in ("truncchunked", "truncshort") or (kind == "trunconce" and n == 1):
            self.truncated(kind != "truncshort")
        elif kind == "trunconce":
            self.reply(200, ok)
        elif kind == "big":
            self.big()
        elif kind == "stall":
            self.partial(200, "application/octet-stream")
        elif kind == "stallerr":
            self.partial(503, "application/json")
        elif kind == "stallbig":
            self.partial(400, "application/json", sent=70000, length=1000000)
        elif kind == "stall302":
            self.partial(302, "text/plain", headers=[("Location", "/x/" + rest)])
        elif kind == "slow":
            time.sleep(3)
            self.reply(200, ok)
        else:
            self.reply(200, ok)

    def log_message(self, *args):
        pass

port = int(sys.argv[1]) if len(sys.argv) > 1 else 8787
AGENT = sys.argv[2] if len(sys.argv) > 2 else "robust-check/1 ocaml-openapi/"
other = ThreadingHTTPServer(("127.0.0.1", port + 1), Handler)
threading.Thread(target=other.serve_forever, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
