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

- **Bound clients.** Running several operations with one client repeats
  the runner and the client at each call, and `let run = Client.run
  client` loses both the polymorphism (the value restriction) and the
  optional arguments. `Client.bound : t -> bound` is to give a record
  whose polymorphic fields, `run`, `all`, `fold_pages`, `exchange`,
  `download` and `upload`, keep both: `let cf = Client.bound client in
  cf.run ~timeout:5. op`. A record rather than a first-class module, since
  it is an ordinary value; the cost is that `List.map cf.run ops` must be
  written `List.map (fun op -> cf.run op) ops`. No binding operators:
  `let* x = cf.run @@ op` is short enough.
- **Credentials that the generated `Api` cannot express**: HTTP basic
  authentication, API keys in the query or in a cookie, and requirements
  that combine several schemes. They fall back to a bearer token from
  `NAME_TOKEN`.
- **`Retry.failure` and the rules without `~now`**, for the callers that
  do not wait, as the gcloud SDK's port asked.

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
