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

- **What the gcloud SDK's switch may need later**: a word on shared
  machines, where another local user could complete the flow, and a way
  to stop `poll` under Async.
- **The JWT-bearer grant's retries**: `jwt_bearer` and `jwt_credentials`
  retry by default, sending the same JWT again. Google accepts it again
  until it expires. A server that refuses a `jti` it has seen (RFC 7523
  allows it) answers such a retry with `invalid_grant`, but the call
  would have failed without the retry anyway, so retrying is never
  worse; unlike `refresh`, where a retry with a rotated refresh token can
  make a server revoke the whole grant. Signing a new JWT for each try
  would need the retries in the provider rather than in the runner.

## Generator

- **Stripe's and GitHub's events through `Webhook_events`**: Resend's
  and OpenAI's front ends use it, but Stripe's (`gen/src/events.ml`)
  and GitHub's (`gen/src/webhooks.ml`) keep emitters of their own: a
  Stripe event's case holds the object it is about rather than the whole
  event, and a GitHub event's type is in a header, with an action in the
  body. `Webhook_events.files` would need a payload path and a decoder
  given its type.

