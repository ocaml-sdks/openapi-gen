# openapi-gen

OCaml bindings generated from OpenAPI specifications (3.0 and 3.1), and
the runtime to run them with Lwt (natively and in JavaScript), Eio or
Async.

- **Typed bindings**, with their documentation: one module per group of
  operations, the schemas they share defined once, records and variants with
  [jsont](https://erratique.ch/software/jsont) codecs, tagged and
  untagged unions, recursive types, dates and times as
  [Ptime](https://erratique.ch/software/ptime) values, forms (multipart
  and urlencoded), paginated lists (cursors, page numbers, `Link`
  headers) and server-sent events.
- **No I/O in generated code**: an operation describes a request and how
  to decode its response. A runner sends it, with retries (exponential
  backoff, `Retry-After`, rate limits, idempotency), redirects, pacing,
  timeouts, logs and streaming.
- **Profiles** for what a specification does not say: how an API groups
  and names its operations, wraps its responses, or paginates.

It generates the bindings of the whole Cloudflare API
([cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare): 3,686
operations), and has been tried on Anthropic's and GitHub's
specifications (1,287 of GitHub's 1,288 operations generate and compile).

## Getting started

The packages are not on opam yet. Once released, install the generator and
a runner (here openapi-lwt with its libcurl backend) with:

```sh
opam install openapi-gen openapi-lwt-curl
```

Until then, and for the development version, pin them from this
repository:

```sh
opam pin add -n git+https://github.com/ocaml-sdks/openapi-gen.git
opam install openapi-gen openapi-lwt-curl
```

The libcurl backends (`openapi-lwt-curl`, `openapi-async`) build ocurl
(opam's `curl` package) against the system's libcurl. On Debian and
Ubuntu, install its OpenSSL flavour, `libcurl4-openssl-dev`, as CI does,
not the GnuTLS one, `libcurl4-gnutls-dev`, which opam's `conf-libcurl`
asks for (`opam install --assume-depexts` then goes on without it):
built with GnuTLS, libcurl cannot verify Stripe's certificate chain
(DigiCert's 2026 cross-signs), and every request to Stripe fails.

In a dune project, generate bindings for a specification, here GitHub's
([`descriptions/api.github.com/api.github.com.json`](https://github.com/github/rest-api-description/tree/main/descriptions/api.github.com)),
as library `github_api` in directory `github/`:

```sh
openapi-gen github api.github.com.json github github_api
```

and call them (`dune`: `(libraries github_api openapi-lwt openapi-lwt-curl
lwt.unix)`):

```ocaml
(* GitHub's API: its base URL, GITHUB_TOKEN, GITHUB_BASE_URL and GITHUB_LOG
   (Github_api.Api, generated). *)
module Github = Openapi_lwt.Make (Github_api.Api)

let () =
  let client = Github.Client.from_env () in
  Lwt_main.run
    (let open Lwt.Syntax in
     let+ issues = Github.Client.run client (Github_api.Issues.list_for_repo ~owner:"ocaml" ~repo:"ocaml" ~per_page:3L ()) in
     List.iter (fun (i : Github_api.Issues.Issue.t) -> Printf.printf "#%Ld %s\n" i.number i.title) issues.items)
```

GitHub's integers are `int64`s (its profile says so: its ids are beyond
2^30): an OCaml `int` has 63 bits natively, but 32 with js_of_ocaml and
31 with wasm_of_ocaml, where larger values would fail to decode. Other
profiles keep `int` for integers whose format does not say otherwise;
`openapi-gen --int64` makes them `int64`s, for programs compiled to
JavaScript or WebAssembly.

`Github.Client.all` and `fold_pages` follow the pages. Credentials can
also be given to a client (`Github.Client.make (Openapi_runner.Token t)`;
`Openapi_runner.Headers []` for none: GitHub answers public requests
anonymously), or per call (`Github.run ~auth`). `GITHUB_LOG=debug` logs
the requests.

`Github_api.Api` comes from the specification: the base URL is its first
server's, and the credentials those of its security schemes (a bearer
token, or an API key in a header), else a bearer token (`GITHUB_TOKEN`,
from the library's name). Profiles can say otherwise: Anthropic's reads
`ANTHROPIC_API_KEY` into the `x-api-key` header, and sends
`anthropic-version` with every request.

Failed requests are retried (`Openapi_runner.Retry`), twice by default:

- rate limits (429; with GitHub's rules, `Retry.github_rules`, also its
  403s: `x-ratelimit-remaining: 0`, or a secondary limit), whatever the
  method, after `Retry-After` or until
  `x-ratelimit-reset`, or after a secondary limit without either, a
  minute (then twice as long), as GitHub asks (on a 429 with any API's
  rules, on a 403 with GitHub's); when
  that is further away than `max_retry_after`
  (60 s), the request fails at once with `Rate_limited`, which says when
  the limit resets and keeps the rate-limit headers and request ids;
- 408, 5xx and transport errors (timeouts included) only for idempotent
  requests: `GET`, `PUT` and `DELETE`, or what the call
  (`run ~idempotent:true`) or the operation (`Openapi_runtime.make
  ~idempotent`) says; a `POST` may have been performed.

The rest is the API's (`Api.retry_rules`, from the profile): GitHub's
waits at least a minute after any rate limit without a delay (then twice
as long); Stripe's sends an `Idempotency-Key` with each `POST`
and `PATCH`, the same for all its attempts, and retries them;
Anthropic's and Cloudflare's retry every method, and 409, as their SDKs
do. Successful responses report their rate-limit headers to the logger
(`Log.Response`), e.g. to pace requests on `x-ratelimit-remaining`.

Redirects (301, 302, 307, 308; 303 as a `GET`) are followed by the
runners, up to 5, keeping credentials only on the same origin
(`Openapi_runner.Redirect`), except for operations that only redirect
(their response is `Raw`, e.g. GitHub's downloads: the `Location` is the
answer); `~follow_redirects` says otherwise. An API can pace its requests
(`Api.pacing`, `Openapi_runner.Pacing`): GitHub's (`github` profile)
sends at most 4 at once, mutations one at a time and a second apart.

GitHub's GraphQL API (v4) is not OpenAPI: two packages of this
repository take it, `graphql-select`, which types its queries, and
`graphql-select-openapi` (`Graphql_select_openapi`), which makes its
requests operations, which every runner, retry rule and pacing apply to:

```ocaml
module P = Graphql_select_openapi.Make (Github.Runner)

let viewer_login client =
  let data = Jsont.(Object.map Fun.id |> Object.mem "viewer" (Object.map Fun.id |> Object.mem "login" string ~enc:Fun.id |> Object.skip_unknown |> Object.finish) ~enc:Fun.id |> Object.finish) in
  Github.Runner.run client (Graphql_select_openapi.op ~query:"{ viewer { login } }" data)
```

Its answer is `{ data; errors }` (`Graphql_select.Response.reply`: a
partial result if both); errors without data fail the operation
(`Graphql_select_openapi.errors` gives them); rate limits in a 200 are
rate limits (`Graphql_select_openapi.classify`, in the `github` profile's
rules: an error whose code is `RATE_LIMITED`, GitHub's, `RATELIMITED`,
Linear's, or `THROTTLED`, Shopify's; `~codes` replaces these,
`Graphql_select_openapi.rate_limit_codes @ [ ... ]` extends them); `P.fold_connection` follows a connection's pages
(`pageInfo { hasNextPage endCursor }`, an `after` variable). The `github`
profile also sends GitHub's recommended headers (`Accept:
application/vnd.github+json`, `X-GitHub-Api-Version`).

`Graphql_select` (`graphql-select`, depending only on jsont and ptime) types GraphQL
queries: a selection is an applicative over the fields of one GraphQL type
(a phantom type), so code generated from a schema (one module per type,
one value per field) gives queries that are valid by construction, and
`and+` combines them into one request:

```ocaml
let issue =
  let+ number = Issue.number and+ title = Issue.title in
  (number, title)

let q =
  let+ dune = Query.repository ~owner:"ocaml" ~name:"dune" (Repository.issues ~first:10 (Connection.nodes issue))
  and+ opam = Query.repository ~owner:"ocaml" ~name:"opam" Repository.stargazer_count in
  (dune, opam)

let run client = P.run client (Graphql_select_openapi.Query.op q)
(* (_, Graphql_select_openapi.failure) result Lwt.t *)
```

The document is printed with fields merged or aliased and every argument
a variable; the response is decoded by alias, each error attributed to
the `null` it explains (`` `Field ``, with the server's errors, whose
code, `Graphql_select.Response.code`, is `extensions.code` or GitHub's
`type`), and a response without data is `` `Rejected ``; a failed request
is `` `Failed ``. `Query.op ~compact:true` (`Query.request`, `prepare`)
prints the document on one line, without indentation. The generator is to come; `test/graphql-selection/github`
has a few types written as it is to emit them.

For GitHub, also:

- **Conditional requests**: a client made with a cache
  (`Github.Client.make ~cache:(Openapi_runner.Cache.lru ()) auth`) sends
  `If-None-Match` (or `If-Modified-Since`) with a `GET` it has answered
  before, and decodes the stored response on a `304`, which GitHub does
  not count against its primary rate limit. Entries are per URL and
  request headers (so per token and `Accept`); only `run`, `fold_pages`
  and `all` use them.
- **Per-call headers**: `~headers:[ ("Accept",
  "application/vnd.github.raw") ]` (file contents),
  `application/vnd.github.star+json` (dated stargazers): they replace the
  operation's headers of the same names.
- **Response headers**: `~on_response:(fun ~status ~headers -> ...)` sees
  every response, e.g. `X-Poll-Interval` (`Openapi_runner.poll_interval`)
  when polling notifications or events.
- **Errors must not be ignored**: GitHub may restrict or suspend an
  integration that keeps sending requests that fail (4xx or 5xx, rate
  limits included); stop or slow down instead of retrying blindly. The
  runtime reports them (as `Error` results; `Log.Retry` and
  `Log.Failure` to the logger) but does not throttle on them: beyond the
  retries of one request, nothing slows the next requests down after
  repeated failures; that is the program's to do. A private resource
  the credentials cannot see is a `404`, not a `403`: a missing
  permission can look like a missing resource.

## Packages

| Package | Contents |
|---|---|
| `openapi-gen` | The `openapi-gen` command, and the generator as a library (`Openapi_gen`), for other front ends |
| `openapi-runtime` | `Openapi_runtime`: what generated code needs (operations, codecs, pages, server-sent events); `Openapi_runner` (`openapi-runtime.runner`): what the runners share (requests, errors, credentials, retries, logs, settings, `API`) |
| `openapi-lwt` | `Openapi_lwt`: `run`, `fold_pages`, `all`, `download`, `upload`. A dune virtual library: link one of the three backends below |
| `openapi-lwt-curl` | Native backend: libcurl (ocurl), one multi handle driven by a worker thread: connections reused, HTTP/2 multiplexed |
| `openapi-lwt-cohttp` | Native backend: cohttp-lwt-unix. With OpenSSL 4, needs ssl ≥ 0.8.1 |
| `openapi-lwt-js` | `fetch` backend, for js_of_ocaml and wasm_of_ocaml (≥ 6.4.0) |
| `openapi-eio` | `Openapi_eio`: the same with Eio, natively (cohttp's HTTP/1.1 codec, TLS from tls-eio) |
| `openapi-async` | `Openapi_async`: the same with Async (libcurl, as `openapi-lwt-curl`) |
| `graphql-select` | `Graphql_select`: typed GraphQL selections (queries as values: documents printed, responses decoded with errors routed by path) , GraphQL's wire types, codecs of scalars (`int64`, Ptime); only jsont and ptime |
| `graphql-select-openapi` | `Graphql_select_openapi`, with openapi-runtime: GraphQL requests and selections as operations (GitHub's API v4), errors, rate limits, connections |

`openapi-eio` and `openapi-async` need OCaml ≥ 5.1; the other packages
(the generator, generated code, the runtime, graphql-select and the Lwt
runners) work with OCaml ≥ 4.14.

The runners are functors over an API (`Openapi_runner.API`: its default
base URL, `User-Agent`, logger and settings from the environment), and
include the instance for `Openapi_runner.Default_api` (`OPENAPI_TOKEN`,
no default base URL). The libcurl backends (`openapi-lwt-curl`,
`openapi-async`) share one pool of connections per program (keep-alive,
HTTP/2 multiplexing, DNS and TLS session caches); a request that may not
be sent twice (one the retry rules would not retry, e.g. a `POST` without
idempotency key) and a streamed upload (`upload`) open a connection of
their own, since libcurl sends a request again when a reused connection
turns out to be closed. The cohttp and Eio
backends open a connection for each request; fetch pools connections
itself.

With the libcurl backends, a transfer that is cancelled or times out
closes its connection at once: a test server in the same process that is
still writing the response gets `SIGPIPE`, which kills the process unless
the server ignores it (`Sys.set_signal Sys.sigpipe Sys.Signal_ignore`, as
servers do).

## Documentation

- [The generator](doc/generator.md): from the specification to OCaml,
  profiles, overrides.
- [Typed GraphQL](doc/graphql-select-design.md): the design of
  `graphql-select` and of the GitHub GraphQL SDK built on it (selections,
  printing, decoding, the executor, the generator, other APIs).
- [The API documentation](https://ocaml-sdks.github.io/openapi-gen/),
  from the code (`dune build @doc`), published from `main` by CI.

## Layout

- `gen/`: the generator (`markdown_odoc.ml`: Markdown to odoc,
  `profile.ml`, `openapi31.ml`: 3.1 to 3.0 forms, `normalise.ml`: OpenAPI
  to an intermediate representation, `emit.ml`: `.mli`/`.ml` output,
  `overrides.ml`, `main.ml`: `openapi-gen`), and its tests (`gen/test`: a
  3.1 specification, Anthropic's, and schemas shared by two groups).
- `runtime/`: `Openapi_runtime` (and `runtime/runner/`: `Openapi_runner`); `lwt/` (with `curl/`, `cohttp/`, `js/`),
  `eio/`, `async/`: the runners.
- `graphql-select/`: `Graphql_select`; `graphql-select-openapi/`:
  `Graphql_select_openapi`.
- `test/`: the runtime's tests (`test/doc`: the documentation of SDK
  runtimes built on it), `graphql-select`'s (`test/graphql-select`)
  and `graphql-select-openapi`'s (`test/graphql`,
  `test/graphql-selection`: typed selections, with a few of GitHub's
  types).
- `checks/robust`: retries, `Retry-After`, rate limits, idempotency,
  redirects, pacing, timeouts and streamed bodies against a
  fault-injection server, with every runner (`run.sh`; CI runs it).
- `checks/graphql`: GraphQL against a fake server (data, errors, rate
  limits in a 200, a 502, a connection), with every runner (`run.sh`; CI
  runs it).
- `checks/anthropic`: Anthropic's API, live (needs `ANTHROPIC_API_KEY`).

## License

ISC.
