(** What code generated from OpenAPI specifications needs, whatever the
    API.

    The generator, openapi-gen, turns each operation of a specification
    into a function that returns an {!op}: a description of the HTTP
    request and of how to decode its response. These functions perform no
    I/O. A {b runner} sends the operation: [Openapi_lwt], [Openapi_eio] or
    [Openapi_async].
    {{:https://github.com/ocaml-sdks/openapi-gen/blob/0.1.0/doc/generator.md}The
    generator} describes the generated code, and
    {{:https://github.com/ocaml-sdks/openapi-gen/blob/0.1.0/doc/runners.md}Running
    operations} the runners.

    This module holds what generated code uses: operations, the encoding
    of paths and queries, request bodies, pages of paginated lists, codecs
    for unions and lenient decoding, merge patches, formats such as dates,
    64-bit integers and base64, and server-sent events. What the runners
    share, from errors to retries and logs, is in {!Openapi_runner}, in the
    library [openapi-runtime.runner]. An SDK's runtime can include this
    module for its generated code, and define errors of its own without
    shadowing any. *)

(** Maps with string keys, for JSON objects used as maps. *)
module String_map :
  Map.S with type key = string and type 'a t = 'a Map.Make(String).t

type meth = [ `GET | `POST | `PUT | `PATCH | `DELETE ]
(** The methods of operations. *)

(** {1 Operations} *)

(** [multipart/form-data] bodies (RFC 7578), which carry files and form
    fields. *)
module Multipart : sig
  type file = {
    filename : string option;
        (** The [filename] of the part's [Content-Disposition]. *)
    content_type : string option;  (** The part's [Content-Type]. *)
    data : string;  (** The contents, as bytes. *)
  }
  (** The contents of a part. A text field is a [file] without a filename
      or a content type. *)

  val file : ?filename:string -> ?content_type:string -> string -> file
  (** [file data] is the contents of a part, with an optional filename and
      content type. *)

  type part = string * file
  (** A part: its name and its contents. *)

  val text : string -> string -> part
  (** [text name value] is a text field. *)

  val json : string -> 'a Jsont.t -> 'a -> part
  (** [json name codec v] is the part [name], which holds [v] as JSON,
      with the content type [application/json]. Raises [Invalid_argument]
      if [v] cannot be encoded. *)

  val by_filename : string -> file -> part
  (** [by_filename name f] is a part named by [f]'s filename, or by [name]
      if [f] has none. *)

  val encode : part list -> string * string
  (** [encode parts] is the [Content-Type] of the body, with its boundary,
      and the body. The boundary is random, and occurs in no part. In names
      and filenames, double quotes, CR and LF are percent-encoded, as
      browsers do. Raises [Invalid_argument] if a part's content type
      contains CR, LF or NUL. *)
end

(** A request body. *)
type body =
  | Json_body : 'a Jsont.t * 'a -> body  (** A JSON value, with its codec. *)
  | Raw_body of { content_type : string; data : string }
      (** Any other body, as bytes, with its content type, such as
          [application/octet-stream]. *)
  | Multipart_body of Multipart.part list  (** A [multipart/form-data] body. *)
  | Form_body of (string * string) list
      (** An [application/x-www-form-urlencoded] body: names and values,
          before encoding. *)

type raw = { status : int; headers : (string * string) list; body : string }
(** A whole HTTP response, with header names in lowercase. *)

type page_info = {
  page : int option;  (** The page's number. *)
  per_page : int option;  (** The number of items on a full page. *)
  count : int option;  (** The number of items on this page. *)
  total_count : int option;  (** The number of items in the list. *)
  total_pages : int option;  (** The number of pages. *)
  cursor : string option;
      (** The cursor of the next page, if the response gives one. *)
  raw : Jsont.json;
      (** The JSON value that the page's information comes from: the
          whole response, or for an API that wraps its responses in an
          envelope, the envelope's member that describes pages, such as
          Cloudflare's [result_info]. *)
}
(** What a page says about its list. A field is [None] when the response
    does not say. *)

type 'a page = { items : 'a list; info : page_info option }
(** One page of a paginated list: its items, and what it says about the
    list. *)

(** How to decode the response of an operation. *)
type 'a response =
  | Json : 'a Jsont.t -> 'a response
      (** The whole body, decoded with the codec. For an API that wraps its
          responses in an envelope, the codec reads the result inside, as
          [Cloudflare_runtime.result_jsont] does. *)
  | Text : string response  (** A body that is not JSON, as bytes. *)
  | Empty : unit response  (** No result: the body is ignored. *)
  | Exists : bool response
      (** [true] for a 2xx status and [false] for a 404, whose body is
          ignored: GitHub's operations that check something answer 204
          for yes and 404 for no. *)
  | Raw : raw response
      (** The response itself, for a 2xx or 3xx status. Generated
          operations that only answer with a redirect, such as a
          download's [Location], return it. To get the headers of another
          operation's response, replace its [response] with [Raw]. *)
  | Link_page : 'a Jsont.t * string option -> 'a page response
      (** [Link_page (item, member)] is a list whose next page is given by
          the [Link] header, as GitHub's: the URL with [rel="next"]. The
          body is an array of items or, with [member], an object that holds
          them in that member, maybe with a [total_count]. The next page's
          request has the query of the [Link] URL, which [info.cursor]
          holds, and [info.raw] is the body. *)

type paging = {
  cursor_param : string option;
      (** The query parameter that takes a cursor, such as [cursor] or [page_token]. *)
  page_param : string option;
      (** The query parameter that takes a page number. *)
  offset_param : string option;
      (** The query parameter that takes an offset. *)
  backward : (string * string) option;
      (** [Some (param, member)] says that a request with [param] in its
          query pages backward, and that the next page's request sets
          [param] to the response's [member]. Anthropic's API pages
          backward with [before_id] and [first_id]. *)
}
(** How the pages of a paginated list are selected, with query parameters
    ({!next_page}). A generated operation says which parameters it takes,
    and takes none when its pages are selected in the request body. *)

val default_paging : paging
(** A cursor in [cursor], and a page number in [page]. *)

type 'a op = {
  meth : meth;
  base_url : string option;
      (** The URL that the path is relative to, for APIs whose operations
          are not all on one host, such as Google's, which have one root
          URL per API. [None] stands for the API's base URL
          ({!Openapi_runner.API.base_url}). A base URL given to a runner or
          a client, such as an emulator's, overrides it
          ({!request_base_url}). *)
  path : string;  (** The absolute path, percent-encoded already. *)
  query : (string * string) list;  (** The query parameters, before encoding. *)
  headers : (string * string) list;
      (** Request headers, such as header parameters. *)
  body : body option;
  response : 'a response;  (** How to decode the response. *)
  paging : paging;  (** How to select the pages of a paginated list. *)
  idempotent : bool option;
      (** Whether the request may be sent again after a failure that may
          have been performed, such as a 5xx, a 408 or a network error.
          [None] leaves it to the default, by method and API
          ({!Openapi_runner.Retry.prepare}). Generated operations leave it
          [None], and code can say that a [POST] is safe to repeat, such as
          a search. *)
  mutation : bool option;
      (** Whether the request changes something on the server, for pacing
          ({!Openapi_runner.Pacing}), which spaces mutations. [None] leaves
          it to the method: any method but [GET], [HEAD] and [OPTIONS] is a
          mutation. Generated operations leave it [None]. A GraphQL query,
          sent with [POST], sets it to [Some false]. *)
  secret : bool;
      (** Whether the request's and the response's bodies hold secrets, as
          an OAuth token request's do: its client secret or refresh token,
          and the tokens in its response. The runners then leave these
          bodies out of their log events ({!Openapi_runner.Log}), so that
          not even a logger that prints bodies sees them. Generated
          operations leave it [false]. *)
}
(** An operation: a request that returns a value of type ['a] on
    success. Make one with {!make}, or from another one with
    [{ op with ... }], rather than with a record of all its fields: later
    versions may add fields. *)

val make :
  meth:meth ->
  ?base_url:string ->
  path:string ->
  ?query:(string * string) list ->
  ?headers:(string * string) list ->
  ?body:body ->
  ?paging:paging ->
  ?idempotent:bool ->
  ?mutation:bool ->
  ?secret:bool ->
  response:'a response ->
  unit ->
  'a op
(** [make ~meth ~path ~response ()] is an operation. [paging] defaults to
    {!default_paging}, and [secret] to [false]. *)

val request_base_url :
  ?override:string -> default:string option -> 'a op -> string option
(** [request_base_url ~override ~default op] is the base URL of the request
    of [op]: [override], given to the runner or the client; else the
    operation's own; else [default], the API's. *)

(** {1 Paths and queries} *)

val path_segment : string -> string
(** [path_segment s] percent-encodes a path parameter, as one segment of
    the path.

    Raises [Invalid_argument] if [s] is ["."] or [".."], which would make
    the request name another resource: [DELETE /b/my-bucket/o/..] would be
    sent as [DELETE /b/my-bucket/]. *)

val path_reserved : string -> string
(** [path_reserved s] percent-encodes a path parameter that may span
    several segments, such as Google's resource names,
    [projects/p/topics/t]. It keeps slashes and the characters that a path
    segment may hold: letters, digits, [-._~], [!$&'()*+,;=], [:] and [@].
    It encodes everything else, [%] included, so a value is never taken as
    encoded already. This is not RFC 6570's reserved expansion, [{+name}],
    which also keeps [?], [#], brackets and [%XX] triplets.

    Raises [Invalid_argument] if a segment of [s] is ["."] or [".."], as
    {!path_segment} does, so that [../../tenant-b/secrets/s] cannot climb
    out of its place in the path. *)

val path_strict : string -> string
(** [path_strict s] percent-encodes a path parameter that may span several
    segments, as {!path_reserved} does, but keeps only slashes, letters,
    digits and [-._~]: [a+b:c] becomes [a%2Bb%3Ac]. It is for an API that
    reads some of the characters that {!path_reserved} keeps its own way,
    such as Firestore, which takes [+] for a space and a final [:verb] for
    a method. A profile chooses it with [Profile.path_encoder].

    Raises [Invalid_argument] if a segment of [s] is ["."] or [".."], as
    {!path_reserved} does. *)

(** Query parameters, as generated code encodes them. *)
module Query : sig
  val opt : string -> ('a -> string) -> 'a option -> (string * string) list
  (** [opt name f x] is the parameter [name] with the value [f v] when [x]
      is [Some v], and nothing otherwise. *)

  val list : string -> ('a -> string) -> 'a list -> (string * string) list
  (** [list name f l] is one parameter [name] for each element of [l]. *)

  val opt_list :
    string -> ('a -> string) -> 'a list option -> (string * string) list

  val csv : string -> ('a -> string) -> 'a list -> (string * string) list
  (** [csv name f l] is one parameter [name] whose value is the elements of
      [l], separated by commas, or nothing when [l] is empty. *)

  val opt_csv :
    string -> ('a -> string) -> 'a list option -> (string * string) list

  val float : float -> string
  (** A number as text: without a fraction when it is an integer, else
      with 17 significant digits. *)

  val json : 'a Jsont.t -> 'a -> string
  (** [json codec v] is [v] as compact JSON text. Raises
      [Invalid_argument] if [v] cannot be encoded. *)

  val deep : string -> 'a Jsont.t -> 'a -> (string * string) list
  (** [deep name codec v] encodes [v] in the [deepObject] style: [a[k]=x]
      for each member [k] of an object, [a[0]=x], [a[1]=y] and so on for an
      array, recursively, where [a] is [name]. A scalar is [a=x], and
      [null] is an empty value. Raises [Invalid_argument] if [v] cannot be
      encoded. *)

  val opt_deep : string -> 'a Jsont.t -> 'a option -> (string * string) list
end

(** {1 Paginated lists} *)

val list_page_jsont :
  items:string ->
  next:string ->
  ?next_in:string list ->
  ?more:string ->
  ?in_last_item:bool ->
  ?url_param:string ->
  'a Jsont.t ->
  'a page Jsont.t
(** [list_page_jsont ~items ~next item] is the codec of a page of a
    paginated list without an envelope. The items are in the member
    [items], and the cursor of the next page is in the member [next], as in
    [{data, next_page}]. With [more], there is no next page when that
    member is [false], as in [{data, has_more, first_id, last_id}]. A
    cursor is a string, or an integer such as a page number.

    With [in_last_item], [next] is a member of the last item. Stripe's
    lists are [{data, has_more}], and the next page starts after the last
    item's [id].

    With [next_in], [next] is a member of the object that these members
    lead to, from the page, or with [in_last_item] from the last item.
    Hetzner's lists are [{servers, meta}], and the next page's number is
    [meta.pagination.next_page]: [~next_in:["meta"; "pagination"]].

    With [~items:""], the page is the array of items, and the list ends
    with an empty page. Discord's lists of a guild's members are arrays
    whose next page starts after the last member's [user.id]:
    [~items:"" ~in_last_item:true ~next_in:["user"] ~next:"id"].

    With [url_param], [next] is the URL of the next page, and the cursor
    is the value of its query parameter [url_param]. Stripe's v2 lists are
    [{data, next_page_url}], whose URL has a [page] parameter and the
    request's other ones.

    The operation's [paging.cursor_param] takes the cursor, and
    [info.raw] is the whole response. *)

val next_page : 'a page op -> 'a page -> 'a page op option
(** [next_page op p] is the request for the page after [p], where [op] is
    the request that returned [p], or [None] if [p] is the last page.
    - For a [Link_page] response, the next request has the query of the
      [Link] header's URL.
    - When [op] pages backward ([paging.backward]) and [p] says there are
      more pages, the next request asks for those before the page's first
      item.
    - Otherwise, [next_page] uses what [p] says and what [op] takes
      ([op.paging]), in this order: the next cursor; the next page number,
      while the totals say there are more pages, or without totals, while
      pages are full; the next offset, while it is below the response's
      [total].

    The next request may be one already sent, if the server gives back a
    cursor or page number it was sent, or one of an earlier page:
    {!Openapi_runner.follow_page}, which the runners' [fold_pages], [all]
    and [items] use, makes that an error, rather than loop forever.

    Raises [Invalid_argument] if [p] says there are more pages but [op]
    cannot select them with its query, as a search paginated in its request
    body. The runners' [all] then fails, rather than stop early or repeat
    the page. *)

(** {1 Untagged unions}

    Generated code decodes a [oneOf] or [anyOf] schema without a tag with
    this module. The kind of the JSON value, and for an object its member
    names, rank the candidates, which are tried in order until one
    decodes. *)

(** Decoding unions without a tag. *)
module Untagged : sig
  (** The values a candidate decodes. *)
  type kind =
    | Object of string list * string list
        (** An object, with its known member names and its required member
            names. *)
    | Any_object
    | String
    | Enum of string list
        (** A string among these values only. Generated enums accept any
            string, with their [Other] case. *)
    | Number
    | Integer  (** A number without a fraction. *)
    | Bool
    | Array
    | Any  (** Any value. *)

  type 'a case
  (** A candidate of a union of type ['a]. *)

  val case : kind -> 'b Jsont.t -> ('b -> 'a) -> 'a case
  (** [case kind codec f] is a candidate for values of this kind, decoded
      with [codec], then mapped with [f]. *)

  val decode : other:(Jsont.json -> 'a) -> 'a case list -> Jsont.json -> 'a
  (** [decode ~other cases j] decodes [j] with the first candidate that
      succeeds, or with [other] when none does.

      For an object, the candidates whose required members are all present
      and that know every member come first. Then come those whose
      required members are all present, then [Any_object], then the
      others. Within these groups, those that know more members come
      first. For a string or a number, [Enum] and [Integer] come before
      [String] and [Number]. [Any] comes after them, except before object
      candidates that know none of the members. *)

  val encode : 'b Jsont.t -> 'b -> Jsont.json
  (** [encode codec v] is [v] as JSON. Raises [Invalid_argument] if [v]
      cannot be encoded. *)
end

(** {1 Tagged unions}

    Generated code uses this module so that an object whose tag is unknown
    keeps its tag: [Other j] holds the whole object, tag member included,
    and encodes back to it. *)

(** Tagged unions whose unknown tags are kept. *)
module Tagged : sig
  type t
  (** A tagged union. *)

  val create : name:string -> t
  (** [create ~name] is a union whose tag member is [name]. *)

  val tag_jsont : t -> string Jsont.t
  (** The codec of the tag member. *)

  val opt_tag_jsont : t -> known:string list -> string option Jsont.t
  (** [opt_tag_jsont t ~known] decodes a known tag value [s] to [Some s],
      and an unknown one to [None], which it records so that {!other} can
      put the tag member back. *)

  val known : t -> unit
  (** Called by the decoder of a known case, with {!tag_jsont}: drops the
      recorded tag. *)

  val other : t -> Jsont.json -> Jsont.json
  (** Called by the decoder of the [Other] case: the members, with the tag
      member put back. *)

  val encode_other : t -> Jsont.json -> Jsont.json
  (** Called by the encoder of [Other j]: [j] without its tag member, which
      {!tag_jsont} or {!opt_tag_jsont} encodes. *)

  val protect : (unit -> 'a) -> 'a
  (** [protect f] runs [f], a decode or an encode, and drops the tags it
      recorded when it returns or raises, so that a failed decode or
      encode leaves none behind. Generated codecs are built when first
      used: when [f] raises [Lazy.Undefined] because another domain or
      thread is building one of them, [protect] runs [f] again once that
      build is over. *)

  (** {2 Unions of whole objects}

      A union whose alternatives have no member in common but the tag is a
      variant whose cases hold the whole objects: a case is decoded from
      the object with its own codec, tag member included, and encoded with
      the tag member that the case says. *)

  val union :
    kind:string ->
    tag:string ->
    dec:(string option -> Jsont.json -> 'a) ->
    enc:('a -> Jsont.json) ->
    'a Jsont.t
  (** [union ~kind ~tag ~dec ~enc] decodes a JSON object [j] to
      [dec (Some t) j], [t] being the value of its member [tag], which
      must be a string, and encodes [v] to the object [enc v]. *)

  val case : 'a Jsont.t -> Jsont.json -> 'a
  (** [case codec j] decodes [j] with [codec], for [union]'s [dec]. Raises
      [Jsont.Error] if it cannot. *)

  val encode_case : tag:string -> string -> 'a Jsont.t -> 'a -> Jsont.json
  (** [encode_case ~tag value codec v] is [v] encoded with [codec], its
      member [tag] set to [value], first. *)

  val tag_only : tag:string -> string -> Jsont.json
  (** [tag_only ~tag value] is the object whose only member is [tag], set
      to [value]: a case without members of its own. *)
end

(** {1 Lenient decoding} *)

val lenient : 'a -> 'a Jsont.t -> 'a Jsont.t
(** [lenient zero codec] decodes as [codec] does, except that [null]
    decodes as [zero]. Generated code uses it for members that the
    specification marks as required and not nullable, but that the API
    sometimes sends as [null]. Encoding is unchanged. *)

val decode_json : 'a Jsont.t -> string -> ('a, string) result
(** [decode_json codec s] decodes the JSON text [s], with an error message
    on one line, for people, such as ["Expected string but found number
    (at .notes[2].title)"]. *)

val json_error : Jsont.Error.t -> string
(** The message that {!decode_json} gives for a jsont error, which the
    runtime's other errors use too.

    The runtime's messages are plain text, the same in a terminal, a log
    file or a test's output. jsont's own messages are not: it adds ANSI
    escapes, for colours, when [TERM] is set and [NO_COLOR] is not, and
    under js_of_ocaml. *)

val plain : string -> string
(** [plain s] is [s] without ANSI escapes, such as a message of jsont. *)

val nullable : 'a Jsont.t -> 'a option option Jsont.t
(** [nullable codec] is the codec of an optional member that may be
    [null], in a type sent in requests. [Some (Some v)] is a value,
    [Some None] is [null], and [None] leaves the member out, with
    [~dec_absent:None] and [~enc_omit:Option.is_none]. *)

val default_value : 'a Jsont.t -> string -> 'a option
(** [default_value codec json] is the specification's default of a
    required member, the JSON text [json] decoded with [codec], or [None]
    if it does not decode. Generated code uses it for members whose
    default is an object, such as Anthropic's [caller]
    ([{"type": "direct"}]): absent, they decode to it. *)

val default_exn : 'a Jsont.t -> string -> 'a
(** [default_exn codec json] is {!default_value}'s value, the default of
    an argument of [make]. It raises [Invalid_argument] if [json] does not
    decode, an error of the specification. *)

(** {1 Merge patches}

    A {b JSON merge patch} (RFC 7396) lists only the members to change. A
    member left out stays as it is, and a [null] member is removed.
    Objects, nested objects and maps included, are merged member by member,
    and anything else, arrays included, is replaced. The bodies of the
    operations that a profile selects ([Profile.merge_patch]) are merge
    patches. The [patch] constructors and [patch_of] functions, generated
    in the modules of the records that these bodies reach, call this
    module: see
    {{:https://github.com/ocaml-sdks/openapi-gen/blob/0.1.0/doc/generator.md#merge-patches}Merge
    patches}. *)

(** JSON merge patches: built member by member, or from two values. *)
module Patch : sig
  type member
  (** A member of a patch: left out, [null], or a value. *)

  val value : string -> 'a Jsont.t -> 'a option option -> member
  (** [value name codec x] is the member [name]: left out if [x] is [None],
      [null] if [Some None], and [v] encoded with [codec] if
      [Some (Some v)]. Raises [Invalid_argument] if [v] cannot be
      encoded. *)

  val map :
    string -> 'a Jsont.t -> 'a option String_map.t option option -> member
  (** [map name codec x] is the member [name] for a map, as {!value}. In a
      map [Some (Some m)], each entry is set by [Some v], or removed by
      [None], sent as [null]. The other entries stay as they are. *)

  val make : member list -> Jsont.json
  (** [make members] is the JSON object of the members not left out, in
      order. *)

  val diff :
    ?omit:string list list -> 'a Jsont.t -> ?before:'a -> 'a -> Jsont.json
  (** [diff codec ~before after] is the merge patch that turns [before]
      into [after], both encoded with [codec]. A member equal in both is
      left out, where [Jsont.Json.equal] compares numbers as floats. A
      member that [after] lacks is [null]. Two objects, nested objects and
      maps included, are compared member by member. Anything else, arrays
      included, is [after]'s value. Without [before], the patch is [after]
      encoded: it sets what [after] has, and leaves the rest as it is.

      [omit] lists members to leave out whatever their values, each as a
      path of member names. An object that this leaves empty is left out
      too. The generated [patch_of] functions omit the schema's read-only
      members, which [patch] leaves out as well.

      Raises [Invalid_argument] if a value cannot be encoded, or does not
      encode to an object. *)
end

(** {1 Formats}

    Codecs for scalars that JSON carries as strings: OpenAPI's [byte]
    format, and 64-bit integers as protobuf's JSON mapping writes them,
    which Google's APIs use. Profiles map formats to them
    ([Profile.formats]). *)

val int64_string : int64 Jsont.t
(** An [int64], written as a JSON string. Decoding also takes a number. *)

val uint64_string : int64 Jsont.t
(** An unsigned 64-bit integer held in an [int64], written as an unsigned
    decimal string. Values above [Int64.max_int] are negative. Decoding
    also takes a number. *)

val uint64_to_string : int64 -> string
(** The unsigned decimal form of a {!uint64_string} value. *)

val base64 : string Jsont.t
(** Bytes, written in base64 with the standard alphabet and padding.
    Decoding takes the standard or the URL-safe alphabet, with or without
    padding, and skips line breaks. It fails on any other character, such
    as a space, on a last group of a single character, on [=] before the
    end or more than two of them, and on padding that does not complete
    the last group. *)

val base64_encode : string -> string
(** Bytes in base64, with the standard alphabet and padding. *)

(** {1 Dates and times}

    OpenAPI's [date-time] and [date] formats, as Ptime values. They are
    RFC 3339 strings in JSON, and the same strings in parameters and form
    fields. Profiles map formats to them ([Profile.formats]). Members of
    these types have no zero value, so required ones are options too,
    decoded with {!optional}. *)

val date_time : Ptime.t Jsont.t
(** An RFC 3339 date-time, such as [2026-12-02T10:15:40.5+01:00].

    Decoding takes any UTC offset, [-00:00] included, and any number of
    fractional digits, kept to the picosecond. It accepts [t], [z] and a
    space as well. A date-time without an offset, such as
    [2021-03-09T00:58:59.045655], is read as UTC. A JSON number is a time
    in seconds since 1970, as GitHub's webhooks send some. A malformed
    value fails decoding, with a message that names it.

    Encoding writes UTC with [Z], and the fractional digits needed, at
    most 9, finer ones being truncated: [2026-12-02T09:15:40.5Z]. *)

val date_time_of_string : string -> (Ptime.t, string) result
(** The value of a date-time string, as {!date_time} decodes it. *)

val date_time_to_string : Ptime.t -> string
(** The string of a date-time, as {!date_time} encodes it, for
    parameters. *)

val date : Ptime.date Jsont.t
(** An RFC 3339 full date, [YYYY-MM-DD], such as [2026-12-02], which must
    be a valid date. *)

val date_of_string : string -> (Ptime.date, string) result
(** The value of a date string, as {!date} decodes it. *)

val date_to_string : Ptime.date -> string
(** The string of a date, as {!date} encodes it. *)

val optional : 'a Jsont.t -> 'a option Jsont.t
(** [optional codec] is the codec of an optional member whose type JSON
    carries as a string, such as {!date_time} or {!date}, with
    [~dec_absent:None] and [~enc_omit:Option.is_none]. [null] and [""]
    decode to [None]. Any other value decodes with [codec], and fails if it
    does not, so that a malformed value is not taken for a missing one. *)

(** {1 Integers}

    OpenAPI's [integer] is an OCaml [int], which holds 63 bits natively,
    but 32 with js_of_ocaml and 31 with wasm_of_ocaml. Formats whose values
    may not fit have other types. The formats [int64] and [uint64], and an
    integer whose [maximum] is beyond 2{^30}, give an [int64], read with
    {!int64}. Profiles map the format [uint32] to {!Uint32.t}, and Unix
    times, Stripe's format [unix-time], to Ptime values with {!unix_time}
    ([Profile.formats]). *)

val int64 : int64 Jsont.t
(** A JSON number, or a decimal string, as some APIs send 64-bit integers.

    A number with a fraction, such as [1.5], fails decoding, as with
    {!int64_string}, {!uint64_string} and {!Uint32.jsont}, while
    {!unix_time} keeps fractions. Beyond 2{^53}, a JSON number is not
    exact, since jsont reads numbers as floats: it decodes to the nearest
    float's value rather than failing.

    Encoding writes a JSON number, or a decimal string beyond 2{^53}, as
    [Jsont.int64] does. *)

(** Unsigned 32-bit integers, OpenAPI's [uint32], held in [int64]s:
    [(x :> int64)] is the [int64]. *)
module Uint32 : sig
  type t = private int64

  val of_int64 : int64 -> t option
  (** [None] outside \[0;2{^32}-1\]. *)

  val of_int64_exn : int64 -> t
  (** Raises [Invalid_argument] outside \[0;2{^32}-1\]. *)

  val of_int : int -> t option
  (** [None] outside \[0;2{^32}-1\]. *)

  val of_int_exn : int -> t
  (** Raises [Invalid_argument] outside \[0;2{^32}-1\]. For literals,
      such as [Uint32.of_int_exn 3]. *)

  val to_int64 : t -> int64

  val to_string : t -> string
  (** In decimal, for parameters. *)

  val of_string : string -> t option
  (** A decimal integer, with an optional sign, in range; [None]
      otherwise. *)

  val zero : t
  val compare : t -> t -> int
  val equal : t -> t -> bool
  val pp : Format.formatter -> t -> unit

  val jsont : t Jsont.t
  (** A JSON number, or a decimal string, in \[0;2{^32}-1\]. A value out
      of range fails decoding, with a message that names it. *)
end

val unix_time : Ptime.t Jsont.t
(** A Unix time: seconds since 1970-01-01T00:00:00Z, as a JSON number, or
    leniently as a decimal string. Decoding keeps fractions of a second,
    and encoding drops them, rounding down, to write a JSON integer. *)

val unix_time_of_string : string -> (Ptime.t, string) result
(** A Unix time from a decimal integer. *)

val unix_time_to_string : Ptime.t -> string
(** A Unix time in decimal seconds, for parameters. *)

(** {1 Hashes and signatures} *)

(** SHA-256 and HMAC-SHA256, in OCaml, so that they work the same natively
    and in JavaScript or WebAssembly: to check the signature of a webhook,
    or to sign a URL. *)
module Sha256 : sig
  val digest : string -> string
  (** [digest s] is the SHA-256 of [s] (FIPS 180-4): 32 bytes. *)

  val hmac : key:string -> string -> string
  (** [hmac ~key s] is the HMAC-SHA256 of [s] with [key] (RFC 2104): 32
      bytes. *)

  val to_hex : string -> string
  (** [to_hex d] is [d] in lowercase hexadecimal, as signatures are often
      written: [to_hex (hmac ~key s)]. *)

  val equal : string -> string -> bool
  (** [equal a b] compares [a] and [b] in a time that depends only on their
      lengths, not on where they first differ: compare a signature that a
      request carries with the expected one with [equal], so that the time
      taken does not tell an attacker how much of a forged one is right. *)
end

(** Webhooks signed as the
    {{:https://www.standardwebhooks.com}Standard Webhooks} specification
    says, as Svix signs them, for Resend, OpenAI and others.

    Each delivery carries three headers: [webhook-id], the delivery's ID,
    the same when it is sent again; [webhook-timestamp], when it was sent,
    in seconds since the epoch; and [webhook-signature], the HMAC-SHA256 of
    [id.timestamp.body], keyed by the webhook's signing secret, in base64
    after [v1,]. Svix names them [svix-id], [svix-timestamp] and
    [svix-signature]: either names are read. The signing secret is
    [whsec_] followed by the key in base64. *)
module Standard_webhooks : sig
  type error =
    [ `Missing_header of string
      (** No such header (named as Standard Webhooks names it). *)
    | `Bad_secret  (** The secret is not [whsec_] and base64. *)
    | `Bad_signature
      (** None of the signatures is that of the body with the secret. *)
    | `Stale of float
      (** It was sent this many seconds before [now], or after if negative:
          maybe a delivery replayed by someone else. *)
    ]

  val verify :
    ?previous_secret:string ->
    ?tolerance:float ->
    now:float ->
    secret:string ->
    headers:(string * string) list ->
    string ->
    (string * float, [> error ]) result
  (** [verify ~now ~secret ~headers body] is the delivery's ID and time,
      if one of its signatures is that of [body] with [secret] and it was
      sent within [tolerance] seconds of [now] (300 by default). [now] is
      the time in seconds since the epoch, such as [Unix.gettimeofday ()].
      While a new secret replaces [secret], [previous_secret] is accepted
      too. Check [body] as received, before anything reads or reformats
      it. Header names are matched in any case. *)

  val sign : secret:string -> id:string -> timestamp:float -> string -> string
  (** [sign ~secret ~id ~timestamp body] is the value of
      [webhook-signature] for [body]: [v1,] and the signature in base64, to
      test a server. Raises [Invalid_argument] if [secret] is not a signing
      secret. *)

  val pp_error : Format.formatter -> [< error ] -> unit
end

(** {1 Server-sent events} *)

(** Streamed responses of type [text/event-stream], cut into events. Read
    the body in chunks, such as with a runner's [download], and feed them
    to a parser. *)
module Sse : sig
  type event = {
    event : string option;  (** The [event:] field, if any. *)
    data : string;  (** The [data:] lines, joined with newlines. *)
    id : string option;  (** The last [id:] field, if any. *)
  }
  (** An event. *)

  type parser
  (** The state of a stream being cut into events. *)

  val parser : unit -> parser
  (** A parser at the start of a stream. *)

  val feed : parser -> string -> event list
  (** [feed p chunk] is the events that [chunk] completes. Lines may end
      with LF, CRLF or CR, and chunks may split anything. Comments, which
      are lines that start with [:], and events without data are dropped,
      and so is a byte order mark at the start of the stream. *)

  val finish : parser -> event list
  (** [finish p] is the last event, when the stream ends without a blank
      line. *)

  val pending : parser -> int
  (** [pending p] is about the size in bytes of what [p] holds of the
      event in progress: its data, and the line not yet ended. It bounds
      the memory that a stream that never ends its event takes. *)

  val decode : 'a Jsont.t -> event -> ('a, string) result
  (** [decode codec e] decodes the data of [e] as JSON, with error messages
      on one line, as {!decode_json}. *)
end

(** {1 Retries} *)

val with_idempotent : bool -> 'a op -> 'a op
(** [with_idempotent b op] is [op], said to be idempotent or not: whether
    its request may be sent again after a failure that may have been
    performed, such as a 5xx, a 408 or a network error. It replaces the
    default, by method and API ({!Openapi_runner.Retry.prepare}): a search
    sent with [POST], for example, is safe to repeat. *)

(** {1 Per-call headers} *)

val add_headers : (string * string) list -> 'a op -> 'a op
(** [add_headers hs op] is [op] with the headers [hs], such as those
    that a runner's [Client.with_] gives, which replace the operation's
    headers of the same names, in any case. Such an [Authorization] thus
    replaces the client's credentials, and such an [Accept] the API's
    default one.
    {!Openapi_runner.to_http} lists the precedence of all the headers of a
    request. *)

(** {1 Locks} *)

type lock
(** A lock for state shared between domains, such as the response cache of
    [Openapi_runner.Cache.lru]. It is a mutex on OCaml 5. On OCaml 4.14,
    which has a single domain, it does nothing, and does not protect
    against threads. *)

val lock : unit -> lock
(** A new lock. *)

val locked : lock -> (unit -> 'a) -> 'a
(** [locked l f] runs [f] holding [l], which is released when [f] returns
    or raises. A lock is not reentrant: [f] must not take [l] again. *)

(**/**)

(* For Openapi_runner and SDKs' runtimes (Cloudflare_runtime). *)

val rng : unit -> Random.State.t
(* The random state of the calling domain (of the program, on OCaml 4.14),
   seeded on first use. *)

val check_header_value : what:string -> string -> unit
val check_header_name : what:string -> string -> unit

val set_query :
  string -> string -> (string * string) list -> (string * string) list

val pct_decode : string -> string
