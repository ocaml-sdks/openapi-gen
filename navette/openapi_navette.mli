(** Run operations with httpc, whatever the runtime.

    A {b runner} sends the operations of a generated library and decodes
    their responses. This one sends them with httpc (ocaml-sdks/navette),
    whose connections are kept, reused and shared, over HTTP/1.1 or
    HTTP/2. It is written once, over httpc's client signature
    ([Httpc.Client.S]), so that it runs with each of httpc's drivers:
    [Httpc_eio], [Httpc_lwt] and [Httpc_async], with ocaml-tls, their
    OpenSSL variants, or a virtual runtime in tests. Its functions return
    the driver's [io]: an Lwt promise with [Httpc_lwt], a value with
    [Httpc_eio], a deferred with [Httpc_async].

    The program makes the driver's client, which holds httpc's settings:
    TLS, proxies, the limits of its pool. One client for the program lets
    every request share its connections:
    {[
      module Runner = Openapi_navette.Make_driver (Httpc_lwt)
      module Notes = Runner.Make (Notes_api.Api)

      let http = Httpc_lwt.create ()
      let client = Notes.Client.from_env http
    ]}

    [Make (Api)] is the runner for an API, made from the [Api] module of
    its generated library ({!Openapi_runner.API}), which gives its default
    base URL, its environment variables, its retry rules and its pacing.
    [Make_driver (C)] itself is the runner for
    {!Openapi_runner.Default_api}, which has no default base URL.

    It behaves as openapi-gen's other runners, openapi-lwt, openapi-eio and
    openapi-async, whose guide,
    {{:https://github.com/ocaml-sdks/openapi-gen/blob/main/doc/runners.md}Running
    operations}, applies to it: the same retries
    ({!Openapi_runner.Retry}), redirects ({!Openapi_runner.Redirect}),
    pacing ({!Openapi_runner.Pacing}), timeouts and logs, checked against
    the same fault-injection server. When a request fails, the [io] fails
    with {!Openapi_runner.Error}; [Runner.run] returns a result instead.

    The runner times each attempt itself, as the others do: [timeout] is
    the longest an attempt of [run] or [exchange] may take, response body
    included, and for [download], [upload] and the streams, the longest
    wait for the response's head or for more of a body. httpc's own limits
    of a request's head and body reads are not used, but for its
    connection's: [connect_timeout] and [queue_timeout] stay the client's.
    A request that httpc did not send is sent again, whatever its method.
    [run], [fold_pages], [all] and [items] ask for compressed responses,
    which httpc decodes; [exchange] and [download] give the bytes as
    sent. *)

module Make_driver (C : Httpc.Client.S) : sig
  type download = {
    status : int;
    headers : (string * string) list;
        (** The response headers, as httpc gives them: compare their names
            in any case. *)
    next : unit -> string option C.io;
        (** [next ()] is the next piece of the body, as it arrives, or
            [None] at its end. It fails with {!Openapi_runner.Error}: a
            [Transport] error if the transfer breaks off, or a timeout when
            nothing happens for [timeout] seconds, because no data arrives
            while a read waits, or because no read is made. *)
    close : unit -> unit;
        (** Stops the transfer at once, such as to give up on a body: the
            connection, or its HTTP/2 stream, is released now, and reads
            then fail. Calling it again does nothing, and it is not needed
            once the body has been read to its end. *)
  }
  (** A response whose body is streamed, as {!S.val-download} gives it. *)

  type ('i, 'r) reader = {
    next : unit -> 'i option C.io;
        (** [next ()] is the next item, as soon as the decoder has it, or
            [None] once the body has ended and given all its items. *)
    result : unit -> 'r;
        (** [result ()] is what the decoder made of the items, once [next]
            has given [None]. Before that, it raises [Invalid_argument]. *)
  }
  (** A stream's items, read as they are wanted, as {!CALLS.val-with_stream}
      gives them. *)

  (** Running an operation, as every runner of openapi-gen does. *)
  module type CALLS = sig
    type client

    val run : client -> 'a Openapi_runtime.op -> 'a C.io
    (** [run client op] sends the request of [op] with the credentials and
        settings of [client], and decodes the response. It retries and
        follows redirects as needed. *)

    val poll :
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      client ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b C.io
    (** [poll client ready op] runs [op] until [ready] gives a value, as
        {!Openapi_runner.Poll} describes. *)

    val stream_with :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit C.io) ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r C.io
    (** [stream_with client decoder op] sends [op] and decodes its body as
        it arrives, with a new [decoder ()] for each attempt, giving each
        item to [on_item]. [whole] decodes a response that is not an event
        stream with [op]'s own decoder instead. A [deadline], in seconds,
        bounds the whole call. With [count_pauses], the time between reads,
        such as [on_item]'s, counts in [timeout] too. *)

    val with_stream :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b C.io) ->
      'b C.io
    (** [with_stream client decoder op f] is {!stream_with}, with the items
        read by [f] as it wants them. The body is closed once [f] is done. *)
  end

  (** Paged lists, as every runner of openapi-gen reads them. *)
  module type PAGES = sig
    type client
    type ('r, 'i) page

    val fold_pages :
      client ->
      ('acc -> ('r, 'i) page -> 'acc C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io
    (** [fold_pages client f acc op] folds [f] over the pages of [op], each
        requested once the one before has been folded. *)

    val fold_pages_until :
      client ->
      ('acc -> ('r, 'i) page -> [ `Continue of 'acc | `Stop of 'acc ] C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io
    (** [fold_pages_until] is {!fold_pages}, whose function may stop the
        fold with [`Stop acc]. *)

    val all : client -> ('r, 'i) page Openapi_runtime.op -> 'i list C.io
    (** [all client op] is the items of all the pages of [op]. *)
  end

  module type S = sig
    exception Error of Openapi_runner.error
    (** {!Openapi_runner.Error}, which every API's runner shares. *)

    type retry = Openapi_runner.Retry.t = {
      max_retries : int;
      initial_delay : float;
      max_delay : float;
      max_retry_after : float;
      rate_limit_delay : float option;
      max_elapsed : float option;
    }

    val default_retry : retry
    (** {!Openapi_runner.Retry.default}. *)

    val no_retry : retry
    (** No retries. *)

    val now : unit -> float
    (** The current time, in seconds since the epoch, as the runner reads
        it: the time of day when the runner was made, advanced by the
        driver's clock. *)

    val sleep : C.t -> float -> unit C.io
    (** [sleep http s] waits for [s] seconds, with the driver's timer. *)

    (** {1 Clients} *)

    module Client : sig
      type t
      (** What every request needs: the httpc client, the credentials, and
          the settings of the calls. *)

      type credentials =
        ?rejected:(string * string) list -> unit -> (string * string) list C.io
      (** A credentials provider: the headers to send, asked for before
          each attempt, and again, with the headers that were [rejected],
          after a 401. *)

      val make :
        ?base_url:string ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?allow_http:bool ->
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.auth ->
        t
      (** [make http auth] is a client that sends its requests with [http]
          and the credentials [auth]. [timeout] defaults to the API's, and
          [pacing] to the API's pacing ({!Openapi_runner.API.pacing}). *)

      val from_env :
        ?getenv:(string -> string option) ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?allow_http:bool ->
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        C.t ->
        t
      (** [from_env http] is a client with the credentials, base URL and
          logs of the API's environment variables
          ({!Openapi_runner.API.config_from_env}). *)

      val of_config :
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.Config.t ->
        t

      val http : t -> C.t
      (** The httpc client that sends the requests. *)

      val config : t -> Openapi_runner.Config.t
      val with_auth : t -> Openapi_runner.auth -> t
      val with_credentials : t -> credentials -> t
      val with_base_url : t -> string option -> t
      val headers : t -> (string * string) list

      val foreign : t -> t
      (** [foreign c] is the client [c] for a URL outside the API, such as a
          presigned URL where the API asks for a file to be put: the request
          goes to its operation's base URL, without the client's credentials
          (its headers stay), and follows no redirect, so that a redirect
          cannot send the request's body elsewhere. It shares the pacing and
          the cache of [c], and its other settings. Run an operation made
          with that URL as its [base_url] and the path [""]. *)

      val with_ :
        ?timeout:float ->
        ?retry:retry ->
        ?headers:(string * string) list ->
        ?follow_redirects:bool ->
        ?base_url:string ->
        ?credentials:bool ->
        ?on_response:(status:int -> headers:(string * string) list -> unit) ->
        ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
        ?verdict:
          (Openapi_runner.error ->
          Openapi_runner.Retry.verdict ->
          Openapi_runner.Retry.verdict) ->
        t ->
        t
      (** A copy of the client with other settings, which shares its
          pacing, its cache and its credentials provider. [base_url]
          replaces the client's, and its credentials go there too: give
          a URL that the program chose, never one that a response gave. *)
    end

    (** {1 Running operations} *)

    include CALLS with type client := Client.t

    val exchange : Client.t -> 'a Openapi_runtime.op -> Openapi_runtime.raw C.io
    (** [exchange client op] sends [op] and gives its response whatever its
        status, without decoding it. It retries as [run] does, but does not
        follow redirects unless the client says so. *)

    include
      PAGES
        with type client := Client.t
         and type ('r, 'i) page := 'i Openapi_runtime.page

    val items :
      Client.t ->
      'i Openapi_runtime.page Openapi_runtime.op ->
      unit ->
      'i option C.io
    (** [items client op] is a function that gives the items of the pages
        of [op], one per call, then [None]: a page is requested when the
        items of the one before have been given, and nothing is requested
        before the first call. A call fails as {!fold_pages} does when its
        page cannot be had. Make a call only once the previous one is
        determined. *)

    type nonrec download = download = {
      status : int;
      headers : (string * string) list;
      next : unit -> string option C.io;
      close : unit -> unit;
    }

    val download :
      ?deadline:float -> Client.t -> 'a Openapi_runtime.op -> download C.io
    (** [download client op] sends [op] and streams the response's body,
        once a 2xx has come: for large raw bodies. It retries and follows
        redirects until then. A [deadline], in seconds, bounds the whole
        call, reads included. *)

    val upload :
      ?content_type:string ->
      ?length:int ->
      Client.t ->
      (unit -> string option C.io) ->
      'a Openapi_runtime.op ->
      'a C.io
    (** [upload client next op] sends [op] with its body read from [next],
        one piece per call until [None], and decodes the response.
        [content_type] defaults to the operation's; [length], when given,
        is sent as [Content-Length], and the body must have that length.
        The request is paced as any, but neither retried nor redirected,
        since its body cannot be sent again. *)

    module Io : Openapi_runner.IO with type 'a t = 'a C.io

    (** The runner, whose [run] returns a result instead of failing. *)
    module Runner :
      Openapi_runner.RUNNER with module Io = Io and type client = Client.t
  end

  module Make (Api : Openapi_runner.API) : S [@@warning "-67"]
  include S with type download := download
end
