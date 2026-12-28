# Running operations

A generated function returns an **operation**: a value of type
`'a Openapi_runtime.op` that describes a request and how to decode its
response. A **runner** sends operations, and there is one for each I/O
library:

- `Openapi_lwt`, package `openapi-lwt`, for Lwt. Its **backend**, which
  sends the requests, is chosen when the program is linked. By default,
  it is httpc ([ocaml-sdks/navette](https://github.com/ocaml-sdks/navette)),
  natively. A program can link another one instead: `openapi-lwt-curl`
  uses libcurl, and `openapi-lwt-js` uses `fetch`, for programs compiled with js_of_ocaml or
  wasm_of_ocaml.
- `Openapi_eio`, package `openapi-eio`, for Eio, with httpc.
- `Openapi_async`, package `openapi-async`, for Async, with httpc by
  default too, or libcurl when the program links `openapi-async-curl`.
- `Openapi_navette`, package `openapi-navette`, for any of the three,
  over httpc ([ocaml-sdks/navette](https://github.com/ocaml-sdks/navette)).
  It is written once over httpc's client, and
  `Openapi_navette.Make_driver (Httpc_lwt)` is a runner for Lwt, as
  `Make_driver (Httpc_eio)` is one for Eio and `Make_driver (Httpc_async)`
  one for Async. Its clients take the httpc client that sends their
  requests, its functions return the driver's promises, and its streamed
  bodies are read with a function rather than an Lwt stream or a pipe.
  Otherwise, all that this guide says applies to it.

The examples use the bindings of the small API of [the generator's
guide](generator.md), library `notes_api`, and Lwt. The last sections
show what changes with Eio and Async.

## A first request

You make a runner for an API by applying `Make` to the library's `Api`
module. A **client** holds what every request needs: the credentials,
and optionally a base URL, a timeout, a retry policy, a logger and an
application name for the `User-Agent`. Every function of the runner
takes a client, then the operation:

```ocaml
module Notes_lwt = Openapi_lwt.Make (Notes_api.Api)

let print_note ~note_id =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.make (Openapi_runner.Token (Sys.getenv "NOTES_TOKEN")) in
  let+ note = Notes_lwt.run client (Notes_api.Notes.get ~note_id ()) in
  print_endline note.title
```

`Notes_api.Notes.get` builds the operation. `Notes_lwt.run` sends it,
with the API's base URL, and decodes the response. Natively, the program
needs no other library: the requests go through httpc. Compiled to
JavaScript or WebAssembly, it links `openapi-lwt-js`.

## Clients and credentials

Make a client once, and use it for every request:

```ocaml
let note_titles () =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.from_env ~user_agent:"notes-cli/1.0" () in
  let+ notes = Notes_lwt.all client (Notes_api.Notes.list ()) in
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

The generated `Api` module says which variables hold credentials. It
takes them from the specification's security schemes or from the
profile. See [the generator's guide](generator.md#the-api-module).

A client can be copied with other settings. The copy shares the
client's pacing, its response cache and its credentials provider, so
that the two never send more requests together than the API allows, and
use the same tokens. `Client.with_` changes how the copy sends requests:
its timeout and retry policy, extra headers, whether it follows
redirects and sends credentials, and functions called on each response
and before each retry. The sections below show each of them. For one
long request:

```ocaml
let export client = Notes_lwt.run (Notes_lwt.Client.with_ ~timeout:600. client) (Notes_api.Notes.list ())
```

`Client.with_auth` gives the copy other credentials, and
`Client.with_base_url` another base URL, or none. With none, each
request goes to its operation's own base URL, or else to the API's.
This lets a client send an operation made for a URL that a server
returned, such as the session URI of a resumable upload, with the same
headers and credentials. `Client.headers` gives the headers that a
client adds to its requests.

### Credentials that expire

Some credentials only last an hour, such as Google's access tokens or the
installation tokens of a GitHub App. `Client.with_auth` gives a client new
credentials, which is enough when the program knows when they expire. A
**credentials provider** goes further. It is a function that the client
calls before each attempt of a request, and that returns the headers to
send. A retry after a long wait then gets a token that is still valid.

When the server answers 401 anyway, the client calls the provider again,
with the headers that were rejected, and sends the request once more,
whatever its method, since the server did not perform it. There is no
retry delay, but a client that paces requests (see [Pacing](#pacing))
waits for its turn, as for any attempt. This happens once per call, and
does not count as a retry. The rejected headers let a provider that
keeps its token tell whether another request has renewed it already, so
that a hundred requests failing with the same expired token lead to one
renewal, not a hundred:

```ocaml
let expiring_client (fetch_token : unit -> string Lwt.t) =
  let token = ref None in
  let credentials ?rejected () =
    let open Lwt.Syntax in
    let+ t =
      match (!token, rejected) with
      | Some t, None -> Lwt.return t
      (* Another request has renewed the token since. *)
      | Some t, Some sent when List.assoc_opt "Authorization" sent <> Some ("Bearer " ^ t) -> Lwt.return t
      | _ ->
          let+ t = fetch_token () in
          token := Some t;
          t
    in
    [ ("Authorization", "Bearer " ^ t) ]
  in
  Notes_lwt.Client.make ~credentials (Openapi_runner.Headers [])
```

A provider that cannot renew the credentials, such as one that holds a
fixed token, returns the rejected headers unchanged. The request is then
not sent again: the call fails with the 401, or `exchange` returns it.
The client calls the provider during the attempt's turn, so with pacing,
a provider that declines still uses up a turn. In the log, the renewal
is a `Retry` event with a delay of 0. Attempt numbers keep counting up,
and retries used before the 401 are not given back.

The first time, requests that start together still fetch a token each.
To avoid that, a provider can share a fetch in progress between them.
The provider's headers replace headers of the same names from the
client's credentials, the operation or the client's `?headers`, but
those given to `Client.with_` win over them. They are not sent after a redirect to
another origin. If the provider raises an exception, the call fails with
that exception, without a retry.

The provider runs while the request holds its place in the client's
pacing, so that a request that waits for its turn does not hold a token
that expires meanwhile. A provider that gets its token through the same
client would wait for a place that it holds itself. It must use another
client, such as one made for the token endpoint.

`upload` asks the provider once. After a 401, it fails with the 401
rather than send its body again, since the body is a stream that cannot
be read twice.

A client made with `Client.with_ ~credentials:false` sends no
credentials at all, neither the client's nor the provider's. This is for
a URL that carries its own authorization, such as a signed URL or the
session URI of a resumable upload. Headers given to `Client.make` or
`Client.with_` are still sent, since they are not credentials. Put a header that must not reach such a URL in the client's
`auth` or in the provider's headers.

## Lists that span several pages

An operation that returns a paginated list returns an `'a
Openapi_runtime.page`. `run` gets one page. `all` keeps requesting pages
until it has the whole list. `fold_pages` gives you each page as it
arrives, so that you need not hold the whole list in memory:

```ocaml
let count_notes client =
  Notes_lwt.fold_pages client
    (fun n (page : _ Openapi_runtime.page) -> Lwt.return (n + List.length page.items))
    0
    (Notes_api.Notes.list ~limit:100 ())
```

`items` gives the items one by one, as an `Lwt_seq.t`, and requests a
page only once you have used the items of the page before. A program
that stops early, here at the first note with a title, requests no more
pages than it needs:

```ocaml
let first_titled client =
  let open Lwt.Syntax in
  let rec find notes =
    let* node = notes () in
    match node with
    | Lwt_seq.Nil -> Lwt.return None
    | Lwt_seq.Cons ((n : Notes_api.Note.t), rest) -> if n.title <> "" then Lwt.return (Some n) else find rest
  in
  find (Notes_lwt.items client (Notes_api.Notes.list ()))
```

When a page cannot be fetched, reading the next item fails, as
`fold_pages` would.

`fold_pages_until` stops early too, with a fold: its function returns
`` `Continue acc `` to ask for the next page, or `` `Stop acc `` to end
the fold. Here, the first 250 notes at most:

```ocaml
let first_notes client =
  Notes_lwt.fold_pages_until client
    (fun acc (page : _ Openapi_runtime.page) ->
      let acc = acc @ page.items in
      Lwt.return (if List.length acc >= 250 then `Stop acc else `Continue acc))
    []
    (Notes_api.Notes.list ~limit:100 ())
```

## When a request fails

Failures raise `Openapi_runner.Error`, also available as
`Notes_lwt.Error`. Its argument says what went wrong:

- `Status`: the API answered with an error status. It carries the status
  and what the error body says: its message, its `code` and `param`, and
  its other string members. This is the general form, which Anthropic's
  and Stripe's APIs use.
- `Api`: the same, for APIs whose errors are a list, such as Cloudflare's.
- `Rate_limited`: a rate limit, once retries are spent. It wraps the
  error above, with how long the server asked to wait and when the limit
  resets.
- `Unexpected`: a response that could not be decoded.
- `Redirected`: a redirect that was not followed, with its `Location`.
- `Transport`: no HTTP response at all, such as a network error, a TLS
  error or a timeout. The server may have received the request.
- `Not_sent`: no HTTP response either, but the request never left the
  machine, for example because the connection could not be opened, or
  the attempt's timeout ran out before it could. The server cannot have
  acted on it, so it is safe to send again, whatever its method. httpc,
  the native runners' default, can tell this case apart, on every
  runner; with the libcurl and `fetch` backends, every failure
  without a response is a `Transport` error.
- `Unsendable`: the request was not sent, and cannot be, because its
  client is closed or its URL is invalid, for example. Sending it again
  would fail the same way, so the runners do not retry it, and neither
  should a loop of your own. httpc tells this case apart too.

`Openapi_runner.pp_error` prints them. This function deletes a note, and
treats "already gone" as success:

```ocaml
let delete_note client ~note_id =
  Lwt.catch
    (fun () -> Notes_lwt.run client (Notes_api.Notes.delete ~note_id ()))
    (function
      | Openapi_runner.Error (Status { status = 404; _ }) -> Lwt.return ()
      | e -> Lwt.fail e)
```

## Streaming large bodies

`run` holds the whole response in memory. For large bodies, `download`
streams the response body, and `upload` streams the request body.
`Notes_api` has no operation with a large body, but `download` works
with any operation. This function saves a note's JSON to a file:

```ocaml
let save_note client ~note_id file =
  let open Lwt.Syntax in
  let* d = Notes_lwt.download client (Notes_api.Notes.get ~note_id ()) in
  Lwt_io.with_file ~mode:Output file (fun oc -> Lwt_stream.iter_s (Lwt_io.write oc) d.body)
```

For streamed bodies, the timeout measures inactivity. A transfer may
take as long as it needs, but it is aborted once no data has moved for
`timeout` seconds. This includes a downloaded body that you stop
reading.
When a body fails half-way, reading it raises `Openapi_runner.Error`, so
a truncated body cannot be mistaken for a complete one. An upload is not
retried, since its stream has been consumed.

`exchange` returns the whole response, whatever its status, for
protocols where a status other than 2xx is an answer, such as 308 in
Google's resumable uploads. It only retries network errors and timeouts.

## Retries

The runners retry requests that failed for a reason that may go away:

- **A rate limit** is retried whatever the method, since the request was
  not performed. This means a 429, and, with GitHub's rules, a GitHub
  403 that reports a rate limit.
- **A request that was not sent** (`Not_sent`) is retried whatever the
  method, since the server never saw it.
- **A network error, a timeout, a 408 or a 5xx** is retried only when the
  request is idempotent, since it may have been performed. By default,
  `GET`, `PUT` and `DELETE` are, and `POST` and `PATCH` are not.

A request is tried at most 3 times: the first attempt and 2 retries. The
runner waits between attempts, starting at 0.5 s and doubling up to 8 s,
with some randomness. When the server says how long to wait, with
`Retry-After`, or with `x-ratelimit-reset` once `x-ratelimit-remaining`
is 0, the runner waits that long, if it is at most 60 s. If the server
asks for longer, the request fails at once with `Rate_limited`. Each
attempt times out after 60 s, unless the API's `Api` module says
otherwise. Anthropic's waits 10 minutes, since a message can take that
long.

A client's `?timeout`, in seconds, and `?retry` apply to all its
requests, and `Client.with_` gives a copy other ones.
`Openapi_runner.Retry.make` builds a retry policy, and
`Notes_lwt.no_retry` turns retries off:

```ocaml
let patient = Openapi_runner.Retry.make ~max_retries:5 ~max_delay:30. ()

let all_notes client =
  Notes_lwt.all (Notes_lwt.Client.with_ ~timeout:120. ~retry:patient client) (Notes_api.Notes.list ())
```

An operation says whether its request may be sent again after a failure
where the server may have performed it. By default, the method and the
API decide. `Openapi_runtime.with_idempotent true op` lets a `POST` that
is safe to repeat be retried, and `with_idempotent false` keeps a `PUT`
from being sent twice.

For finer control, `Client.with_ ~verdict` decides how each failure is
retried. It gets the error and the API's verdict, and returns the
verdict to apply, such as `Openapi_runner.Retry.Fail` to give up at
once. The retry policy still limits the number of retries.

Each API's `Api` module holds its **retry rules**, which the profile
sets:

- `Retry.github_rules`, which GitHub's SDK uses, waits at least a
  minute after a rate limit that gives no delay, then twice as long, as
  GitHub asks. It also counts GitHub's 403 rate limits, and with
  `Retry.graphql_rate_limits`, GraphQL's rate limits in a 200.
- The rules of the `stripe` profile send an `Idempotency-Key` with each
  `POST` and `PATCH`, the same for all its attempts, and then retry
  them.
- Anthropic's SDK retries every method, and 409, as Anthropic's own
  SDKs do.

## Redirects

The runners follow redirects, up to 5 in a row. 301, 302, 307 and 308
keep the method and body, and 303 becomes a `GET`. Credentials are only
sent along when the redirect stays on the same scheme, host and port.
Only `http` and `https` locations are followed.

`run`, `fold_pages`, `all` and `items` follow redirects, except for operations
that only answer with one, such as GitHub's downloads. For those, the
result is the redirect itself, and its `Location` is the answer.
`download` follows them too, `exchange` does not, and `upload` never
does. `Client.with_ ~follow_redirects` changes the default. A redirect that is not
followed fails with a `Redirected` error, which gives the status and the
`Location` header as the server sent it. `exchange` is the exception,
since it returns any response.

## Plain http

A base URL written `http://` by mistake would send every request, and its
credentials, unencrypted. So by default, a client only sends plain http
to this machine and its local link: `localhost`, a name that ends in
`.localhost`, or a loopback or link-local address, such as `127.0.0.1`,
`[::1]` or `169.254.169.254`. Any other http URL, the first or a
redirect's, fails with a `Transport` error before it is sent. Names are
not resolved: `metadata.google.internal`, though it stands for a
link-local address, is another host here.

An emulator or a fake API on another host, such as a service of a
docker-compose file, needs `~allow_http:true`:

```ocaml
let emulator_client token =
  Notes_lwt.Client.make ~allow_http:true ~base_url:"http://notes-emulator:8085"
    (Openapi_runner.Token token)
```

`from_env` takes it too, as does `Openapi_runner.Config.make`, whose
`allow_http` field holds it. This rule is the runners'. It holds with
every backend, while the backends' own rules, such as httpc's, come on
top. The httpc clients that the runners make allow plain http to any
host, and leave the choice to each client's `allow_http`. A client that
the program makes, and gives to `set_client` or to `Openapi_eio`'s
`of_httpc`, keeps its own `cleartext` setting. With httpc's default,
that setting only lets plain http reach local hosts, whatever
`allow_http` says.

## Pacing

An API's `Api` module can **pace** requests: cap how many are in flight,
how many of them change something, and how often such a request starts.
GitHub's SDK allows 4 requests at once, and one mutation at a time, a
second apart, as GitHub asks. openapi-gen's profiles do not pace.

A **mutation** is a request with any method other than `GET`, `HEAD` and
`OPTIONS`, unless its operation says otherwise. A GraphQL query is sent
with `POST` but changes nothing, so its operation is made with
`~mutation:false`, and it waits only for a free slot:

```ocaml
let search =
  Openapi_runtime.make ~meth:`POST ~mutation:false ~path:"/graphql"
    ~body:
      (Openapi_runtime.Raw_body
         { content_type = "application/json"; data = {|{"query":"{ viewer { login } }"}|} })
    ~response:Openapi_runtime.Empty ()
```

When a 303 redirect turns a request into a `GET`, the new request is
paced as a `GET`, whatever its operation says.

Each client paces its own requests, and shares that pacing with the
copies made from it by `Client.with_auth` and the like. The time spent
waiting does not count in the timeout.

## Headers and responses

Headers given to `Client.with_` replace those of the same names that
the operation and the client would send. With GitHub,
`Client.with_ ~headers:[ ("Accept", "application/vnd.github.raw") ]`
asks for a file's raw contents.

`Client.with_ ~on_response` sees the status and headers of every
response. GitHub asks clients that poll its notifications or events to
wait as long as `X-Poll-Interval` says, which
`Openapi_runner.poll_interval` reads:

```ocaml
let list_with_interval client =
  let interval = ref None in
  let on_response ~status:_ ~headers = interval := Openapi_runner.poll_interval headers in
  Lwt.map
    (fun notes -> (notes, !interval))
    (Notes_lwt.run (Notes_lwt.Client.with_ ~on_response client) (Notes_api.Notes.list ()))
```

Such functions add up rather than replace each other. A copy of a
client that has an `on_response` calls both: the client's first, then
its own. Code that watches responses for its own needs thus keeps the
caller's. `on_retry`, called before each retry, and `verdict` work the
same way.

**Conditional requests.** A client made with a cache sends
`If-None-Match` or `If-Modified-Since` with a `GET` that it has a stored
answer for, and decodes that answer when the server replies `304 Not
Modified`. GitHub does not count such replies against its primary rate
limit. The cache keys its entries by URL and request headers, so each
token gets its own entries. Only `run`,
`fold_pages`, `all` and `items` use the cache.

```ocaml
let cached_client token = Notes_lwt.Client.make ~cache:(Openapi_runner.Cache.lru ()) (Openapi_runner.Token token)
```

## Logs

Set `NOTES_LOG=debug`, with the API's prefix, to see every request on
stderr, or `NOTES_LOG=info` to see only retries and failures. To handle
the events yourself, pass `~log`, a function that receives
`Openapi_runner.Log.event`s, to `Client.make`.

`NOTES_LOG=trace` also prints the bodies of requests and responses, the
first 4 KB of each, on a line after the event:

```
[notes] POST https://api.example.com/v1/notes
[notes]   body: {"title":"Shopping"}
[notes] POST https://api.example.com/v1/notes: 200 in 0.084s
[notes]   body: {"id":"n_42","title":"Shopping","created_at":"2026-12-11T10:00:00Z"}
```

Bodies hold whatever the API exchanges, including secrets such as the
client secret of an OAuth token request and the tokens in its response,
or a payment's client secret. Use `trace` to debug, never in production
logs. Streamed bodies are not printed, except an error's, and binary
ones are shown as their length. The events that `~log` receives carry
the bodies too, in their `body` field. A logger of your own should be
just as careful with them.

The runners' log events never contain request headers, so they never
contain credentials sent in headers. In URLs, the values of query
parameters that usually hold secrets, such as `key`, `access_token` or
`signature`, are replaced by `REDACTED`, and so is a user name and
password, as in `https://user:password@host/`.

With httpc, the default of `openapi-lwt` and `openapi-async` and the
client of `openapi-eio` and `openapi-navette`, TLS is done by the `tls`
library, which logs through the Logs library. At debug level, its source
`tls.tracing` would log every decrypted TLS record and the handshake
secrets. Over HTTP/1.1, the records show the request headers,
credentials included, and the bodies; over HTTP/2, the bodies. The
runners have no say in it: an operation that says its bodies hold
secrets (`Openapi_runtime.make ~secret:true`) keeps them out of the
runners' events only. So httpc keeps that source above debug: before
each call to the `tls` library that may log, it puts the source back to
info if it is at debug, so that `Logs.set_level (Some Logs.Debug)` does
not turn the traces on.

A program that wants them, to debug a TLS handshake, sets `tls_tracing`
in the config of its httpc client, as `Openapi_lwt_navette.set_client`
takes it. The source is the program's, not the client's: every httpc
client, and every httpd server, must ask for the traces, or one that
does not silences them for all.

## Connections

How connections are reused depends on the backend:

- httpc, the default of `openapi-lwt` and `openapi-async`, and the client
  of `openapi-eio` and `openapi-navette`, keeps a pool of connections,
  over HTTP/1.1 or HTTP/2. A request that must not be sent twice goes on
  an HTTP/1.1 connection only if that connection was used a moment ago,
  or else on a new one. A request that httpc did not send, or that the
  server refused without processing it, is sent again whatever its
  method. It asks for compressed responses for `run`, `fold_pages`,
  `all` and `items`, and httpc decodes them; their headers then lose
  `Content-Encoding` and `Content-Length`. It goes through the proxies
  named by the environment, such as `HTTPS_PROXY` and `NO_PROXY`, and
  checks certificates against the system's CA certificates.
- The libcurl backends, `openapi-lwt-curl` and `openapi-async-curl`,
  share a pool of connections within a program, and send concurrent
  requests to the same host over one HTTP/2 connection. A request that must not be
  sent twice, and a streamed upload, get a connection of their own.
- `fetch` manages its own connections. In a browser, it hides redirects,
  which then fail.

With Lwt and Async, httpc's client is made at the first request, with
httpc's defaults. A program that wants other settings, such as more
connections per host, or that sends requests of its own with httpc and
wants them to share the pool, gives its client before the first request,
with `Openapi_lwt_navette.set_client` (library `openapi-lwt.navette`) or
`Openapi_async_navette.set_client` (library `openapi-async.navette`).
With Eio, the program makes the client: `make` makes one, and
`of_httpc` takes one made by the program.

A client can also have connections of its own, with settings of its
own: a server's own CA certificate, a client certificate, as a
Kubernetes cluster asks for, or other proxies. With Lwt and Async, it
gets a **transport** of its own, such as an httpc client's, which only
the clients made from it then use:

```ocaml
let cluster_client ~ca ~certificate token =
  let http =
    Httpc_lwt.create
      ~tls:(Httpc.Client.Ocaml_tls (X509.Authenticator.chain_of_trust
              ~time:(fun () -> Some (Ptime_clock.now ())) ca))
      ~certificate ()
  in
  Notes_lwt.Client.make ~base_url:"https://10.0.0.1:6443"
    ~transport:(Openapi_lwt_navette.transport http)
    (Openapi_runner.Token token)
```

The clients made from it with `with_` or `foreign` keep its transport,
and share its connections; the other clients of the program use the
backend's. A transport is a record of functions
(`Openapi_lwt_transport.t`, `Openapi_async_transport.t`), so a test can
give a client one that answers by itself. With Eio, each connection
context is an httpc client already: a client made with another one,
from `of_httpc`, has its connections and settings.

With the libcurl backends, a transfer that is cancelled or times out
closes its connection at once. A test server in the same process that is
still writing the response then gets `SIGPIPE`, which kills the process
unless the server ignores it with
`Sys.set_signal Sys.sigpipe Sys.Signal_ignore`, as most servers do.

The libcurl backends ask for compressed responses for `run`,
`fold_pages`, `all` and `items`, since these decode the response
themselves. The headers that `on_response` sees for them still describe
the compressed body (`Content-Encoding`, `Content-Length`). `exchange`
and `download` hand over the body as the server sent it, so that
checksums and byte ranges still match it. `fetch` asks for compressed
responses everywhere, and hands over the decompressed body. The libcurl
backends use the proxies named by libcurl's environment variables, such
as `https_proxy` and `no_proxy`, and check certificates against the
system's CA certificates.

A program that moves from libcurl to httpc may see a few other
differences. httpc reads the system's CA certificates at the first https
connection, so a program that only speaks plain http, to an emulator in
a container without CA certificates, needs none. It reads them from the
file in `SSL_CERT_FILE` and the directories in `SSL_CERT_DIR`, as
OpenSSL does, or else from the system's usual places. It refuses
servers whose RSA keys have fewer than 2048 bits, and before TLS 1.3,
key exchanges with parameters that the server chooses (finite-field
Diffie-Hellman), as OpenSSL does at its default security level. Some
proxies that intercept TLS still use them. A compressed response that
`run`, `fold_pages`, `all` or `items` reads may not decompress to more
than 64 MiB. httpc ignores the uppercase `HTTP_PROXY`, as libcurl does,
since a CGI program gets the request's `Proxy` header under that name.
It goes through http, https and SOCKS5 proxies, but not SOCKS4 ones.

## Eio

`Openapi_eio` runs the same operations in direct style. Its clients
hold a connection context, made from Eio's network and clock:

```ocaml
module Notes_eio = Openapi_eio.Make (Notes_api.Api)

let print_titles env =
  Eio.Switch.run @@ fun sw ->
  let conn = Notes_eio.make ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) () in
  let client = Notes_eio.Client.from_env conn in
  let notes = Notes_eio.all client (Notes_api.Notes.list ()) in
  List.iter (fun (n : Notes_api.Note.t) -> print_endline n.title) notes
```

Pass it a switch and the environment of `Eio_main.run`. The requests go
through httpc's Eio driver, whose connections belong to the switch: they
are kept and reused, over HTTP/1.1 or HTTP/2, until the switch ends.
TLS is done by ocaml-tls, and certificates are checked against the
system's CA certificates. `?authenticator` changes that. With
`download`, you read the body inside the function you pass; if nothing
is read for `timeout` seconds, the body is aborted, and reading it
raises. `items` gives a `Seq.t`, which requests a page when the sequence
reaches it, and raises when the page cannot be fetched.

## Async

`Openapi_async` returns Async deferreds:

```ocaml
module Notes_async = Openapi_async.Make (Notes_api.Api)

let note_titles () =
  let client = Notes_async.Client.from_env () in
  Async_kernel.Deferred.map
    (Notes_async.all client (Notes_api.Notes.list ()))
    ~f:(List.map (fun (n : Notes_api.Note.t) -> n.title))
```

Errors are raised to the current monitor. Catch them with
`Async.Monitor.try_with ~extract_exn:true`. Streamed bodies are
`string Pipe.Reader.t`s, and closing the pipe aborts the transfer.
`items` gives a pipe of results. Each item comes as `Ok`, followed by an
`Error` if a page cannot be fetched. Closing the pipe stops the
requests.

## Code written once for every runner

A layer over the operations, such as an SDK's services, can be written
once for every runner, as a functor over `Openapi_runner.RUNNER`. That
signature gives the runner's promises, `Io`, its `run`, which returns a
result rather than raising, and `with_`, which copies a client with
another timeout, retry policy, headers, redirect setting or base URL.
`Io.protect` runs a function and then a finaliser, even when the call
fails or is cancelled. The finaliser does not wait, so that it can run
at any of those moments: it releases a lock, or aborts a download.

This function makes a single attempt, and sends the request once more
only if it never left the machine, which is safe whatever its method:

```ocaml
module Create (R : Openapi_runner.RUNNER) = struct
  let once client op =
    let client = R.with_ ~retry:Openapi_runner.Retry.none client in
    R.Io.bind (R.run client op) (function
      | Error (Openapi_runner.Not_sent _) -> R.run client op
      | result -> R.Io.return result)
end

module Create_lwt = Create (Notes_lwt.Runner)
```

## SDKs with a client of their own

An SDK can wrap a runner in a client of its own, to hold settings that
the API needs, such as Google Cloud's project and location. Its functions
should still read like the runners': the client first, then the
operation. The settings of a call belong to the client, which the SDK
can copy with other settings, as `Client.with_` does. Each
runner states that convention in two signatures: `CALLS`, for `run`,
and `PAGES`, for `fold_pages`, `fold_pages_until`, `all` and `items`,
over the SDK's own type of pages. A test in the SDK checks that its
functions follow them, so that a difference breaks its build:

```ocaml
module type CHECK = sig
  module Client : sig
    type t
  end

  include Openapi_lwt.CALLS with type client := Client.t
  include Openapi_lwt.PAGES with type client := Client.t and type ('r, 'i) page := 'i Openapi_runtime.page
end

module _ : CHECK = Notes_lwt
```

Here the check is on a runner itself, which follows both. An SDK names
its own client and page types instead.

## GraphQL

GraphQL APIs, such as GitHub's API v4, are not described by OpenAPI.
[graphql-gen](https://github.com/ocaml-sdks/graphql-gen) sends their
requests as operations, so the runners, their retry rules and their
pacing apply to them too. GraphQL servers report rate limits in a 200
response. `Openapi_runner.Retry.graphql_rate_limits` recognises them,
and GitHub's SDK uses it.

## What GitHub asks of clients

GitHub may restrict or suspend an integration that keeps sending
requests that fail, rate limits included. Stop or slow down rather than
retry blindly. The runners report failures, as errors and to the
logger. Beyond the retries of a single request, though, they do not slow
down after repeated failures. That is up to your program.

GitHub answers 404 for a private resource that the credentials cannot
see, so a missing permission can look like a missing resource.
