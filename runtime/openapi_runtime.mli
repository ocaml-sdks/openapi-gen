(** The runtime of code generated from OpenAPI specifications by the
    generator ([gen/], [openapi-gen]).

    Generated operations do not perform any I/O. They return an {!op}: a
    description of the HTTP request and of how to decode the response,
    which a runner executes ([Openapi_lwt], [Openapi_eio], [Openapi_async]).
    This module holds what generated code needs whatever the API
    (operations, query and path encoding, multipart bodies, union and
    lenient codecs, and pages) and what the runners share (HTTP requests
    and responses, errors, retries, logs, settings). *)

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
          API's ({!API.base_url}). A base URL given to the runner (a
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
          for the default, by method and API (see {!Retry.prepare}).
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
(** Percent-encode a path parameter. *)

val path_reserved : string -> string
(** Percent-encode a path parameter that may span several segments
    (Google's resource names, [projects/p/topics/t]): the characters a
    path segment may hold as they are (RFC 3986's pchar: letters, digits,
    [-._~], [!$&'()*+,;=], [:], [@]) and slashes kept, everything else
    encoded, [%] included (a value is not taken for already encoded).
    That is how Google's Go client sends them: Pub/Sub, for one, takes
    [%2B] literally, so [+] must be sent as such. Not RFC 6570's reserved
    expansion ([{+name}]), which also keeps [?], [#], [\[], [\]] and
    [%XX] triplets: [?] and [#] would change the URL. *)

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

(** {1 Errors} *)

type message = {
  code : int;
  message : string;
  documentation_url : string option;
}

type error =
  | Api of { status : int; errors : message list; messages : message list }
      (** The API answered with an error status and a list of errors
          ([{"errors": [{"code": ..., "message": ...}], "messages": [...]}],
          Cloudflare's). *)
  | Status of {
      status : int;
      kind : string option;
      message : string;
      code : string option;
          (** The error object's [code]: a string (Stripe's [card_declined]),
              or a number in decimal (Google's [404]). *)
      param : string option;  (** The error object's [param] (Stripe's: the parameter at fault). *)
      details : (string * string) list;
          (** The error object's other members whose values are strings, in
              order: e.g. Stripe's [decline_code], [doc_url],
              [request_log_url]; Google's [status]. *)
      body : string;
    }
      (** The API answered with an error status and an error body of another
          general form: [{"error": {"type": kind, "message": message, "code":
          code, "param": param, ...}}] (Anthropic's, Stripe's, among
          others), [{"error": message}] or [{"message": message}]. [body] is
          its start (at most 64 KiB). *)
  | Unexpected of { status : int; reason : string; body : string }
      (** The response body could not be decoded, or was not what the
          operation expects. [body] is its start (at most 64 KiB). *)
  | Transport of string  (** No HTTP response (network, TLS, ...). *)
  | Runtime of string
      (** A failure outside HTTP, reported by the platform: e.g. a call to
          a Cloudflare Worker binding (KV, R2, ...) failed (the message of
          the JavaScript exception), or a service reported a partial
          failure of an operation otherwise performed. *)
  | Rate_limited of {
      error : error;  (** The response's error ([Api], [Status] or [Unexpected], with its status). *)
      retry_after : float option;
          (** The wait the server asked for, in seconds, when the response
              came: from [Retry-After] ([retry-after-ms]), or until
              [reset]. *)
      reset : float option;
          (** When the limit resets (seconds since the epoch), from
              [x-ratelimit-reset] when [x-ratelimit-remaining] is 0. *)
      headers : (string * string) list;
          (** The response's rate-limit headers and request ids (see
              {!rate_limit_headers}). *)
    }
      (** The API rejected the request because of a rate limit, without
          performing it (see {!Retry.val-classify}): a 429, or GitHub's 403s.
          Reported once retries are spent, or at once when the wait is
          longer than the retry policy accepts ([max_retry_after]). *)

val rate_limit_headers : (string * string) list -> (string * string) list
(** The headers saying how a client is rate limited, or identifying a
    request, with names in lowercase: those with [ratelimit] or
    [rate-limit] in their name ([x-ratelimit-remaining],
    [anthropic-ratelimit-requests-remaining], ...), [retry-after] and
    [retry-after-ms], request ids ([x-github-request-id], [request-id],
    [x-request-id], ...) and [cf-ray]. *)

val utc : float -> string
(** A time (seconds since the epoch) in UTC, as [2026-12-02T10:15:40Z]. *)

val failure_jsont : (message list * message list) Jsont.t
(** An error list ([errors], [messages]), as in the body of a failed
    Cloudflare request ([success: false]). *)

val pp_error : Format.formatter -> error -> unit

(** {1 Transports} *)

type auth =
  | Token of string  (** A bearer token ([Authorization: Bearer ...]). *)
  | Headers of (string * string) list
      (** Credentials as request headers: e.g. Anthropic's
          [[("x-api-key", key); ("anthropic-version", "2023-06-01")]]. *)

val with_headers : (string * string) list -> auth -> auth
(** [with_headers defaults auth]: the credentials [auth], with the headers
    of [defaults] that they do not set (e.g. an API version), except a
    [Content-Type] or a [User-Agent] (in any case): {!to_http} gives the
    body's and the computed one, which a default would replace once
    merged into the credentials. A default [Content-Type] is thus not
    sent with a request without a body either. *)

type http_request = {
  meth : string;
  url : string;
  headers : (string * string) list;
  body : string option;
}

val to_http : base_url:string -> ?agent:string -> ?user_agent:string -> auth:auth -> 'a op -> http_request
(** The HTTP request for an operation. The [User-Agent] is [agent]
    (default {!default_user_agent}: the library's), after [user_agent] if
    given (an application's name and version), unless the operation sets
    one.

    Its headers, by precedence (a header replaces those of the same name,
    in any case, below it): the operation's (its header parameters, then a
    call's [?headers]: {!add_headers}); the credentials' ([auth], with the
    API's default headers that they do not set: {!with_headers}); the
    body's [Content-Type] and the [User-Agent]. The defaults merged by
    {!with_headers} never include a [Content-Type] or a [User-Agent], so
    they do not replace the body's or the computed one. *)

val version : string
(** This library's version (["dev"] outside releases). *)

val default_user_agent : string
(** ["ocaml-openapi/VERSION (OCaml VERSION)"]. *)

val of_http : ?headers:(string * string) list -> 'a op -> status:int -> string -> ('a, error) result
(** Decode the HTTP response (status, headers and body) of an operation. *)

(** {1 Runners}

    Shared by the runners ([Openapi_lwt], [Openapi_eio], [Openapi_async]),
    which perform the requests. *)

exception Error of error
(** How the runners report failures: an API error, an undecodable response,
    a transport failure (including a timeout), a rate limit, or a failed
    Worker binding call. *)

(** Retries. A failed attempt is classified by the API's rules ({!Retry.rules}:
    {!Retry.val-classify} by default) and retried, or not, by the retry policy
    ({!Retry.t}) and the request's idempotency:

    - rate limits (429; with GitHub's rules, its 403s with
      [x-ratelimit-remaining: 0], a [Retry-After] or a message about a
      secondary rate limit) are
      retried, whatever the method (the request was not performed), after
      the server's delay ([Retry-After], or until [x-ratelimit-reset]), or
      without one after a minimum delay, doubling (60 s after a message
      about a secondary rate limit, whatever the API; else the API's), or
      else exponential backoff; when the wait is longer than
      [max_retry_after], the request fails at once, with a {!Rate_limited}
      error saying when the limit resets;
    - 408, 5xx and transport errors (including timeouts), which may have
      been performed, are retried for idempotent requests only (by
      default [GET], [PUT] and [DELETE], or with an idempotency key; some
      APIs retry every method, as Cloudflare's and Anthropic's SDKs do);
    - 409 only for APIs that say so (Cloudflare's);
    - nothing else. *)
module Retry : sig
  type t = {
    max_retries : int;  (** Retries after the first attempt. *)
    initial_delay : float;  (** Seconds before the first retry. *)
    max_delay : float;  (** Cap on the delay between attempts (backoff). *)
    max_retry_after : float;
        (** The longest wait for a server's delay ([Retry-After], a rate
            limit's reset) or a rate limit's minimum delay, which is then
            waited for exactly; beyond it, the request fails instead
            (default 60 s). *)
    rate_limit_delay : float option;
        (** The minimum delay after a rate limit for which the server gives
            no delay, doubling at each attempt (0: backoff), overriding
            the response's ({!verdict}) and the API's
            ({!rules}[.rate_limit_delay]): [None] for those. *)
  }
  (** A retry policy: the client's choice (see {!rules} for the API's). *)

  val default : t
  (** 2 retries, 0.5 s doubling up to 8 s; a server's delay honoured up
      to 60 s; the API's rate-limit delay. *)

  val none : t

  val make :
    ?max_retries:int ->
    ?initial_delay:float ->
    ?max_delay:float ->
    ?max_retry_after:float ->
    ?rate_limit_delay:float ->
    unit ->
    t
  (** A policy, from {!default}'s values. *)

  (** {2 What the API says} *)

  type verdict =
    | Fail  (** Not retried. *)
    | Retry of { delay : float option; safe : bool }
        (** Retried after [delay] (the server's), else after backoff.
            [safe]: the request was not performed, so it is retried
            whatever its method; otherwise only if it is idempotent. *)
    | Rate_limit of { delay : float option; reset : float option; minimum : float option }
        (** A rate limit (the request was not performed): retried after
            [delay] (the server's), or without one after a minimum delay,
            doubling at each attempt: the policy's
            ([Retry.t.rate_limit_delay]) if set, else [minimum] (the
            response's: GitHub's secondary limits call for 60 s), else the
            API's ([rules.rate_limit_delay]). [reset]: when the limit
            resets (seconds since the epoch). The error is a
            {!Rate_limited}. *)
  (** How a failed response is retried. *)

  type rules = {
    classify : now:float -> status:int -> headers:(string * string) list -> string -> verdict;
        (** The verdict on an error response: its status, headers and body
            ([now]: the current time, in seconds since the epoch).
            Successful responses that fail to decode are classified too
            (with their 2xx status). *)
    rate_limit_delay : float;
        (** The minimum delay after a rate limit for which neither the
            server nor the classification gives a delay, doubling at each
            attempt (GitHub's: 60 s); 0 for exponential backoff. *)
    retry_all_methods : bool;
        (** Retry every request after a failure that may have been
            performed, not only idempotent ones (Cloudflare's and
            Anthropic's SDKs do). *)
    idempotency_key : string option;
        (** A header taking an idempotency key (Stripe's
            [Idempotency-Key]): runners send a new key with each [POST] and
            [PATCH] (the same for all its attempts), unless the operation
            sets one, and retry them as idempotent requests. *)
  }
  (** An API's retry rules ({!API.retry_rules}). *)

  val classify : ?conflict:bool -> now:float -> status:int -> headers:(string * string) list -> string -> verdict
  (** The default classification:
      - {!Rate_limit}: 429 (not 403: in most APIs a permission error; see
        {!forbidden_rate_limits}). The server's delay: [Retry-After] or
        [retry-after-ms], else a second after [x-ratelimit-reset] if the
        remaining count is 0 (epoch seconds; values before 2001 are
        seconds from now); without either, a message about a secondary
        rate limit sets [minimum] to 60 s, as GitHub asks, whatever the
        API's [rate_limit_delay];
      - [Retry { safe = false }]: 408 and 5xx, with [Retry-After];
      - [Retry { safe = true }]: 409, with [conflict] (default [false]:
        a conflict, e.g. GitHub's or Google's; Cloudflare's SDKs retry
        it);
      - {!Fail}: anything else. *)

  val forbidden_rate_limits :
    (now:float -> status:int -> headers:(string * string) list -> string -> verdict) ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** [forbidden_rate_limits base]: [base], except that a 403 with
      rate-limit evidence ([x-ratelimit-remaining: 0], [Retry-After] or
      [retry-after-ms], or a message about a secondary rate limit or abuse
      detection, GitHub's) is a {!Rate_limit}, with the delays of
      {!val-classify}; any other response goes to [base]. E.g. [{ rules
      with classify = forbidden_rate_limits rules.classify }], or over
      [classify ~conflict:true]. *)

  val github_rules : rules
  (** GitHub's: [{ default_rules with classify = forbidden_rate_limits
      default_rules.classify; rate_limit_delay = 60. }] (its 403 rate
      limits; 60 s at least after a rate limit without a delay). *)

  val default_rules : rules
  (** {!val-classify} (a 403 is not a rate limit), no minimum delay for
      rate limits (backoff), only
      idempotent requests retried after a failure that may have been
      performed, no idempotency key. *)

  val transport : verdict
  (** The verdict on a transport error or a timeout: [Retry { delay = None;
      safe = false }] (the request may have been performed). *)

  val idempotent_method : meth -> bool
  (** [GET], [PUT] and [DELETE] (also [HEAD] and [OPTIONS] in HTTP); not
      [POST] and [PATCH]. *)

  val prepare : ?rules:rules -> ?idempotent:bool -> 'a op -> http_request -> http_request * bool
  (** Before the first attempt of an operation's request (from
      {!to_http}): the request to send at every attempt, with a new
      idempotency key if the rules take one, and whether it is
      idempotent: [idempotent] if given (the caller's), else the
      operation's, else [true] if it has an idempotency key, the rules
      retry every method or its method is idempotent. *)

  val decode :
    ?rules:rules ->
    now:float ->
    headers:(string * string) list ->
    'a op ->
    status:int ->
    string ->
    [ `Ok of 'a | `Error of error * verdict ]
  (** {!of_http}, and the rules' verdict on a failure (whose error is a
      {!Rate_limited} for a rate limit). [rules] defaults to
      {!default_rules}. *)

  val failure :
    ?rules:rules -> now:float -> headers:(string * string) list -> status:int -> string -> error * verdict
  (** The error for a non-2xx response with this body, and the verdict. *)

  val decide : t -> rules -> idempotent:bool -> attempt:int -> verdict -> float option
  (** The delay before retrying after attempt number [attempt] (from 1)
      failed with this verdict, or [None] to give up: after the last retry;
      after a failure that may have been performed, for a request that is
      not idempotent; when the server's delay or the rate limit's minimum
      delay is longer than [max_retry_after]. *)

  val retry_after : ?now:float -> (string * string) list -> float option
  (** The delay the server asks for, in seconds: [retry-after-ms]
      (milliseconds), or [Retry-After], in seconds or as an HTTP date
      (with [now], the current time in seconds since the epoch). *)

  val http_date : string -> float option
  (** An HTTP date ([Sun, 06 Nov 1994 08:49:37 GMT]), in seconds since the
      epoch. *)

  val delay : t -> attempt:int -> retry_after:float option -> float option
  (** The delay before retrying after attempt number [attempt] (from 1)
      failed with a retryable error, or [None] to give up: the server's
      delay ([retry_after]) if it asked for one, up to [max_retry_after]
      (beyond it, [None]), else exponential backoff with jitter. *)

  val timed_out : float -> error
end

(** {1 Redirects}

    The runners follow redirects themselves (their backends never do), so
    that all behave the same, as GitHub asks: 301, 302, 307 and 308 with
    the same method and body, 303 as a [GET] without body; at most
    {!Redirect.max} in a row; credentials kept only on the same origin.
    Each one is logged ({!Log.Redirect}), and does not count as a retry.
    [run], [fold_pages] and [all] follow them, unless the operation's
    response is [Raw] (operations that only redirect, e.g. GitHub's
    downloads: their [Location] is the answer); [download] does too
    (a download wants the body); [exchange] does not; [upload] never does
    (its body is a stream, which cannot be sent again). Each takes
    [?follow_redirects] to say otherwise.

    With [openapi-lwt-js] in a browser, fetch hides redirects ([redirect:
    "manual"] gives an opaque response, of status 0), which then fail; in
    node, fetch gives the redirect itself, which is followed as natively
    (checked); Cloudflare's workerd is documented to do the same (not
    checked here). *)
module Redirect : sig
  val max : int
  (** 5. *)

  val resolve : base:string -> string -> string option
  (** [resolve ~base reference]: a [Location] (absolute, or relative to
      [base], the request's URL), as an absolute URL without fragment
      (RFC 3986), or [None] if [base] is not absolute. *)

  val same_origin : string -> string -> bool
  (** Same scheme, host (in any case) and port (the scheme's default if
      none). *)

  val credentials : auth -> string list
  (** The headers dropped on a redirect to another origin: [Authorization],
      [Proxy-Authorization], [Cookie], and the headers of [Headers]
      credentials (lowercase names). *)

  val next :
    ?credentials:string list -> http_request -> status:int -> headers:(string * string) list -> http_request option
  (** The request a response redirects to, if it is a redirect (301, 302,
      303, 307, 308 with a [Location] to an [http] or [https] URL; a 308
      without one, as Google's resumable uploads answer, is not, nor a
      redirect to [file:], [ftp:], ..., which is then the answer): the same request at the new URL,
      or for a 303 a [GET] without body (nor its [Content-*] headers);
      without the [credentials] headers (default: those of
      [credentials (Headers [])]) if it goes to another origin. *)

  val too_many : status:int -> error
  (** The error when there are more than {!max} redirects in a row. *)

  val follows : 'a op -> bool
  (** Whether [run] follows redirects by default: unless the operation's
      response is [Raw]. *)
end

(** {1 Pacing}

    How fast a runner's client sends requests, per API ({!API.pacing}):
    nothing by default. GitHub wants requests serial, and mutations ([POST],
    [PATCH], [PUT], [DELETE]) at least a second apart. Each attempt is a
    request (retries and redirects too); the wait does not count in the
    timeout. *)
module Pacing : sig
  type t = {
    max_concurrent : int option;  (** Requests in flight at once, at most ([None]: no limit). *)
    max_concurrent_mutations : int option;  (** Mutations in flight at once, at most. *)
    mutation_interval : float;  (** Seconds between the starts of two mutations (0: none). *)
  }

  val none : t
  (** No limit. *)

  val make : ?max_concurrent:int -> ?max_concurrent_mutations:int -> ?mutation_interval:float -> unit -> t

  val mutating : string -> bool
  (** Any method but [GET], [HEAD] and [OPTIONS]. *)

  type schedule
  (** When the next mutation may start; safe to share between domains. *)

  val schedule : unit -> schedule

  val reserve : t -> schedule -> now:float -> float
  (** [reserve t s ~now]: how long to wait before starting a mutation, the
      start being reserved (the next one comes [mutation_interval] later). *)
end

(** {1 Per-call headers, poll intervals and conditional requests} *)

val add_headers : (string * string) list -> 'a op -> 'a op
(** [add_headers hs op]: [op] with the headers [hs] (a call's [?headers]),
    replacing the operation's of the same names (in any case). A request's
    headers are then, by precedence: the call's, the operation's, the
    credentials', the body's [Content-Type] and the [User-Agent], the API's
    defaults (so a call's [Authorization] replaces the client's, and a
    call's [Accept] the API's default one; see {!to_http}). *)

val poll_interval : (string * string) list -> float option
(** GitHub's [X-Poll-Interval] (seconds): how long to wait before polling
    again (notifications, events), from a response's headers (see the
    runners' [?on_response]). *)

(** Conditional requests, for a client's cache ([Client.make ?cache]):
    a [GET] whose earlier answer had an [ETag] (or [Last-Modified]) is sent
    with [If-None-Match] (or [If-Modified-Since]); a [304] then gives the
    stored response, decoded as if it had been received (logged as a
    {!Log.Response} with [cached]). GitHub does not count such [304]s
    against its primary rate limit (with credentials).

    Entries are keyed by method, URL and a digest of every request header
    (credentials, [Accept], ...): different users or representations do
    not share them. Only [2xx] responses with an [ETag] or [Last-Modified]
    are stored, not those with [Cache-Control: no-store]; a request whose
    caller set [If-None-Match] or [If-Modified-Since] is left alone; the
    cache is never used without a [304]. [run], [fold_pages] and [all]
    use it, not [download], [exchange] nor [upload]. *)
module Cache : sig
  type entry = { status : int; headers : (string * string) list; body : string }

  type t = { find : string -> entry option; add : string -> entry -> unit }
  (** A store (keys are opaque strings); it must be safe to share between
      the client's users (domains, with Eio). *)

  val lru : ?size:int -> ?max_body:int -> unit -> t
  (** In memory: at most [size] entries (default 256), the least recently
      used going first, of at most [max_body] bytes each (default 1 MiB);
      protected by a mutex on OCaml 5. On OCaml 4.14 there is no lock: use
      it from one thread (the runners use it from their scheduler's
      thread). *)

  val key : http_request -> string
  (** An entry's key: the method, the URL (with its query) and the MD5
      digest (hex) of every request header (names in lower case, sorted),
      separated by spaces. MD5 is not meant to resist chosen collisions:
      do not share one store between users who do not trust each other.
      Credentials carried in the URL (an API key as a query parameter) are
      in the key in clear: mind it if the store is persisted or shared. *)

  val prepare :
    t option ->
    http_request ->
    http_request * (status:int -> headers:(string * string) list -> string -> (int * (string * string) list * string) * bool)
  (** [prepare cache r]: the request to send (with validators), and what
      to make of its response: the response to decode (the stored one on a
      [304]), and whether it came from the cache. Stores what it may. *)
end

(** {1 Logging and settings} *)

(** What the runners report, to a [log] function: requests, responses,
    retries and failures. Request headers (credentials) are never
    reported; of response headers, only rate-limit headers and request
    ids. *)
module Log : sig
  type event =
    | Request of { meth : string; url : string; attempt : int }  (** About to be sent. *)
    | Response of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        duration : float;  (** seconds *)
        headers : (string * string) list;
            (** The response's rate-limit headers and request ids
                ({!rate_limit_headers}): e.g. to pace requests on
                [x-ratelimit-remaining]. *)
        cached : bool;  (** A 304 answered from the client's cache ({!Cache}). *)
      }
    | Retry of { meth : string; url : string; attempt : int; delay : float; error : error }
    | Failure of { meth : string; url : string; attempt : int; error : error }  (** Given up. *)
    | Redirect of { meth : string; url : string; attempt : int; status : int; location : string }
        (** A redirect followed, to [location] (absolute). *)

  val pp : Format.formatter -> event -> unit
  val to_stderr : ?name:string -> event -> unit
  (** On stderr, after [[name]] (default ["openapi"]). *)

  val from_env :
    ?var:string -> ?name:string -> ?getenv:(string -> string option) -> unit -> (event -> unit) option
  (** [var=debug] (default [OPENAPI_LOG]): every event, on stderr (see
      {!to_stderr}); [info]: retries and failures. *)

  val resolver : (unit -> (event -> unit) option) -> (event -> unit) option -> (event -> unit) option
  (** [resolver from_env log] is [log] if given, or the logger [from_env]
      gives (computed once, by the first call without one). *)

  val resolve : (event -> unit) option -> (event -> unit) option
  (** The {!resolver} of {!from_env}'s default. *)

  (** {2 Secrets in URLs}

      URLs may hold credentials in their query (an API key, a signed URL's
      signature, Google's resumable upload [upload_id]): the runners
      replace the values of an API's list of query parameters
      ({!API.log_redact}) in every event's URLs. *)

  val default_redact : string list
  (** [key], [api_key], [apikey], [access_token], [token], [upload_id],
      [signature], [sig], [x-amz-signature], [x-amz-credential],
      [x-amz-security-token], [x-goog-signature], [x-goog-credential],
      [client_secret], [password]. *)

  val redact_url : string list -> string -> string
  (** [redact_url names url]: [url] with the values of the query
      parameters named in [names] (in any case, after percent-decoding)
      replaced by [REDACTED]. *)

  val map_url : (string -> string) -> event -> event
  (** An event with its URLs (and a redirect's [location]) mapped. *)

  val redacting : string list -> (event -> unit) option -> (event -> unit) option
  (** A logger receiving events whose URLs are redacted ({!redact_url}). *)
end

(** Settings for a runner's client ([Openapi_lwt.Client],
    [Openapi_eio.Client], [Openapi_async.Client]). *)
module Config : sig
  type t = {
    auth : auth;
    base_url : string option;
        (** Overrides the operations' own base URLs ([op.base_url]). Default:
            theirs, else the API's ({!API.base_url}). *)
    timeout : float;  (** Per attempt, in seconds (default 60). *)
    retry : Retry.t;
    log : (Log.event -> unit) option;
    user_agent : string option;  (** Prepended to the [User-Agent], e.g. ["my-app/1.2"]. *)
  }

  val make :
    ?base_url:string -> ?timeout:float -> ?retry:Retry.t -> ?log:(Log.event -> unit) -> ?user_agent:string -> auth -> t
end

(** {1 I/O libraries}

    What code written once for every runner (e.g. the REST implementations
    of Cloudflare's services) needs from an I/O library: [Openapi_lwt.Io],
    [Openapi_eio.Io] ([type 'a t = 'a], direct style) and
    [Openapi_async.Io]. *)

module type IO = sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val map : ('a -> 'b) -> 'a t -> 'b t

  val fail : exn -> 'a t
  (** A failure with this exception. *)

  val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
  (** [catch f h] is [f ()], or [h e] if it fails with [e]. *)
end

(** A runner, as seen by such code: [Openapi_lwt.Runner],
    [Openapi_eio.Runner], [Openapi_async.Runner]. *)
module type RUNNER = sig
  module Io : IO

  type client
  (** The runner's client ([Openapi_lwt.Client.t], ...): credentials and
      settings (base URL, timeout, retries, logger, User-Agent). *)

  val run : client -> 'a op -> ('a, error) result Io.t
  (** Run an operation, with the client's settings. *)
end

(** {1 APIs}

    What a runner needs to know of an API besides its operations: the
    runners are functors over it ([Openapi_lwt.Make], ...), and their
    default instance is {!Default_api}'s. *)

module type API = sig
  val base_url : string option
  (** The default base URL, if the API has one: that of operations
      without one of their own ([op.base_url]), unless a [~base_url] or a
      client's is given (see {!Openapi_runtime.request_base_url}).
      Without it, the runners need a [base_url]. *)

  val user_agent : string
  (** The library's part of the [User-Agent]. *)

  val headers : (string * string) list
  (** Headers sent with every request (e.g. an API version), unless the
      credentials, the operation or a call's [?headers] set them (see
      {!Openapi_runtime.with_headers}). A [Content-Type] or a [User-Agent]
      here is ignored: a body's and the computed one win (the API's part
      of the latter is {!user_agent}). *)

  val log : (Log.event -> unit) option -> (Log.event -> unit) option
  (** The logger, if none is given (see {!Openapi_runtime.Log.resolver}). *)

  val pacing : Pacing.t
  (** How fast requests are sent: {!Openapi_runtime.Pacing.none}, or e.g.
      GitHub's (a few requests at once, mutations one at a time and a
      second apart). Each client ([Client.t]) paces its own requests, and
      the functions without client share one pacing per runner instance
      ([Make (A)]). *)

  val log_redact : string list
  (** The query parameters whose values are replaced in log events' URLs
      (see {!Openapi_runtime.Log.redact_url}):
      {!Openapi_runtime.Log.default_redact}, or more, or [[]]. *)

  val retry_rules : Retry.rules
  (** How the API's failures are retried: {!Openapi_runtime.Retry.default_rules}, or e.g.
      Cloudflare's (409 and every method retried), GitHub's (60 s after a
      secondary rate limit), Stripe's (an [Idempotency-Key]). *)

  val config_from_env :
    ?getenv:(string -> string option) ->
    ?timeout:float ->
    ?retry:Retry.t ->
    ?log:(Log.event -> unit) ->
    ?user_agent:string ->
    unit ->
    Config.t
  (** Settings from environment variables ([Client.from_env]). *)
end

(** An API configured by environment variables: its credentials, the first
    of [credentials] that is set (e.g. [[("GITHUB_TOKEN", fun t -> Token t)]]),
    [NAME_BASE_URL] and [NAME_LOG] (see
    {!Log.from_env}), {!Openapi_runtime.Retry.default_rules},
    {!Openapi_runtime.Pacing.none} and {!Openapi_runtime.Log.default_redact}. Generated libraries
    have one, [Api].

    [NAME_BASE_URL], if set (and not blank), applies wherever the API's
    base URL does, as [NAME_LOG] applies wherever no logger is given:
    - it is the API's base URL ([base_url], instead of the parameter's),
      that of operations without their own, with the runners' functions
      and every client, unless a [~base_url] or a client's base URL is
      given;
    - with [config_from_env] ([Client.from_env]), it is also the client's
      base URL, which overrides the operations' own ones too (Google's
      APIs have one per operation), as a [~base_url] would.

    An explicit base URL ([~base_url], [Client.make ~base_url]) always
    wins. [NAME_BASE_URL] is read once, when the functor is applied
    ([base_url] is a value), [NAME_LOG] on the first request without a
    logger, and both again by each [config_from_env] (from its
    [?getenv]).

    Its other values can be replaced: the runners take them from the
    module they are given, and nothing in [Env_api] depends on them. For
    instance, an SDK's library part of the [User-Agent], its retry rules
    and its pacing (as generated [Api]s do with a profile's [retry_rules]
    and [pacing]):
    {[
      module Api : Openapi_runtime.API = struct
        include Openapi_runtime.Env_api (struct
          let name = "EXAMPLE"
          let base_url = Some "https://api.example.com"
          let credentials = [ ("EXAMPLE_TOKEN", fun t -> Openapi_runtime.Token t) ]
          let headers = []
        end)

        let user_agent = "example-sdk/1.0 " ^ Openapi_runtime.default_user_agent
        let retry_rules = Openapi_runtime.Retry.github_rules
        let pacing = Openapi_runtime.Pacing.make ~max_concurrent:4 ()
      end
    ]} *)
module Env_api (_ : sig
  val name : string  (** e.g. ["GITHUB"] *)

  val base_url : string option

  val credentials : (string * (string -> auth)) list
  (** Environment variables holding credentials, by preference, and the
      credentials each gives; [[]] for an API without credentials. *)

  val headers : (string * string) list
end) : API

module Default_api : API
(** [OPENAPI_TOKEN] (a bearer token), [OPENAPI_BASE_URL], [OPENAPI_LOG], no
    default base URL but [OPENAPI_BASE_URL]. *)

(**/**)

(* For Cloudflare_runtime. *)

val rng : unit -> Random.State.t
(* The random state of the calling domain (of the program, on OCaml 4.14),
   seeded on first use. *)

val check_header_value : what:string -> string -> unit
val check_header_name : what:string -> string -> unit
val plain : string -> string
val set_query : string -> string -> (string * string) list -> (string * string) list

(* The retry and redirect loop of the runners: attempts made by [once]
   (after [pace]), retried as {!Retry.decide} says, redirects followed
   (with [follow]) as {!Redirect.next} says, events logged. *)
module Loop (M : sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val fail : exn -> 'a t
end) : sig
  type 'a outcome = Done of 'a | Failed of error * Retry.verdict | Redirect of int * http_request

  val run :
    ?cache:Cache.t ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    log:(Log.event -> unit) option ->
    retry:Retry.t ->
    rules:Retry.rules ->
    idempotent:bool ->
    on_retry:(attempt:int -> delay:float -> error -> unit) ->
    follow:bool ->
    credentials:string list ->
    now:(unit -> float) ->
    sleep:(float -> unit M.t) ->
    pace:(meth:string -> (unit -> 'a outcome M.t) -> 'a outcome M.t) ->
    http_request ->
    (attempt:int ->
    response:(status:int -> headers:(string * string) list -> unit) ->
    received:(status:int -> headers:(string * string) list -> string -> int * (string * string) list * string) ->
    redirect:(status:int -> headers:(string * string) list -> http_request option) ->
    http_request ->
    'a outcome M.t) ->
    'a M.t
end

(* The Content-Type of a runner's upload: [content_type], else the
   operation's raw body's, else [application/octet-stream]. Raises
   [Invalid_argument] if it contains CR, LF or NUL. *)
val upload_content_type : ?content_type:string -> 'a op -> string
