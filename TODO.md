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
  and macOS. Left: tagging and submitting. Since openapi-runtime depends
  on navette-kit, and openapi-lwt, openapi-async and openapi-eio on
  httpc, navette's packages must be on opam first.

## Runners

- **Credentials that the generated `Api` cannot express**: HTTP basic
  authentication, API keys in the query or in a cookie, and requirements
  that combine several schemes. They fall back to a bearer token from
  `NAME_TOKEN`.

## openapi-oauth2

- **What the gcloud SDK's switch may need later**: a credentials provider
  that keeps serving a valid token for a while when a refresh fails and
  refuses tokens that arrive expired; a word on shared machines, where another local
  user could complete the flow; revocation (RFC 7009); a way to stop
  `poll` under Async; and `Make` over a smaller signature than
  `RUNNER`, which has grown `with_`, and `protect` in its `Io`.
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

- **The weekly update of a specification**, shared by the SDKs: the
  workflow's commit and pull request, around `openapi-gen-diff`, which
  already lists what changed.
