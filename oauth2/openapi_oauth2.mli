(** OAuth 2.0 access tokens, for the clients of every runner.

    An application that acts for a user, rather than with a key of its
    own, gets an access token from the user's account. The user signs in
    on the server's site and allows the application. This library does
    the client's part of three ways of getting there:

    - the {b device flow} (RFC 8628), for programs without a browser: the
      program shows a short code, the user enters it on the server's site,
      and the program asks the server for the token until it is granted
      ({!S.device}, {!S.poll});
    - the {b web flow} (RFC 6749, with PKCE, RFC 7636): the program sends
      the user's browser to the server's authorization page, which sends
      it back with a code that the program exchanges for the token
      ({!start}, {!redirect}, {!S.exchange}). [openapi-oauth2-loopback]
      receives the redirect on [127.0.0.1], for programs that run on the
      user's machine;
    - the {b refresh} of tokens that expire: a credentials provider for the
      runners' clients that keeps a token and renews it with its refresh
      token ({!S.val-credentials}).

    A program that acts for itself rather than for a user gets its token
    with its own credentials: the {b client credentials grant}, with its
    client ID and secret ({!S.val-client_credentials}), as Shopify's apps
    do, or the {b JWT-bearer grant}, with a JWT signed with its key
    ({!S.val-jwt_bearer}), as Google's service accounts do. Their
    credentials providers ask for a new token before the old one expires
    ({!S.val-grant_credentials}, {!S.val-jwt_credentials}).

    Requests go through a runner's client, as an API's operations do: a
    {!Make} instance for [Openapi_lwt], [Openapi_eio] or [Openapi_async].
    That client must have no credentials of its own and no base URL. Its
    credentials would be sent to the authorization server along with the
    request, and a base URL would replace the server's, so that the client
    secret would go to the API's host. A client made for these requests
    will do: [Client.make (Openapi_runner.Headers [])].

    These requests carry the client secret, refresh tokens or assertions,
    and their responses the tokens. They are marked as such
    ({!Openapi_runtime.op.secret}): the client's log events leave out their
    bodies, even at the [trace] level, which prints the bodies of an API's
    calls.

    A server may answer an error with a 400 or 401 status, as RFC 6749
    says, or with a 200, as GitHub does. Both give {!Refused}. So does the
    error object of Google's other credential endpoints (IAM Credentials,
    STS), [{"error": {"code": ..., "status": ..., "message": ...}}].

    The library has no C code, so programs compiled to JavaScript or
    WebAssembly use it as it is. *)

(** {1 Clients} *)

type client
(** An application registered with an authorization server: its client
    ID, maybe its client secret, and the server's endpoints. No function
    of this library prints the secret. *)

val client :
  ?client_secret:string ->
  ?authorization_endpoint:string ->
  ?device_authorization_endpoint:string ->
  ?revocation_endpoint:string ->
  ?now:(unit -> Ptime.t) ->
  token_endpoint:string ->
  string ->
  client
(** [client ~token_endpoint client_id] is the application [client_id] of
    the server whose token endpoint is [token_endpoint], the URL where
    grants are exchanged for tokens. The web flow needs
    [authorization_endpoint], the page where users allow applications, and
    the device flow needs [device_authorization_endpoint]. Some servers
    need [client_secret] for some grants: GitHub needs it for the web
    flow, and for refreshing a token that the device flow did not give.
    {!S.val-revoke} needs [revocation_endpoint], such as Google's
    [https://oauth2.googleapis.com/revoke].

    [now] is the clock of the flows of this client, by default the
    system's: the times of its tokens and devices are computed from it,
    and a credentials provider reads it to tell when a token is due. A
    test gives it a clock that it moves itself.

    Raises [Invalid_argument] if an endpoint is not an [https] URL, or an
    [http] one to this machine ([127.0.0.1], [localhost] or [[::1]], as a
    test server is), or has a query or a fragment: plain HTTP to another
    host would carry the client secret and the tokens in clear. *)

val client_id : client -> string

val now : client -> Ptime.t
(** [now c] is the current time of the client's clock ({!val-client}'s
    [now]). *)

val time_of_seconds : float -> Ptime.t
(** [time_of_seconds s] is the time [s] seconds after the epoch, for a
    program whose clock and times are in seconds, as [Unix.gettimeofday]
    gives them: [~now:(fun () -> time_of_seconds (now ()))], or a token's
    [expires_at]. [Ptime.to_float_s] gives such a time back as it was
    between years 0 and 9999. Times before are the earliest time, and times
    after, infinity and [nan] the latest: a token whose expiry is [nan]
    does not expire by the clock, as one whose expiry is unknown. *)

val client_secret : client -> string option
(** The client secret, as {!val-client} got it, for a program that saves
    the client with its tokens, as Google's [authorized_user] files do. *)

val authorization_endpoint : client -> string option
(** The authorization endpoint, which a program may allow
    [Openapi_oauth2_loopback.open_browser] to open, and nothing else. *)

(** {1 Tokens} *)

type token = {
  access_token : string;
  token_type : string;
      (** Always [bearer], in upper or lower case, since this library
          refuses the other types. *)
  expires_at : Ptime.t option;
      (** When the access token expires, if the server said. *)
  refresh_token : string option;
      (** The token that gets a new access token, for a token that expires. *)
  refresh_token_expires_at : Ptime.t option;
      (** When the refresh token expires, if the server said, as GitHub
          does ([refresh_token_expires_in]). *)
  scope : string option;
      (** The scopes granted, separated by spaces, if the server said. *)
  id_token : string option;
      (** An OpenID Connect ID token, a JWT that says who the user is,
          which servers such as Google's give with the [openid] scope.
          This library does not check its signature. *)
}
(** An access token, as a token endpoint gives it. Its times are computed
    from the durations in the response ([expires_in]), counted from when
    the response came. A response whose [expires_in] is negative, or not a
    number, gives {!Invalid}: the token expired before it came, and would fail every
    request. An [expires_in] of 0 is taken as unknown, as Go's oauth2
    package takes it. *)

val headers : token -> (string * string) list
(** [headers t] is [[("Authorization", "Bearer " ^ t.access_token)]]: the
    credentials of a client, as [Client.make ~headers] or
    [Client.with_auth c (Headers (headers t))] take them. *)

val token_jsont : token Jsont.t
(** A JSON codec of tokens, to save them: an object with the fields of
    {!token}, times in RFC 3339. *)

(** {1 JWTs}

    JSON Web Tokens (RFC 7519): a header and claims in JSON, signed. *)

module Jwt : sig
  type signer = string -> (string, string) result
  (** A function that signs bytes, giving the signature's bytes, or an
      error. [openapi-jwt] makes one for RS256 from a private key, natively.
      A signer that must be waited for, such as WebCrypto's or a key
      service like Google's IAM [signBlob], goes with {!input} and
      {!signed} instead. *)

  val encode :
    ?alg:string ->
    ?kid:string ->
    signer ->
    Jsont.json ->
    (string, string) result
  (** [encode signer claims] is a JWT: the header
      [{"alg":"RS256","typ":"JWT"}], with ["kid"] if given (the id of the
      key, which Google's service-account files give as
      [private_key_id]), then [claims], signed by [signer]. [alg] must
      name the algorithm that [signer] uses. Fails if [claims] is not an
      object, or with [signer]'s error. *)

  val input :
    ?alg:string -> ?kid:string -> Jsont.json -> (string, string) result
  (** [input claims] is what a JWT's signature covers: its header and
      [claims], each in base64url, separated by a dot. Together with
      {!signed}, it replaces {!encode} when the signer must be waited for,
      as WebCrypto's ([openapi-jwt-webcrypto]) or a key service must:
      {[
        let encode_lwt sign claims =
          match Openapi_oauth2.Jwt.input claims with
          | Error m -> Lwt.return (Error m)
          | Ok input ->
              Lwt.map
                (Result.map (fun signature ->
                     Openapi_oauth2.Jwt.signed input ~signature))
                (sign input)
      ]}
      Fails as {!encode} does. *)

  val signed : string -> signature:string -> string
  (** [signed input ~signature] is the JWT whose {!input} is [input] and
      whose signature, the bytes that the signer gave, is [signature]. *)

  val claims : string -> (Jsont.json, string) result
  (** [claims jwt] is the claims of [jwt], a JSON object, {e without
      checking its signature}. Use it only on a token that the program
      received itself from its issuer, for example to read when it
      expires. *)

  val expiry : string -> (Ptime.t, string) result
  (** [expiry jwt] is when [jwt] expires, its claim [exp], read as
      {!claims} reads them. *)

  val base64url : string -> string
  (** Bytes in base64url without padding, as JWTs write their parts. *)

  val base64url_decode : string -> (string, string) result
  (** The bytes of base64url, with or without padding. *)
end

(** {1 ID tokens}

    With the [openid] scope, servers such as Google's give an ID token with
    the access token ({!token}'s [id_token]): a JWT whose claims say who
    the user is. *)

module Id_token : sig
  type claims = {
    iss : string;  (** The issuer, such as [https://accounts.google.com]. *)
    sub : string;  (** The user's identifier at the issuer, never reused. *)
    aud : string list;  (** The clients it is for: their ids. *)
    azp : string option;
        (** The client it was given to, when there are several audiences. *)
    exp : Ptime.t;  (** When it expires. *)
    iat : Ptime.t option;  (** When it was issued. *)
    nonce : string option;
        (** The [nonce] of the authorization request, if it had one. *)
    email : string option;  (** With the [email] scope. *)
    email_verified : bool option;  (** Whether the issuer checked [email]. *)
    name : string option;  (** With the [profile] scope. *)
    json : Jsont.json;  (** All the claims, such as Google's [hd]. *)
  }

  val claims : string -> (claims, string) result
  (** [claims jwt] reads the claims of an ID token, {e without checking its
      signature}, and fails if it has no [iss], [sub] or [exp]. *)

  val check :
    ?nonce:string ->
    issuers:string list ->
    client_id:string ->
    now:Ptime.t ->
    claims ->
    (unit, string) result
  (** [check ~issuers ~client_id ~now c] checks what can be checked without
      the signature:
      - the issuer is one of [issuers] (Google's are
        [https://accounts.google.com] and [accounts.google.com]);
      - the token is for [client_id], and was given to it ([azp]) when it
        says to whom, as it must when it is for several clients;
      - it has not expired at [now];
      - its [nonce] is [nonce], if given.

      This is enough only for an ID token that the program received itself
      from the issuer's token endpoint, over TLS, in exchange for its
      authorization code: OpenID Connect allows that in place of checking
      the signature (Core 1.0, 3.1.3.7, item 6). Never trust in this way
      an ID token that comes from anywhere else, such as one that a browser
      or another program sends to your server: anyone can write one, and
      only checking its signature with the issuer's public keys tells a
      real one apart. *)
end

(** {1 Errors} *)

type error =
  | Refused of {
      error : string;
      description : string option;
      uri : string option;
      status : int option;
      endpoint : string option;
    }
      (** The server refused, with an OAuth error code (RFC 6749, 5.2):
          [invalid_grant], [access_denied], [expired_token],
          [incorrect_client_credentials] (GitHub, for a refresh token used
          twice)... [description] and [uri] are the server's
          [error_description] and [error_uri]. With Google's error object,
          [error] is its [status], such as [INVALID_ARGUMENT], and
          [description] its [message]. [status] is the response's HTTP
          status and [endpoint] the URL of the request.

          A redirect with an [error] parameter gives it too, without
          [status] or [endpoint]: its text comes from whoever sent the
          browser there. So this library keeps only their printable ASCII
          characters, and shortens them to 64 characters for [error] and
          200 for the others, whether they come from the server or from a
          redirect. *)
  | Failed of { error : Openapi_runner.error; endpoint : string }
      (** The request to [endpoint] failed without such an answer: a
          network error, or a response that is neither a token nor an
          OAuth error. A successful response that does not decode has no
          body in [error]: it may hold tokens. *)
  | Invalid of string
      (** An answer that this library does not accept: a redirect without
          the session's [state], a token response without a token, a token
          type other than [bearer], a token that has already expired. *)
  | Stopped of string
      (** The flow stopped before the server's answer: the loopback
          listener waited too long for the redirect, or was closed
          ([Openapi_oauth2_loopback.wait]). *)

val pp_error : Format.formatter -> error -> unit
(** Prints an error for people, such as [OAuth error invalid_client (HTTP
    401 from https://oauth2.googleapis.com/token): The OAuth client was
    not found.] *)

val runner_error : error -> Openapi_runner.error
(** [runner_error e] is [e] as a runner's error: [Failed] is its [error], and
    the others are a {!Openapi_runner.constructor-Status} error. For
    {!Refused}, its status is the response's, or 400 when there was no
    response or when it was a 200, and its [code] is the OAuth error code.
    For the others, it is 400. A credentials provider fails with it
    ({!S.val-credentials}). *)

(** {1 The web flow} *)

module Pkce : sig
  val verifier : random:(int -> string) -> string
  (** A code verifier: 32 bytes of [random] in base64url, 43 characters.
      [random n] gives [n] bytes of a cryptographically secure generator,
      such as [Openapi_oauth2_loopback.random], or [crypto.getRandomValues]
      in JavaScript. Raises [Invalid_argument] if it gives another number
      of bytes. *)

  val challenge : string -> string
  (** The S256 challenge of a verifier: the base64url of its SHA-256,
      without padding. *)
end

type session
(** One authorization of the web flow. It holds the client, the redirect
    URI, and two random values that only the program knows. The [state]
    tells this authorization's redirect from any other request, and the
    PKCE verifier makes the code useless to whoever steals it. *)

val start :
  random:(int -> string) ->
  redirect_uri:string ->
  ?scope:string list ->
  ?params:(string * string) list ->
  client ->
  session
(** [start ~random ~redirect_uri client] is a new authorization, whose
    redirect comes back to [redirect_uri]. [random] is as
    {!Pkce.verifier}'s. [scope] lists the scopes to ask for. Without it,
    the URL has no [scope], and the server grants its default scopes.
    GitHub Apps take no scopes, since their permissions are the app's.
    [params] are other parameters of the authorization URL, such as
    GitHub's [login] or [prompt].

    Raises [Invalid_argument] if [client] has no authorization endpoint,
    if [params] sets a parameter that [start] sets or sets one twice, if
    a scope is empty or has a space (two scopes are two strings of the
    list), or if [random] gives the same bytes twice. [device] and
    [refresh] check their scopes too. *)

val url : session -> string
(** The authorization URL, to open in the user's browser:
    [response_type=code], [client_id], [redirect_uri], [scope], [state],
    [code_challenge] and [code_challenge_method=S256], then [params]. *)

val redirect_uri : session -> string
val session_client : session -> client

type code
(** An authorization code, received by the redirect. It has no printer:
    it is a secret until it is exchanged. *)

val code_scope : code -> string option
(** The scopes granted, separated by spaces, if the redirect said, as
    Google's does. They may be fewer than those asked for: a user can
    refuse some. {!S.exchange} gives them to the token when its
    response has none. *)

val redirect : session -> string -> (code, error) result option
(** [redirect session query] reads the query of a request to the redirect
    URI, without its [?]. It is [None] when the request is not this
    session's redirect, which any web page that the user visits could
    send: the query has no [state], several, or another one than the
    session's (compared in constant time). Otherwise it is [Ok] with the
    code, or an error. The error is {!Refused} for an [error] parameter,
    and {!Invalid} for a missing [code], or for [code] or [error] given
    twice. *)

(** {1 The device flow} *)

type device
(** A device authorization: the code that the user enters, and the code
    that the program polls with, which has no printer. *)

val user_code : device -> string
(** The code to show the user, such as [WDJB-MJHT]. *)

val verification_uri : device -> string
(** Where the user enters the code, such as
    [https://github.com/login/device]. *)

val verification_uri_complete : device -> string option
(** A URL with the code in it, if the server gives one: it needs no
    typing, so it fits a QR code. *)

val device_expires_at : device -> Ptime.t
(** When the codes expire. *)

(** {1 Requests} *)

(** A runner's promises. *)
module type IO = sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val map : ('a -> 'b) -> 'a t -> 'b t
  val fail : exn -> 'a t
  val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
end

(** What this library needs of a runner: its promises, and [run]. Every
    {!Openapi_runner.RUNNER} is one, such as [Openapi_lwt.Runner], and
    so is a test's runner that answers from a script, which needs nothing
    more. *)
module type RUNNER = sig
  module Io : IO

  type client

  val run :
    client -> 'a Openapi_runtime.op -> ('a, Openapi_runner.error) result Io.t
end

(** A lock, for one renewal at a time. Each runner has one:
    [Openapi_lwt.Lock], [Openapi_eio.Lock] and [Openapi_async.Lock].

    [protect f] runs [f] so that cancelling its caller does not stop it:
    a refresh goes on, and its token is saved, when the request that
    started it is cancelled, since the server may have replaced the
    refresh token already. With [Openapi_lwt.Lock], a request that is
    cancelled while it waits for a renewal, or runs it, returns at once,
    and the renewal goes on, holding the lock until it ends: its
    [with_lock] is [Lwt.protected (Lwt_mutex.with_lock m f)]. With
    [Openapi_eio.Lock], [protect] is [Eio.Cancel.protect]: the fibre that
    runs the renewal is cancelled once it ends, and those that wait for it
    at once. Async cannot cancel.

    A lock of your own whose [protect] is [fun f -> f ()] makes another
    choice: the renewal is cancelled with the request that runs it, at
    once, and the next request that needs a token starts another. A
    refresh cancelled after the server answered loses the new refresh
    token: neither [on_renewal] nor the cache gets it, nor a renewal
    function that keeps the refresh token itself. That matters only with
    servers that replace it at each refresh, such as GitHub's. *)
module type LOCK = sig
  type 'a io
  type t

  val create : unit -> t
  val with_lock : t -> (unit -> 'a io) -> 'a io
  val protect : (unit -> 'a io) -> 'a io
end

(** A token, renewed before it expires: what the credentials providers
    of {!S} are made of, for a program that needs more of it than headers,
    such as an SDK whose errors and clock are its own. *)
module type CACHE = sig
  type 'a io
  (** The runner's promises. *)

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list io
  (** The runner's credentials provider. *)

  type 'e t
  (** A token cache whose renewals fail with ['e]. *)

  val make :
    ?margin:float ->
    ?cooldown:float ->
    ?now:(unit -> Ptime.t) ->
    ?on_renewal:(token -> unit io) ->
    ?token:token ->
    expired:'e ->
    (token option -> (token, 'e) result io) ->
    'e t
  (** [make ~expired renew] keeps a token, [token] at first if given,
      and asks [renew current] for a new one when a request needs one:
      the first time, [margin] seconds (300 by default) before the token
      expires by the clock [now] (the system's by default), and once
      the server has refused it ({!invalidate}). One renewal at a time:
      the requests that need a token meanwhile wait for it, and get its
      failure if it fails. [on_renewal t] is called with each new token,
      before the waiting requests get it, to save it.

      A renewal fails when [renew] gives [Error], raises an exception,
      or gives a token that has already expired, whose failure is
      [Error expired]; the latter's new refresh token, if any, is kept,
      and given to [on_renewal]. While the current token has not
      expired, and the server did not refuse it, it is then kept, and no
      renewal is tried for [cooldown] seconds (30 by default). So is a
      new token that already expires within [margin] seconds: a server
      that gives the same token until shortly before it expires, as
      Google's metadata server does, is asked every [cooldown] seconds,
      not at each request. *)

  val static : token -> 'e t
  (** [static token] is never renewed: a token without a refresh token,
      or one that the program got elsewhere. *)

  val token : 'e t -> (token, 'e) result io
  (** [token c] is the current token, renewed first if it is due, or
      the renewal's failure: [Error], or the exception that [renew]
      raised. *)

  val current : 'e t -> token option
  (** [current c] is the token that [c] holds, if any, without renewing
      it: it may have expired. *)

  val invalidate : 'e t -> token -> unit
  (** [invalidate c t] says that the server refused [t], with a 401: if
      [t] is still the current token, the next {!val-token} renews it,
      and it is not kept if the renewal fails. Requests refused with the
      same token thus renew it once, and a request refused with an older
      token gets the current one. *)

  val credentials :
    ?headers:(token -> (string * string) list) ->
    error:('e -> exn) ->
    'e t ->
    credentials
  (** [credentials ~error c] is the runner's credentials provider over
      [c]: the [headers] of its {!val-token}, by default
      {!Openapi_oauth2.headers}. With [rejected], the headers that a
      request sent and the server refused with a 401: if they include
      the current token's [headers], whatever other headers they have,
      that token is {!invalidate}d first. A {!static} token's rejected
      headers are given back as they were, which the runners take as
      final: the request fails with its 401. A renewal's failure fails
      the request with [error e], or with the exception that [renew]
      raised. *)
end

(** The token cache over the promises [Io] and the lock [L], for a
    program that needs it alone: [Make]'s [Cache] is [Cache (R.Io) (L)],
    but this one needs no runner. *)
module Cache (Io : IO) (_ : LOCK with type 'a io := 'a Io.t) :
  CACHE with type 'a io := 'a Io.t

(** The flows' requests, through a runner's client, [http]. *)
module type S = sig
  type 'a io
  (** The runner's promises. *)

  type http
  (** The runner's client, which sends the requests. *)

  val exchange : http -> session -> code -> (token, error) result io
  (** [exchange http session code] exchanges the code of the session's
      redirect for a token, with the PKCE verifier, and the client secret
      if the client has one. A code works once. The token's [scope] is the
      response's, or else the redirect's ({!Openapi_oauth2.code_scope}). *)

  val device : ?scope:string list -> http -> client -> (device, error) result io
  (** [device http client] asks for a device authorization. Show
      {!Openapi_oauth2.user_code} and {!Openapi_oauth2.verification_uri}
      to the user, then call {!val-poll}.
      [scope] is the scopes to ask for. The request carries the client
      secret, if the client has one, as RFC 8628 asks of confidential
      clients. *)

  val poll :
    sleep:(float -> unit io) ->
    http ->
    client ->
    device ->
    (token, error) result io
  (** [poll ~sleep http client device] asks for the token every few
      seconds until the user has allowed the application. [sleep d] waits
      [d] seconds: [Lwt_unix.sleep], [Eio.Time.sleep clock] or
      [fun d -> Async.after (Time_float.Span.of_sec d)]. It waits as the
      server says, 5 seconds more each time it says [slow_down], and
      twice as long after a network error, a 408, a 429 or a 5xx, which
      the runner does not retry for this request. It stops when the
      server refuses ([access_denied] when the user did
      not allow the application, [expired_token]), or with
      [Refused {error = "expired_token"; _}] once the codes expire. *)

  val refresh :
    ?retry:bool ->
    ?scope:string list ->
    http ->
    client ->
    token ->
    (token, error) result io
  (** [refresh http client token] is a new token for [token], obtained
      with its refresh token. A server may give a new refresh token, as
      GitHub does, and the old one then no longer works: save the new
      token before anything else. Without a new refresh token, the new
      token keeps the old one, and without scopes, the old ones. The result
      is {!Openapi_oauth2.constructor-Invalid} if [token] has no refresh
      token.

      With [~retry:true], the runner retries the request after a network
      error or a 5xx, as it retries the requests that can be sent twice.
      It is [false] by default, because a server that gives a new refresh
      token may have given it already: the response was lost, and the old
      one that the retry sends no longer works. Google's refresh tokens
      stay the same, so its refresh can be retried. *)

  val jwt_bearer :
    ?retry:bool ->
    ?scope:string list ->
    ?now:(unit -> Ptime.t) ->
    http ->
    token_endpoint:string ->
    assertion:string ->
    (token, error) result io
  (** [jwt_bearer http ~token_endpoint ~assertion] is a token for
      [assertion], a JWT that the program signed with its private key,
      from the server whose token endpoint is [token_endpoint]: the
      JWT-bearer grant (RFC 7523), as Google's service accounts use it.
      [openapi-jwt] signs such a JWT with RS256 in native programs, and
      [openapi-jwt-webcrypto] in JavaScript and WebAssembly. The JWT is the
      program's credential, so the request sends neither a [client_id] nor
      a secret. [now] is the clock from which the token's expiry is
      computed, as {!Openapi_oauth2.val-client}'s. [token_endpoint] must
      be a URL that {!Openapi_oauth2.val-client} takes, or
      [Invalid_argument] is raised.

      The request is retried by default after a network error or a 5xx:
      Google accepts the same JWT again until it expires. RFC 7523 lets a
      server refuse a JWT whose [jti] it has seen, and such a server would
      answer a retry with [invalid_grant] if the first answer was lost:
      give it [~retry:false], or sign a new JWT for each request. *)

  val client_credentials :
    ?retry:bool ->
    ?scope:string list ->
    http ->
    client ->
    (token, error) result io
  (** [client_credentials http client] is a token for the application
      itself, from its client ID and secret: the client credentials grant
      (RFC 6749, 4.4), as Shopify's apps use it. The ID and the secret go in
      the request's body. Such a token has no refresh token: ask for
      another one ({!val-grant_credentials}).

      The request is retried by default after a network error or a 5xx,
      since each request gives a new token and uses nothing up. *)

  val revoke : ?retry:bool -> http -> client -> token -> (unit, error) result io
  (** [revoke http client token] asks the server to revoke [token] (RFC
      7009), at the client's revocation endpoint: its refresh token if it
      has one, which revokes the grant and the access tokens that it gave,
      or else its access token. Revoke a token when the user signs out, and
      delete it where it was saved. The result is
      {!Openapi_oauth2.constructor-Invalid} if the client has no
      revocation endpoint.

      A server answers 200 for a token that it no longer knows (RFC 7009,
      2.2), and some, such as Google's, refuse it with [invalid_token]:
      either way, the token no longer works. The request is retried by
      default after a network error or a 5xx, since revoking twice does
      no harm. *)

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list io
  (** The runner's credentials provider. *)

  (** {!Openapi_oauth2.Cache} over the runner's promises and lock. *)
  module Cache :
    CACHE with type 'a io := 'a io and type credentials := credentials

  val credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?retry:bool ->
    ?on_refresh:(token -> unit io) ->
    ?error:(error -> exn) ->
    http ->
    client ->
    token ->
    credentials
  (** [credentials http client token] gives the access token of [token]
      as a bearer token. It refreshes the token with {!val-refresh},
      through [http], [margin] seconds (5 minutes by default) before it
      expires, or when the server rejects it, with [retry] as
      {!val-refresh}'s. It refreshes one at a time, and requests that need
      the token meanwhile wait for it. [on_refresh t] is called with each
      new token, before the waiting requests get it, to save it, since the
      refresh token that it replaces no longer works.

      [http] must be another client than the one that the provider serves,
      made apart from it, without credentials and without a base URL (see
      above): [Client.make (Openapi_runner.Headers [])].

      A token without a refresh token is never refreshed: when the server
      rejects it, the request fails with the 401. A refresh fails when the
      server refuses it, when it raises an exception, or when it gives a
      token that has already expired by the client's clock (whose new
      refresh token, if any, is kept and given to [on_refresh]). While the
      token has not expired, and the server did not reject it, the
      provider then keeps sending it, and tries again [cooldown] seconds
      later (30 by default): a server that is down for a minute does not
      fail requests, and is not asked again by each of them. So is a new
      token that already expires within [margin] seconds: a server that
      gives the same token until shortly before it expires, as Google's
      metadata server does, is asked every [cooldown] seconds, not at
      each request. Otherwise, the request that wanted the token fails,
      with {!Openapi_runner.Error} ({!Openapi_oauth2.runner_error}) or the
      exception that the refresh raised, and so do those that waited for
      the refresh. The next request tries again. When [on_refresh] fails,
      the request fails with its exception, and the provider keeps the new
      token.

      [headers] makes the headers that carry a token: by default
      {!Openapi_oauth2.headers}, a bearer token. [error] is the exception
      of a refresh's failure, by default {!Openapi_runner.Error}, with the
      {!Openapi_oauth2.runner_error} of the error: an SDK's own exception,
      for one. The provider is {!Cache.credentials} over a {!Cache.make},
      or a {!Cache.static} for a token without a refresh token. *)

  val grant_credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?error:(error -> exn) ->
    client ->
    (unit -> (token, error) result io) ->
    credentials
  (** [grant_credentials client grant] gives the tokens of [grant], for a
      token that is renewed by asking for another one rather than with a
      refresh token, such as {!val-client_credentials}'s. It gets the first
      token when a request first needs one, and a new one [margin] seconds
      (5 minutes by default) before the token expires, by [client]'s clock,
      or when the server rejects it. One at a time, as {!val-credentials}.

      [headers] makes the headers that carry a token, by default a bearer
      token. Shopify's Admin API wants its own:

      {[
        let shopify http client =
          M.grant_credentials
            ~headers:(fun t -> [ ("X-Shopify-Access-Token", t.access_token) ])
            client
            (fun () -> M.client_credentials http client)
      ]}

      [http], which [grant] uses, is a client apart, as {!val-credentials}
      needs. When the grant fails while the current token is still valid,
      it is kept for [cooldown] seconds, as {!val-credentials} does.
      Otherwise the request that wanted the token fails with [error e],
      as {!val-credentials}'s, and the next request tries again. *)

  val jwt_credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?error:(error -> exn) ->
    ?retry:bool ->
    ?scope:string list ->
    ?now:(unit -> Ptime.t) ->
    http ->
    token_endpoint:string ->
    assertion:(Ptime.t -> (string, string) result io) ->
    credentials
  (** [jwt_credentials http ~token_endpoint ~assertion] gives tokens of the
      JWT-bearer grant ({!val-jwt_bearer}) as bearer tokens, for a program
      that acts for itself, such as a Google service account. It gets the first
      token when a request first needs one, and a new one [margin] seconds
      (5 minutes by default) before the token expires, or when the server
      rejects it. One at a time, as {!val-credentials}. [headers] is as
      {!val-grant_credentials}'s.

      Each new token comes from a new JWT, which [assertion t] writes and
      signs. [t] is the current time by the clock [now], the system's by
      default, and the JWT's [iat] and [exp] claims are computed from it.
      Since [assertion] returns a promise, it may sign with WebCrypto
      ([openapi-jwt-webcrypto]) or call a key service. It runs under the
      provider's lock, which an exception does not leave locked. With
      [retry], as {!val-jwt_bearer}'s ([true] by default), the runner
      sends the same JWT again after a network error or a 5xx. Only the
      next token gets a new JWT.

      [http] is a client apart, as {!val-credentials} needs. When the
      signing or the grant fails while the current token is still valid,
      it is kept for [cooldown] seconds, as {!val-credentials} does.
      Otherwise the request that wanted the token fails with
      {!Openapi_runner.Error} ([Runtime]) when the signing failed, or with
      [error e], as {!val-credentials}'s, when the grant did. The next
      request tries again. A server whose tokens last less than [margin]
      seconds gets a new JWT every [cooldown] seconds: give a smaller
      [margin].

      A Google service account's JWT, signed with openapi-jwt and the key
      of its file, given as
      [~assertion:(fun now -> Lwt.return (assertion ~email key now))]:

      {[
        (* The test of openapi-jwt (test/jwt) compiles this example. *)
        let assertion ~email key now =
          let now = Float.round (Ptime.to_float_s now) in
          let s name v = Jsont.Json.mem (Jsont.Json.name name) (Jsont.Json.string v) in
          let n name v = Jsont.Json.mem (Jsont.Json.name name) (Jsont.Json.number v) in
          Openapi_oauth2.Jwt.encode (Openapi_jwt.signer key)
            (Jsont.Json.object'
               [
                 s "iss" email;
                 s "aud" "https://oauth2.googleapis.com/token";
                 s "scope" "https://www.googleapis.com/auth/cloud-platform";
                 n "iat" now;
                 n "exp" (now +. 3600.);
               ])
      ]} *)
end

(** The flows with the runner [R], and the lock of its promises. *)
module Make (R : RUNNER) (_ : LOCK with type 'a io := 'a R.Io.t) :
  S with type 'a io := 'a R.Io.t and type http := R.client
