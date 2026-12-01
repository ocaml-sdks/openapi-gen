## Unreleased

First release, extracted from
[cloudflare-ocaml](https://github.com/vouillon/cloudflare), whose bindings
it generates.

- `openapi-gen`: bindings for OpenAPI specifications (3.0 and 3.1), one
  module per group of operations, with profiles (`default`, `anthropic`)
  and overrides; also a library, for other front ends. Tried on
  Cloudflare's, Anthropic's and GitHub's specifications.
- `openapi-runtime`: operations, codecs (tagged and untagged unions,
  lenient decoding, `null` in requests), pages (cursors, page numbers,
  backward paging, `Link` headers), server-sent events, and what the
  runners share: requests, errors, retries, logs, settings, and `API`
  (`Env_api`: an API configured by environment variables).
- Runners, functors over an API: `openapi-lwt` (with the
  `openapi-lwt-curl`, `openapi-lwt-cohttp` and `openapi-lwt-js` backends),
  `openapi-eio`, `openapi-async`. `checks/robust` checks their retries,
  timeouts and streamed bodies against a fault-injection server (fetch
  under node).
- Generated libraries have an `Api` module for the runners
  (`Openapi_lwt.Make (Github_api.Api)`): the base URL from the
  specification's servers, credentials from environment variables (from
  its security schemes, or the profile's), and the profile's client
  headers (`anthropic-version`).
- Alternatives between lists of objects are lists of alternatives (GitHub's
  stargazers); an optional request body without a schema is left out, so
  all 1,288 of GitHub's operations generate.
