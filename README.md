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
  that describes the request. A **runner** sends it, and handles
  retries, rate limits, redirects, timeouts, logs and streamed bodies.
- **Profiles** describe what a specification does not say, such as how
  an API groups its operations or how it wants to be retried.

It generates the bindings in
[cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare), which
cover the whole Cloudflare API with its thousands of operations, and
those in [github](https://github.com/ocaml-sdks/github), for GitHub's
REST API and its more than a thousand operations. It has also been tried
on Anthropic's and Stripe's specifications.

## Installing

The packages are not on opam yet. Once they are released, this command
will install the generator and a runner, openapi-lwt:

```shell
opam install openapi-gen openapi-lwt
```

Until then, and for the development version, pin them from this
repository. The runners send their requests with
[httpc](https://github.com/ocaml-sdks/navette), which is not on opam yet
either: pin its packages too, with the version that the runners ask
for:

```shell
for p in navette-kit navette-wire httpc httpd navette-lwt navette-eio navette-async; do
  opam pin add -n $p.0.1 git+https://github.com/ocaml-sdks/navette.git
done
opam pin add -n git+https://github.com/ocaml-sdks/openapi-gen.git
opam install openapi-gen openapi-lwt
```

The libcurl backends, `openapi-lwt-curl` and `openapi-async-curl`, which
a program may link instead of httpc, build against the system's
libcurl. On Debian and Ubuntu, install its OpenSSL
flavour, `libcurl4-openssl-dev`. opam's `conf-libcurl` asks for the
GnuTLS flavour, `libcurl4-gnutls-dev`, instead. With
`--assume-depexts`, `opam install` goes on without that package. Built
with GnuTLS, libcurl cannot verify the certificate chain of Stripe's
servers, and every request to Stripe fails.

## Quick start

[`doc/notes.json`](doc/notes.json) describes a small API for notes. Copy it
into one of your dune projects. In that project, this command generates
its bindings as the library `notes_api`, in the directory `notes`:

```sh
$ openapi-gen default notes.json notes notes_api
1 groups, 5 operations (0 skipped), 5 schemas in 1 units
```

`default` is the profile for a plain specification. The directory has
a `dune` file, a module for each group of operations (here only
`Notes_api.Notes`), and an `Api` module that says where the API is and
where to find credentials. A program that uses these bindings with Lwt
needs these libraries:

```
(executable
 (name notes)
 (libraries notes_api openapi-lwt lwt.unix))
```

openapi-lwt sends the requests with httpc, unless the program links
another of its backends, such as `openapi-lwt-curl` for libcurl.

`Notes_api.Notes.list` builds the request that lists notes. A runner
sends it, and `Openapi_lwt.Make` makes the runner for the API:

```ocaml
module Notes_lwt = Openapi_lwt.Make (Notes_api.Api)

let main () =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.from_env () in
  let+ notes = Notes_lwt.all client (Notes_api.Notes.list ()) in
  List.iter (fun (n : Notes_api.Note.t) -> print_endline n.title) notes

let run () = Lwt_main.run (main ())
```

`Client.from_env` reads the token from `NOTES_TOKEN`, and `all`
follows the pages of the list. Failed requests are retried when that is
safe, and `NOTES_LOG=debug` shows every request on stderr.

For a real API, pass its specification and the matching profile, such
as `stripe` for Stripe's. A profile is an OCaml value, so an API with
needs of its own gets its own **front end**: a small program that calls
the generator as a library. The SDKs for GitHub, Cloudflare and
Anthropic are built that way.

## Documentation

- [The generator](doc/generator.md): what openapi-gen writes for a
  specification, profiles, overrides, and the generator as a library.
- [Running operations](doc/runners.md): clients and credentials, pages,
  errors, retries, redirects, pacing, logs, streamed bodies, Eio and
  Async.
- [User tokens with OAuth](doc/oauth2.md): signing a user in, from a
  terminal or through the browser, refreshing tokens, and a program's
  own tokens.
- [The API documentation](https://ocaml-sdks.github.io/openapi-gen/).

## Packages

| Package | Contents |
|---|---|
| `openapi-gen` | The `openapi-gen` command, and the generator as a library, `Openapi_gen`, for other front ends |
| `openapi-runtime` | `Openapi_runtime`, which generated code uses: operations, codecs, pages, server-sent events. `Openapi_runner` (library `openapi-runtime.runner`), which the runners share: errors, credentials, retries, logs, settings |
| `openapi-lwt` | `Openapi_lwt`, the runner for Lwt. It is a dune virtual library whose backend, by default, is httpc: one pool of connections for the program, over HTTP/1.1 or HTTP/2. A program may link one of the three backends below instead |
| `openapi-lwt-curl` | Native backend of `openapi-lwt`, with libcurl. It reuses connections and speaks HTTP/2 |
| `openapi-lwt-cohttp` | Native backend of `openapi-lwt`, with cohttp. With OpenSSL 4, it needs ssl 0.8.1 or later |
| `openapi-lwt-js` | Backend of `openapi-lwt` with `fetch`, for js_of_ocaml and wasm_of_ocaml 6.4.0 or later |
| `openapi-eio` | `Openapi_eio`, the runner for Eio, for native programs, with httpc |
| `openapi-async` | `Openapi_async`, the runner for Async. It is a dune virtual library whose backend, by default, is httpc |
| `openapi-async-curl` | Backend of `openapi-async`, with libcurl. It reuses connections and speaks HTTP/2 |
| `openapi-navette` | `Openapi_navette`, a runner over [httpc](https://github.com/ocaml-sdks/navette), for Lwt, Eio or Async: one pool of connections for the program, over HTTP/1.1 or HTTP/2 |
| `openapi-oauth2` | `Openapi_oauth2`, OAuth 2.0 tokens that act for a user or for the program, with any runner |
| `openapi-oauth2-loopback` | Native programs on the user's machine: the browser's redirect on `127.0.0.1`, and tokens saved to files |
| `openapi-jwt` | RS256 signatures for the JSON Web Tokens of `openapi-oauth2`, natively |
| `openapi-jwt-webcrypto` | The same signatures with WebCrypto, for js_of_ocaml and wasm_of_ocaml 6.5.0 or later |

`openapi-eio` and `openapi-async` need OCaml 5.1 or later. The other
packages work with OCaml 4.14 or later.

With httpc, the native runners' default client, TLS is done by the `tls`
library, which logs the handshake secrets and every decrypted TLS
record, credentials and response bodies included, through the Logs
source `tls.tracing` at debug level. That is out of the runners' reach:
it ignores, for instance, the operations that say their bodies hold
secrets. In production, do not set every Logs source to debug, or keep
`tls.tracing` above debug. See [Logs](doc/runners.md#logs).

## Repository layout

- `gen/`: the generator and its tests.
- `runtime/`: `Openapi_runtime`, and `Openapi_runner` in
  `runtime/runner/`.
- `lwt/`, `eio/` and `async/`: the runners. The backends of the Lwt
  runner are in `lwt/navette/` (the default), `lwt/curl/`, `lwt/cohttp/`
  and `lwt/js/`, those of the Async runner in `async/navette/` (the
  default) and `async/curl/`.
- `navette/`: the runner over httpc, for any runtime, on which the Eio
  runner is built.
- `test/`: the tests of the runtime.
- `checks/robust/`: tests every runner's retries, rate limits,
  redirects, pacing, timeouts and streamed bodies against a server that
  injects faults. CI runs it.
- `checks/anthropic/`: Anthropic's API, live, with `ANTHROPIC_API_KEY`.
- `doc/`: the guides, and the small specification their examples use.

## Licence

ISC.
