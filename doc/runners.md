# Running operations

A generated function returns an **operation**: a value of type
`'a Openapi_runtime.op` that describes a request and how to decode its
response. A **runner** sends operations, and there is one for each I/O
library:

- `Openapi_lwt`, package `openapi-lwt`, for Lwt. It needs one of three
  **backends**: `openapi-lwt-curl` uses libcurl, `openapi-lwt-cohttp`
  uses cohttp, and `openapi-lwt-js` uses `fetch`, for programs compiled
  with js_of_ocaml or wasm_of_ocaml.
- `Openapi_eio`, package `openapi-eio`, for Eio.
- `Openapi_async`, package `openapi-async`, for Async. It uses libcurl.

The examples use the bindings of the small API of [the generator's
guide](generator.md), library `notes_api`, and Lwt. The last sections
show what changes with Eio and Async.

## A first request

A runner is made for an API by applying `Make` to the library's `Api`
module:

```ocaml
module Notes_lwt = Openapi_lwt.Make (Notes_api.Api)

let print_note ~note_id =
  let open Lwt.Syntax in
  let auth = Openapi_runner.Token (Sys.getenv "NOTES_TOKEN") in
  let+ note = Notes_lwt.run ~auth (Notes_api.Notes.get ~note_id ()) in
  print_endline note.title
```

`Notes_api.Notes.get` builds the operation. `Notes_lwt.run` sends it,
with the API's base URL, and decodes the response. The program links
`openapi-lwt-curl`, or another backend.

## Clients and credentials

A **client** holds what every request needs: the credentials, and
optionally a base URL, a timeout, a retry policy, a logger and an
application name for the `User-Agent`. Each runner has a `Client` module,
with the same functions as the runner, minus these settings:

```ocaml
let note_titles () =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.from_env ~user_agent:"notes-cli/1.0" () in
  let+ notes = Notes_lwt.Client.all client (Notes_api.Notes.list ()) in
  List.map (fun (n : Notes_api.Note.t) -> n.title) notes
```

`Client.from_env` reads the environment variables of the `Api` module,
`NOTES_TOKEN` here. It raises `Failure` when none is set.
`NOTES_BASE_URL` sends requests elsewhere, for instance to a test
server. `Client.make` takes the credentials themselves:

- `Openapi_runner.Token t` sends a bearer token: `Authorization: Bearer
  t`.
- `Openapi_runner.Headers l` sends the headers `l`, such as an API key.
  `Headers []` sends no credentials, for public requests.

The generated `Api` module says which variables hold credentials, from
the specification's security schemes or the profile: see [the
generator's guide](generator.md#the-api-module).

## Lists that span several pages

An operation that returns a paginated list returns an `'a
Openapi_runtime.page`. `run` gets one page. `all` keeps requesting pages
until it has the whole list. `fold_pages` gives you each page as it
arrives, so that you need not hold the whole list in memory:

```ocaml
let count_notes client =
  Notes_lwt.Client.fold_pages client
    (fun n (page : _ Openapi_runtime.page) -> Lwt.return (n + List.length page.items))
    0
    (Notes_api.Notes.list ~limit:100 ())
```

## When a request fails

Failures raise `Openapi_runner.Error`, also available as
`Notes_lwt.Error`. Its argument says what went wrong:

- `Status`: the API answered with an error status. It carries the status
  and what the error body says: its message, its `code` and `param`, and
  its other string members. This is the general form, as Anthropic's and
  Stripe's APIs answer.
- `Api`: the same, for APIs whose errors are a list, as Cloudflare's.
- `Rate_limited`: a rate limit, once retries are spent. It wraps the
  error above, with how long the server asked to wait and when the limit
  resets.
- `Unexpected`: a response that could not be decoded.
- `Transport`: no HTTP response at all, such as a network error, a TLS
  error or a timeout.

`Openapi_runner.pp_error` prints them. This deletes a note, and treats
"already gone" as success:

```ocaml
let delete_note client ~note_id =
  Lwt.catch
    (fun () -> Notes_lwt.Client.run client (Notes_api.Notes.delete ~note_id ()))
    (function
      | Openapi_runner.Error (Status { status = 404; _ }) -> Lwt.return ()
      | e -> Lwt.fail e)
```

## Large bodies

`run` holds the whole response in memory. For large bodies, `download`
streams the response body, and `upload` streams the request body.
`Notes_api` has no such operation, but any operation works, here a
note's JSON:

```ocaml
let save_note client ~note_id file =
  let open Lwt.Syntax in
  let* d = Notes_lwt.Client.download client (Notes_api.Notes.get ~note_id ()) in
  Lwt_io.with_file ~mode:Output file (fun oc -> Lwt_stream.iter_s (Lwt_io.write oc) d.body)
```

For streamed bodies, the timeout applies to inactivity: a transfer may
take as long as it needs, but it is aborted once nothing has moved for
`timeout` seconds, including a downloaded body that you stop reading.
When a body fails half-way, reading it raises `Openapi_runner.Error`, so
a truncated body cannot be mistaken for a complete one. An upload is not
retried, since its stream has been consumed.

`exchange` returns the whole response, whatever its status, for
protocols where a status other than 2xx is an answer, such as 308 in
Google's resumable uploads. It only retries network errors and timeouts.

## Retries

The runners retry requests that failed for a reason that may go away:

- **A rate limit** is retried whatever the method, since the request was
  not performed. That is a 429, and with GitHub's rules, its 403s that
  say so.
- **A network error, a timeout, a 408 or a 5xx** is retried only when the
  request is idempotent, since it may have been performed. By default,
  `GET`, `PUT` and `DELETE` are, and `POST` and `PATCH` are not.

A request is tried at most 3 times: the first attempt and 2 retries. The
runner waits between attempts, starting at 0.5 s and doubling up to 8 s,
with some randomness. When the server says how long to wait, with
`Retry-After`, or with `x-ratelimit-reset` once `x-ratelimit-remaining`
is 0, the runner waits that long, if it is at most 60 s. If the server
asks for longer, the request fails at once with `Rate_limited`. Each
attempt times out after 60 s.

Every runner function takes `?timeout`, in seconds, and `?retry`.
`Openapi_runner.Retry.make` builds a retry policy, and
`Notes_lwt.no_retry` turns retries off:

```ocaml
let patient = Openapi_runner.Retry.make ~max_retries:5 ~max_delay:30. ()

let all_notes client = Notes_lwt.Client.all ~timeout:120. ~retry:patient client (Notes_api.Notes.list ())
```

`?idempotent` says whether a request may be sent again after a failure
that may have been performed. `~idempotent:true` lets a `POST` that is
safe to repeat be retried, and `~idempotent:false` keeps a `PUT` from
being sent twice.

Each API has **retry rules**, in its `Api` module, which the profile
sets:

- `github` waits at least a minute after a rate limit that gives no
  delay, then twice as long, as GitHub asks. It also counts GitHub's 403
  rate limits, and GraphQL's rate limits in a 200.
- `stripe` sends an `Idempotency-Key` with each `POST` and `PATCH`, the
  same for all its attempts, and then retries them.
- `anthropic` retries every method, and 409, as Anthropic's SDKs do.

## Redirects

The runners follow redirects, up to 5 in a row. 301, 302, 307 and 308
keep the method and body, and 303 becomes a `GET`. Credentials are only
sent along when the redirect stays on the same scheme, host and port.
Only `http` and `https` locations are followed.

`run`, `fold_pages` and `all` follow redirects, except for operations
that only answer with one, such as GitHub's downloads: their result is
the redirect, whose `Location` is the answer. `download` follows them
too, `exchange` does not, and `upload` never does. `?follow_redirects`
changes the default.

## Pacing

An API's `Api` module can **pace** requests: cap how many are in flight,
how many of them change something, and how often such a request starts.
The `github` profile allows 4 requests at once, and one mutation at a
time, a second apart, as GitHub asks. Other profiles do not pace.

Each client paces its own requests. The functions without a client share
one pacing for each runner made by `Make`. The time spent waiting does
not count in the timeout.

## Headers and responses

Every runner function takes `?headers`, which replace the operation's
headers of the same names. With GitHub, `~headers:[ ("Accept",
"application/vnd.github.raw") ]` asks for a file's raw contents.

`?on_response` sees the status and headers of every response. GitHub
asks clients that poll its notifications or events to wait as long as
`X-Poll-Interval` says, which `Openapi_runner.poll_interval` reads:

```ocaml
let list_with_interval client =
  let interval = ref None in
  let on_response ~status:_ ~headers = interval := Openapi_runner.poll_interval headers in
  Lwt.map (fun notes -> (notes, !interval)) (Notes_lwt.Client.run ~on_response client (Notes_api.Notes.list ()))
```

**Conditional requests.** A client made with a cache sends
`If-None-Match` or `If-Modified-Since` with a `GET` it has an answer to,
and decodes the stored answer when the server replies `304 Not
Modified`. GitHub does not count such replies against its primary rate
limit.
Entries are per URL and request headers, so per token. Only `run`,
`fold_pages` and `all` use the cache.

```ocaml
let cached_client token = Notes_lwt.Client.make ~cache:(Openapi_runner.Cache.lru ()) (Openapi_runner.Token token)
```

## Logs

Set `NOTES_LOG=debug`, with the API's prefix, to see every request on
stderr, or `NOTES_LOG=info` to see only retries and failures. To handle
the events yourself, pass `~log`, a function that receives
`Openapi_runner.Log.event`s, to a client or a runner function.

The runners' log events never contain request headers, so they never
contain credentials sent in headers. In URLs, the values of query parameters that usually
hold secrets, such as `key`, `access_token` or `signature`, are replaced
by `REDACTED`.

With `openapi-eio`, TLS is done by the `tls` library, which logs through
the Logs library. At debug level, its source `tls.tracing` logs every
decrypted TLS record and the handshake secrets: credentials and response
bodies included. In production, do not set every Logs source to debug,
or keep `tls.tracing` above debug. Call this after `Logs.set_level`,
which sets the level of every source:

```ocaml
let quiet_tls () =
  List.iter
    (fun src -> if Logs.Src.name src = "tls.tracing" then Logs.Src.set_level src (Some Logs.Info))
    (Logs.Src.list ())
```

## Connections

How connections are reused depends on the backend:

- The libcurl backends, `openapi-lwt-curl` and `openapi-async`, share a
  pool of connections within a program, and send concurrent requests to
  the same host over one HTTP/2 connection. A request that must not be
  sent twice, and a streamed upload, get a connection of their own.
- The cohttp and Eio backends open a connection for each request.
- `fetch` manages its own connections. In a browser, it hides redirects,
  which then fail.

With the libcurl backends, a transfer that is cancelled or times out
closes its connection at once. A test server in the same process that is
still writing the response then gets `SIGPIPE`, which kills the process
unless the server ignores it, as servers do:
`Sys.set_signal Sys.sigpipe Sys.Signal_ignore`.

## Eio

`Openapi_eio` runs the same operations in direct style. Its functions
take a value made from Eio's network and clock:

```ocaml
module Notes_eio = Openapi_eio.Make (Notes_api.Api)

let print_titles env =
  let conn = Notes_eio.make ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) () in
  let client = Notes_eio.Client.from_env conn in
  let notes = Notes_eio.Client.all client (Notes_api.Notes.list ()) in
  List.iter (fun (n : Notes_api.Note.t) -> print_endline n.title) notes
```

Pass it the environment of `Eio_main.run`. TLS is done by tls-eio, in
OCaml, and certificates are checked against the system's CA
certificates; `?authenticator` changes that. With `download`, you read
the body inside the function you pass, which is cancelled if nothing is
read for `timeout` seconds. Mind the `tls.tracing` logs described in
[Logs](#logs).

## Async

`Openapi_async` returns Async deferreds:

```ocaml
module Notes_async = Openapi_async.Make (Notes_api.Api)

let note_titles () =
  let client = Notes_async.Client.from_env () in
  Async_kernel.Deferred.map
    (Notes_async.Client.all client (Notes_api.Notes.list ()))
    ~f:(List.map (fun (n : Notes_api.Note.t) -> n.title))
```

Errors are raised to the current monitor: catch them with
`Async.Monitor.try_with ~extract_exn:true`. Streamed bodies are
`string Pipe.Reader.t`s, and closing the pipe aborts the transfer.

## GraphQL

GraphQL APIs, such as GitHub's API v4, are not described by OpenAPI.
`Graphql_select_openapi`, package `graphql-select-openapi`, makes their
requests operations, so that every runner, retry rule and pacing applies.
`op` takes a GraphQL document and a jsont codec for its `data`:

```ocaml
module Github_v4 = struct
  include Openapi_runner.Env_api (struct
    let name = "GITHUB"
    let base_url = Some "https://api.github.com"
    let credentials = [ ("GITHUB_TOKEN", fun t -> Openapi_runner.Token t) ]
    let headers = []
  end)

  let retry_rules =
    let rules = Openapi_runner.Retry.github_rules in
    { rules with classify = Graphql_select_openapi.classify rules.classify }
end

module Github = Openapi_lwt.Make (Github_v4)

let viewer =
  Jsont.Object.map Fun.id
  |> Jsont.Object.mem "viewer"
       (Jsont.Object.map Fun.id |> Jsont.Object.mem "login" Jsont.string ~enc:Fun.id |> Jsont.Object.finish)
       ~enc:Fun.id
  |> Jsont.Object.finish

let viewer_login client =
  Lwt.map Graphql_select_openapi.data
    (Github.Client.run client (Graphql_select_openapi.op ~query:"{ viewer { login } }" viewer))
```

`Github_v4` is an API module written by hand: GitHub's base URL, a
token from `GITHUB_TOKEN`, and GitHub's retry rules, which
`Graphql_select_openapi.classify` extends to rate limits reported in a
200. The `github` profile generates the same rules for GitHub's REST
API.

A GraphQL server answers with `data` and `errors`, with status 200 even
when there are errors. `op` returns both, a partial result when there
are both. A response without data fails, and
`Graphql_select_openapi.errors` gives its errors.
`Graphql_select_openapi.Make (Runner)` follows a connection's pages,
with `fold_connection`.

`Graphql_select`, package `graphql-select`, types GraphQL queries: a
**selection** picks fields of one GraphQL type, and `let+` and `and+`
combine selections. With a module for each GraphQL type and a value for
each field, queries are valid by construction:

```ocaml
open Github_graphql
open Selection

let issue =
  let+ number = Issue.number and+ title = Issue.title in
  (number, title)

let two_repositories =
  let+ dune = Query.repository ~owner:"ocaml" ~name:"dune" (Repository.issues ~first:10 (Connection.nodes issue))
  and+ opam = Query.repository ~owner:"ocaml" ~name:"opam" Repository.stargazer_count in
  (dune, opam)

module Graphql = Graphql_select_openapi.Make (Github.Runner)

let fetch client = Graphql.run client (Graphql_select_openapi.Query.op two_repositories)
```

This prints one document, which asks for both repositories, and decodes
the response into a pair. The generator of such modules from a GraphQL
schema is still to come: `Github_graphql` has a few of GitHub's types,
written by hand as it will write them, in `test/graphql-selection`. [The
design of graphql-select](graphql-select-design.md) explains selections,
printing, decoding and errors.

## What GitHub asks of clients

GitHub may restrict or suspend an integration that keeps sending
requests that fail, rate limits included. Stop or slow down rather than
retry blindly. The runners report failures, as errors and to the
logger, but beyond the retries of one request, nothing slows the next
requests down after repeated failures: that is up to the program.

A private resource that the credentials cannot see is a 404, not a 403,
so a missing permission can look like a missing resource.
