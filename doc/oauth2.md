# User tokens with OAuth

An application that acts for a user, rather than with a key of its own,
asks the user's permission on the server's site. The user signs in there
and allows the application, and the application gets an **access token**
that acts for the user. This is OAuth 2.0. The package `openapi-oauth2`
implements the application's side of it, with any runner.

There are two ways to ask the user:

- The **device flow** suits programs without a browser, such as command
  line tools. The program shows a short code, the user enters it on the
  server's site, and the program waits for the token.
- The **web flow** sends the user's browser to the server's
  authorization page. The server sends the browser back to the program
  with a code, which the program exchanges for the token. A program that
  runs on the user's machine receives the browser on `127.0.0.1`, with
  the package `openapi-oauth2-loopback`.

Tokens that expire come with a **refresh token**, which gets a new
access token without asking the user again. A credentials provider keeps
the token and renews it.

The examples use Lwt and an imaginary server, `auth.example.com`. The
GitHub SDK gives GitHub's endpoints.

## Setting up the application

You register the application with the server, which gives it a client
ID and, for some flows, a client secret. `Openapi_oauth2.client` holds
them together with the server's endpoints:

```ocaml
let app =
  Openapi_oauth2.client
    ~authorization_endpoint:"https://auth.example.com/authorize"
    ~device_authorization_endpoint:"https://auth.example.com/device"
    ~token_endpoint:"https://auth.example.com/token"
    "my-client-id"
```

The requests to the server go through a runner's client, like an API's
operations. `Openapi_oauth2.Make` takes the runner and a lock. Of the
runner, it needs only the promises and `run`, so a test can give it a
runner that answers from a script. With the lock, the requests that
need a new token wait for a single renewal instead of each starting its
own. Each runner has one. With Lwt's, a request that is cancelled while
a renewal runs returns at once, and the renewal goes on, since the
server may already have replaced the refresh token:

```ocaml
module Oauth = Openapi_oauth2.Make (Openapi_lwt.Runner) (Openapi_lwt.Lock)
```

The client that talks to the server must have no credentials and no base
URL of its own. Credentials would be sent to the server with each
request. A base URL would replace the server's, and the client secret
would then go to the API's host. So make a separate client for the
server, with neither:

```ocaml
let auth_client () = Openapi_lwt.Client.make (Openapi_runner.Headers [])
```

## Signing in from a terminal with the device flow

The program asks for a code, shows it to the user, then asks for the
token every few seconds until the user has allowed the application.
Between two requests, `poll` waits as long as the server says, and 5
seconds longer each time the server asks it to slow down. After a
network error, a 408, a 429 or a 5xx, it doubles its wait and tries
again, since the runner does not retry these requests itself:

```ocaml
let sign_in () =
  let open Lwt.Syntax in
  let http = auth_client () in
  let* d = Oauth.device http app in
  match d with
  | Error e -> Lwt.return (Error e)
  | Ok d ->
      Printf.printf "Enter the code %s at %s\n%!" (Openapi_oauth2.user_code d)
        (Openapi_oauth2.verification_uri d);
      Oauth.poll ~sleep:Lwt_unix.sleep http app d
```

The result is a token or an error. The error `Refused` carries the
server's error code, such as `access_denied` when the user did not
allow the application, or `expired_token` when the user's code expired
first, which takes 15 minutes on most servers. Some servers send the
error with a 400 or 401 status, as the standard says. Others, such as
GitHub, send it with a 200. `Refused` covers all of them, and carries
the status and the endpoint's URL, which `Openapi_oauth2.pp_error`
prints. It also covers the error object of Google's other credential
endpoints, IAM Credentials and STS. The object's `status` field, such
as `UNAUTHENTICATED`, then becomes the error code.

## Signing in through the browser on the user's machine

The program listens on `127.0.0.1`, opens the authorization page in the
user's browser, and waits for the browser to come back.
`Openapi_oauth2_loopback.authorize` does all three. Its listener blocks,
so a Lwt program runs it in a separate thread. The program then
exchanges the code it gets for the token:

```ocaml
let show url =
  match Openapi_oauth2_loopback.open_browser url with
  | Ok () -> print_endline "Your browser shows the authorization page."
  | Error _ -> Printf.printf "Open %s in your browser.\n%!" url

let sign_in_with_browser () =
  let open Lwt.Syntax in
  let* r =
    Lwt_preemptive.detach (fun () -> Openapi_oauth2_loopback.authorize ~path:"/callback" ~show app) ()
  in
  match r with
  | Error e -> Lwt.return (Error e)
  | Ok (session, code) -> Oauth.exchange (auth_client ()) session code
```

The browser comes back to `http://127.0.0.1:PORT/callback`, where the
system chose `PORT`. The server must accept that address, which you
enter in the application's settings on the server. RFC 8252, the
standard for native applications, asks servers to accept any port on a
loopback address. GitHub does, so `http://127.0.0.1/callback` in an
app's settings matches a redirect to any port. If a server wants the
exact port, the program listens on a fixed one, and you enter that port
in the settings:

```ocaml
let sign_in_on_port () =
  let listener = Openapi_oauth2_loopback.listen ~port:8765 () in
  Lwt_preemptive.detach (fun () -> Openapi_oauth2_loopback.authorize ~listener ~path:"/callback" ~show app) ()
```

Each authorization has a random `state`, which the redirect must carry.
If a page sends the browser to the listener with the code of another
authorization, the redirect is refused. Each authorization also has a
random **PKCE verifier**, a secret that the exchange sends along with
the code, so that someone who intercepts the code cannot use it. The
listener ignores requests for another path, with a `Host` other than
`127.0.0.1:PORT`, or without the authorization's `state`, so that a web
page cannot end the sign-in. The listener stops after 5 minutes.

The redirect's `error` and `error_description` come from whoever sent
the browser to the listener. They are therefore reduced to printable
ASCII, and truncated, before they reach the program. Google's redirect
also lists the scopes that the user granted, which may be fewer than
those the program asked for. `Openapi_oauth2.code_scope` returns them.
When the token response leaves out the scopes, the token's `scope`
holds these too.

With `~allowed:[endpoint]`, where `endpoint` is
`Openapi_oauth2.authorization_endpoint app`, `open_browser` opens only
the authorization page. It refuses any other URL that reaches `show`.

A program that receives the redirect itself, such as a web server, uses
`Openapi_oauth2.start`, `url` and `redirect` instead.

## Refreshing user tokens before they expire

GitHub's user tokens last 8 hours, and come with a refresh token that
lasts 6 months. `Oauth.credentials` is a credentials provider that sends
the token. It refreshes the token 5 minutes before it expires, or when
the server rejects it:

```ocaml
let save token =
  (match Openapi_oauth2_loopback.save "token.json" token with
  | Ok () -> ()
  | Error m -> prerr_endline m);
  Lwt.return_unit

let user_client token =
  let credentials = Oauth.credentials ~on_refresh:save (auth_client ()) app token in
  Openapi_lwt.Client.make ~credentials (Openapi_runner.Headers [])
```

The server may replace the refresh token at each refresh, as GitHub
does. The old one then stops working. `on_refresh` receives each new
token before the requests that wait for it, so that the program saves it
before anything else. `Openapi_oauth2_loopback.save` writes it to a file
that only its owner can read, and `load` reads it back when the program
starts again.

When the refresh fails while the token is still valid, the provider
keeps sending it, and tries again 30 seconds later (`~cooldown`). So a
server that is down for a minute fails no request. When the token has
expired, or the server rejected it, the request that needed the token
fails with the server's error, and so do the requests that were waiting
for the same refresh. The next request tries again. A refresh is not
retried after a network error or a 5xx, since the server may have
replaced the refresh token before the response was lost. If the server
keeps its refresh tokens, as Google's does, pass `~retry:true` to
`Oauth.credentials` to retry the refresh. A token that comes without a
refresh token is used unchanged until the server rejects it.

## Tokens for a program that acts for itself

A program that acts for itself, with no user to sign in, gets its token
with its client ID and secret. This is the **client credentials grant**.
Shopify's apps work this way. Their tokens last a day and come without a
refresh token, so the program asks for a new token instead.
`Oauth.grant_credentials` is a credentials provider that asks for the
first token when a request needs one. It asks for a new one 5 minutes
before the token expires, or when the server rejects it. Shopify wants
the token in a header of its own, which the `~headers` argument builds:

```ocaml
let shop_client ~shop ~client_id ~client_secret =
  let app =
    Openapi_oauth2.client ~client_secret
      ~token_endpoint:(Printf.sprintf "https://%s.myshopify.com/admin/oauth/access_token" shop)
      client_id
  in
  let credentials =
    Oauth.grant_credentials
      ~headers:(fun t -> [ ("X-Shopify-Access-Token", t.access_token) ])
      app
      (fun () -> Oauth.client_credentials (auth_client ()) app)
  in
  Openapi_lwt.Client.make ~credentials (Openapi_runner.Headers [])
```

Unlike a refresh, the grant is retried after a network error or a 5xx,
since each request gets a new token and invalidates nothing. When the
grant fails, the provider keeps a token that is still valid, as
`Oauth.credentials` does. Otherwise the request that needed the token
fails with the server's error, and the next request tries again.

## Signing out

When the user signs out, the program asks the server to revoke the
token (RFC 7009), and deletes it where it was saved. Revoking the
refresh token ends the grant: the access tokens that it gave stop
working too. `Oauth.revoke` sends the refresh token if there is one,
and the access token otherwise, to the client's revocation endpoint:

```ocaml
let sign_out token =
  let app =
    Openapi_oauth2.client ~revocation_endpoint:"https://auth.example.com/revoke"
      ~token_endpoint:"https://auth.example.com/token" "my-client-id"
  in
  let open Lwt.Syntax in
  let+ r = Oauth.revoke (auth_client ()) app token in
  (match r with
  | Ok () -> ()
  | Error e -> Format.eprintf "%a@." Openapi_oauth2.pp_error e);
  if Sys.file_exists "token.json" then Sys.remove "token.json"
```

A token that the server no longer knows needs nothing more. Some
servers answer it with success, as RFC 7009 asks, and others, such as
Google's, with an `invalid_token` error.

## Using Eio or Async

With Eio, the lock is `Openapi_eio.Lock`, `sleep` is
`Eio.Time.sleep clock`, and the listener runs in
`Eio_unix.run_in_systhread`. With Async, the lock is
`Openapi_async.Lock`, `sleep` is
`fun d -> Async.after (Time_float.Span.of_sec d)`, and the listener runs
in `In_thread.run`.

## A token cache of your own

The credentials providers are made of `Oauth.Cache`, a token that is
renewed before it expires, which a program can use directly. An SDK
whose errors are its own, or whose tokens come from somewhere this
library does not know, such as a cloud's metadata server, gives it the
function that gets a new token, with its own error type:

```ocaml
let metadata_token () = Lwt.return (Error "the metadata server is not reachable")

let cache =
  Oauth.Cache.make ~expired:"the token has already expired"
    (fun _ -> metadata_token ())

let credentials = Oauth.Cache.credentials ~error:(fun m -> Failure m) cache
```

`Oauth.Cache.token` gives the current token, renewed if it is due, for a
request that a runner's client does not send. `Oauth.Cache.invalidate`
says that the server refused a token, which the next request then
renews, once for all the requests refused with it. The credentials
provider does it for the runner's clients: it compares only the token's
own headers with those of the request that was refused, so that other
headers, such as a project to bill, may differ from one client to
another.

`Oauth.Cache` comes with the runner given to `Openapi_oauth2.Make`, but
does not use it. Code that wants the cache alone, such as an SDK's
authentication layer written once for every runner, makes it from the
runner's promises and lock:

```ocaml
module Token_cache =
  Openapi_oauth2.Cache (Openapi_lwt.Runner.Io) (Openapi_lwt.Lock)
```

The cache's clock and times are `Ptime.t`. A program that counts seconds
since the epoch, as `Unix.gettimeofday` does, converts them with
`Openapi_oauth2.time_of_seconds`, both the clock and the tokens'
`expires_at`:

```ocaml
let my_clock () = Unix.gettimeofday ()

let seconds_cache =
  Token_cache.make
    ~now:(fun () -> Openapi_oauth2.time_of_seconds (my_clock ()))
    ~expired:"the token has already expired"
    (fun _ -> metadata_token ())
```

## OAuth in JavaScript

`openapi-oauth2` works in programs compiled with js_of_ocaml or
wasm_of_ocaml, but `openapi-oauth2-loopback` does not. Such a program
passes random bytes from `crypto.getRandomValues` to `Openapi_oauth2.start`.
