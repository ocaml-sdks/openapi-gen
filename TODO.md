# To do

The work planned on openapi-gen: the generator, the runtime, the
runners and openapi-oauth2. A finished item is deleted from this list:
[CHANGES.md](CHANGES.md) says what was done.

## Release

- **Prepare 0.1.0**, with graphql-gen's packages: the version
  constraints between the packages, `dune-release`'s metadata, and a dry
  run of opam-repository's checks (lint, lower bounds, each package on
  its own). Stop before tagging or submitting.
- **The loopback tests on macOS**: `test_loopback` counts descriptors in
  `/proc/self/fd` and relies on how Linux delivers `SIGPIPE`, but
  opam-repository also runs tests on macOS. Guard those cases.

## Runners

- **Credentials that the generated `Api` cannot express**: HTTP basic
  authentication, API keys in the query or in a cookie, and requirements
  that combine several schemes. They fall back to a bearer token from
  `NAME_TOKEN`.
- **`Retry.failure` and the rules without `~now`**, for the callers that
  do not wait, as the gcloud SDK's port asked.
- **Connections that each host gets right.** The libcurl backends pool
  connections and send concurrent requests over one HTTP/2 connection;
  the cohttp and Eio backends open a connection for each request, and no
  backend lets a client choose per host. What is left, after the design
  notes in [dev/notes/http-transport.md](dev/notes/http-transport.md):
  - a pool for Eio: a thread that drives libcurl's multi interface, as
    the notes propose, or `httpun` and `h2` for a backend without C;
  - policies per host: HTTP/2 for Cloudflare's REST API and Google's
    APIs, pools of HTTP/1.1 connections for R2 and S3, which refuse
    HTTP/2 (Cloudflare's TODO waits for these);
  - idle HTTP/2 connections pinged or closed before a load balancer drops
    them;
  - HTTP/3 as an option, where libcurl has it.

  Pacing already caps how many requests are in flight, as GitHub needs.
- **Waiting for a long job**: a loop with a deadline, backoff and
  cancellation, given by the SDK what says that the job is done and where
  its result is. Anthropic's message batches are polled by hand today,
  and the gcloud SDK has its own loop for Google's long-running
  operations.
- **A page token sent twice**: `all` and `items` never stop when a server
  sends back a cursor it already sent. They should stop with an
  error of their own, as the gcloud SDK's pages do.
- **JSON Lines**: a decoder of one JSON value per line, next to
  `Openapi_runtime.Sse`, and its helper in the runners. It is in the
  Anthropic SDK today (`Anthropic_batch`), for a batch's results.
- **Bodies in the logs**: a `trace` level (`NAME_LOG=trace`) that also
  prints the request and response bodies, cut at a few KB, for debugging.
  Bodies may hold secrets (Stripe's `client_secret`, OAuth tokens), so it
  is an opt-in documented as unsafe for production logs; request headers
  stay out, as today.
- **SHA-256 and HMAC in openapi-runtime**: openapi-oauth2's SHA-256, in
  OCaml, exported with HMAC, so that the gcloud SDK (signed URLs) and
  GitHub's webhooks use one implementation, without C.

## openapi-oauth2

- **The claims of an ID token** (`iss`, `aud`, `sub`, `email`, `exp`),
  read without checking the signature, with what that proves and does
  not prove; the gcloud SDK has them.
- **What the gcloud SDK's switch may need later**: a credentials provider
  that keeps serving a valid token for a while when a refresh fails and
  refuses tokens that arrive expired; a word on shared machines, where another local
  user could complete the flow; revocation (RFC 7009); a way to stop
  `poll` under Async; and `Make` over a smaller signature than
  `RUNNER`.
- **JWTs signed with RS256** and the JWT-bearer grant (RFC 7523), in a
  package of their own, so that `openapi-oauth2` stays without C: GitHub
  Apps and Google's service accounts sign them, and `github-app` and the
  gcloud SDK each have a copy.

## Generator

- **`Library.schema_module` for every generated schema**: it knows only
  the schemas of operations and of `~extra`, not those they reach, which
  its documentation promises. The Stripe SDK's front end passes the
  events' objects as extras to get their modules.
- **The webhooks of OpenAPI 3.1**: types for the payloads of a
  specification's `webhooks`, and a variant of them. GitHub's front end
  does it today (`gen/src/webhooks.ml` in its repository), and Stripe's
  for its events (`gen/src/events.ml`, from `x-stripeEvent`, as
  polymorphic variants, since they are more than OCaml's 246 constructors
  with arguments): the emitter of a variant chosen by a string, with its
  decoder, can be shared, while how each API names, finds and signs its
  events stays in its front end.
- **A code span that ends with a backslash** gives an odoc warning in
  the documentation that `Markdown_odoc` converts (seen in Google's
  descriptions). The fix may change Cloudflare's generated
  documentation.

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

- **A `.ocamlformat` file**, so that contributions can be formatted the
  way the code is.
