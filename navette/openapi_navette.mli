(** Runtime-agnostic OpenAPI runner built once over any {!Httpc.Client.S}
    driver ([Httpc_eio], [Httpc_lwt], [Httpc_async], OpenSSL drivers, or a
    virtual test runner).

    Instantiate once for a driver, then specialize to an API (or use the
    included {!Openapi_runner.Default_api} instance directly):
    {[
      module Runner_eio = Openapi_navette.Make_driver (Httpc_eio)
      module My_api = Runner_eio.Make (My_sdk.Api)
    ]} *)

module Make_driver (C : Httpc.Client.S) : sig
  type download = {
    status : int;
    headers : (string * string) list;
    next : unit -> string option C.io;
    close : unit -> unit;
  }

  type ('i, 'r) reader = {
    next : unit -> 'i option C.io;
    result : unit -> 'r;
  }

  module type CALLS = sig
    type client

    val run : client -> 'a Openapi_runtime.op -> 'a C.io

    val poll :
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      client ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b C.io

    val stream_with :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit C.io) ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r C.io

    val with_stream :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b C.io) ->
      'b C.io
  end

  module type PAGES = sig
    type client
    type ('r, 'i) page

    val fold_pages :
      client ->
      ('acc -> ('r, 'i) page -> 'acc C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io

    val fold_pages_until :
      client ->
      ('acc -> ('r, 'i) page -> [ `Continue of 'acc | `Stop of 'acc ] C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io

    val all : client -> ('r, 'i) page Openapi_runtime.op -> 'i list C.io
  end

  module type S = sig
    exception Error of Openapi_runner.error

    type retry = Openapi_runner.Retry.t = {
      max_retries : int;
      initial_delay : float;
      max_delay : float;
      max_retry_after : float;
      rate_limit_delay : float option;
      max_elapsed : float option;
    }

    val default_retry : retry
    val no_retry : retry

    module Client : sig
      type t

      type credentials =
        ?rejected:(string * string) list ->
        unit ->
        (string * string) list C.io

      val make :
        ?base_url:string ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.auth ->
        t

      val from_env :
        ?getenv:(string -> string option) ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        C.t ->
        t

      val of_config :
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.Config.t ->
        t

      val http : t -> C.t
      val config : t -> Openapi_runner.Config.t
      val with_auth : t -> Openapi_runner.auth -> t
      val with_credentials : t -> credentials -> t
      val with_base_url : t -> string option -> t
      val headers : t -> (string * string) list

      val with_ :
        ?timeout:float ->
        ?retry:retry ->
        ?headers:(string * string) list ->
        ?follow_redirects:bool ->
        ?credentials:bool ->
        ?on_response:(status:int -> headers:(string * string) list -> unit) ->
        ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
        ?verdict:
          (Openapi_runner.error ->
          Openapi_runner.Retry.verdict ->
          Openapi_runner.Retry.verdict) ->
        t ->
        t
    end

    include CALLS with type client := Client.t

    val exchange : Client.t -> 'a Openapi_runtime.op -> Openapi_runtime.raw C.io

    include
      PAGES
        with type client := Client.t
         and type ('r, 'i) page := 'i Openapi_runtime.page

    type nonrec download = download = {
      status : int;
      headers : (string * string) list;
      next : unit -> string option C.io;
      close : unit -> unit;
    }

    val download :
      ?deadline:float -> Client.t -> 'a Openapi_runtime.op -> download C.io

    val upload :
      ?content_type:string ->
      ?length:int ->
      Client.t ->
      (unit -> string option C.io) ->
      'a Openapi_runtime.op ->
      'a C.io

    module Io : Openapi_runner.IO with type 'a t = 'a C.io

    module Runner :
      Openapi_runner.RUNNER with module Io = Io and type client = Client.t
  end

  module Make (Api : Openapi_runner.API) : S
  [@@warning "-67"]

  include S with type download := download
end
