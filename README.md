# openapi-gen

OCaml bindings generated from OpenAPI specifications (3.0 and 3.1), and
the runtime to run them with Lwt (natively and in JavaScript), Eio or
Async.

- **Typed bindings**, with their documentation: one module per group of
  operations, records and variants with
  [jsont](https://erratique.ch/software/jsont) codecs, tagged and
  untagged unions, recursive types, forms (multipart and urlencoded),
  paginated lists (cursors, page numbers, `Link` headers) and server-sent
  events.
- **No I/O in generated code**: an operation describes a request and how
  to decode its response. A runner sends it, with retries (exponential
  backoff, `Retry-After`), timeouts, logs and streaming.
- **Profiles** for what a specification does not say: how an API groups
  and names its operations, wraps its responses, or paginates.

It generates the bindings of the whole Cloudflare API
([cloudflare-ocaml](https://github.com/vouillon/cloudflare): 3,686
operations), and has been tried on Anthropic's and GitHub's
specifications (1,287 of GitHub's 1,288 operations generate and compile).

## Getting started

The packages are not released yet: pin them from this repository.

```sh
opam pin add -n git+https://github.com/vouillon/openapi-gen.git
opam install openapi-gen openapi-lwt-curl
```

In a dune project, generate bindings for a specification, here GitHub's
([`descriptions/api.github.com/api.github.com.json`](https://github.com/github/rest-api-description/tree/main/descriptions/api.github.com)),
as library `github_api` in directory `github/`:

```sh
openapi-gen default api.github.com.json github github_api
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
     let+ issues = Github.Client.run client (Github_api.Issues.list_for_repo ~owner:"ocaml" ~repo:"ocaml" ~per_page:3 ()) in
     List.iter (fun (i : Github_api.Issues.Issue.t) -> Printf.printf "#%d %s\n" i.number i.title) issues.items)
```

`Github.Client.all` and `fold_pages` follow the pages. Credentials can
also be given to a client (`Github.Client.make (Openapi_runtime.Token t)`;
`Openapi_runtime.Headers []` for none: GitHub answers public requests
anonymously), or per call (`Github.run ~auth`). `GITHUB_LOG=debug` logs
the requests.

`Github_api.Api` comes from the specification: the base URL is its first
server's, and the credentials those of its security schemes (a bearer
token, or an API key in a header), else a bearer token (`GITHUB_TOKEN`,
from the library's name). Profiles can say otherwise: Anthropic's reads
`ANTHROPIC_API_KEY` into the `x-api-key` header, and sends
`anthropic-version` with every request.

## Packages

| Package | Contents |
|---|---|
| `openapi-gen` | The `openapi-gen` command, and the generator as a library (`Openapi_gen`), for other front ends |
| `openapi-runtime` | `Openapi_runtime`: what generated code needs (operations, codecs, pages, server-sent events) and what the runners share (requests, errors, retries, logs, settings) |
| `openapi-lwt` | `Openapi_lwt`: `run`, `fold_pages`, `all`, `download`, `upload`. A dune virtual library: link one of the three backends below |
| `openapi-lwt-curl` | Native backend: libcurl (ocurl) in Lwt's thread pool |
| `openapi-lwt-cohttp` | Native backend: cohttp-lwt-unix. With OpenSSL 4, needs ssl ≥ 0.8.1 |
| `openapi-lwt-js` | `fetch` backend, for js_of_ocaml and wasm_of_ocaml (≥ 6.4.0) |
| `openapi-eio` | `Openapi_eio`: the same with Eio, natively (cohttp-eio, TLS from tls-eio) |
| `openapi-async` | `Openapi_async`: the same with Async (libcurl in Async's thread pool) |

The runners are functors over an API (`Openapi_runtime.API`: its default
base URL, `User-Agent`, logger and settings from the environment), and
include the instance for `Openapi_runtime.Default_api` (`OPENAPI_TOKEN`,
no default base URL).

## Documentation

- [The generator](doc/generator.md): from the specification to OCaml,
  profiles, overrides.
- The API documentation comes from the code (`dune build @doc`).

## Layout

- `gen/`: the generator (`markdown_odoc.ml`: Markdown to odoc,
  `profile.ml`, `openapi31.ml`: 3.1 to 3.0 forms, `normalise.ml`: OpenAPI
  to an intermediate representation, `emit.ml`: `.mli`/`.ml` output,
  `overrides.ml`, `main.ml`: `openapi-gen`), and its tests (`gen/test`: a
  3.1 specification, and Anthropic's).
- `runtime/`: `Openapi_runtime`; `lwt/` (with `curl/`, `cohttp/`, `js/`),
  `eio/`, `async/`: the runners.
- `test/`: the runtime's tests.
- `checks/robust`: retries, `Retry-After`, timeouts and streamed bodies
  against a fault-injection server, with every runner (`run.sh`; CI runs
  it).
- `checks/anthropic`: Anthropic's API, live (needs `ANTHROPIC_API_KEY`).

## License

ISC.
