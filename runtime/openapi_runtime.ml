module String_map = Map.Make (String)

type meth = [ `GET | `POST | `PUT | `PATCH | `DELETE ]

(* Seeded on first use, in each domain: Workers forbid generating random
   values at global scope (module initialisation). *)
let rng_key = Compat.new_key (fun () -> Random.State.make_self_init ())
let rng () = Compat.get rng_key

let check_header_value ~what v =
  if not (Navette_kit.Headers.is_value v) then
    invalid_arg (what ^ ": header value contains a control character")

let check_header_name ~what k =
  if k = "" then invalid_arg (what ^ ": empty header name");
  if not (Navette_kit.Headers.is_name k) then
    invalid_arg
      (Printf.sprintf "%s: invalid character in header name %S" what k)

module Tagged = struct
  type t = { name : string }

  (* Shared per-domain tag stack: nested tagged unions decode/encode in
     strict LIFO order, and a single domain-local stack lets [protect]
     restore depth on any error without knowing which unions ran. *)
  let tags : string Stack.t Compat.key = Compat.new_key Stack.create
  let create ~name = { name }
  let push s = Stack.push s (Compat.get tags)
  let pop () = Option.value ~default:"" (Stack.pop_opt (Compat.get tags))

  (* A generated codec is built the first time it is used: a [Jsont.rec']
     of a lazy value, as are jsont's own [Jsont.json] and graphql-gen's
     codecs. When another domain or thread is building the same codec,
     [Lazy.force] raises [Lazy.Undefined]. Decoding and encoding have no
     effects, so [f] runs again until that build is over: a thread may
     have to wait for the next tick of the runtime, when the one building
     the codec runs again. A codec whose build needs itself raises
     [Lazy.Undefined] however long it waits: after a second of processor
     time, the exception goes up. *)
  let protect f =
    let st = Compat.get tags in
    let depth = Stack.length st in
    let once () =
      Fun.protect
        ~finally:(fun () ->
          while Stack.length st > depth do
            ignore (Stack.pop_opt st)
          done)
        f
    in
    let rec again since =
      match once () with
      | v -> v
      | exception Lazy.Undefined when Sys.time () -. since < 1. ->
          Compat.cpu_relax ();
          again since
    in
    match once () with
    | v -> v
    | exception Lazy.Undefined ->
        Compat.cpu_relax ();
        again (Sys.time ())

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
        Jsont.Object
          (((t.name, Jsont.Meta.none), Jsont.Json.string tag) :: mems, meta)
    | j -> j

  let encode_other t (j : Jsont.json) =
    match j with
    | Jsont.Object (mems, meta) ->
        let tag, rest = List.partition (fun ((n, _), _) -> n = t.name) mems in
        (match tag with
        | (_, Jsont.String (s, _)) :: _ -> push s
        | _ -> push "");
        Jsont.Object (rest, meta)
    | j ->
        push "";
        j

  (* Unions of whole objects. *)
  let objects ~kind =
    Jsont.Object.map ~kind Fun.id
    |> Jsont.Object.keep_unknown Jsont.json_mems ~enc:Fun.id
    |> Jsont.Object.finish

  let union ~kind ~tag ~dec ~enc =
    Jsont.map ~kind
      ~dec:(fun j ->
        match j with
        | Jsont.Object (mems, meta) -> (
            match Jsont.Json.find_mem tag mems with
            | Some (_, Jsont.String (s, _)) -> dec (Some s) j
            | Some (_, v) ->
                Jsont.Error.msgf (Jsont.Json.meta v)
                  "Expected string for member %s of %s object" tag kind
            | None ->
                Jsont.Error.msgf meta "Missing member %s in %s object" tag kind)
        | j -> dec None j)
      ~enc (objects ~kind)

  let case codec j =
    match Jsont.Json.decode' codec j with
    | Ok v -> v
    | Error e -> raise (Jsont.Error e)

  let with_tag ~tag value = function
    | Jsont.Object (mems, meta) ->
        Jsont.Object
          ( (Jsont.Json.name tag, Jsont.Json.string value)
            :: List.filter (fun ((n, _), _) -> n <> tag) mems,
            meta )
    | j -> j

  let encode_case ~tag value codec v =
    match Jsont.Json.encode' codec v with
    | Ok j -> with_tag ~tag value j
    | Error e -> raise (Jsont.Error e)

  let tag_only ~tag value = with_tag ~tag value (Jsont.Json.object' [])
end

module Multipart = struct
  type file = {
    filename : string option;
    content_type : string option;
    data : string;
  }

  let file ?filename ?content_type data = { filename; content_type; data }

  type part = string * file

  let text name data = (name, { filename = None; content_type = None; data })

  let json name t v =
    match Tagged.protect (fun () -> Jsont_bytesrw.encode_string' t v) with
    | Ok data ->
        (name, { filename = None; content_type = Some "application/json"; data })
    | Error e ->
        invalid_arg ("Openapi_runtime.Multipart.json: " ^ Ansi.json_error e)

  let by_filename name f =
    ((match f.filename with Some n -> n | None -> name), f)

  let contains ~sub s =
    let n = String.length sub and m = String.length s in
    let rec matches i j = j = n || (s.[i + j] = sub.[j] && matches i (j + 1)) in
    let rec at i = i + n <= m && (matches i 0 || at (i + 1)) in
    at 0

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
    let state = rng () in
    let rec go () =
      let a = Random.State.bits64 state and b = Random.State.bits64 state in
      let cand = Printf.sprintf "ocaml-openapi-%016Lx%016Lx" a b in
      if occurs cand then go () else cand
    in
    go ()

  (* navette-kit writes names and filenames as browsers do. *)
  let encode parts =
    List.iter
      (fun (_, f) ->
        Option.iter
          (check_header_value ~what:"Openapi_runtime.Multipart.encode")
          f.content_type)
      parts;
    Navette_kit.Multipart.encode ~boundary:(boundary parts)
      (List.map
         (fun (name, f) ->
           {
             Navette_kit.Multipart.name;
             filename = f.filename;
             content_type = f.content_type;
             data = f.data;
           })
         parts)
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
  | Exists : bool response
  | Raw : raw response
  | Link_page : 'a Jsont.t * string option -> 'a page response

type paging = {
  cursor_param : string option;
  page_param : string option;
  offset_param : string option;
  backward : (string * string) option;
}

let default_paging =
  {
    cursor_param = Some "cursor";
    page_param = Some "page";
    offset_param = None;
    backward = None;
  }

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
  mutation : bool option;
  secret : bool;
}

let make ~meth ?base_url ~path ?(query = []) ?(headers = []) ?body
    ?(paging = default_paging) ?idempotent ?mutation ?(secret = false) ~response
    () =
  {
    meth;
    base_url;
    path;
    query;
    headers;
    body;
    response;
    paging;
    idempotent;
    mutation;
    secret;
  }

let request_base_url ?override ~default (op : _ op) =
  match (override, op.base_url) with
  | Some b, _ | None, Some b -> Some b
  | None, None -> default

(* The characters that each kind of path parameter keeps; the others are
   percent-encoded. *)
let unreserved = Navette_kit.Pct.unreserved

let unreserved_and_slash =
  Navette_kit.Pct.of_predicate (function
    | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' | '/' -> true
    | _ -> false)

(* RFC 3986's pchar, and '/'. *)
let pchar_and_slash =
  Navette_kit.Pct.of_predicate (function
    | 'A' .. 'Z'
    | 'a' .. 'z'
    | '0' .. '9'
    | '-' | '.' | '_' | '~' | '!' | '$' | '&' | '\'' | '(' | ')' | '*' | '+'
    | ',' | ';' | '=' | ':' | '@' | '/' ->
        true
    | _ -> false)

(* "." and ".." are refused, not encoded: libcurl and WHATWG URL parsers
   (fetch) take "%2E" and "%2E%2E" for dot segments too and remove them,
   and the Eio backend would send them raw, for the server to resolve. A
   parameter could otherwise climb out of its place in the template. *)
let check_dot_segment ~what seg =
  if seg = "." || seg = ".." then
    invalid_arg (Printf.sprintf "%s: %S is not a valid path segment" what seg)

let path_segment s =
  check_dot_segment ~what:"Openapi_runtime.path_segment" s;
  Navette_kit.Pct.encode unreserved s

(* RFC 3986's pchar and '/' kept, everything else ('%' too) encoded: as
   Google's Go client (Pub/Sub takes "%2B" literally). *)
let path_reserved s =
  List.iter
    (check_dot_segment ~what:"Openapi_runtime.path_reserved")
    (String.split_on_char '/' s);
  Navette_kit.Pct.encode pchar_and_slash s

(* Only the unreserved characters and '/' kept: Firestore reads '+' as a
   space and a final ":verb" as a method, and "%2B", "%3A" as '+', ':'. *)
let path_strict s =
  List.iter
    (check_dot_segment ~what:"Openapi_runtime.path_strict")
    (String.split_on_char '/' s);
  Navette_kit.Pct.encode unreserved_and_slash s

module Query = struct
  let opt name f = function None -> [] | Some v -> [ (name, f v) ]
  let list name f l = List.map (fun v -> (name, f v)) l
  let opt_list name f = function None -> [] | Some l -> list name f l

  let csv name f = function
    | [] -> []
    | l -> [ (name, String.concat "," (List.map f l)) ]

  let opt_csv name f = function None -> [] | Some l -> csv name f l

  let float f =
    if Float.is_integer f && Float.abs f < 1e15 then Printf.sprintf "%.0f" f
    else Integers.c99_exponent (Printf.sprintf "%.17g" f)

  (* Rare: object-valued query parameters, sent as compact JSON text. *)
  let json t v =
    match Tagged.protect (fun () -> Jsont_bytesrw.encode_string' t v) with
    | Ok s -> s
    | Error e -> invalid_arg (Ansi.json_error e)

  (* deepObject: name[key]=v for object members, name[i]=v for array
     elements, recursively; null as an empty value. *)
  let deep name t v =
    let j =
      match Tagged.protect (fun () -> Jsont.Json.encode' t v) with
      | Ok j -> j
      | Error e -> invalid_arg (Ansi.json_error e)
    in
    let rec go name (j : Jsont.json) acc =
      match j with
      | Jsont.Null _ -> (name, "") :: acc
      | Jsont.Bool (b, _) -> (name, string_of_bool b) :: acc
      | Jsont.Number (f, _) -> (name, float f) :: acc
      | Jsont.String (s, _) -> (name, s) :: acc
      | Jsont.Array (l, _) ->
          List.fold_left
            (fun (i, acc) v ->
              (i + 1, go (Printf.sprintf "%s[%d]" name i) v acc))
            (0, acc) l
          |> snd
      | Jsont.Object (m, _) ->
          List.fold_left
            (fun acc ((k, _), v) -> go (Printf.sprintf "%s[%s]" name k) v acc)
            acc m
    in
    List.rev (go name j [])

  let opt_deep name t = function None -> [] | Some v -> deep name t v
end

let lenient zero t =
  Jsont.map ~kind:"lenient"
    ~dec:(function Some v -> v | None -> zero)
    ~enc:Option.some (Jsont.option t)

let plain = Ansi.plain
let json_error = Ansi.json_error

let decode_json codec s =
  match
    Tagged.protect (fun () -> Jsont_bytesrw.decode_string' ~locs:false codec s)
  with
  | Ok v -> Ok v
  | Error e -> Error (json_error e)

let default_value codec json = Result.to_option (decode_json codec json)

let default_exn codec json =
  match decode_json codec json with
  | Ok v -> v
  | Error e ->
      invalid_arg
        (Printf.sprintf
           "Openapi_runtime.default_exn: the default %s does not decode: %s"
           json e)

let nullable t =
  Jsont.map ~kind:"nullable" ~dec:Option.some
    ~enc:(function Some v -> v | None -> None)
    (Jsont.option t)

(* JSON merge patches (RFC 7396), built by the generated [patch]
   constructors and [patch_of] functions: JSON objects. *)
module Patch = struct
  type member = (string * Jsont.json) option

  let encode name c v =
    match Tagged.protect (fun () -> Jsont.Json.encode' c v) with
    | Ok j -> j
    | Error e ->
        invalid_arg
          (Printf.sprintf "Openapi_runtime.Patch: %s: %s" name
             (Ansi.json_error e))

  let value name c = function
    | None -> None
    | Some None -> Some (name, Jsont.Json.null ())
    | Some (Some v) -> Some (name, encode name c v)

  let map name c = function
    | None -> None
    | Some None -> Some (name, Jsont.Json.null ())
    | Some (Some m) ->
        Some
          ( name,
            Jsont.Json.object'
              (List.map
                 (fun (k, v) ->
                   ( Jsont.Json.name k,
                     match v with
                     | None -> Jsont.Json.null ()
                     | Some v -> encode (name ^ "." ^ k) c v ))
                 (String_map.bindings m)) )

  let make members =
    Jsont.Json.object'
      (List.filter_map
         (Option.map (fun (n, v) -> (Jsont.Json.name n, v)))
         members)

  (* RFC 7396's patch generation: members equal in both left out, those
     [a] lacks null, two objects diffed member by member, anything else
     (arrays included) [a]'s value. *)
  let rec diff_json (b : Jsont.json) (a : Jsont.json) =
    match (b, a) with
    | Object (bm, _), Object (am, meta) ->
        let find n ms =
          List.find_map (fun ((n', _), v) -> if n' = n then Some v else None) ms
        in
        let changed =
          List.filter_map
            (fun (((n, _) as name), av) ->
              match find n bm with
              | Some bv when Jsont.Json.equal bv av -> None
              | Some (Object _ as bv)
                when match av with Object _ -> true | _ -> false ->
                  Some (name, diff_json bv av)
              | _ -> Some (name, av))
            am
        and removed =
          List.filter_map
            (fun ((n, _), _) ->
              if find n am = None then
                Some (Jsont.Json.name n, Jsont.Json.null ())
              else None)
            bm
        in
        Jsont.Object (changed @ removed, meta)
    | _ -> a

  (* The members at [paths] (lists of member names) removed, and the
     objects this leaves empty: a patch [{"a":{}}] would still create
     member [a]. *)
  let rec drop paths = function
    | Jsont.Object (ms, meta) ->
        Jsont.Object
          ( List.filter_map
              (fun ((n, nm), v) ->
                if List.mem [ n ] paths then None
                else
                  let sub =
                    List.filter_map
                      (function
                        | k :: (_ :: _ as rest) when k = n -> Some rest
                        | _ -> None)
                      paths
                  in
                  if sub = [] then Some ((n, nm), v)
                  else
                    match (v, drop sub v) with
                    | Jsont.Object (_ :: _, _), Jsont.Object ([], _) -> None
                    | _, v -> Some ((n, nm), v))
              ms,
            meta )
    | j -> j

  let diff ?(omit = []) c ?before after =
    let obj what v =
      match encode what c v with
      | Object _ as j -> j
      | _ ->
          invalid_arg
            ("Openapi_runtime.Patch.diff: " ^ what ^ " is not an object")
    in
    let a = obj "after" after in
    let d =
      match before with None -> a | Some b -> diff_json (obj "before" b) a
    in
    if omit = [] then d else drop omit d
end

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
        Buffer.add_char b
          (if i + k - 1 < n then b64.[(x lsr (18 - (6 * k))) land 63] else '=')
      done;
      go (i + 3))
  in
  go 0;
  Buffer.contents b

(* Both alphabets, padded or not, and line breaks skipped (line-wrapped
   base64). Refused: other characters, a last group of one character
   (6 bits, not a byte), "=" before the end or more than two, and padding
   that does not complete the last group. Bits left over in the last
   group are ignored, as most decoders do. *)
let base64_decode s =
  let fail fmt = Jsont.Error.msgf Jsont.Meta.none fmt in
  let value = function
    | 'A' .. 'Z' as c -> Char.code c - 65
    | 'a' .. 'z' as c -> Char.code c - 71
    | '0' .. '9' as c -> Char.code c + 4
    | '+' | '-' -> 62
    | '/' | '_' -> 63
    | c -> fail "Invalid base64 character %C" c
  in
  let b = Buffer.create (String.length s * 3 / 4) in
  let acc = ref 0 and bits = ref 0 and chars = ref 0 and pad = ref 0 in
  String.iter
    (fun c ->
      match c with
      | '\n' | '\r' -> ()
      | '=' ->
          incr pad;
          if !pad > 2 then fail "Invalid base64: more than two '='"
      | c ->
          if !pad > 0 then fail "Invalid base64: '=' before the end";
          acc := (!acc lsl 6) lor value c land 0xffffff;
          bits := !bits + 6;
          incr chars;
          if !bits >= 8 then (
            bits := !bits - 8;
            Buffer.add_char b (Char.chr ((!acc lsr !bits) land 0xff))))
    s;
  if !chars mod 4 = 1 then fail "Invalid base64: a last group of one character";
  if !pad > 0 && (!chars + !pad) mod 4 <> 0 then
    fail "Invalid base64: padding that does not complete the last group";
  Buffer.contents b

let base64 =
  Jsont.map ~kind:"base64" ~dec:base64_decode ~enc:base64_encode Jsont.string

let set_query k v q = List.filter (fun (k', _) -> k' <> k) q @ [ (k, v) ]

(* Percent-decoding (and + as a space), for query strings; a string with an
   invalid escape is kept as it is. *)
let pct_decode s =
  Option.value (Navette_kit.Pct.decode ~plus_as_space:true s) ~default:s

let parse_query q =
  List.filter_map
    (fun kv ->
      if kv = "" then None
      else
        match String.index_opt kv '=' with
        | Some k ->
            Some
              ( pct_decode (String.sub kv 0 k),
                pct_decode (String.sub kv (k + 1) (String.length kv - k - 1)) )
        | None -> Some (pct_decode kv, ""))
    (String.split_on_char '&' q)

(* The next page, by what the response says and what the operation
   accepts: a cursor, a page number, or an offset. *)
let list_page_jsont ~items ~next ?(next_in = []) ?more ?(in_last_item = false)
    ?url_param item =
  let dec (j : Jsont.json) =
    let mem_of j k =
      match j with
      | Jsont.Object (ms, _) ->
          List.find_map (fun ((n, _), v) -> if n = k then Some v else None) ms
      | _ -> None
    in
    (* [items = ""]: the page is the array of items. *)
    let mem k = if k = "" && items = "" then Some j else mem_of j k in
    let raw_items =
      match mem items with Some (Jsont.Array (l, _)) -> l | _ -> []
    in
    let list =
      match mem items with
      | None | Some (Jsont.Null _) -> []
      | Some l -> (
          match Jsont.Json.decode' (Jsont.list item) l with
          | Ok v -> v
          | Error e -> raise (Jsont.Error e))
    in
    (* [more]: a member of the page. *)
    let more =
      match Option.bind more mem with
      | Some (Jsont.Bool (false, _)) -> false
      | _ -> true
    in
    (* The cursor: a member of the object that [next_in] leads to, from
       the page or from its last item. *)
    let mem k =
      let rec down j = function
        | [] -> mem_of j k
        | m :: rest -> Option.bind (mem_of j m) (fun j -> down j rest)
      in
      if in_last_item then
        match List.rev raw_items with
        | last :: _ -> down last next_in
        | [] -> None
      else down j next_in
    in
    (match j with
    | Jsont.Array _ when items = "" -> ()
    | (Jsont.Object _ | Jsont.Null _) when items <> "" -> ()
    | _ when items = "" ->
        Jsont.Error.msgf Jsont.Meta.none "a page of a list is an array"
    | _ ->
        Jsont.Error.msgf Jsont.Meta.none "a page of a list is an object with %S"
          items);
    (* A string or integer cursor (a page token or number). *)
    let cursor =
      match mem next with
      | Some (Jsont.String (s, _)) when more && s <> "" -> (
          match url_param with
          | None -> Some s
          | Some param -> (
              (* The URL of the next page: its parameter [param]. *)
              match String.index_opt s '?' with
              | Some i -> (
                  match
                    List.assoc_opt param
                      (parse_query
                         (String.sub s (i + 1) (String.length s - i - 1)))
                  with
                  | Some c when c <> "" -> Some c
                  | _ -> None)
              | None -> None))
      | Some (Jsont.Number (f, _)) when more && Float.is_integer f ->
          Some (Printf.sprintf "%.0f" f)
      | _ -> None
    in
    {
      items = list;
      info =
        Some
          {
            page = None;
            per_page = None;
            count = Some (List.length list);
            total_count = None;
            total_pages = None;
            cursor;
            raw = j;
          };
    }
  in
  let enc p =
    match p.info with
    | Some { raw; _ } -> raw
    | None -> (
        match Jsont.Json.encode' (Jsont.list item) p.items with
        | Ok l when items = "" -> l
        | Ok l ->
            Jsont.Json.object' [ Jsont.Json.mem (Jsont.Json.name items) l ]
        | Error e -> raise (Jsont.Error e))
  in
  Jsont.map ~kind:"list page" ~dec ~enc Jsont.json

let next_page : type a. a page op -> a page -> a page op option =
 fun op p ->
  match (op.response, p.info) with
  | Link_page _, Some { cursor = Some q; _ } ->
      (* The query of the Link header's next URL. *)
      let query = parse_query q in
      if query = [] then None else Some { op with query }
  | Link_page _, _ -> None
  | _ -> (
      match p.info with
      | None -> None
      | Some info
        when match op.paging.backward with
             | Some (param, _) -> List.mem_assoc param op.query
             | None -> false -> (
          (* Backward: [info.cursor] says whether there are more pages; the next
         one starts before this one's first item. *)
          let param, member = Option.get op.paging.backward in
          let first =
            match info.raw with
            | Jsont.Object (m, _) -> (
                match
                  List.find_map
                    (fun ((n, _), v) -> if n = member then Some v else None)
                    m
                with
                | Some (Jsont.String (s, _)) when s <> "" -> Some s
                | _ -> None)
            | _ -> None
          in
          match (info.cursor, first) with
          | Some _, Some first ->
              Some { op with query = set_query param first op.query }
          | _ -> None)
      | Some info -> (
          let n_items = List.length p.items in
          let next_cursor =
            match (op.paging.cursor_param, info.cursor) with
            | Some param, Some c -> Some (param, c)
            | _ -> None
          in
          (* A page number: more pages by the totals, or (no totals) a full
         page. *)
          let more_pages =
            match info with
            | { page = Some n; total_pages = Some t; _ } -> Some (n < t)
            | { page = Some n; per_page = Some pp; total_count = Some tc; _ }
              when pp > 0 ->
                Some (n * pp < tc)
            | { page = Some _; per_page = Some pp; _ } when pp > 0 ->
                Some (n_items > 0 && n_items >= pp)
            | _ -> None
          in
          let total name =
            match info.raw with
            | Jsont.Object (m, _) -> (
                match
                  List.find_map
                    (fun ((n, _), v) -> if n = name then Some v else None)
                    m
                with
                | Some (Jsont.Number (f, _)) -> Some (Float.to_int f)
                | _ -> None)
            | _ -> None
          in
          match (next_cursor, op.paging, more_pages) with
          | Some (param, c), _, _ ->
              Some { op with query = set_query param c op.query }
          | None, { page_param = Some param; _ }, Some true ->
              let n = Option.value info.page ~default:1 in
              Some
                {
                  op with
                  query = set_query param (string_of_int (n + 1)) op.query;
                }
          | None, { offset_param = Some param; _ }, _ -> (
              let offset =
                Option.value
                  (Option.bind
                     (List.assoc_opt param op.query)
                     int_of_string_opt)
                  ~default:0
              in
              let next = offset + n_items in
              match (total "total", n_items) with
              | Some t, _ when next < t && n_items > 0 ->
                  Some
                    {
                      op with
                      query = set_query param (string_of_int next) op.query;
                    }
              | _ -> None)
          | None, _, _ ->
              (* More pages, but no way to ask for them in the query (e.g. a
             search paginated in its request body): say so, rather than
             stop at the first page or repeat it. *)
              let cursor_left =
                info.cursor <> None && op.paging.cursor_param = None
              in
              if
                cursor_left
                || (more_pages = Some true && op.paging.page_param = None)
              then
                invalid_arg
                  (Printf.sprintf
                     "Openapi_runtime.next_page: %s %s has more pages, which \
                      its query parameters cannot select (set the page in the \
                      request instead)"
                     (match op.meth with
                     | `GET -> "GET"
                     | `POST -> "POST"
                     | `PUT -> "PUT"
                     | `PATCH -> "PATCH"
                     | `DELETE -> "DELETE")
                     op.path)
              else None))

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
        let overlap =
          List.length (List.filter (fun n -> List.mem n known) names)
        in
        let exact = has_required && overlap = List.length names in
        Some
          ((if exact then 3000000 else if has_required then 2000000 else 0)
          + overlap)
    | Jsont.Object _, Any_object -> Some 1000000
    | Jsont.String (s, _), Enum values ->
        if List.mem s values then Some 1000001 else None
    | Jsont.Number (f, _), Integer ->
        if Float.is_integer f then Some 1000001 else None
    | Jsont.String _, String
    | Jsont.Number _, Number
    | Jsont.Bool _, Bool
    | Jsont.Array _, Array ->
        Some 1000000
    | _, Any -> Some 1
    | _ -> None

  let decode ~other cases j =
    let candidates =
      List.stable_sort
        (fun (a, _) (b, _) -> compare b a)
        (List.filter_map
           (fun c -> Option.map (fun s -> (s, c)) (score j c))
           cases)
    in
    let rec try_ = function
      | [] -> other j
      | (_, Case (_, codec, f)) :: rest -> (
          match Tagged.protect (fun () -> Jsont.Json.decode codec j) with
          | Ok v -> f v
          | Error _ -> try_ rest)
    in
    try_ candidates

  let encode codec v =
    match Tagged.protect (fun () -> Jsont.Json.encode' codec v) with
    | Ok j -> j
    | Error e -> invalid_arg (Ansi.json_error e)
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
module Sha256 = Sha256

(* Standard Webhooks' signatures (https://www.standardwebhooks.com), as
   Svix makes them: HMAC-SHA256 of "id.timestamp.body", keyed by the
   bytes of the secret's base64 after "whsec_". *)
module Standard_webhooks = struct
  type error =
    [ `Missing_header of string
    | `Bad_secret
    | `Bad_signature
    | `Stale of float ]

  let decode64 s =
    match base64_decode s with b -> Some b | exception Jsont.Error _ -> None

  let key secret =
    let b64 =
      let p = "whsec_" in
      let n = String.length p in
      if String.length secret > n && String.sub secret 0 n = p then
        String.sub secret n (String.length secret - n)
      else secret
    in
    match decode64 b64 with Some k when k <> "" -> Some k | _ -> None

  let signature ~key ~id ~timestamp body =
    Sha256.hmac ~key (String.concat "." [ id; timestamp; body ])

  let sign ~secret ~id ~timestamp body =
    match key secret with
    | None -> invalid_arg "Standard_webhooks.sign: not a signing secret"
    | Some key ->
        "v1,"
        ^ base64_encode
            (signature ~key ~id
               ~timestamp:(Printf.sprintf "%.0f" timestamp)
               body)

  (* The header's v1 signatures, decoded: "v1,BASE64" separated by
     spaces. Those of other versions, such as v1a's asymmetric ones, are
     left out. *)
  let signatures value =
    List.filter_map
      (fun s ->
        match String.index_opt s ',' with
        | Some i when String.sub s 0 i = "v1" ->
            decode64 (String.sub s (i + 1) (String.length s - i - 1))
        | _ -> None)
      (String.split_on_char ' ' value)

  let header headers names =
    List.find_map
      (fun name ->
        List.find_map
          (fun (n, v) ->
            if String.lowercase_ascii n = name then Some (String.trim v)
            else None)
          headers)
      names

  let verify ?previous_secret ?(tolerance = 300.) ~now ~secret ~headers body =
    let ( let* ) = Result.bind in
    let get name =
      match header headers [ "webhook-" ^ name; "svix-" ^ name ] with
      | Some v -> Ok v
      | None -> Error (`Missing_header ("webhook-" ^ name))
    in
    let* id = get "id" in
    let* ts = get "timestamp" in
    let* sigs = get "signature" in
    let* keys =
      match List.filter_map key (secret :: Option.to_list previous_secret) with
      | [] -> Error `Bad_secret
      | l -> Ok l
    in
    let sigs = signatures sigs in
    let* () =
      if
        List.exists
          (fun key ->
            let expected = signature ~key ~id ~timestamp:ts body in
            List.exists (Sha256.equal expected) sigs)
          keys
      then Ok ()
      else Error `Bad_signature
    in
    let* timestamp =
      match float_of_string_opt ts with
      | Some t -> Ok t
      | None -> Error `Bad_signature
    in
    let age = now -. timestamp in
    if Float.abs age > tolerance then Error (`Stale age) else Ok (id, timestamp)

  let pp_error ppf : [< error ] -> unit = function
    | `Missing_header h -> Format.fprintf ppf "no %s header" h
    | `Bad_secret ->
        Format.pp_print_string ppf "not a signing secret (whsec_...)"
    | `Bad_signature -> Format.pp_print_string ppf "the signature is wrong"
    | `Stale age when age >= 0. ->
        Format.fprintf ppf "sent %.0f seconds before now" age
    | `Stale age -> Format.fprintf ppf "sent %.0f seconds after now" (-.age)
end

let unix_time = Integers.unix_time
let unix_time_of_string = Integers.unix_time_of_string
let unix_time_to_string = Integers.unix_time_to_string

module Sse = struct
  type event = { event : string option; data : string; id : string option }

  (* navette-kit's parser, which the runner bounds itself, with [pending]. *)
  type parser = Navette_kit.Sse.Parser.t

  let parser () = Navette_kit.Sse.Parser.create ~max_event_size:max_int ()
  let pending = Navette_kit.Sse.Parser.pending

  let event (e : Navette_kit.Sse.event) =
    { event = e.event_type; data = e.data; id = e.id }

  (* A parser without a bound has no other error. *)
  let feed p chunk =
    match Navette_kit.Sse.Parser.feed p chunk with
    | Ok events -> List.map event events
    | Error (`Too_large _) -> []

  let finish p =
    match Navette_kit.Sse.Parser.finish p with
    | Ok (Some e) -> [ event e ]
    | Ok None | Error (`Too_large _) -> []

  let decode codec (e : event) = decode_json codec e.data
end

(* Per-call headers. *)

let with_idempotent b (op : _ op) = { op with idempotent = Some b }

let add_headers headers (op : _ op) =
  match headers with
  | [] -> op
  | hs ->
      let names = List.map (fun (k, _) -> String.lowercase_ascii k) hs in
      {
        op with
        headers =
          List.filter
            (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names))
            op.headers
          @ hs;
      }

(* For Openapi_runner: the response cache's lock. *)

type lock = Compat.lock

let lock = Compat.lock
let locked = Compat.locked
