(** The runtime of code generated from OpenAPI specifications by the
    generator ([gen/], [openapi-gen]).

    Generated operations do not perform any I/O. They return an {!op}: a
    description of the HTTP request and of how to decode the response,
    which a runner executes ([Openapi_lwt], [Openapi_eio], [Openapi_async]).
    This module holds what generated code needs whatever the API:
    operations, query and path encoding, multipart bodies, union and
    lenient codecs, formats (dates, integers, base64), pages and
    server-sent events. What the runners share (errors, credentials, HTTP
    requests and responses, retries, logs, settings, the [API] they are
    instantiated with) is [Openapi_runner], in the [openapi-runtime.runner]
    library: an SDK's runtime can include this module, for its generated
    code, and define its own errors without shadowing any. *)

module String_map : Map.S with type key = string and type 'a t = 'a Map.Make(String).t

type meth = [ `GET | `POST | `PUT | `PATCH | `DELETE ]

(** [multipart/form-data] bodies (RFC 7578). *)
module Multipart : sig
  type file = {
    filename : string option;
        (** The [filename] of the part's [Content-Disposition]. *)
    content_type : string option;  (** The part's [Content-Type]. *)
    data : string;  (** The contents (bytes). *)
  }
  (** The contents of a part. A text field is a [file] without filename
      nor content type. *)

  val file : ?filename:string -> ?content_type:string -> string -> file

  type part = string * file
  (** A part: its name and its contents. *)

  val text : string -> string -> part
  (** [text name value]: a text field. *)

  val json : string -> 'a Jsont.t -> 'a -> part
  (** [json name t v]: [v] as JSON, with content type [application/json]. *)

  val by_filename : string -> file -> part
  (** [by_filename name f]: a part named by [f]'s filename, or by [name] if
      [f] has none. *)

  val encode : part list -> string * string
  (** The [Content-Type] (with its boundary) and the body. The boundary is
      chosen randomly so that it occurs in no part. In part names and
      filenames, double quotes, CR and LF are percent-encoded, as browsers
      do. Raises [Invalid_argument] if a part's [content_type] contains
      CR, LF or NUL. *)
end

type body =
  | Json_body : 'a Jsont.t * 'a -> body  (** A JSON body, with its codec. *)
  | Raw_body of { content_type : string; data : string }
      (** Any other body (bytes), e.g. [application/octet-stream]. *)
  | Multipart_body of Multipart.part list  (** A [multipart/form-data] body. *)
  | Form_body of (string * string) list
      (** An [application/x-www-form-urlencoded] body: names and values,
          not encoded. *)

type raw = { status : int; headers : (string * string) list; body : string }
(** A whole HTTP response (header names in lowercase). *)

type page_info = {
  page : int option;
  per_page : int option;
  count : int option;  (** Number of items on this page. *)
  total_count : int option;
  total_pages : int option;
  cursor : string option;
      (** Cursor of the next page: from [cursor], [cursors.after],
          [next_cursor] or [next_page_token], whichever the response has. *)
  raw : Jsont.json;  (** The whole [result_info], whatever its members. *)
}

type 'a page = { items : 'a list; info : page_info option }
(** One page of a paginated list. *)

type 'a response =
  | Json : 'a Jsont.t -> 'a response
      (** The whole response body, decoded with the codec (which, for APIs
          with an envelope, reads the result in it: e.g.
          [Cloudflare_runtime.result_jsont]). *)
  | Text : string response  (** Any non-JSON body, as raw bytes. *)
  | Empty : unit response
  | Raw : raw response
      (** The undecoded response, for 2xx and 3xx statuses: generated
          operations that only answer with a redirect (a download's
          [Location]) return it; replace [response] in another op to get
          headers. *)
  | Link_page : 'a Jsont.t * string option -> 'a page response
      (** [Link_page (item, member)]: a list whose next page is given by the
          [Link] header ([rel="next"], GitHub's): the next page's request has
          the query of that URL ([info.cursor] holds it). The body is an
          array of items or, with [member], an object holding them in that
          member (and maybe a [total_count]); [info.raw] is the body. *)

type paging = {
  cursor_param : string option;  (** The query parameter taking a cursor ([cursor], [page_token]). *)
  page_param : string option;  (** The query parameter taking a page number. *)
  offset_param : string option;  (** The query parameter taking an offset. *)
  backward : (string * string) option;
      (** [Some (param, member)]: a request with [param] in its query pages
          backward, its next page having [param] set to the response's
          [member] (Anthropic's [before_id] and [first_id]). *)
}
(** How the pages of a paginated list are selected, by query parameters
    (see {!next_page}). Generated operations say which parameters they
    accept; none, when their pages are selected in the request body. *)

val default_paging : paging
(** [cursor] and [page]. *)

type 'a op = {
  meth : meth;
  base_url : string option;
      (** The URL the path is relative to, for APIs whose operations are not
          all on one host (Google's: one root URL per API): [None] for the
          API's ({!Openapi_runner.API.base_url}). A base URL given to the runner (a
          client's, e.g. an emulator's) overrides it
          ({!request_base_url}). *)
  path : string;  (** Absolute path, already percent-encoded. *)
  query : (string * string) list;  (** Not encoded. *)
  headers : (string * string) list;  (** Extra request headers. *)
  body : body option;
  response : 'a response;
  paging : paging;  (** For paginated lists. *)
  idempotent : bool option;
      (** Whether the request may be sent again after a failure that may
          have been performed (a 5xx, a 408, a transport error): [None]
          for the default, by method and API (see {!Openapi_runner.Retry.prepare}).
          Generated operations leave it to [None]; code may say that a
          [POST] is safe (a search, a poll). *)
}
(** A request returning a value of type ['a] on success. *)

val make :
  meth:meth ->
  ?base_url:string ->
  path:string ->
  ?query:(string * string) list ->
  ?headers:(string * string) list ->
  ?body:body ->
  ?paging:paging ->
  ?idempotent:bool ->
  response:'a response ->
  unit ->
  'a op
(** [paging] defaults to {!default_paging}. *)

val request_base_url : ?override:string -> default:string option -> 'a op -> string option
(** The base URL of an operation's request: [override] (the runner's
    [~base_url], a client's), else the operation's own ([op.base_url]),
    else [default] (the API's). *)

val path_segment : string -> string
(** Percent-encode a path parameter.

    Raises [Invalid_argument] if it is ["."] or [".."]: whatever their
    encoding, libcurl and fetch would resolve such a segment against the
    rest of the path, so that the request would name another resource
    ([DELETE /b/my-bucket/o/..] sent as [DELETE /b/my-bucket/]). *)

val path_reserved : string -> string
(** Percent-encode a path parameter that may span several segments
    (Google's resource names, [projects/p/topics/t]): the characters a
    path segment may hold as they are (RFC 3986's pchar: letters, digits,
    [-._~], [!$&'()*+,;=], [:], [@]) and slashes kept, everything else
    encoded, [%] included (a value is not taken for already encoded).
    That is how Google's Go client sends them: Pub/Sub, for one, takes
    [%2B] literally, so [+] must be sent as such. Not RFC 6570's reserved
    expansion ([{+name}]), which also keeps [?], [#], [\[], [\]] and
    [%XX] triplets: [?] and [#] would change the URL.

    Raises [Invalid_argument] if a segment of it is ["."] or [".."], as
    {!path_segment}: [../../tenant-b/secrets/s] cannot climb out of its
    place in the path. *)

(** Query string helpers used by the generated code. *)
module Query : sig
  val opt : string -> ('a -> string) -> 'a option -> (string * string) list
  val list : string -> ('a -> string) -> 'a list -> (string * string) list
  val opt_list : string -> ('a -> string) -> 'a list option -> (string * string) list
  val csv : string -> ('a -> string) -> 'a list -> (string * string) list
  val opt_csv : string -> ('a -> string) -> 'a list option -> (string * string) list
  val float : float -> string
  val json : 'a Jsont.t -> 'a -> string

  val deep : string -> 'a Jsont.t -> 'a -> (string * string) list
  (** The [deepObject] style: [deep "a" t v] is [a[k]=x] for each member
      [k] of an object, [a[0]=x], [a[1]=y], ... for an array, recursively;
      [null] is an empty value. A scalar is [a=x]. *)

  val opt_deep : string -> 'a Jsont.t -> 'a option -> (string * string) list
end


val list_page_jsont :
  items:string -> next:string -> ?more:string -> ?in_last_item:bool -> 'a Jsont.t -> 'a page Jsont.t
(** A paginated list without envelope: its items in member [items], the
    cursor of the next page in member [next] (if [more] is given, only
    while it is true): [{data, next_page}], or [{data, has_more, first_id,
    last_id}]; a cursor is a string or an integer (a page number). With
    [in_last_item], [next] is a member of the last item: [{data, has_more}]
    with [starting_after] the last item's [id] (Stripe's). The operation's
    [paging.cursor_param] takes the cursor. [info.raw] is the whole
    response. *)

val next_page : 'a page op -> 'a page -> 'a page op option
(** [next_page op p] is the request for the page after [p], [op] being the
    request that returned [p], or [None] if [p] is the last page. It uses
    what [p] says and what [op] accepts ([op.paging]), in this order: the
    next cursor; the next page number, while the totals say there are more
    pages (or, without totals, while pages are full); the next offset.
    Raises [Invalid_argument] if [p] says there are more pages but [op]
    cannot select them by its query (e.g. a search paginated in its request
    body), rather than stop or repeat the page: [Cloudflare_lwt.all] and
    the like then fail. *)

(** {1 Untagged unions}

    Used by generated code for [oneOf]/[anyOf] schemas without a tag:
    alternatives are chosen by the JSON value's kind, and objects by their
    member names; candidates are tried in that order until one decodes. *)

module Untagged : sig
  type kind =
    | Object of string list * string list
        (** Known member names, required member names. *)
    | Any_object
    | String
    | Enum of string list
        (** A string among these values only (generated enums accept any
            string, through their [Other] case). *)
    | Number
    | Integer
    | Bool
    | Array
    | Any

  type 'a case

  val case : kind -> 'b Jsont.t -> ('b -> 'a) -> 'a case

  val decode : other:(Jsont.json -> 'a) -> 'a case list -> Jsont.json -> 'a
  (** Objects: candidates with all their required members present and no
      unknown member come first, then those with their required members
      present (most known members first), then the others. [other] when
      nothing decodes. *)

  val encode : 'b Jsont.t -> 'b -> Jsont.json
end

(** {1 Tagged unions}

    Used by generated code so that an object whose tag is unknown keeps its
    tag: [Other j] holds the whole object, tag member included, and encodes
    back to it. jsont does not pass the tag to the case decoders, so the tag
    codec records it on a stack (nested unions push and pop in LIFO order). *)

module Tagged : sig
  type t

  val create : name:string -> t
  (** For a union whose tag member is [name]. *)

  val tag_jsont : t -> string Jsont.t
  (** The codec of the tag member. *)

  val opt_tag_jsont : t -> known:string list -> string option Jsont.t
  (** [opt_tag_jsont t ~known] decodes known tag values to [Some s] without
      pushing onto the stack, and unknown values to [None] (pushing them so
      {!other} can restore the tag member). *)

  val known : t -> unit
  (** In the decoder of a known case (for {!tag_jsont}). *)

  val other : t -> Jsont.json -> Jsont.json
  (** In the decoder of the [Other] case: the members with the tag added back. *)

  val encode_other : t -> Jsont.json -> Jsont.json
  (** In the encoder of [Other j]: [j] without its tag member, which is
      encoded by {!tag_jsont} or {!opt_tag_jsont}. *)

  val protect : (unit -> 'a) -> 'a
  (** Run a function and restore the domain-local tag stack depth on exit,
      so failed decodes or encodes never leave stale tags behind. *)
end

(** {1 Lenient decoding} *)

val lenient : 'a -> 'a Jsont.t -> 'a Jsont.t
(** [lenient zero t] decodes like [t], but decodes [null] as [zero]. Used for
    members the specification marks as required and not nullable, which the
    API nevertheless sometimes sends as [null] (as the official Go SDK does,
    which decodes them to the zero value). Encoding is unchanged. *)

val decode_json : 'a Jsont.t -> string -> ('a, string) result
(** Decode a JSON text, with an error message on one line, for people
    (e.g. a 400 response): ["Expected string but found number (at
    .notes[2].title)"]. *)

val json_error : Jsont.Error.t -> string
(** The message of {!decode_json}, for a jsont error. *)

val nullable : 'a Jsont.t -> 'a option option Jsont.t
(** [nullable t]: for an optional member that may be [null], in a type sent
    in requests. [Some (Some v)] is a value, [Some None] is [null]; the
    member is absent when the value is [None] (with [~dec_absent:None]
    and [~enc_omit:Option.is_none]). *)

(** {1 Merge patches}

    JSON merge patches (RFC 7396), the bodies of the operations a profile
    selects ([Profile.merge_patch]): a member left out is unchanged, one
    [null] is removed, objects (nested objects, maps) are merged member by
    member, anything else (arrays included) is replaced. The [patch]
    constructors and [patch_of] functions generated in the modules of the
    records these bodies reach call this module. *)

module Patch : sig
  type member
  (** A member of a patch: left out, [null], or a value. *)

  val value : string -> 'a Jsont.t -> 'a option option -> member
  (** [value name codec x]: left out if [x] is [None], [null] if
      [Some None], [v] encoded if [Some (Some v)]. Raises
      [Invalid_argument] if [v] does not encode. *)

  val map : string -> 'a Jsont.t -> 'a option String_map.t option option -> member
  (** A map: as {!value}, each entry of [Some (Some m)] being set ([Some v])
      or removed ([None], sent as [null]); the other entries are left as
      they are. *)

  val make : member list -> Jsont.json
  (** The JSON object of the members not left out, in order. *)

  val diff : ?omit:string list list -> 'a Jsont.t -> ?before:'a -> 'a -> Jsont.json
  (** [diff codec ~before after]: the JSON merge patch turning [before]
      into [after], both encoded with [codec]: a member equal in both is
      left out ([Jsont.Json.equal]: numbers as floats), one [after] lacks
      is [null], two objects (nested objects, maps) are diffed member by
      member, anything else (arrays included) is [after]'s value. Without
      [before], [after] encoded: what it has is set, the rest left as it
      is. [omit] lists members left out whatever their values, each as a
      path of member names, and an object this leaves empty goes too: the
      generated [patch_of] gives the schema's read-only members, which
      [patch] leaves out too. Raises
      [Invalid_argument] if a value does not encode, or does not encode
      to an object. *)
end

(** {1 Formats}

    Codecs for scalars that JSON carries as strings: OpenAPI's [byte]
    format, and 64-bit integers as protobuf's JSON mapping writes them
    (Google's APIs). Profiles map formats to them ([Profile.formats]). *)

val int64_string : int64 Jsont.t
(** An [int64] written as a JSON string; read from a string or a number. *)

val uint64_string : int64 Jsont.t
(** A [uint64] held in an [int64] (values above [Int64.max_int] are
    negative), written as an unsigned decimal string; read from a string or
    a number. *)

val uint64_to_string : int64 -> string
(** The unsigned decimal form of a {!uint64_string} value. *)

val base64 : string Jsont.t
(** Bytes, written in base64 (standard alphabet, padded); read in the
    standard or the URL-safe alphabet, padded or not. *)

val base64_encode : string -> string
(** The standard, padded base64 form of bytes. *)

(** {1 Dates and times}

    OpenAPI's [date-time] and [date] formats, as Ptime values: RFC 3339
    strings in JSON, and the same strings in parameters and form fields.
    Profiles map formats to them ([Profile.formats]); members of these types
    have no zero value, so required ones are options too, decoded by
    {!optional}. *)

val date_time : Ptime.t Jsont.t
(** An RFC 3339 date-time ([2026-12-02T10:15:40.5+01:00]): any UTC offset
    (or [-00:00]), any number of fractional digits (kept to the picosecond),
    [t], [z] or a space accepted; leniently, a date-time without offset
    ([2021-03-09T00:58:59.045655]) is read as UTC. Encoded in UTC with [Z] and the fractional
    digits needed, at most 9 (finer is truncated):
    [2026-12-02T09:15:40.5Z]. A malformed value fails decoding, with a
    message naming it. *)

val date_time_of_string : string -> (Ptime.t, string) result
(** The value of a date-time string, as {!date_time} decodes it. *)

val date_time_to_string : Ptime.t -> string
(** The string of a date-time, as {!date_time} encodes it (for parameters). *)

val date : Ptime.date Jsont.t
(** An RFC 3339 full-date, [YYYY-MM-DD] ([2026-12-02]), a valid date. *)

val date_of_string : string -> (Ptime.date, string) result
(** The value of a date string, as {!date} decodes it. *)

val date_to_string : Ptime.date -> string
(** The string of a date, as {!date} encodes it. *)

val optional : 'a Jsont.t -> 'a option Jsont.t
(** [optional t]: for a member of a type carried as a JSON string
    ({!date_time}, {!date}), with [~dec_absent:None] and
    [~enc_omit:Option.is_none]. [null] and [""] are [None]; any other string
    decodes with [t], failing if it does not (so a malformed value is not
    taken for an absent one). *)

(** {1 Integers}

    OpenAPI's [integer] is an OCaml [int], which holds 63 bits natively but
    32 with js_of_ocaml and 31 with wasm_of_ocaml. Formats whose values may
    not fit are other types: [int64] (and [uint64], or a [maximum] beyond
    2{^30}) is [int64], read with {!int64}; [uint32] is {!Uint32.t}; Unix
    times ([unix-time], Stripe's) are Ptime values ({!unix_time}).
    Profiles map formats to them ([Profile.formats]). *)

val int64 : int64 Jsont.t
(** A JSON number, or a decimal string (as some APIs send 64-bit
    integers). A number with a fraction ([1.5]) fails decoding, as with
    {!int64_string}, {!uint64_string} and {!Uint32.jsont} ({!unix_time}
    keeps fractions). Beyond 2{^53}, a JSON number is not exact (jsont
    reads numbers as floats): it decodes to the nearest float's value
    rather than failing. Encoded as a JSON number, or as a decimal string
    beyond 2{^53} ([Jsont.int64]). *)

(** Unsigned 32-bit integers ([uint32]), as [int64]s: [(x :> int64)]. *)
module Uint32 : sig
  type t = private int64

  val of_int64 : int64 -> t option
  (** [None] outside \[0;2{^32}-1\]. *)

  val of_int64_exn : int64 -> t
  (** Raises [Invalid_argument] outside \[0;2{^32}-1\]. *)

  val of_int : int -> t option

  val of_int_exn : int -> t
  (** Raises [Invalid_argument] outside \[0;2{^32}-1\]: for literals
      ([Uint32.of_int_exn 3]). *)

  val to_int64 : t -> int64

  val to_string : t -> string
  (** Decimal: for parameters. *)

  val of_string : string -> t option
  (** Decimal digits only. *)

  val zero : t
  val compare : t -> t -> int
  val equal : t -> t -> bool
  val pp : Format.formatter -> t -> unit

  val jsont : t Jsont.t
  (** A JSON number, or a decimal string, in \[0;2{^32}-1\]; out of range
      fails decoding, with a message naming the value. *)
end

val unix_time : Ptime.t Jsont.t
(** A Unix time: seconds since 1970-01-01T00:00:00Z, a JSON number (or,
    leniently, a decimal string). Fractions of a second are kept on
    decoding, and dropped (rounded down) on encoding, as a JSON integer. *)

val unix_time_of_string : string -> (Ptime.t, string) result
(** A decimal Unix time. *)

val unix_time_to_string : Ptime.t -> string
(** A Unix time in decimal seconds (for parameters). *)

(** {1 Server-sent events}

    Streamed responses ([text/event-stream]): a body read in chunks (e.g.
    with a runner's [download]) cut into events. *)
module Sse : sig
  type event = {
    event : string option;  (** The [event:] field, if any. *)
    data : string;  (** The [data:] lines, joined with newlines. *)
    id : string option;  (** The last [id:] field, if any. *)
  }

  type parser

  val parser : unit -> parser

  val feed : parser -> string -> event list
  (** [feed p chunk]: the events [chunk] completes. Lines may end with LF,
      CRLF or CR, and chunks may split anything. Comments ([:...]) and
      events without data are dropped. *)

  val finish : parser -> event list
  (** The last event, when the stream ends without a blank line. *)

  val decode : 'a Jsont.t -> event -> ('a, string) result
  (** An event's data, as JSON (one-line errors, as {!decode_json}). *)
end

(** {1 Per-call headers} *)

val add_headers : (string * string) list -> 'a op -> 'a op
(** [add_headers hs op]: [op] with the headers [hs] (a call's [?headers]),
    replacing the operation's of the same names (in any case). A request's
    headers are then, by precedence: the call's, the operation's, the
    credentials', the body's [Content-Type] and the [User-Agent], the API's
    defaults (so a call's [Authorization] replaces the client's, and a
    call's [Accept] the API's default one; see {!Openapi_runner.to_http}). *)

(** {1 Locks} *)

type lock
(** A lock for state shared between domains, as the response cache's
    ([Openapi_runner.Cache.lru]): a mutex on OCaml 5 (in JavaScript, one
    that never waits); nothing on OCaml 4.14, which has one domain (no
    protection against systhreads there). *)

val lock : unit -> lock

val locked : lock -> (unit -> 'a) -> 'a
(** [locked l f] runs [f] holding [l], released when [f] returns or
    raises. Not reentrant: [f] must not take [l] again. *)

(**/**)

(* For Openapi_runner and SDKs' runtimes (Cloudflare_runtime). *)

val rng : unit -> Random.State.t
(* The random state of the calling domain (of the program, on OCaml 4.14),
   seeded on first use. *)

val check_header_value : what:string -> string -> unit
val check_header_name : what:string -> string -> unit
val plain : string -> string
val set_query : string -> string -> (string * string) list -> (string * string) list
val pct_decode : string -> string

