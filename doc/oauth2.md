# User tokens with OAuth

An application that acts for a user, rather than with a key of its own,
asks the user's permission on the server's site. The user signs in there
and allows the application, and the application gets an **access token**
that acts for the user. This is OAuth 2.0, and the package
`openapi-oauth2` does the application's part with any runner.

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

## The application

An application is registered with the server, which gives it a client
ID, and for some flows a client secret. `Openapi_oauth2.client` holds
them with the server's endpoints:

```ocaml
let app =
  Openapi_oauth2.client
    ~authorization_endpoint:"https://auth.example.com/authorize"
    ~device_authorization_endpoint:"https://auth.example.com/device"
    ~token_endpoint:"https://auth.example.com/token"
    "my-client-id"
```

The requests to the server go through a runner's client, as an API's
operations do. `Openapi_oauth2.Make` takes the runner and a lock, which
makes requests that need a new token wait for one renewal instead of
starting their own, and keeps a renewal going when the request that
started it is cancelled, since the server may already have replaced the
refresh token:

```ocaml
module Lock = struct
  type t = Lwt_mutex.t

  let create = Lwt_mutex.create
  let with_lock = Lwt_mutex.with_lock
  let protect f = Lwt.no_cancel (f ())
end

module Oauth = Openapi_oauth2.Make (Openapi_lwt.Runner) (Lock)
```

The client that talks to the server must have no credentials and no base
URL of its own. Credentials would be sent to the server with each
request, and a base URL would replace the server's, so that the client
secret would go to the API's host. A client made for the purpose has
neither:

```ocaml
let auth_client () = Openapi_lwt.Client.make (Openapi_runner.Headers [])
```

## The device flow

The program asks for a code, shows it to the user, then asks for the
token every few seconds until the user has allowed the application.
`poll` waits as long as the server says between two requests, and 5
seconds more each time the server asks it to slow down:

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

The result is a token, or an error. `Refused` carries the server's error
code: `access_denied` when the user did not allow the application, and
`expired_token` when the code expired first, after 15 minutes on most
servers. Some servers give the error with a 400 or 401 status, as the
standard says, and others with a 200, as GitHub does: `Refused` stands
for all of them, with the status and the endpoint's URL, which
`Openapi_oauth2.pp_error` prints. So does the error object that
Google's other credential endpoints send (IAM Credentials, STS), whose
`status`, such as `UNAUTHENTICATED`, is then the error code.

## The web flow on the user's machine

The program listens on `127.0.0.1`, opens the authorization page in the
user's browser, and waits for the browser to come back.
`Openapi_oauth2_loopback.authorize` does all three. Its listener blocks,
so a Lwt program runs it in a thread of its own. The code it gets is
then exchanged for the token:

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

The browser comes back to `http://127.0.0.1:PORT/callback`, where `PORT`
is one that the system chose. The server must accept that address, which
the application's settings on the server name. The standard for native
applications, RFC 8252, asks servers to accept any port on a loopback
address, and GitHub does: `http://127.0.0.1/callback` in an app's
settings matches the redirect of any port. For a server
that wants the exact port, the program listens on a fixed one, and the
settings name it:

```ocaml
let sign_in_on_port () =
  let listener = Openapi_oauth2_loopback.listen ~port:8765 () in
  Lwt_preemptive.detach (fun () -> Openapi_oauth2_loopback.authorize ~listener ~path:"/callback" ~show app) ()
```

Each authorization has a random `state`, which the redirect must carry,
so that a page that sends the browser to the listener with another
authorization's code is refused. It also has a random PKCE verifier,
which the exchange sends: a code that someone else intercepts is useless
without it. The listener ignores requests for another path, with another
`Host` than `127.0.0.1:PORT`, or without the authorization's `state`, so
that a web page cannot end the sign-in, and stops after 5 minutes.

The redirect's `error` and `error_description` come from whoever sent
the browser to the listener, so they are reduced to printable ASCII and
cut before they reach the program. Google's redirect also says which
scopes the user granted, which may be fewer than those asked for:
`Openapi_oauth2.code_scope` gives them, and so does the token's `scope`
when the token response does not.

`open_browser ~allowed:[endpoint]` opens nothing but the authorization
page, where `endpoint` is `Openapi_oauth2.authorization_endpoint app`:
a URL from elsewhere that reaches `show` is then refused, not opened.

A program that receives the redirect itself, such as a web server, uses
`Openapi_oauth2.start`, `url` and `redirect` instead.

## Tokens that expire

GitHub's user tokens last 8 hours, and come with a refresh token that
lasts 6 months. `Oauth.credentials` is a credentials provider that sends
the token and refreshes it 5 minutes before it expires, or when the
server rejects it:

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
does, and the old one then stops working. `on_refresh` receives each new
token before the requests that wait for it, so that the program saves it
before anything else. `Openapi_oauth2_loopback.save` writes it to a file
that only its owner can read, and `load` reads it back when the program
starts again.

When the refresh fails, the request that needed the token fails with
the server's error, and the next request tries again. A refresh is not
retried after a network error or a 5xx, since the server may have
replaced the refresh token before the response was lost. A server that
keeps its refresh tokens, as Google's does, can have it retried:
`Oauth.credentials ~retry:true`. A token without a
refresh token is used as it is until the server rejects it.

## A program's own token

A program that acts for itself, with no user to sign in, gets its token
with its client ID and secret: the client credentials grant. Shopify's
apps do so, and their tokens last a day, without a refresh token: the
program asks for another one. `Oauth.grant_credentials` is a credentials
provider that asks for the first token when a request needs one, and for
a new one 5 minutes before it expires, or when the server rejects it.
Shopify wants the token in a header of its own, which `headers` makes:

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

The grant is retried after a network error or a 5xx: each request gives
a new token, and uses nothing up. When it fails, the request that needed
the token fails with the server's error, and the next request tries
again.

## Eio and Async

With Eio, the lock is `Eio.Mutex`, `sleep` is `Eio.Time.sleep clock`,
and the listener runs in `Eio_unix.run_in_systhread`. With Async, the
lock is a `Throttle.Sequencer`, `sleep` is
`fun d -> Async.after (Time_float.Span.of_sec d)`, and the listener runs
in `In_thread.run`. The interface of `Openapi_oauth2` shows each lock.

## In JavaScript

`openapi-oauth2` works in programs compiled with js_of_ocaml or
wasm_of_ocaml, but `openapi-oauth2-loopback` does not. Such a program
gives `Openapi_oauth2.start` random bytes from `crypto.getRandomValues`.
