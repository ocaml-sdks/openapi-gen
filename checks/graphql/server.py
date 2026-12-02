#!/usr/bin/env python3
"""A fake GraphQL server for checks/graphql: server.py [PORT] (default 8805).

POST /graphql/CASE/ID, with {"query", "variables"}; paths end with a
per-run id, so that runs do not share counters. Answers, with status 200
unless said otherwise:
  data        {"data": {"viewer": {"login": "octocat"}}}
  errors      {"errors": [NOT_FOUND]} (no data)
  partial     {"data": {"viewer": null}, "errors": [NOT_FOUND]}
  limited     RATE_LIMITED with x-ratelimit-remaining: 0 and
              x-ratelimit-reset a second ahead, then data
  limitedfar  RATE_LIMITED, reset in an hour
  timeout     502 (GitHub's 10 s timeout), then data
  timeout_mutation  the same (for a mutation, not sent again)
  connection  a 2-page connection, by the variable "after": nodes a, b
              (endCursor "c2"), then c
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

counts = {}
NOT_FOUND = {"type": "NOT_FOUND", "path": ["viewer"], "locations": [{"line": 1, "column": 3}],
             "message": "Could not resolve to a User."}
DATA = {"data": {"viewer": {"login": "octocat"}}}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, status, obj, headers=()):
        body = json.dumps(obj).encode() if obj is not None else b"Bad Gateway"
        self.send_response(status)
        self.send_header("Content-Type", "application/json" if obj is not None else "text/plain")
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        request = json.loads(self.rfile.read(n) or b"{}")
        parts = self.path.strip("/").split("/")
        if len(parts) != 3 or parts[0] != "graphql":
            return self.answer(404, {"message": "Not Found"})
        case, key = parts[1], self.path
        counts[key] = counts.get(key, 0) + 1
        first = counts[key] == 1
        if case == "data":
            self.answer(200, DATA)
        elif case == "errors":
            self.answer(200, {"errors": [NOT_FOUND]})
        elif case == "partial":
            self.answer(200, {"data": {"viewer": None}, "errors": [NOT_FOUND]})
        elif case in ("limited", "limitedfar"):
            if first or case == "limitedfar":
                reset = int(time.time()) + (1 if case == "limited" else 3600)
                self.answer(200, {"errors": [{"type": "RATE_LIMITED", "message": "API rate limit exceeded"}]},
                            [("x-ratelimit-remaining", "0"), ("x-ratelimit-reset", str(reset))])
            else:
                self.answer(200, DATA, [("x-ratelimit-remaining", "4999")])
        elif case in ("timeout", "timeout_mutation"):
            if first:
                self.answer(502, None)
            else:
                self.answer(200, DATA)
        elif case == "connection":
            after = (request.get("variables") or {}).get("after")
            if after is None:
                page = {"nodes": [{"login": "a"}, {"login": "b"}], "pageInfo": {"hasNextPage": True, "endCursor": "c2"}}
            elif after == "c2":
                page = {"nodes": [{"login": "c"}], "pageInfo": {"hasNextPage": False, "endCursor": "c3"}}
            else:
                return self.answer(200, {"errors": [{"message": "bad cursor " + str(after)}]})
            self.answer(200, {"data": {"viewer": {"followers": page}}})
        else:
            self.answer(404, {"message": "Not Found"})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8805
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
