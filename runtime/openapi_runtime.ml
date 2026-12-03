module String_map = Map.Make (String)

type meth = [ `GET | `POST | `PUT | `PATCH | `DELETE ]

(* Seeded on first use, in each domain: Workers forbid generating random
   values at global scope (module initialisation). *)
let rng = Domain.DLS.new_key (fun () -> Random.State.make_self_init ())

let check_header_value ~what v =
  String.iter
    (function
      | '\r' | '\n' | '\000' -> invalid_arg (what ^ ": header value contains CR, LF or NUL")
      | _ -> ())
    v

let check_header_name ~what k =
  if k = "" then invalid_arg (what ^ ": empty header name");
  String.iter
    (fun c ->
      let code = Char.code c in
      if code <= 32 || code >= 127 || c = ':' then
        invalid_arg (Printf.sprintf "%s: invalid character in header name %S" what k))
    k

module Tagged = struct
  type t = { name : string }

  (* Shared per-domain tag stack: nested tagged unions decode/encode in
     strict LIFO order, and a single domain-local stack lets [protect]
     restore depth on any error without knowing which unions ran. *)
  let tags : string Stack.t Domain.DLS.key = Domain.DLS.new_key Stack.create

  let create ~name = { name }
  let push s = Stack.push s (Domain.DLS.get tags)
  let pop () = Option.value ~default:"" (Stack.pop_opt (Domain.DLS.get tags))

  let protect f =
    let st = Domain.DLS.get tags in
    let depth = Stack.length st in
    Fun.protect
      ~finally:(fun () ->
        while Stack.length st > depth do
          ignore (Stack.pop_opt st)
        done)
      f

  let tag_jsont _t =
    Jsont.map ~kind:"tag"
      ~dec:(fun s ->
        push s;
        s)
      ~enc:(fun s -> if s = "" then pop () else s)
      Jsont.string

  let opt_tag_jsont _t ~known =
    Jsont.map ~kind:"tag"
      ~dec:(fun s ->
        if List.mem s known then Some s
        else begin
          push s;
          None
        end)
      ~enc:(function Some s -> s | None -> pop ())
      Jsont.string

  let known _t = ignore (pop ())

  let other t (j : Jsont.json) =
    let tag = pop () in
    match j with
    | Jsont.Object (mems, meta) ->
        Jsont.Object (((t.name, Jsont.Meta.none), Jsont.Json.string tag) :: mems, meta)
    | j -> j

  let encode_other t (j : Jsont.json) =
    match j with
    | Jsont.Object (mems, meta) ->
        let tag, rest = List.partition (fun ((n, _), _) -> n = t.name) mems in
        (match tag with (_, Jsont.String (s, _)) :: _ -> push s | _ -> push "");
        Jsont.Object (rest, meta)
    | j ->
        push "";
        j
end

module Multipart = struct
  type file = { filename : string option; content_type : string option; data : string }

  let file ?filename ?content_type data = { filename; content_type; data }

  type part = string * file

  let text name data = (name, { filename = None; content_type = None; data })

  let json name t v =
    match Tagged.protect (fun () -> Jsont_bytesrw.encode_string t v) with
    | Ok data -> (name, { filename = None; content_type = Some "application/json"; data })
    | Error e -> invalid_arg ("Openapi_runtime.Multipart.json: " ^ e)

  let by_filename name f = ((match f.filename with Some n -> n | None -> name), f)

  let contains ~sub s =
    let n = String.length sub and m = String.length s in
    let rec matches i j = j = n || (s.[i + j] = sub.[j] && matches i (j + 1)) in
    let rec at i = i + n <= m && (matches i 0 || at (i + 1)) in
    at 0

  (* Names and filenames are quoted strings: escape quotes and line breaks
     as browsers do. *)
  let quote s =
    let b = Buffer.create (String.length s + 2) in
    Buffer.add_char b '"';
    String.iter
      (function
        | '"' -> Buffer.add_string b "%22"
        | '\r' -> Buffer.add_string b "%0D"
        | '\n' -> Buffer.add_string b "%0A"
        | c -> Buffer.add_char b c)
      s;
    Buffer.add_char b '"';
    Buffer.contents b

  (* Random 128-bit boundary, verified not to occur in any part. *)
  let boundary parts =
    let occurs b =
      let has = contains ~sub:b in
      List.exists
        (fun (name, f) ->
          has name || has f.data
          || Option.fold ~none:false ~some:has f.filename
          || Option.fold ~none:false ~some:has f.content_type)
        parts
    in
    let state = Domain.DLS.get rng in
    let rec go () =
      let a = Random.State.bits64 state and b = Random.State.bits64 state in
      let cand = Printf.sprintf "ocaml-openapi-%016Lx%016Lx" a b in
      if occurs cand then go () else cand
    in
    go ()

  let encode parts =
    List.iter
      (fun (_, f) ->
        Option.iter (check_header_value ~what:"Openapi_runtime.Multipart.encode") f.content_type)
      parts;
    let boundary = boundary parts in
    let b = Buffer.create 1024 in
    List.iter
      (fun (name, f) ->
        Printf.bprintf b "--%s\r\nContent-Disposition: form-data; name=%s" boundary (quote name);
        Option.iter (fun n -> Printf.bprintf b "; filename=%s" (quote n)) f.filename;
        Buffer.add_string b "\r\n";
        Option.iter (fun ct -> Printf.bprintf b "Content-Type: %s\r\n" ct) f.content_type;
        Buffer.add_string b "\r\n";
        Buffer.add_string b f.data;
        Buffer.add_string b "\r\n")
      parts;
    Printf.bprintf b "--%s--\r\n" boundary;
    ("multipart/form-data; boundary=" ^ boundary, Buffer.contents b)
end

type body =
  | Json_body : 'a Jsont.t * 'a -> body
  | Raw_body of { content_type : string; data : string }
  | Multipart_body of Multipart.part list
  | Form_body of (string * string) list
type raw = { status : int; headers : (string * string) list; body : string }

type page_info = {
  page : int option;
  per_page : int option;
  count : int option;
  total_count : int option;
  total_pages : int option;
  cursor : string option;
  raw : Jsont.json;
}

type 'a page = { items : 'a list; info : page_info option }

type 'a response =
  | Json : 'a Jsont.t -> 'a response
  | Text : string response
  | Empty : unit response
  | Raw : raw response
  | Link_page : 'a Jsont.t * string option -> 'a page response

type paging = {
  cursor_param : string option;
  page_param : string option;
  offset_param : string option;
  backward : (string * string) option;
}

let default_paging = { cursor_param = Some "cursor"; page_param = Some "page"; offset_param = None; backward = None }

type 'a op = {
  meth : meth;
  base_url : string option;
  path : string;
  query : (string * string) list;
  headers : (string * string) list;
  body : body option;
  response : 'a response;
  paging : paging;
  idempotent : bool option;
}

let make ~meth ?base_url ~path ?(query = []) ?(headers = []) ?body ?(paging = default_paging) ?idempotent ~response () =
  { meth; base_url; path; query; headers; body; response; paging; idempotent }

let request_base_url ?override ~default (op : _ op) =
  match (override, op.base_url) with Some b, _ | None, Some b -> Some b | None, None -> default

let percent_encode ~slash s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' -> Buffer.add_char b c
      | '/' when slash -> Buffer.add_char b '/'
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    s;
  Buffer.contents b

let path_segment s = percent_encode ~slash:false s
(* RFC 3986's pchar and '/' kept, everything else ('%' too) encoded: as
   Google's Go client (Pub/Sub takes "%2B" literally). *)
let path_reserved s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' | '!' | '$' | '&' | '\'' | '(' | ')' | '*' | '+' | ','
      | ';' | '=' | ':' | '@' | '/' ->
          Buffer.add_char b c
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    s;
  Buffer.contents b

module Query = struct
  let opt name f = function None -> [] | Some v -> [ (name, f v) ]
  let list name f l = List.map (fun v -> (name, f v)) l
  let opt_list name f = function None -> [] | Some l -> list name f l
  let csv name f = function [] -> [] | l -> [ (name, String.concat "," (List.map f l)) ]
  let opt_csv name f = function None -> [] | Some l -> csv name f l

  let float f =
    if Float.is_integer f && Float.abs f < 1e15 then Printf.sprintf "%.0f" f
    else Printf.sprintf "%.17g" f

  (* Rare: object-valued query parameters, sent as compact JSON text. *)
  let json t v =
    match Tagged.protect (fun () -> Jsont_bytesrw.encode_string t v) with
    | Ok s -> s
    | Error e -> invalid_arg e

  (* deepObject: name[key]=v for object members, name[i]=v for array
     elements, recursively; null as an empty value. *)
  let deep name t v =
    let j = match Tagged.protect (fun () -> Jsont.Json.encode' t v) with Ok j -> j | Error e -> invalid_arg (Jsont.Error.to_string e) in
    let rec go name (j : Jsont.json) acc =
      match j with
      | Jsont.Null _ -> (name, "") :: acc
      | Jsont.Bool (b, _) -> (name, string_of_bool b) :: acc
      | Jsont.Number (f, _) -> (name, float f) :: acc
      | Jsont.String (s, _) -> (name, s) :: acc
      | Jsont.Array (l, _) ->
          List.fold_left (fun (i, acc) v -> (i + 1, go (Printf.sprintf "%s[%d]" name i) v acc)) (0, acc) l |> snd
      | Jsont.Object (m, _) -> List.fold_left (fun acc ((k, _), v) -> go (Printf.sprintf "%s[%s]" name k) v acc) acc m
    in
    List.rev (go name j [])

  let opt_deep name t = function None -> [] | Some v -> deep name t v
end

let lenient zero t =
  Jsont.map ~kind:"lenient"
    ~dec:(function Some v -> v | None -> zero)
    ~enc:Option.some (Jsont.option t)

(* Without ANSI escapes: jsont styles its messages when it believes it
   writes to a terminal (as under js_of_ocaml in workerd). *)
let plain s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      if s.[i] = '\027' && i + 1 < n && s.[i + 1] = '[' then
        let j = ref (i + 2) in
        while !j < n && not (s.[!j] >= '@' && s.[!j] <= '~') do incr j done;
        go (!j + 1)
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
  in
  go 0;
  Buffer.contents b

let json_error ((context, _, kind) : Jsont.Error.t) =
  let path =
    String.concat ""
      (List.map
         (fun (_, (i : Jsont.Path.index)) -> match i with Mem (n, _) -> "." ^ n | Nth (k, _) -> Printf.sprintf "[%d]" k)
         context)
  in
  let msg = String.map (function '\n' -> ' ' | c -> c) (plain (Jsont.Error.kind_to_string kind)) in
  if path = "" then msg else Printf.sprintf "%s (at %s)" msg path

let decode_json codec s =
  match Tagged.protect (fun () -> Jsont_bytesrw.decode_string' ~locs:false codec s) with
  | Ok v -> Ok v
  | Error e -> Error (json_error e)

let nullable t =
  Jsont.map ~kind:"nullable" ~dec:Option.some ~enc:(function Some v -> v | None -> None) (Jsont.option t)

(* Integers carried as strings: see Integers. *)
let int64_string = Integers.int64_string
let uint64_to_string = Integers.uint64_to_string
let uint64_string = Integers.uint64_string

let b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

let base64_encode s =
  let n = String.length s in
  let b = Buffer.create ((n + 2) / 3 * 4) in
  let get i = if i < n then Char.code s.[i] else 0 in
  let rec go i =
    if i < n then (
      let x = (get i lsl 16) lor (get (i + 1) lsl 8) lor get (i + 2) in
      for k = 0 to 3 do
        Buffer.add_char b (if i + k - 1 < n then b64.[(x lsr (18 - (6 * k))) land 63] else '=')
      done;
      go (i + 3))
  in
  go 0;
  Buffer.contents b

let base64_decode s =
  let value = function
    | 'A' .. 'Z' as c -> Char.code c - 65
    | 'a' .. 'z' as c -> Char.code c - 71
    | '0' .. '9' as c -> Char.code c + 4
    | '+' | '-' -> 62
    | '/' | '_' -> 63
    | c -> Jsont.Error.msgf Jsont.Meta.none "Invalid base64 character %C" c
  in
  let b = Buffer.create (String.length s * 3 / 4) in
  let acc = ref 0 and bits = ref 0 in
  String.iter
    (fun c ->
      if c <> '=' && c <> '\n' && c <> '\r' then (
        acc := ((!acc lsl 6) lor value c) land 0xffffff;
        bits := !bits + 6;
        if !bits >= 8 then (
          bits := !bits - 8;
          Buffer.add_char b (Char.chr ((!acc lsr !bits) land 0xff)))))
    s;
  Buffer.contents b

let base64 = Jsont.map ~kind:"base64" ~dec:base64_decode ~enc:base64_encode Jsont.string


let set_query k v q = List.filter (fun (k', _) -> k' <> k) q @ [ (k, v) ]

(* The next page, by what the response says and what the operation
   accepts: a cursor, a page number, or an offset. *)
let list_page_jsont ~items ~next ?more ?(in_last_item = false) item =
  let dec (j : Jsont.json) =
    let mem_of j k =
      match j with Jsont.Object (ms, _) -> List.find_map (fun ((n, _), v) -> if n = k then Some v else None) ms | _ -> None
    in
    let mem = mem_of j in
    let raw_items = match mem items with Some (Jsont.Array (l, _)) -> l | _ -> [] in
    let list =
      match mem items with
      | None | Some (Jsont.Null _) -> []
      | Some l -> ( match Jsont.Json.decode' (Jsont.list item) l with Ok v -> v | Error e -> raise (Jsont.Error e))
    in
    (* [more]: a member of the page. *)
    let more = match Option.bind more mem with Some (Jsont.Bool (false, _)) -> false | _ -> true in
    (* The cursor: a member of the page, or of its last item. *)
    let mem k =
      if in_last_item then match List.rev raw_items with last :: _ -> mem_of last k | [] -> None else mem k
    in
    (match j with
    | Jsont.Object _ | Jsont.Null _ -> ()
    | _ -> Jsont.Error.msgf Jsont.Meta.none "a page of a list is an object with %S" items);
    (* A string or integer cursor (a page token or number). *)
    let cursor =
      match mem next with
      | Some (Jsont.String (s, _)) when more && s <> "" -> Some s
      | Some (Jsont.Number (f, _)) when more && Float.is_integer f -> Some (Printf.sprintf "%.0f" f)
      | _ -> None
    in
    {
      items = list;
      info =
        Some
          { page = None; per_page = None; count = Some (List.length list); total_count = None; total_pages = None; cursor; raw = j };
    }
  in
  let enc p =
    match p.info with
    | Some { raw; _ } -> raw
    | None -> (
        match Jsont.Json.encode (Jsont.list item) p.items with
        | Ok l -> Jsont.Json.object' [ Jsont.Json.mem (Jsont.Json.name items) l ]
        | Error e -> Jsont.Error.msg Jsont.Meta.none e)
  in
  Jsont.map ~kind:"list page" ~dec ~enc Jsont.json

(* Percent-decoding (and + as a space), for query strings. *)
let pct_decode s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      if s.[i] = '%' && i + 2 < n then (
        match int_of_string_opt ("0x" ^ String.sub s (i + 1) 2) with
        | Some c ->
            Buffer.add_char b (Char.chr c);
            go (i + 3)
        | None ->
            Buffer.add_char b s.[i];
            go (i + 1))
      else (
        Buffer.add_char b (if s.[i] = '+' then ' ' else s.[i]);
        go (i + 1))
  in
  go 0;
  Buffer.contents b

let parse_query q =
  List.filter_map
    (fun kv ->
      if kv = "" then None
      else
        match String.index_opt kv '=' with
        | Some k -> Some (pct_decode (String.sub kv 0 k), pct_decode (String.sub kv (k + 1) (String.length kv - k - 1)))
        | None -> Some (pct_decode kv, ""))
    (String.split_on_char '&' q)

let next_page : type a. a page op -> a page -> a page op option =
 fun op p ->
  match (op.response, p.info) with
  | Link_page _, Some { cursor = Some q; _ } ->
      (* The query of the Link header's next URL. *)
      let query = parse_query q in
      if query = [] || query = op.query then None else Some { op with query }
  | Link_page _, _ -> None
  | _ ->
  match p.info with
  | None -> None
  | Some info when (match op.paging.backward with Some (param, _) -> List.mem_assoc param op.query | None -> false) -> (
      (* Backward: [info.cursor] says whether there are more pages; the next
         one starts before this one's first item. *)
      let param, member = Option.get op.paging.backward in
      let first =
        match info.raw with
        | Jsont.Object (m, _) -> (
            match List.find_map (fun ((n, _), v) -> if n = member then Some v else None) m with
            | Some (Jsont.String (s, _)) when s <> "" -> Some s
            | _ -> None)
        | _ -> None
      in
      match (info.cursor, first) with
      | Some _, Some first when List.assoc_opt param op.query <> Some first ->
          Some { op with query = set_query param first op.query }
      | _ -> None)
  | Some info -> (
      let n_items = List.length p.items in
      let next_cursor =
        match (op.paging.cursor_param, info.cursor) with
        | Some param, Some c when List.assoc_opt param op.query <> Some c -> Some (param, c)
        | _ -> None
      in
      (* A page number: more pages by the totals, or (no totals) a full
         page. *)
      let more_pages =
        match info with
        | { page = Some n; total_pages = Some t; _ } -> Some (n < t)
        | { page = Some n; per_page = Some pp; total_count = Some tc; _ } when pp > 0 -> Some (n * pp < tc)
        | { page = Some _; per_page = Some pp; _ } when pp > 0 -> Some (n_items > 0 && n_items >= pp)
        | _ -> None
      in
      let total name =
        match info.raw with
        | Jsont.Object (m, _) -> (
            match List.find_map (fun ((n, _), v) -> if n = name then Some v else None) m with
            | Some (Jsont.Number (f, _)) -> Some (Float.to_int f)
            | _ -> None)
        | _ -> None
      in
      match (next_cursor, op.paging, more_pages) with
      | Some (param, c), _, _ -> Some { op with query = set_query param c op.query }
      | None, { page_param = Some param; _ }, Some true ->
          let n = Option.value info.page ~default:1 in
          Some { op with query = set_query param (string_of_int (n + 1)) op.query }
      | None, { offset_param = Some param; _ }, _ -> (
          let offset = Option.value (Option.bind (List.assoc_opt param op.query) int_of_string_opt) ~default:0 in
          let next = offset + n_items in
          match (total "total", n_items) with
          | Some t, _ when next < t && n_items > 0 -> Some { op with query = set_query param (string_of_int next) op.query }
          | _ -> None)
      | None, _, _ ->
          (* More pages, but no way to ask for them in the query (e.g. a
             search paginated in its request body): say so, rather than
             stop at the first page or repeat it. *)
          let cursor_left = info.cursor <> None && op.paging.cursor_param = None in
          if cursor_left || (more_pages = Some true && op.paging.page_param = None) then
            invalid_arg
              (Printf.sprintf
                 "Openapi_runtime.next_page: %s %s has more pages, which its query parameters cannot select (set \
                  the page in the request instead)"
                 (match op.meth with `GET -> "GET" | `POST -> "POST" | `PUT -> "PUT" | `PATCH -> "PATCH" | `DELETE -> "DELETE")
                 op.path)
          else None)

module Untagged = struct
  type kind =
    | Object of string list * string list
    | Any_object
    | String
    | Enum of string list
    | Number
    | Integer
    | Bool
    | Array
    | Any
  type 'a case = Case : kind * 'b Jsont.t * ('b -> 'a) -> 'a case

  let case kind codec f = Case (kind, codec, f)

  (* Higher is tried first; None: not a candidate for this kind of value. *)
  let score (j : Jsont.json) (Case (kind, _, _)) =
    match (j, kind) with
    | Jsont.Object (mems, _), Object (known, required) ->
        let names = List.map (fun ((n, _), _) -> n) mems in
        let has_required = List.for_all (fun r -> List.mem r names) required in
        let overlap = List.length (List.filter (fun n -> List.mem n known) names) in
        let exact = has_required && overlap = List.length names in
        Some ((if exact then 3000000 else if has_required then 2000000 else 0) + overlap)
    | Jsont.Object _, Any_object -> Some 1000000
    | Jsont.String (s, _), Enum values -> if List.mem s values then Some 1000001 else None
    | Jsont.Number (f, _), Integer -> if Float.is_integer f then Some 1000001 else None
    | Jsont.String _, String | Jsont.Number _, Number | Jsont.Bool _, Bool | Jsont.Array _, Array -> Some 1000000
    | _, Any -> Some 1
    | _ -> None

  let decode ~other cases j =
    let candidates =
      List.stable_sort (fun (a, _) (b, _) -> compare b a)
        (List.filter_map (fun c -> Option.map (fun s -> (s, c)) (score j c)) cases)
    in
    let rec try_ = function
      | [] -> other j
      | (_, Case (_, codec, f)) :: rest -> (
          match Tagged.protect (fun () -> Jsont.Json.decode codec j) with Ok v -> f v | Error _ -> try_ rest)
    in
    try_ candidates

  let encode codec v =
    match Tagged.protect (fun () -> Jsont.Json.encode codec v) with Ok j -> j | Error e -> invalid_arg e
end

(* Dates and times: see Dates. *)
let date_time = Dates.date_time
let date_time_of_string = Dates.date_time_of_string
let date_time_to_string = Dates.date_time_to_string
let date = Dates.date
let date_of_string = Dates.date_of_string
let date_to_string = Dates.date_to_string
let optional = Dates.optional

(* Integers: see Integers. *)
let int64 = Integers.int64

module Uint32 = Integers.Uint32

let unix_time = Integers.unix_time
let unix_time_of_string = Integers.unix_time_of_string
let unix_time_to_string = Integers.unix_time_to_string

module Sse = struct
  type event = { event : string option; data : string; id : string option }

  type parser = {
    line : Buffer.t;
    mutable data : string list;
    mutable event : string option;
    mutable id : string option;
    mutable pending_cr : bool;
    mutable started : bool;  (** past the stream's first bytes (and a BOM) *)
  }

  let parser () = { line = Buffer.create 256; data = []; event = None; id = None; pending_cr = false; started = false }

  (* A blank line ends an event; one without data is dropped. *)
  let dispatch p out =
    let out =
      match p.data with
      | [] -> out
      | lines -> { event = p.event; data = String.concat "\n" (List.rev lines); id = p.id } :: out
    in
    p.data <- [];
    p.event <- None;
    out

  let handle_line p line out =
    if line = "" then dispatch p out
    else if line.[0] = ':' then out (* a comment *)
    else
      let field, value =
        match String.index_opt line ':' with
        | None -> (line, "")
        | Some i ->
            let start = if i + 1 < String.length line && line.[i + 1] = ' ' then i + 2 else i + 1 in
            (String.sub line 0 i, String.sub line start (String.length line - start))
      in
      (match field with
      | "data" -> p.data <- value :: p.data
      | "event" -> p.event <- Some value
      | "id" -> p.id <- Some value
      | _ -> ());
      out

  (* Incremental line scanner: LF, CRLF and CR, split anywhere. *)
  let rec feed p bytes =
    if bytes = "" then []
    else if not p.started then (
      (* A byte order mark at the start of the stream is skipped (it may
         arrive in pieces). *)
      let bom = "\xEF\xBB\xBF" in
      let bytes = Buffer.contents p.line ^ bytes in
      Buffer.clear p.line;
      if String.length bytes < 3 && String.starts_with ~prefix:bytes bom then
        (* A strict prefix of a BOM: too short to tell, keep it for the
           next chunk. *)
        (Buffer.add_string p.line bytes; [])
      else (
        p.started <- true;
        let bytes = if String.starts_with ~prefix:bom bytes then String.sub bytes 3 (String.length bytes - 3) else bytes in
        feed p bytes))
    else
    let len = String.length bytes in
    let take seg_start i = if i > seg_start then Buffer.add_substring p.line bytes seg_start (i - seg_start) in
    let line () =
      let l = Buffer.contents p.line in
      Buffer.clear p.line;
      l
    in
    let rec scan i seg_start out =
      if i >= len then (
        take seg_start i;
        out)
      else
        match bytes.[i] with
        | '\n' ->
            take seg_start i;
            scan (i + 1) (i + 1) (handle_line p (line ()) out)
        | '\r' ->
            take seg_start i;
            let out = handle_line p (line ()) out in
            if i + 1 < len then
              let next = if bytes.[i + 1] = '\n' then i + 2 else i + 1 in
              scan next next out
            else (
              p.pending_cr <- true;
              out)
        | _ -> scan (i + 1) seg_start out
    in
    let start =
      if p.pending_cr then (
        p.pending_cr <- false;
        if len > 0 && bytes.[0] = '\n' then 1 else 0)
      else 0
    in
    List.rev (scan start start [])

  let finish p =
    let out =
      if Buffer.length p.line > 0 then (
        let l = Buffer.contents p.line in
        Buffer.clear p.line;
        handle_line p l [])
      else []
    in
    List.rev (dispatch p out)

  let decode codec (e : event) = decode_json codec e.data
end

(* Running operations: errors, HTTP requests and responses, retries, logs,
   settings. *)

(* Errors *)

type message = { code : int; message : string; documentation_url : string option }

type error =
  | Api of { status : int; errors : message list; messages : message list }
  | Status of {
      status : int;
      kind : string option;
      message : string;
      code : string option;
      param : string option;
      details : (string * string) list;
      body : string;
    }
  | Unexpected of { status : int; reason : string; body : string }
  | Transport of string
  | Runtime of string
  | Rate_limited of {
      error : error;
      retry_after : float option;
      reset : float option;
      headers : (string * string) list;
    }

(* The headers that say how a client is rate limited, or identify a
   request: x-ratelimit-*, anthropic-ratelimit-*, ratelimit-*,
   retry-after(-ms), request ids (x-github-request-id, request-id, ...),
   cf-ray. Names in lowercase. *)
let rate_limit_headers headers =
  let contains ~sub s =
    let n = String.length sub and m = String.length s in
    let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
    go 0
  in
  List.filter_map
    (fun (k, v) ->
      let k = String.lowercase_ascii k in
      if
        contains ~sub:"ratelimit" k || contains ~sub:"rate-limit" k
        || String.starts_with ~prefix:"retry-after" k
        || contains ~sub:"request-id" k || contains ~sub:"requestid" k || k = "cf-ray"
      then Some (k, v)
      else None)
    headers

(* Days since 1970-01-01 of a date of the proleptic Gregorian calendar, and
   back (H. Hinnant's days_from_civil and civil_from_days). *)
let days_from_civil y m d =
  let y = if m <= 2 then y - 1 else y in
  let era = (if y >= 0 then y else y - 399) / 400 in
  let yoe = y - (era * 400) in
  let mp = (m + 9) mod 12 in
  let doy = (((153 * mp) + 2) / 5) + d - 1 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  (era * 146097) + doe - 719468

let civil_from_days z =
  let z = z + 719468 in
  let era = (if z >= 0 then z else z - 146096) / 146097 in
  let doe = z - (era * 146097) in
  let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
  let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
  let mp = ((5 * doy) + 2) / 153 in
  let d = doy - (((153 * mp) + 2) / 5) + 1 in
  let m = if mp < 10 then mp + 3 else mp - 9 in
  ((yoe + (era * 400)) + (if m <= 2 then 1 else 0), m, d)

(* A time (seconds since the epoch) in UTC, ISO 8601. Floats: wasm_of_ocaml's
   ints are 31-bit. *)
let utc t =
  if not (Float.is_finite t) || t < 0. || t > 253402300799. then Printf.sprintf "%.0f" t
  else
    let days = Float.to_int (Float.floor (t /. 86400.)) in
    let secs = Float.to_int (t -. (Float.of_int days *. 86400.)) in
    let y, m, d = civil_from_days days in
    Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ" y m d (secs / 3600) (secs / 60 mod 60) (secs mod 60)

let message_jsont =
  Jsont.Object.map ~kind:"message" (fun code message documentation_url ->
      { code; message; documentation_url })
  |> Jsont.Object.mem "code" Jsont.int ~enc:(fun m -> m.code)
  |> Jsont.Object.mem "message" Jsont.string ~enc:(fun m -> m.message)
  |> Jsont.Object.mem "documentation_url" (Jsont.option Jsont.string) ~dec_absent:None
       ~enc_omit:Option.is_none ~enc:(fun m -> m.documentation_url)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let failure_jsont =
  let raw =
    Jsont.Object.map ~kind:"failure" (fun success errors messages -> (success, errors, messages))
    |> Jsont.Object.mem "success" (Jsont.option Jsont.bool) ~dec_absent:None ~enc_omit:Option.is_none
         ~enc:(fun (s, _, _) -> s)
    |> Jsont.Object.mem "errors" (Jsont.option (Jsont.list message_jsont)) ~dec_absent:None
         ~enc_omit:Option.is_none ~enc:(fun (_, e, _) -> e)
    |> Jsont.Object.mem "messages" (Jsont.option (Jsont.list message_jsont)) ~dec_absent:None
         ~enc_omit:Option.is_none ~enc:(fun (_, _, m) -> m)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
  in
  Jsont.map ~kind:"failure"
    ~dec:(fun (success, errors, messages) ->
      if success = Some false || errors <> None then
        (Option.value ~default:[] errors, Option.value ~default:[] messages)
      else Jsont.Error.msg Jsont.Meta.none "not an error list")
    ~enc:(fun (errors, messages) -> (Some false, Some errors, Some messages))
    raw

let rec pp_error ppf = function
  | Api { status; errors; _ } ->
      Format.fprintf ppf "HTTP %d" status;
      List.iter (fun m -> Format.fprintf ppf "; error %d: %s" m.code m.message) errors
  | Status { status; kind; message; code; param; _ } ->
      let opt prefix = function Some v -> prefix ^ v | None -> "" in
      Format.fprintf ppf "HTTP %d%s%s%s: %s" status (opt ", " kind) (opt ", code " code) (opt ", param " param) message
  | Unexpected { status; reason; _ } -> Format.fprintf ppf "HTTP %d, unexpected response: %s" status reason
  | Transport msg -> Format.fprintf ppf "transport error: %s" msg
  | Runtime msg -> Format.fprintf ppf "%s" msg
  | Rate_limited { error; retry_after; reset; _ } ->
      Format.fprintf ppf "%a (rate limited%s%s)" pp_error error
        (match reset with Some r -> "; resets at " ^ utc r | None -> "")
        (match retry_after with Some d -> Printf.sprintf "; retry after %.0fs" (Float.ceil d) | None -> "")

(* Transports *)

type auth = Token of string | Headers of (string * string) list

(* A default Content-Type or User-Agent is dropped: [to_http] gives the
   body's and the computed one, which it would replace once merged. *)
let with_headers defaults auth =
  let defaults = List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) [ "content-type"; "user-agent" ])) defaults in
  match defaults with
  | [] -> auth
  | _ ->
      let given = match auth with Token t -> [ ("Authorization", "Bearer " ^ t) ] | Headers h -> h in
      let set = List.map (fun (k, _) -> String.lowercase_ascii k) given in
      Headers (given @ List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) set)) defaults)

type http_request = { meth : string; url : string; headers : (string * string) list; body : string option }

let query_encode s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' -> Buffer.add_char b c
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    s;
  Buffer.contents b

(* "%%VERSION_NUM%%" is replaced by dune subst in releases. *)
let version =
  let v = "%%VERSION_NUM%%" in
  if String.length v >= 2 && String.sub v 0 2 = "%%" then "dev" else v

let default_user_agent = Printf.sprintf "ocaml-openapi/%s (OCaml %s)" version Sys.ocaml_version

let strip_trailing_slash s =
  let rec go i = if i > 0 && s.[i - 1] = '/' then go (i - 1) else String.sub s 0 i in
  go (String.length s)

let to_http ~base_url ?(agent = default_user_agent) ?user_agent ~auth (op : _ op) =
  let meth = match op.meth with `GET -> "GET" | `POST -> "POST" | `PUT -> "PUT" | `PATCH -> "PATCH" | `DELETE -> "DELETE" in
  let query =
    match op.query with
    | [] -> ""
    | q -> "?" ^ String.concat "&" (List.map (fun (k, v) -> query_encode k ^ "=" ^ query_encode v) q)
  in
  let auth_headers =
    match auth with
    | Token t -> [ ("Authorization", "Bearer " ^ t) ]
    | Headers h -> h
  in
  let body, content_type =
    match op.body with
    | None -> (None, [])
    | Some (Json_body (t, v)) -> (
        match Tagged.protect (fun () -> Jsont_bytesrw.encode_string t v) with
        | Ok s -> (Some s, [ ("Content-Type", "application/json") ])
        | Error e -> invalid_arg ("Openapi_runtime.to_http: " ^ e))
    | Some (Raw_body { content_type; data }) -> (Some data, [ ("Content-Type", content_type) ])
    | Some (Multipart_body parts) ->
        let content_type, data = Multipart.encode parts in
        (Some data, [ ("Content-Type", content_type) ])
    | Some (Form_body fields) ->
        ( Some (String.concat "&" (List.map (fun (k, v) -> query_encode k ^ "=" ^ query_encode v) fields)),
          [ ("Content-Type", "application/x-www-form-urlencoded") ] )
  in
  (* An operation's header (e.g. a Content-Type parameter) replaces the
     credentials' and the default ones; a credentials' header (Headers)
     replaces a default one. *)
  let names l = List.map (fun (k, _) -> String.lowercase_ascii k) l in
  let without l hs = List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) (names l))) hs in
  let auth_headers = without op.headers auth_headers in
  let content_type = without (op.headers @ auth_headers) content_type in
  let user_agent =
    without (op.headers @ auth_headers)
      [ ("User-Agent", match user_agent with Some app -> app ^ " " ^ agent | None -> agent) ]
  in
  let headers = auth_headers @ content_type @ user_agent @ op.headers in
  List.iter
    (fun (k, v) ->
      check_header_name ~what:"Openapi_runtime.to_http" k;
      check_header_value ~what:"Openapi_runtime.to_http" v)
    headers;
  let base_url = strip_trailing_slash base_url in
  { meth; url = base_url ^ op.path ^ query; headers; body }

(* What errors keep of a body, and of a decoding error (jsont styles its
   messages with ANSI escapes, which do not belong in logs). *)
let max_error_body = 65536

let error_body body =
  if String.length body <= max_error_body then body else String.sub body 0 max_error_body

let unexpected ~status ~reason body = Unexpected { status; reason = plain reason; body = error_body body }

(* The general forms of error bodies: {"error": {"type": T, "message": M}}
   (Anthropic's, among others; a top-level "message" if the error object
   has none), {"error": M}, {"message": M}, and FastAPI's {"detail": M}. *)
let status_error ~status body =
  let mem k = function Jsont.Object (m, _) -> List.find_map (fun ((n, _), v) -> if n = k then Some v else None) m | _ -> None in
  let str = function Some (Jsont.String (s, _)) -> Some s | _ -> None in
  match Jsont_bytesrw.decode_string Jsont.json body with
  | Error _ -> None
  | Ok j -> (
      let top = match str (mem "message" j) with Some m -> Some m | None -> str (mem "detail" j) in
      let plain message = (None, message, None, None, []) in
      let found =
        match mem "error" j with
        | Some (Jsont.Object (members, _) as e) -> (
            match (str (mem "message" e), top) with
            | Some m, _ | None, Some m ->
                (* A string or integer code; a null or absent one is none. *)
                let code =
                  match mem "code" e with
                  | Some (Jsont.String (s, _)) -> Some s
                  | Some (Jsont.Number (f, _)) when Float.is_integer f -> Some (Printf.sprintf "%.0f" f)
                  | _ -> None
                in
                let details =
                  List.filter_map
                    (fun ((n, _), v) ->
                      match v with
                      | Jsont.String (s, _) when not (List.mem n [ "type"; "message"; "code"; "param" ]) -> Some (n, s)
                      | _ -> None)
                    members
                in
                Some (str (mem "type" e), m, code, str (mem "param" e), details)
            | None, None -> None)
        | Some (Jsont.String (m, _)) -> Some (plain m)
        | _ -> Option.map plain top
      in
      match found with
      | Some (kind, message, code, param, details) ->
          Some (Status { status; kind; message; code; param; details; body = error_body body })
      | None -> None)

(* The query of the URL of a Link header's rel="next" entry
   (<https://api.github.com/repos/o/r/issues?per_page=2&page=3>; rel="next"):
   entries are <URL> then parameters, URLs may hold commas. *)
let link_next link =
  let n = String.length link in
  let rec entries i acc =
    match String.index_from_opt link i '<' with
    | None -> List.rev acc
    | Some a -> (
        match String.index_from_opt link a '>' with
        | None -> List.rev acc
        | Some b ->
            let url = String.sub link (a + 1) (b - a - 1) in
            let next_lt = match String.index_from_opt link b '<' with Some c -> c | None -> n in
            let attrs = String.sub link (b + 1) (next_lt - b - 1) in
            entries next_lt ((url, attrs) :: acc))
  in
  List.find_map
    (fun (url, attrs) ->
      let is_next =
        List.exists
          (fun a ->
            match String.index_opt a '=' with
            | Some k when String.lowercase_ascii (String.trim (String.sub a 0 k)) = "rel" ->
                (* Relation types are case-insensitive (RFC 8288). *)
                let v = String.lowercase_ascii (String.sub a (k + 1) (String.length a - k - 1)) in
                List.mem "next" (String.split_on_char ' ' (String.trim (String.map (function '"' | ',' -> ' ' | c -> c) v)))
            | _ -> false)
          (String.split_on_char ';' attrs)
      in
      (* The query, without a fragment. *)
      let url = match String.index_opt url '#' with Some f -> String.sub url 0 f | None -> url in
      if not is_next then None
      else Option.map (fun q -> String.sub url (q + 1) (String.length url - q - 1)) (String.index_opt url '?'))
    (entries 0 [])

let of_http : type a. ?headers:(string * string) list -> a op -> status:int -> string -> (a, error) result =
 fun ?(headers = []) op ~status body ->
  let redirect = match op.response with Raw -> status >= 300 && status < 400 | _ -> false in
  (* An empty 2xx body (a 204, or a 200 declared without content beside
     one with) decodes as null. *)
  let json_body = if String.trim body = "" then "null" else body in
  if (status >= 200 && status < 300) || redirect then
    match op.response with
    | Json t -> (
        match decode_json t json_body with
        | Ok v -> Ok v
        | Error reason -> Error (unexpected ~status ~reason body))
    | Text -> Ok body
    | Empty -> Ok ()
    | Raw -> Ok { status; headers = List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers; body }
    | Link_page (t, member) -> (
        (* Lenient, as list pages: no list (or null) is an empty one. *)
        let items_jsont = Jsont.map ~dec:(Option.value ~default:[]) ~enc:Option.some (Jsont.option (Jsont.list t)) in
        let decoded =
          match member with
          | None -> Result.map (fun items -> (items, None)) (decode_json items_jsont json_body)
          | Some name ->
              (* The list inside an object, with maybe its total count. *)
              let wrapped =
                Jsont.Object.map (fun items total -> (items, Option.join total))
                |> Jsont.Object.mem name items_jsont ~dec_absent:[] ~enc:fst
                |> Jsont.Object.opt_mem "total_count" (Jsont.option Jsont.int) ~enc:(fun (_, t) -> Some t)
                |> Jsont.Object.skip_unknown |> Jsont.Object.finish
              in
              decode_json (Jsont.map ~dec:(Option.value ~default:([], None)) ~enc:Option.some (Jsont.option wrapped)) json_body
        in
        match decoded with
        | Error reason -> Error (unexpected ~status ~reason body)
        | Ok (items, total_count) ->
            (* Several Link headers are one list (RFC 9110, 5.3). *)
            let link =
              match List.filter_map (fun (k, v) -> if String.lowercase_ascii k = "link" then Some v else None) headers with
              | [] -> None
              | l -> Some (String.concat ", " l)
            in
            let cursor = Option.bind link link_next in
            let raw = match decode_json Jsont.json json_body with Ok j -> j | Error _ -> Jsont.Json.null () in
            Ok
              {
                items;
                info =
                  Some
                    { page = None; per_page = None; count = Some (List.length items); total_count; total_pages = None; cursor; raw };
              })
  else
    match decode_json failure_jsont body with
    | Ok (errors, messages) -> (
        let api = Api { status; errors; messages } in
        (* An empty error list: maybe another form ({"success": false,
           "error": ...}). *)
        match (errors, messages) with
        | [], [] -> ( match status_error ~status body with Some e -> Error e | None -> Error api)
        | _ -> Error api)
    | Error reason -> (
        match status_error ~status body with Some e -> Error e | None -> Error (unexpected ~status ~reason body))

exception Error of error

let () =
  Printexc.register_printer (function
    | Error e -> Some (Format.asprintf "API error: %a" pp_error e)
    | _ -> None)

let make_op = make

module Retry = struct
  type t = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
  }

  let default = { max_retries = 2; initial_delay = 0.5; max_delay = 8.; max_retry_after = 60.; rate_limit_delay = None }
  let none = { default with max_retries = 0 }

  let make ?(max_retries = default.max_retries) ?(initial_delay = default.initial_delay) ?(max_delay = default.max_delay)
      ?(max_retry_after = default.max_retry_after) ?rate_limit_delay () =
    if max_retries < 0 then invalid_arg "Openapi_runtime.Retry.make: max_retries < 0";
    if not (initial_delay >= 0.) then invalid_arg "Openapi_runtime.Retry.make: initial_delay < 0";
    if not (max_delay >= 0.) then invalid_arg "Openapi_runtime.Retry.make: max_delay < 0";
    if not (max_retry_after >= 0.) then invalid_arg "Openapi_runtime.Retry.make: max_retry_after < 0";
    (match rate_limit_delay with
    | Some d when not (d >= 0.) -> invalid_arg "Openapi_runtime.Retry.make: rate_limit_delay < 0"
    | _ -> ());
    { max_retries; initial_delay; max_delay; max_retry_after; rate_limit_delay }

  let months = [ "Jan"; "Feb"; "Mar"; "Apr"; "May"; "Jun"; "Jul"; "Aug"; "Sep"; "Oct"; "Nov"; "Dec" ]

  let days_in_month y m =
    match m with
    | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
    | 4 | 6 | 9 | 11 -> 30
    | 2 -> if (y mod 4 = 0 && y mod 100 <> 0) || y mod 400 = 0 then 29 else 28
    | _ -> 0

  (* An HTTP date (IMF-fixdate, "Sun, 06 Nov 1994 08:49:37 GMT"), as
     seconds since the epoch. Floats: wasm_of_ocaml's ints are 31-bit. *)
  let http_date s =
    try
      Scanf.sscanf (String.trim s) "%_s %d %s %d %d:%d:%d GMT%!" (fun d mon y h mi sec ->
          let rec index i = function [] -> None | m :: r -> if m = mon then Some i else index (i + 1) r in
          match index 1 months with
          | Some m
            when y >= 1970 && y <= 9999 && d >= 1 && d <= days_in_month y m && h >= 0 && h <= 23 && mi >= 0 && mi <= 59
                 && sec >= 0 && sec <= 60 ->
              Some ((float (days_from_civil y m d) *. 86400.) +. float ((h * 3600) + (mi * 60) + sec))
          | _ -> None)
    with _ -> None

  let header headers name =
    Option.map snd (List.find_opt (fun (k, _) -> String.lowercase_ascii k = name) headers)

  (* Decimal numbers only (not "0x10" or "1e3", which float_of_string
     takes). *)
  let number v =
    let v = String.trim v in
    let digits_or_dot = String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.') v in
    if v <> "" && v.[0] <> '.' && digits_or_dot then float_of_string_opt v else None

  let non_negative d = if Float.is_finite d && d >= 0. then Some d else None

  (* retry-after-ms (milliseconds), then Retry-After: seconds, or an HTTP
     date (with [now]). *)
  let retry_after ?now headers =
    let from_ms =
      Option.bind (Option.bind (header headers "retry-after-ms") number) (fun ms -> non_negative (ms /. 1000.))
    in
    match from_ms with
    | Some _ as d -> d
    | None -> (
        match header headers "retry-after" with
        | None -> None
        | Some v -> (
            match number v with
            | Some d -> non_negative d
            | None -> (
                match (now, http_date v) with
                | Some now, Some t -> Some (Float.max 0. (t -. now))
                | _ -> None)))

  type verdict =
    | Fail
    | Retry of { delay : float option; safe : bool }
    | Rate_limit of { delay : float option; reset : float option; minimum : float option }

  (* GitHub's secondary limits say so in their message. *)
  let secondary_limit body =
    let body = String.lowercase_ascii body in
    let contains sub =
      let n = String.length sub and m = String.length body in
      let rec go i = i + n <= m && (String.sub body i n = sub || go (i + 1)) in
      go 0
    in
    contains "secondary rate limit" || contains "abuse detection"

  (* x-ratelimit-reset: epoch seconds (GitHub's); small values (before
     2001) are seconds from now, as some APIs send. *)
  let reset_time ~now headers =
    Option.bind (Option.bind (header headers "x-ratelimit-reset") number) (fun r ->
        if r < 1e9 then Some (now +. r) else Some r)

  (* A second after the reset: the reset is in whole seconds, and clocks
     differ. *)
  let reset_margin = 1.

  (* GitHub's guidance after a secondary limit without Retry-After. *)
  let secondary_limit_delay = 60.

  (* A 429, or (with [forbidden]) a 403 with rate-limit evidence, as a
     Rate_limit verdict. *)
  let rate_limited ~forbidden ~now ~status ~headers body =
    let exhausted =
      match Option.bind (header headers "x-ratelimit-remaining") number with Some r -> r <= 0. | None -> false
    in
    let server_delay = retry_after ~now headers in
    let secondary = secondary_limit body in
    if status = 429 || (forbidden && status = 403 && (exhausted || server_delay <> None || secondary)) then
      let reset = if exhausted then reset_time ~now headers else None in
      let delay =
        match (server_delay, reset) with
        | Some _, _ -> server_delay
        | None, Some r -> Some (Float.max 0. (r -. now) +. reset_margin)
        | None, None -> None
      in
      let minimum = if secondary && delay = None then Some secondary_limit_delay else None in
      Some (Rate_limit { delay; reset; minimum })
    else None

  let classify ?(conflict = false) ~now ~status ~headers body =
    match rate_limited ~forbidden:false ~now ~status ~headers body with
    | Some v -> v
    | None ->
        if status = 408 || status >= 500 then Retry { delay = retry_after ~now headers; safe = false }
        else if status = 409 && conflict then Retry { delay = retry_after ~now headers; safe = true }
        else Fail

  let forbidden_rate_limits base ~now ~status ~headers body =
    match status with
    | 403 -> (
        match rate_limited ~forbidden:true ~now ~status ~headers body with
        | Some v -> v
        | None -> base ~now ~status ~headers body)
    | _ -> base ~now ~status ~headers body

  type rules = {
    classify : now:float -> status:int -> headers:(string * string) list -> string -> verdict;
    rate_limit_delay : float;
    retry_all_methods : bool;
    idempotency_key : string option;
  }

  let default_rules =
    { classify = (fun ~now ~status ~headers body -> classify ~now ~status ~headers body); rate_limit_delay = 0.;
      retry_all_methods = false; idempotency_key = None }

  let github_rules =
    {
      default_rules with
      classify = forbidden_rate_limits default_rules.classify;
      rate_limit_delay = 60.;
    }

  let transport = Retry { delay = None; safe = false }

  let idempotent_method = function `GET | `PUT | `DELETE -> true | `POST | `PATCH -> false

  let has_header name headers =
    let name = String.lowercase_ascii name in
    List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

  (* A version 4 UUID. *)
  let new_key () =
    let st = Domain.DLS.get rng in
    let b = Bytes.init 16 (fun _ -> Char.chr (Random.State.int st 256)) in
    Bytes.set b 6 (Char.chr (0x40 lor (Char.code (Bytes.get b 6) land 0x0f)));
    Bytes.set b 8 (Char.chr (0x80 lor (Char.code (Bytes.get b 8) land 0x3f)));
    let h i = Printf.sprintf "%02x" (Char.code (Bytes.get b i)) in
    let r a z = String.concat "" (List.init (z - a) (fun i -> h (a + i))) in
    String.concat "-" [ r 0 4; r 4 6; r 6 8; r 8 10; r 10 16 ]

  let prepare ?(rules = default_rules) ?idempotent (op : _ op) (r : http_request) =
    let by_method = idempotent_method op.meth in
    let r =
      match rules.idempotency_key with
      | Some name when (not by_method) && not (has_header name r.headers) ->
          { r with headers = r.headers @ [ (name, new_key ()) ] }
      | _ -> r
    in
    let keyed = match rules.idempotency_key with Some name -> has_header name r.headers | None -> false in
    let idempotent =
      match (idempotent, op.idempotent) with
      | Some b, _ | None, Some b -> b
      | None, None -> by_method || keyed || rules.retry_all_methods
    in
    (r, idempotent)

  (* Exponential backoff with jitter (between 75% and 100% of the delay). *)
  let backoff t attempt =
    if t.initial_delay <= 0. || t.max_delay <= 0. then 0.
    else
      let exp = max 0 (attempt - 1) in
      let d = if exp >= 60 then t.max_delay else Float.min t.max_delay (ldexp t.initial_delay exp) in
      d *. (1. -. Random.State.float (Domain.DLS.get rng) 0.25)

  let delay t ~attempt ~retry_after =
    if attempt < 1 || attempt > t.max_retries then None
    else
      match retry_after with
      (* The server's delay, if it is acceptable; retrying sooner would
         only spend the retries inside its window. *)
      | Some d when d <= t.max_retry_after -> Some (Float.max 0. d)
      | Some _ -> None
      | None -> Some (backoff t attempt)

  let decide t rules ~idempotent ~attempt verdict =
    if attempt < 1 || attempt > t.max_retries then None
    else
      match verdict with
      | Fail -> None
      | Retry { safe = false; _ } when not idempotent -> None
      | Retry { delay = d; _ } | Rate_limit { delay = Some _ as d; _ } -> delay t ~attempt ~retry_after:d
      | Rate_limit { delay = None; minimum; _ } ->
          (* The caller's, else the response's, else the API's. *)
          let minimum =
            match (t.rate_limit_delay, minimum) with
            | Some d, _ | None, Some d -> d
            | None, None -> rules.rate_limit_delay
          in
          if minimum <= 0. then Some (backoff t attempt)
          else
            (* The minimum, then doubling; no jitter below the minimum. *)
            let d = if attempt > 60 then infinity else ldexp minimum (attempt - 1) in
            if d <= t.max_retry_after then Some d else None

  let with_verdict ~headers error = function
    | Rate_limit { delay; reset; _ } -> Rate_limited { error; retry_after = delay; reset; headers = rate_limit_headers headers }
    | Fail | Retry _ -> error

  let decode ?(rules = default_rules) ~now ~headers op ~status body =
    match of_http ~headers op ~status body with
    | Ok v -> `Ok v
    | Error e ->
        let verdict = rules.classify ~now ~status ~headers body in
        `Error (with_verdict ~headers e verdict, verdict)

  let raw_op = make_op ~meth:`GET ~path:"" ~response:Raw ()

  let failure ?rules ~now ~headers ~status body =
    match decode ?rules ~now ~headers raw_op ~status body with
    | `Error (e, v) -> (e, v)
    | `Ok _ -> (unexpected ~status ~reason:"unexpected status" body, Fail)

  let timed_out timeout = Transport (Printf.sprintf "timed out after %gs" timeout)
end

(* Redirects: where to, and what is kept. *)
module Redirect = struct
  let max = 5

  (* scheme, authority, path, query (without "?"), of an absolute URL. *)
  let split url =
    match String.index_opt url ':' with
    | None -> None
    | Some i ->
        let scheme = String.lowercase_ascii (String.sub url 0 i) in
        let rest = String.sub url (i + 1) (String.length url - i - 1) in
        let rest = match String.index_opt rest '#' with Some j -> String.sub rest 0 j | None -> rest in
        if not (String.starts_with ~prefix:"//" rest) then None
        else
          let rest = String.sub rest 2 (String.length rest - 2) in
          let n = String.length rest in
          let auth_end =
            let rec go k = if k >= n || rest.[k] = '/' || rest.[k] = '?' then k else go (k + 1) in
            go 0
          in
          let authority = String.sub rest 0 auth_end in
          let tail = String.sub rest auth_end (n - auth_end) in
          let path, query =
            match String.index_opt tail '?' with
            | Some q -> (String.sub tail 0 q, Some (String.sub tail (q + 1) (String.length tail - q - 1)))
            | None -> (tail, None)
          in
          Some (scheme, authority, path, query)

  (* RFC 3986, 5.2.4. *)
  let remove_dot_segments path =
    let absolute = String.starts_with ~prefix:"/" path in
    let segs = String.split_on_char '/' path in
    let segs = if absolute then List.tl segs else segs in
    let last = match List.rev segs with ("." | "..") :: _ -> true | _ -> false in
    let out =
      List.fold_left
        (fun acc s -> match s with "." -> acc | ".." -> (match acc with _ :: r -> r | [] -> []) | s -> s :: acc)
        [] segs
    in
    let out = List.rev (if last then "" :: out else out) in
    (if absolute then "/" else "") ^ String.concat "/" out

  let compose scheme authority path query =
    let path = if path = "" then "/" else path in
    scheme ^ "://" ^ authority ^ path ^ match query with Some q -> "?" ^ q | None -> ""

  (* RFC 3986, 5.2.2 (without fragments, which are not sent). *)
  let resolve ~base reference =
    let reference = match String.index_opt reference '#' with Some j -> String.sub reference 0 j | None -> reference in
    let reference = String.trim reference in
    let has_scheme =
      match String.index_opt reference ':' with
      | Some i ->
          i > 0
          && String.for_all
               (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '+' | '-' | '.' -> true | _ -> false)
               (String.sub reference 0 i)
      | None -> false
    in
    if has_scheme then
      Option.map (fun (s, a, p, q) -> compose s a (remove_dot_segments p) q) (split reference)
    else
      match split base with
      | None -> None
      | Some (scheme, authority, bpath, bquery) ->
          if String.starts_with ~prefix:"//" reference then
            Option.map (fun (s, a, p, q) -> compose s a (remove_dot_segments p) q) (split (scheme ^ ":" ^ reference))
          else
            let rpath, rquery =
              match String.index_opt reference '?' with
              | Some q -> (String.sub reference 0 q, Some (String.sub reference (q + 1) (String.length reference - q - 1)))
              | None -> (reference, None)
            in
            if rpath = "" then Some (compose scheme authority bpath (match rquery with Some _ -> rquery | None -> bquery))
            else if String.starts_with ~prefix:"/" rpath then Some (compose scheme authority (remove_dot_segments rpath) rquery)
            else
              let merged =
                if authority <> "" && bpath = "" then "/" ^ rpath
                else match String.rindex_opt bpath '/' with Some k -> String.sub bpath 0 (k + 1) ^ rpath | None -> rpath
              in
              Some (compose scheme authority (remove_dot_segments merged) rquery)

  (* Scheme, host (lowercase) and port (with the scheme's default). *)
  let origin url =
    match split url with
    | None -> None
    | Some (scheme, authority, _, _) ->
        let hostport = match String.rindex_opt authority '@' with Some k -> String.sub authority (k + 1) (String.length authority - k - 1) | None -> authority in
        let host, port =
          let n = String.length hostport in
          let colon =
            if n > 0 && hostport.[0] = '[' then
              match String.index_opt hostport ']' with
              | Some k when k + 1 < n && hostport.[k + 1] = ':' -> Some (k + 1)
              | _ -> None
            else String.rindex_opt hostport ':'
          in
          match colon with
          | Some k -> (String.sub hostport 0 k, String.sub hostport (k + 1) (n - k - 1))
          | None -> (hostport, "")
        in
        let port = match (port, scheme) with "", "https" -> "443" | "", "http" -> "80" | p, _ -> p in
        Some (scheme, String.lowercase_ascii host, port)

  let same_origin a b = match (origin a, origin b) with Some x, Some y -> x = y | _ -> false

  let credentials auth =
    let names = match auth with Token _ -> [] | Headers h -> List.map (fun (k, _) -> String.lowercase_ascii k) h in
    [ "authorization"; "proxy-authorization"; "cookie" ] @ names

  let header headers name =
    Option.map snd (List.find_opt (fun (k, _) -> String.lowercase_ascii k = name) headers)

  let without names headers = List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names)) headers

  let next ?(credentials = credentials (Headers [])) (r : http_request) ~status ~headers =
    if not (List.mem status [ 301; 302; 303; 307; 308 ]) then None
    else
      (* HTTP and HTTPS only: not file://, ftp://, ... *)
      let web url = match split url with Some (("http" | "https"), _, _, _) -> true | _ -> false in
      match Option.bind (header headers "location") (fun l -> resolve ~base:r.url l) with
      | Some url when not (web url) -> None
      | None -> None
      | Some url ->
          let see_other = status = 303 && r.meth <> "GET" && r.meth <> "HEAD" in
          let hs =
            if see_other then
              without
                [ "content-type"; "content-length"; "content-encoding"; "content-language"; "content-location"; "content-range"; "transfer-encoding" ]
                r.headers
            else r.headers
          in
          let hs = if same_origin r.url url then hs else without credentials hs in
          Some { meth = (if see_other then "GET" else r.meth); url; headers = hs; body = (if see_other then None else r.body) }

  let too_many ~status = Unexpected { status; reason = Printf.sprintf "too many redirects (more than %d)" max; body = "" }

  let follows (type a) (op : a op) = match op.response with Raw -> false | _ -> true
end

(* Pacing: a cap on concurrent requests, and an interval between mutations. *)
module Pacing = struct
  type t = { max_concurrent : int option; max_concurrent_mutations : int option; mutation_interval : float }

  let none = { max_concurrent = None; max_concurrent_mutations = None; mutation_interval = 0. }

  let make ?max_concurrent ?max_concurrent_mutations ?(mutation_interval = 0.) () =
    let check what = function Some n when n < 1 -> invalid_arg ("Openapi_runtime.Pacing.make: " ^ what ^ " < 1") | _ -> () in
    check "max_concurrent" max_concurrent;
    check "max_concurrent_mutations" max_concurrent_mutations;
    if not (mutation_interval >= 0.) then invalid_arg "Openapi_runtime.Pacing.make: mutation_interval < 0";
    { max_concurrent; max_concurrent_mutations; mutation_interval }

  let mutating meth = match String.uppercase_ascii meth with "GET" | "HEAD" | "OPTIONS" -> false | _ -> true

  (* Atomic: a client may be shared by several domains (Eio). *)
  type schedule = float Atomic.t

  let schedule () = Atomic.make neg_infinity

  let reserve t s ~now =
    if t.mutation_interval <= 0. then 0.
    else
      let rec go () =
        let next = Atomic.get s in
        let start = Float.max now next in
        if Atomic.compare_and_set s next (start +. t.mutation_interval) then start -. now else go ()
      in
      go ()
end

module Log = struct
  type event =
    | Request of { meth : string; url : string; attempt : int }
    | Response of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        duration : float;
        headers : (string * string) list;
        cached : bool;
      }
    | Retry of { meth : string; url : string; attempt : int; delay : float; error : error }
    | Failure of { meth : string; url : string; attempt : int; error : error }
    | Redirect of { meth : string; url : string; attempt : int; status : int; location : string }

  let pp ppf = function
    | Redirect { meth; url; status; location; _ } -> Format.fprintf ppf "%s %s: %d, to %s" meth url status location
    | Request { meth; url; attempt } ->
        Format.fprintf ppf "%s %s%s" meth url (if attempt > 1 then Printf.sprintf " (attempt %d)" attempt else "")
    | Response { meth; url; status; duration; cached; _ } ->
        Format.fprintf ppf "%s %s: %d in %.3fs%s" meth url status duration (if cached then ", cached response" else "")
    | Retry { meth; url; attempt; delay; error } ->
        Format.fprintf ppf "%s %s: attempt %d failed (%a), retrying in %.2fs" meth url attempt pp_error error delay
    | Failure { meth; url; attempt; error } ->
        Format.fprintf ppf "%s %s: failed after %d attempt%s: %a" meth url attempt (if attempt > 1 then "s" else "")
          pp_error error

  let to_stderr ?(name = "openapi") e = prerr_endline (Format.asprintf "[%s] %a" name pp e)

  let from_env ?(var = "OPENAPI_LOG") ?name ?(getenv = Sys.getenv_opt) () =
    match Option.map (fun s -> String.lowercase_ascii (String.trim s)) (getenv var) with
    | Some "debug" -> Some (to_stderr ?name)
    | Some "info" ->
        Some (function (Retry _ | Failure _) as e -> to_stderr ?name e | Request _ | Response _ | Redirect _ -> ())
    | _ -> None

  let resolver from_env =
    let cache : (event -> unit) option option Atomic.t = Atomic.make None in
    let default () =
      match Atomic.get cache with
      | Some v -> v
      | None ->
          let v = from_env () in
          ignore (Atomic.compare_and_set cache None (Some v));
          Option.value ~default:v (Atomic.get cache)
    in
    function Some f -> Some f | None -> default ()

  let resolve = resolver (fun () -> from_env ())

  let default_redact =
    [ "key"; "api_key"; "apikey"; "access_token"; "token"; "upload_id"; "signature"; "sig"; "x-amz-signature";
      "x-amz-credential"; "x-amz-security-token"; "x-goog-signature"; "x-goog-credential"; "client_secret"; "password" ]

  (* The query parameters of [url] named in [names] (in any case, after
     percent-decoding), with their values replaced. *)
  let redact_url names url =
    match String.index_opt url '?' with
    | None -> url
    | Some _ when names = [] -> url
    | Some q ->
        let names = List.map String.lowercase_ascii names in
        let query = String.sub url (q + 1) (String.length url - q - 1) in
        let param p =
          let name, has_value = match String.index_opt p '=' with Some e -> (String.sub p 0 e, true) | None -> (p, false) in
          if has_value && List.mem (String.lowercase_ascii (pct_decode name)) names then name ^ "=REDACTED" else p
        in
        String.sub url 0 (q + 1) ^ String.concat "&" (List.map param (String.split_on_char '&' query))

  let map_url f = function
    | Request r -> Request { r with url = f r.url }
    | Response r -> Response { r with url = f r.url }
    | Retry r -> Retry { r with url = f r.url }
    | Failure r -> Failure { r with url = f r.url }
    | Redirect r -> Redirect { r with url = f r.url; location = f r.location }

  let redacting names log =
    match (names, log) with [], _ | _, None -> log | _, Some f -> Some (fun e -> f (map_url (redact_url names) e))
end

module Config = struct
  type t = {
    auth : auth;
    base_url : string option;
    timeout : float;
    retry : Retry.t;
    log : (Log.event -> unit) option;
    user_agent : string option;
  }

  let make ?base_url ?(timeout = 60.) ?(retry = Retry.default) ?log ?user_agent auth =
    { auth; base_url; timeout; retry; log; user_agent }
end

(* GitHub support: per-call headers, poll intervals, conditional requests. *)

let add_headers headers (op : _ op) =
  match headers with
  | [] -> op
  | hs ->
      let names = List.map (fun (k, _) -> String.lowercase_ascii k) hs in
      { op with headers = List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names)) op.headers @ hs }

let poll_interval headers =
  Option.bind
    (List.find_map (fun (k, v) -> if String.lowercase_ascii k = "x-poll-interval" then Some v else None) headers)
    (fun v -> match float_of_string_opt (String.trim v) with Some d when Float.is_finite d && d >= 0. -> Some d | _ -> None)

module Cache = struct
  type entry = { status : int; headers : (string * string) list; body : string }
  type t = { find : string -> entry option; add : string -> entry -> unit }

  let lru ?(size = 256) ?(max_body = 1_048_576) () =
    let table = Hashtbl.create 64 and clock = ref 0 and lock = Mutex.create () in
    let locked f =
      Mutex.lock lock;
      Fun.protect ~finally:(fun () -> Mutex.unlock lock) f
    in
    let find key =
      locked (fun () ->
          match Hashtbl.find_opt table key with
          | Some (e, _) ->
              incr clock;
              Hashtbl.replace table key (e, !clock);
              Some e
          | None -> None)
    in
    let add key (e : entry) =
      if String.length e.body <= max_body && size > 0 then
        locked (fun () ->
            incr clock;
            Hashtbl.replace table key (e, !clock);
            if Hashtbl.length table > size then
              (* Out with the least recently used. *)
              let oldest =
                Hashtbl.fold
                  (fun k (_, t) acc -> match acc with Some (_, t') when t' <= t -> acc | _ -> Some (k, t))
                  table None
              in
              Option.iter (fun (k, _) -> Hashtbl.remove table k) oldest)
    in
    { find; add }

  let header name headers =
    List.find_map (fun (k, v) -> if String.lowercase_ascii k = name then Some v else None) headers

  (* Method, URL and every header as sent (credentials, Accept, ...), the
     headers digested: different users or representations never share an
     entry, and no credential is kept in a key. *)
  let key (r : http_request) =
    let hs = List.sort compare (List.map (fun (k, v) -> (String.lowercase_ascii k, v)) r.headers) in
    let digest = Digest.to_hex (Digest.string (String.concat "\n" (List.map (fun (k, v) -> k ^ ": " ^ v) hs))) in
    r.meth ^ " " ^ r.url ^ " " ^ digest

  let validators = [ "if-none-match"; "if-modified-since" ]

  let prepare cache (r : http_request) =
    let plain = (r, fun ~status ~headers body -> ((status, headers, body), false)) in
    match cache with
    | None -> plain
    | Some _ when r.meth <> "GET" -> plain
    | Some _ when List.exists (fun (k, _) -> List.mem (String.lowercase_ascii k) validators) r.headers -> plain
    | Some cache ->
        let key = key r in
        let entry = cache.find key in
        let sent =
          match entry with
          | None -> r
          | Some e ->
              let v =
                match (header "etag" e.headers, header "last-modified" e.headers) with
                | Some etag, _ -> [ ("If-None-Match", etag) ]
                | None, Some date -> [ ("If-Modified-Since", date) ]
                | None, None -> []
              in
              { r with headers = r.headers @ v }
        in
        let received ~status ~headers body =
          match entry with
          | Some e when status = 304 ->
              (* The stored response, its headers refreshed by the 304's. *)
              let names = List.map (fun (k, _) -> String.lowercase_ascii k) headers in
              let refreshed =
                List.filter (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names)) e.headers
                @ List.filter
                    (fun (k, _) -> not (List.mem (String.lowercase_ascii k) [ "content-length"; "transfer-encoding" ]))
                    headers
              in
              let e = { e with headers = refreshed } in
              cache.add key e;
              ((e.status, e.headers, e.body), true)
          | _ ->
              let no_store =
                match header "cache-control" headers with
                | Some cc -> List.exists (fun d -> String.trim (String.lowercase_ascii d) = "no-store") (String.split_on_char ',' cc)
                | None -> false
              in
              if
                status >= 200 && status < 300 && (not no_store)
                && (header "etag" headers <> None || header "last-modified" headers <> None)
              then cache.add key { status; headers; body };
              ((status, headers, body), false)
        in
        (sent, received)
end

(* The retry and redirect loop of every runner, over its I/O monad. *)
module Loop (M : sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val fail : exn -> 'a t
end) =
struct
  type 'a outcome = Done of 'a | Failed of error * Retry.verdict | Redirect of int * http_request

  let report log event = match log with Some f -> f (event ()) | None -> ()

  let run ?cache ?(on_response = fun ~status:_ ~headers:_ -> ()) ~log ~retry ~rules ~idempotent ~on_retry ~follow ~credentials
      ~now ~sleep ~pace (request : http_request) once =
    let fail ~meth ~url ~attempt error =
      report log (fun () -> Log.Failure { meth; url; attempt; error });
      M.fail (Error error)
    in
    let rec loop ~attempt ~hops ~idempotent (request : http_request) =
      let meth = request.meth and url = request.url in
      let redirect ~status ~headers = if follow then Redirect.next ~credentials request ~status ~headers else None in
      let attempt_once () =
        report log (fun () -> Log.Request { meth; url; attempt });
        let started = now () in
        let report_response ~cached ~status ~headers =
          report log (fun () ->
              Log.Response
                { meth; url; attempt; status; duration = now () -. started; headers = rate_limit_headers headers; cached });
          on_response ~status ~headers
        in
        let response ~status ~headers = report_response ~cached:false ~status ~headers in
        (* Validators go in the request sent, not in [request] (redirects,
           retries). *)
        let sent, from_cache = Cache.prepare cache request in
        let received ~status ~headers body =
          let effective, cached = from_cache ~status ~headers body in
          report_response ~cached ~status ~headers;
          effective
        in
        once ~attempt ~response ~received ~redirect sent
      in
      M.bind (pace ~meth attempt_once) (function
        | Done v -> M.return v
        | Redirect (status, next) ->
            if hops >= Redirect.max then fail ~meth ~url ~attempt (Redirect.too_many ~status)
            else (
              report log (fun () -> Log.Redirect { meth; url; attempt; status; location = next.url });
              (* A 303 turns a POST into a GET, which may be sent again. *)
              let idempotent = idempotent || (next.meth <> meth && not (Pacing.mutating next.meth)) in
              loop ~attempt ~hops:(hops + 1) ~idempotent next)
        | Failed (error, verdict) -> (
            match Retry.decide retry rules ~idempotent ~attempt verdict with
            | Some delay ->
                report log (fun () -> Log.Retry { meth; url; attempt; delay; error });
                on_retry ~attempt ~delay error;
                M.bind (sleep delay) (fun () -> loop ~attempt:(attempt + 1) ~hops ~idempotent request)
            | None -> fail ~meth ~url ~attempt error))
    in
    loop ~attempt:1 ~hops:0 ~idempotent request
end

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

module type RUNNER = sig
  module Io : IO

  type client

  val run : client -> 'a op -> ('a, error) result Io.t
  (** Run an operation, with the client's settings. *)
end

module type API = sig
  val base_url : string option
  val user_agent : string
  val headers : (string * string) list
  val log : (Log.event -> unit) option -> (Log.event -> unit) option
  val pacing : Pacing.t
  val log_redact : string list
  val retry_rules : Retry.rules

  val config_from_env :
    ?getenv:(string -> string option) ->
    ?timeout:float ->
    ?retry:Retry.t ->
    ?log:(Log.event -> unit) ->
    ?user_agent:string ->
    unit ->
    Config.t
end

module Env_api (P : sig
  val name : string
  val base_url : string option
  val credentials : (string * (string -> auth)) list
  val headers : (string * string) list
end) =
struct
  let var suffix = String.uppercase_ascii P.name ^ "_" ^ suffix
  let env_get getenv k = match getenv k with Some v when String.trim v <> "" -> Some (String.trim v) | _ -> None

  (* NAME_BASE_URL wherever the API's base URL is used (as NAME_LOG for
     the logger); read once, here: [base_url] is a value. *)
  let base_url = match env_get Sys.getenv_opt (var "BASE_URL") with Some _ as b -> b | None -> P.base_url
  let user_agent = default_user_agent
  let headers = P.headers
  let log_name = String.lowercase_ascii P.name
  let log_from_env ?getenv () = Log.from_env ~var:(var "LOG") ~name:log_name ?getenv ()
  let log = Log.resolver (fun () -> log_from_env ())
  let retry_rules = Retry.default_rules
  let pacing = Pacing.none
  let log_redact = Log.default_redact

  let config_from_env ?(getenv = Sys.getenv_opt) ?(timeout = 60.) ?(retry = Retry.default) ?log ?user_agent () =
    let get = env_get getenv in
    let auth =
      match List.find_map (fun (v, f) -> Option.map f (get v)) P.credentials with
      | Some a -> a
      | None when P.credentials = [] -> Headers []
      | None ->
          failwith
            (Printf.sprintf "Openapi_runtime.Env_api.config_from_env: set %s"
               (String.concat " or " (List.map fst P.credentials)))
    in
    let log = match log with Some _ -> log | None -> log_from_env ~getenv () in
    (* The client's base URL, overriding the operations' own (unlike the
       API's, which [base_url] also takes from NAME_BASE_URL). *)
    { Config.auth; base_url = get (var "BASE_URL"); timeout; retry; log; user_agent }
end

module Default_api = Env_api (struct
  let name = "OPENAPI"
  let base_url = None
  let credentials = [ ("OPENAPI_TOKEN", fun t -> Token t) ]
  let headers = []
end)

(* The Content-Type of an upload: given, else the op's raw body's, else
   application/octet-stream; checked as headers are by [to_http]. *)
let upload_content_type ?content_type (op : _ op) =
  let ct =
    match (content_type, op.body) with
    | Some ct, _ -> ct
    | None, Some (Raw_body { content_type; _ }) -> content_type
    | None, _ -> "application/octet-stream"
  in
  check_header_value ~what:"upload: content type" ct;
  ct
