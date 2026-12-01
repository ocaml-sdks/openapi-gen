(** The runtime of code generated from OpenAPI specifications by the
    generator ([gen/], [openapi-gen]).

    Generated operations do not perform any I/O. They return an {!op}: a
    description of the HTTP request and of how to decode the response,
    which a runner executes ([Cloudflare_lwt], [Cloudflare_eio],
    [Cloudflare_async], with [Cloudflare_runtime]). This module holds what
    generated code needs whatever the API: operations, query and path
    encoding, multipart bodies, union and lenient codecs, and pages. *)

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
  | Link_page : 'a Jsont.t * string option -> 'a page response
      (** [Link_page (item, member)]: a list whose next page is given by the
          [Link] header ([rel="next"], GitHub's), the next cursor being the
          value of the operation's [paging.cursor_param] in that URL. The
          body is an array of items or, with [member], an object holding
          them in that member (and maybe a [total_count]). *)
      (** The undecoded response (for 2xx statuses). Generated operations
          never use it; replace [response] in an op to get headers. *)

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
  path : string;  (** Absolute path, already percent-encoded. *)
  query : (string * string) list;  (** Not encoded. *)
  headers : (string * string) list;  (** Extra request headers. *)
  body : body option;
  response : 'a response;
  paging : paging;  (** For paginated lists. *)
}
(** A request returning a value of type ['a] on success. *)

val make :
  meth:meth ->
  path:string ->
  ?query:(string * string) list ->
  ?headers:(string * string) list ->
  ?body:body ->
  ?paging:paging ->
  response:'a response ->
  unit ->
  'a op
(** [paging] defaults to {!default_paging}. *)

val path_segment : string -> string
(** Percent-encode a path parameter. *)

(** Query string helpers used by the generated code. *)
module Query : sig
  val opt : string -> ('a -> string) -> 'a option -> (string * string) list
  val list : string -> ('a -> string) -> 'a list -> (string * string) list
  val opt_list : string -> ('a -> string) -> 'a list option -> (string * string) list
  val csv : string -> ('a -> string) -> 'a list -> (string * string) list
  val opt_csv : string -> ('a -> string) -> 'a list option -> (string * string) list
  val float : float -> string
  val json : 'a Jsont.t -> 'a -> string
end


val list_page_jsont : items:string -> next:string -> ?more:string -> 'a Jsont.t -> 'a page Jsont.t
(** A paginated list without envelope: its items in member [items], the
    cursor of the next page in member [next] (if [more] is given, only
    while it is true): [{data, next_page}], or [{data, has_more, first_id,
    last_id}]; a cursor is a string or an integer (a page number). The
    operation's [paging.cursor_param] takes the cursor.
    [info.raw] is the whole response. *)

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

(**/**)

(* For Cloudflare_runtime. *)

val rng : Random.State.t Domain.DLS.key
val check_header_value : what:string -> string -> unit
val check_header_name : what:string -> string -> unit
val plain : string -> string
val set_query : string -> string -> (string * string) list -> (string * string) list
