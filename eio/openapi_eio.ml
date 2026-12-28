(* openapi-navette's runner with httpc's Eio driver, under openapi-eio's
   API: direct style, the connection context given to each client, the
   bodies of [download] and [upload] as Eio flows, [items] as a sequence. *)

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

module N = Openapi_navette.Make_driver (Httpc_eio)

type t = Httpc_eio.t

(* Plain http to any host: each client's [allow_http] decides. *)
let default_config =
  {
    Httpc.Client.default_config with
    cleartext = Httpc.Client.Cleartext_anywhere;
  }

let make ?authenticator ?(config = default_config) ~sw ~net ~clock () =
  Httpc_eio.create
    ?tls:(Option.map (fun a -> Httpc.Client.Ocaml_tls a) authenticator)
    ~config ~sw ~net ~clock ()

let of_httpc http = http
let http t = t

type retry = R.Retry.t = {
  max_retries : int;
  initial_delay : float;
  max_delay : float;
  max_retry_after : float;
  rate_limit_delay : float option;
  max_elapsed : float option;
}

let default_retry = R.Retry.default
let no_retry = R.Retry.none

type download = {
  status : int;
  headers : (string * string) list;
  body : Eio.Flow.source_ty Eio.Resource.t;
}

type ('i, 'r) reader = { next : unit -> 'i option; result : unit -> 'r }

(* A body given piece by piece, as an Eio source. *)
module Pieces_source = struct
  type t = {
    next : unit -> string option;
    mutable piece : string;
    mutable off : int;
  }

  let read_methods = []

  let rec single_read t buf =
    let left = String.length t.piece - t.off in
    if left > 0 then begin
      let n = min left (Cstruct.length buf) in
      Cstruct.blit_from_string t.piece t.off buf 0 n;
      t.off <- t.off + n;
      n
    end
    else
      match t.next () with
      | None -> raise End_of_file
      | Some piece ->
          t.piece <- piece;
          t.off <- 0;
          single_read t buf
end

let pieces_source =
  let ops = Eio.Flow.Pi.source (module Pieces_source) in
  fun next ->
    (Eio.Resource.T ({ Pieces_source.next; piece = ""; off = 0 }, ops)
      :> Eio.Flow.source_ty Eio.Resource.t)

(* A source, read piece by piece. *)
let pieces source =
  let buf = Cstruct.create 65536 in
  fun () ->
    match Eio.Flow.single_read source buf with
    | n -> Some (Cstruct.to_string ~len:n buf)
    | exception End_of_file -> None

module type CALLS = sig
  type client

  val run : client -> 'a Openapi_runtime.op -> 'a

  val poll :
    ?deadline:float ->
    ?min_timeout:float ->
    ?backoff:Openapi_runner.Poll.backoff ->
    ?first:'a ->
    client ->
    ('a -> 'b option) ->
    'a Openapi_runtime.op ->
    'b

  val stream_with :
    ?deadline:float ->
    ?count_pauses:bool ->
    ?on_item:('i -> unit) ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    'r

  val with_stream :
    ?deadline:float ->
    ?count_pauses:bool ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    (('i, 'r) reader -> 'b) ->
    'b
end

module type PAGES = sig
  type client
  type ('r, 'i) page

  val fold_pages :
    client ->
    ('acc -> ('r, 'i) page -> 'acc) ->
    'acc ->
    ('r, 'i) page Openapi_runtime.op ->
    'acc

  val fold_pages_until :
    client ->
    ('acc -> ('r, 'i) page -> [ `Continue of 'acc | `Stop of 'acc ]) ->
    'acc ->
    ('r, 'i) page Openapi_runtime.op ->
    'acc

  val all : client -> ('r, 'i) page Openapi_runtime.op -> 'i list
  val items : client -> ('r, 'i) page Openapi_runtime.op -> 'i Seq.t
end

module type S = sig
  exception Error of Openapi_runner.error

  type nonrec t = t

  val make :
    ?authenticator:X509.Authenticator.t ->
    ?config:Httpc.Client.config ->
    sw:Eio.Switch.t ->
    net:_ Eio.Net.t ->
    clock:_ Eio.Time.clock ->
    unit ->
    t

  val of_httpc : Httpc_eio.t -> t
  val http : t -> Httpc_eio.t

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
  val now : t -> float
  val sleep : t -> float -> unit

  type conn = t

  module Client : sig
    type t

    type credentials =
      ?rejected:(string * string) list -> unit -> (string * string) list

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
      Openapi_runner.auth ->
      conn ->
      t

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
      conn ->
      t

    val of_config :
      ?pacing:Openapi_runner.Pacing.t ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.Config.t ->
      conn ->
      t

    val config : t -> Openapi_runner.Config.t
    val with_auth : t -> Openapi_runner.auth -> t
    val with_credentials : t -> credentials -> t
    val with_base_url : t -> string option -> t
    val headers : t -> (string * string) list
    val foreign : t -> t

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
  end

  include CALLS with type client := Client.t

  val exchange : Client.t -> 'a Openapi_runtime.op -> Openapi_runtime.raw

  include
    PAGES
      with type client := Client.t
       and type ('r, 'i) page := 'i Openapi_runtime.page

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }

  val download :
    ?deadline:float ->
    Client.t ->
    'a Openapi_runtime.op ->
    (download -> 'b) ->
    'b

  val upload :
    ?content_type:string ->
    ?length:int ->
    Client.t ->
    _ Eio.Flow.source ->
    'a Openapi_runtime.op ->
    'a

  module Io : Openapi_runner.IO with type 'a t = 'a

  module Runner :
    Openapi_runner.RUNNER with module Io = Io and type client = Client.t
end

(* An API's instance: its default base URL, logger, User-Agent and
   environment. *)

module Make (A : R.API) = struct
  module M = N.Make (A)

  exception Error = R.Error

  type nonrec t = t

  let make = make
  let of_httpc = of_httpc
  let http = http

  type nonrec retry = retry = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
    max_elapsed : float option;
  }

  let default_retry = default_retry
  let no_retry = no_retry
  let now (_ : t) = M.now ()
  let sleep = M.sleep

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }

  type conn = t

  module Client = struct
    type t = M.Client.t

    type credentials =
      ?rejected:(string * string) list -> unit -> (string * string) list

    let make ?base_url ?timeout ?retry ?log ?user_agent ?allow_http ?pacing
        ?cache ?headers ?(credentials : credentials option) auth conn =
      M.Client.make ?base_url ?timeout ?retry ?log ?user_agent ?allow_http
        ?pacing ?cache ?headers ?credentials conn auth

    let from_env ?getenv ?timeout ?retry ?log ?user_agent ?allow_http ?pacing
        ?cache ?headers conn =
      M.Client.from_env ?getenv ?timeout ?retry ?log ?user_agent ?allow_http
        ?pacing ?cache ?headers conn

    let of_config ?pacing ?cache ?headers ?(credentials : credentials option)
        config conn =
      M.Client.of_config ?pacing ?cache ?headers ?credentials conn config

    let config = M.Client.config
    let with_auth = M.Client.with_auth
    let with_credentials c (f : credentials) = M.Client.with_credentials c f
    let with_base_url = M.Client.with_base_url
    let headers = M.Client.headers
    let with_ = M.Client.with_
    let foreign = M.Client.foreign
  end

  let run = M.run
  let poll = M.poll
  let exchange = M.exchange
  let fold_pages = M.fold_pages
  let fold_pages_until = M.fold_pages_until
  let all = M.all
  let stream_with = M.stream_with

  let with_stream ?deadline ?count_pauses ?whole c make op f =
    M.with_stream ?deadline ?count_pauses ?whole c make op (fun r ->
        f { next = r.next; result = r.result })

  (* A page is requested when the sequence reaches it. *)
  let items c op =
    let rec from sent op () =
      let (p : _ R.page) = run c op in
      let rest =
        match R.follow_page sent op p with
        | Some (op, sent) -> from sent op
        | None -> Seq.empty
      in
      Seq.append (List.to_seq p.items) rest ()
    in
    from (R.first_page op) op

  let download ?deadline c op f =
    let d = M.download ?deadline c op in
    Fun.protect ~finally:d.close (fun () ->
        f
          {
            status = d.status;
            headers = d.headers;
            body = pieces_source d.next;
          })

  let upload ?content_type ?length c source op =
    M.upload ?content_type ?length c (pieces source) op

  (* For code written once for every runner. *)

  module Io = struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail e = raise e

    let catch f h =
      match f () with
      | v -> v
      | exception (Eio.Cancel.Cancelled _ as e) -> raise e
      | exception e -> h e

    (* [finally] runs also when the fibre is cancelled: it does not wait.
       Its own exception wins, as with the other runners. *)
    let protect f ~finally =
      match f () with
      | v ->
          finally ();
          v
      | exception e ->
          let bt = Printexc.get_raw_backtrace () in
          finally ();
          Printexc.raise_with_backtrace e bt
  end

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      try Ok (run client op) with R.Error e -> Stdlib.Error e

    let with_ ?timeout ?retry ?headers ?follow_redirects ?base_url ?on_response
        c =
      Client.with_ ?timeout ?retry ?headers ?follow_redirects ?base_url
        ?on_response c

    let now = M.now
    let sleep c d = M.sleep (M.Client.http c) d
  end
end

include (
  Make
    (R.Default_api) :
      S with type t := t and type download := download and type retry := retry)

module Lock = struct
  type t = Eio.Mutex.t

  let create = Eio.Mutex.create
  let with_lock = Eio.Mutex.use_ro
  let protect = Eio.Cancel.protect
end
