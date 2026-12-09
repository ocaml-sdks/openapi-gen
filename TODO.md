# To do

The work planned on openapi-gen: the generator, the runtime, the
runners and openapi-oauth2. A finished item is deleted from this list:
[CHANGES.md](CHANGES.md) says what was done.

## Release

- **Prepare 0.1.0**, with graphql-gen's packages: the version
  constraints between the packages, `dune-release`'s metadata, and a dry
  run of opam-repository's checks (lint, lower bounds, each package on
  its own). Stop before tagging or submitting.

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

## Generator

- **The Stripe profile**: credentials from `STRIPE_API_KEY`, the
  `Stripe-Version` header, backward pages (`ending_before`, the first
  item's id), and the `people` and `persons` operations of Accounts,
  whose names collide (`get_people_2`).
- **A code span that ends with a backslash** gives an odoc warning in
  the documentation that `Markdown_odoc` converts (seen in Google's
  descriptions). The fix may change Cloudflare's generated
  documentation.

## Repository

- **A `.ocamlformat` file**, so that contributions can be formatted the
  way the code is.
