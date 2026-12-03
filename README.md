# openapi-gen

openapi-gen generates OCaml bindings from the OpenAPI specification of an
HTTP API, and runs them with Lwt, Eio or Async, natively or in JavaScript.

- **Typed bindings**: a function for each operation, with labelled
  arguments, and a record or variant for each schema, with a
  [jsont](https://erratique.ch/software/jsont) codec and the
  specification's documentation. Dates are
  [Ptime](https://erratique.ch/software/ptime) values. Unions, forms,
  paginated lists and server-sent events are supported.
- **No I/O in generated code**: a generated function returns a value
  that describes the request. A runner sends it, with retries, rate
  limits, redirects, timeouts, logs and streamed bodies.
- **Profiles** for what a specification does not say, such as how an API
  groups its operations or wants to be retried.

It generates the bindings of the whole Cloudflare API, 3,687 operations,
for [cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare). It has
also been tried on Anthropic's, GitHub's and Stripe's specifications: all
1,288 of GitHub's operations are generated and compile.

## Installing

The packages are not on opam yet. Once they are released, this will
install the generator and a runner, here openapi-lwt with its libcurl
backend:

```shell
opam install openapi-gen openapi-lwt-curl
```

Until then, and for the development version, pin them from this
repository:

```shell
opam pin add -n git+https://github.com/ocaml-sdks/openapi-gen.git
opam install openapi-gen openapi-lwt-curl
```

The libcurl backends, `openapi-lwt-curl` and `openapi-async`, build
against the system's libcurl. On Debian and Ubuntu, install its OpenSSL
flavour, `libcurl4-openssl-dev`. opam's `conf-libcurl` asks for the
GnuTLS one, `libcurl4-gnutls-dev`, and `opam install --assume-depexts`
goes on without it. Built with GnuTLS, libcurl cannot verify the
certificate chain of Stripe's servers, and every request to Stripe
fails.

## Quick start

[`doc/notes.json`](doc/notes.json) describes a small API for notes. Copy it
into a dune project of yours. There, this generates its bindings, as
library `notes_api` in directory `notes`:

```sh
$ openapi-gen default notes.json notes notes_api
1 groups, 5 operations (0 skipped), 5 schemas in 1 units
```

`default` is the **profile**, for a plain specification. The directory
has a `dune` file, a module for each group of operations, here
`Notes_api.Notes`, and an `Api` module that says where the API is and
where to find credentials. A program that uses it, with Lwt and libcurl,
needs these libraries:

```
(executable
 (name notes)
 (libraries notes_api openapi-lwt openapi-lwt-curl lwt.unix))
```

`Notes_api.Notes.list` builds the request that lists notes, and a
**runner**, made by `Openapi_lwt.Make` for the API, sends it:

```ocaml
module Notes_lwt = Openapi_lwt.Make (Notes_api.Api)

let main () =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.from_env () in
  let+ notes = Notes_lwt.Client.all client (Notes_api.Notes.list ()) in
  List.iter (fun (n : Notes_api.Note.t) -> print_endline n.title) notes

let run () = Lwt_main.run (main ())
```

`Client.from_env` reads the token from `NOTES_TOKEN`, and `Client.all`
follows the pages of the list. Failed requests are retried when that is
safe, and `NOTES_LOG=debug` shows every request on stderr.

For a real API, pass its specification and the matching profile. For
GitHub's,
[`api.github.com.json`](https://github.com/github/rest-api-description/tree/main/descriptions/api.github.com):

```shell
openapi-gen github api.github.com.json github github_api
```

The `github` profile makes integers `int64`s, because GitHub's ids are
beyond what an `int` holds with js_of_ocaml and wasm_of_ocaml. It also
sends GitHub's recommended headers, and retries and paces requests as
GitHub asks. The other profiles are `anthropic` and `stripe`.

## Documentation

- [The generator](doc/generator.md): what openapi-gen writes for a
  specification, profiles, overrides, and the generator as a library.
- [Running operations](doc/runners.md): clients and credentials, pages,
  errors, retries, redirects, pacing, logs, streamed bodies, Eio, Async
  and GraphQL.
- [The design of graphql-select](doc/graphql-select-design.md): typed
  GraphQL queries.
- [The API documentation](https://ocaml-sdks.github.io/openapi-gen/).

## Packages

| Package | Contents |
|---|---|
| `openapi-gen` | The `openapi-gen` command, and the generator as a library, `Openapi_gen`, for other front ends |
| `openapi-runtime` | `Openapi_runtime`, what generated code needs: operations, codecs, pages, server-sent events. `Openapi_runner`, library `openapi-runtime.runner`, what the runners share: errors, credentials, retries, logs, settings |
| `openapi-lwt` | `Openapi_lwt`, the runner for Lwt. A dune virtual library: link one of the three backends below |
| `openapi-lwt-curl` | Native backend of `openapi-lwt`, with libcurl: connections reused, HTTP/2 |
| `openapi-lwt-cohttp` | Native backend of `openapi-lwt`, with cohttp. With OpenSSL 4, it needs ssl 0.8.1 or later |
| `openapi-lwt-js` | Backend of `openapi-lwt` with `fetch`, for js_of_ocaml and wasm_of_ocaml 6.4.0 or later |
| `openapi-eio` | `Openapi_eio`, the runner for Eio, natively: cohttp's HTTP/1.1 codec, and TLS from tls-eio |
| `openapi-async` | `Openapi_async`, the runner for Async, with libcurl |
| `graphql-select` | `Graphql_select`, typed GraphQL queries. Depends only on jsont and ptime |
| `graphql-select-openapi` | `Graphql_select_openapi`: GraphQL requests as operations, for every runner |

`openapi-eio` and `openapi-async` need OCaml 5.1 or later. The other
packages work with OCaml 4.14 or later.

With `openapi-eio`, the `tls` library logs every decrypted TLS record and
the handshake secrets, credentials and response bodies included, through
the Logs source `tls.tracing` at debug level. In production, do not set
every Logs source to debug, or keep `tls.tracing` above debug: see
[Logs](doc/runners.md#logs).

## Repository layout

- `gen/`: the generator and its tests.
- `runtime/`: `Openapi_runtime`, and `Openapi_runner` in
  `runtime/runner/`.
- `lwt/`, with its backends in `curl/`, `cohttp/` and `js/`, `eio/` and
  `async/`: the runners.
- `graphql-select/` and `graphql-select-openapi/`.
- `test/`: the tests of the runtime and of graphql-select.
- `checks/robust/`: retries, rate limits, redirects, pacing, timeouts and
  streamed bodies, against a server that injects faults, with every
  runner. `checks/graphql/`: GraphQL against a fake server. CI runs both.
- `checks/anthropic/`: Anthropic's API, live, with `ANTHROPIC_API_KEY`.
- `doc/`: the guides, and the small specification their examples use.

## Licence

ISC.
