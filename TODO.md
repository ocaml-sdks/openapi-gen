# To do

The work planned on openapi-gen: the generator, the runtime, the
runners and openapi-oauth2. A finished item is deleted from this list:
[CHANGES.md](CHANGES.md) says what was done.

## Release

- **Release 0.1.0**, with graphql-gen's packages. Checked again on
  2026-12-12, after the settings of a call moved into the client and
  `openapi-jwt-webcrypto` was added: `opam lint` and `dune-release lint`
  of every package, and, in CI, in both repositories, each package
  installed by opam on its own, the lower bounds, and the tests on Linux
  and macOS. Left: tagging and submitting.
- **The SDKs, at the release after 0.1.0.** openapi-async no longer
  includes libcurl's backend: the SDKs' Async programs, tests and
  examples must link `openapi-async-curl` (or `openapi-async-httpc`)
  once they build against that release, and their `-async` packages'
  descriptions, which say "openapi-async (libcurl)", should name the
  backends.

## Runners

- **Credentials that the generated `Api` cannot express**: HTTP basic
  authentication, API keys in the query or in a cookie, and requirements
  that combine several schemes. They fall back to a bearer token from
  `NAME_TOKEN`.
- **Connections that each host gets right.** The libcurl backends pool
  connections and send concurrent requests over one HTTP/2 connection;
  the cohttp and Eio backends open a connection for each request, and no
  backend caps the connections to a host. What is left, after the design
  notes in [dev/notes/http-transport.md](dev/notes/http-transport.md):
  - a pool for Eio: a thread that drives libcurl's multi interface, as
    the notes propose, or `httpun` and `h2` for a backend without C;
  - a cap on the connections to a host, for a pool of HTTP/1.1
    connections such as R2's or S3's, shared by the program's clients.
    Waiting for a place must not count in an attempt's timeout, a
    cancelled request must give its place back, and a streamed response
    must keep it until its end. Choosing the HTTP version per host is
    not needed: libcurl already negotiates it by ALPN. On 2026-12-11,
    `api.cloudflare.com` and `storage.googleapis.com` accepted HTTP/2,
    while R2's S3 endpoint and S3 chose HTTP/1.1, whose connections
    libcurl keeps for reuse;
  - idle HTTP/2 connections pinged or closed before a load balancer drops
    them;
  - HTTP/3 as an option, where libcurl has it.

  Pacing already caps how many requests are in flight, as GitHub needs.
- **An HTTP client of our own**, someday: HTTP/1.1 and HTTP/2 under one
  request API, chosen by ALPN, with a real pool (several connections per
  host, idle expiry, limits, a queue per host), proxies (`CONNECT` and
  the environment variables), client certificates, happy eyeballs,
  timeouts for each phase, and h2c for tests. It would be a backend
  next to libcurl and cohttp, which an SDK opts into, and the default
  only once it has earned it: h2spec, an HTTP/1.1 conformance corpus,
  fuzzed parsers, and long runs under the SDKs next to curl.

  gcloud's gRPC client (`grpc/` in ocaml-sdks/gcloud) could seed the
  HTTP/2 half. Its connection is a state machine without I/O over `h2`,
  with TLS through `Tls.Engine`, so a runner only moves bytes. Its
  channel has reconnection with backoff, keepalive, the limit on
  concurrent streams, and the replay of requests a server refused. It
  comes with a deterministic test runner on a virtual clock. Before it
  can move here:
  - its HTTP/2 transport must be separated from gRPC's framing of calls;
  - it keeps one connection per host, right for HTTP/2 but not a pool;
  - it needs a fork of `h2` (ocaml-sdks/ocaml-h2), whose fixes are going
    upstream one pull request at a time: build on it only once they are
    in, or once carrying the fork for good is a decision;
  - it has met Google's front ends only, and has no HTTP/1.1.

  A possible order: gcloud keeps building gRPC, keeping its connection
  and channel free of what is Google's or gRPC's where that is cheap;
  the `h2` fixes go upstream; the transport moves here as a new backend,
  and gcloud's gRPC depends on it; then HTTP/1.1 and the pool.
## openapi-oauth2

- **What the gcloud SDK's switch may need later**: a credentials provider
  that keeps serving a valid token for a while when a refresh fails and
  refuses tokens that arrive expired; a word on shared machines, where another local
  user could complete the flow; revocation (RFC 7009); a way to stop
  `poll` under Async; and `Make` over a smaller signature than
  `RUNNER`.
- **The JWT-bearer grant's retries**: `jwt_bearer` and `jwt_credentials`
  retry by default, sending the same JWT again. Google accepts it again
  until it expires. A server that refuses a `jti` it has seen (RFC 7523
  allows it) answers such a retry with `invalid_grant`, but the call
  would have failed without the retry anyway, so retrying is never
  worse; unlike `refresh`, where a retry with a rotated refresh token can
  make a server revoke the whole grant. Signing a new JWT for each try
  would need the retries in the provider rather than in the runner.

## Generator

- **The webhooks of OpenAPI 3.1**: types for the payloads of a
  specification's `webhooks`, and a variant of them. GitHub's front end
  does it today (`gen/src/webhooks.ml` in its repository), and Stripe's
  for its events (`gen/src/events.ml`, from `x-stripeEvent`, as
  polymorphic variants, since they are more than OCaml's 246 constructors
  with arguments): the emitter of a variant chosen by a string, with its
  decoder, can be shared, while how each API names, finds and signs its
  events stays in its front end.

## Repository

- **`openapi-gen-guide`**, an executable that turns a Markdown guide into
  an odoc page with `Markdown_odoc.page`, which the SDKs now do with
  scripts of their own (Cloudflare's and gcloud's `doc/md2mld.ml`): a
  table of the guides' pages, links to other files as URLs of the
  repository at a branch or tag, the guide's directory to resolve them,
  and code spans to turn into references. Not called `md2mld`, an opam
  package of another author.
- **The weekly update of a specification**, shared by the SDKs: the
  workflow's commit and pull request, around `openapi-gen-diff`, which
  already lists what changed.
