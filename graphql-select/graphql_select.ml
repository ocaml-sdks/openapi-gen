(* Typed GraphQL selections: see the interface.

   A selection is an ordered list of nodes (fields, [__typename], type
   conditions) and a decoder. The printer resolves the nodes of a
   document (merging, aliases, variables) into a tree of response keys
   aligned with them ([res]), which the decoders read: a selection's
   decoder takes the array of its parent's resolutions and the offset of
   its own first node. *)

(* GraphQL's wire types and codecs. *)
module Response = struct
  type location = { line : int; column : int }
  type path_item = Field of string | Index of int

  type error = {
    message : string;
    path : path_item list;
    locations : location list;
    extensions : Jsont.json option;
    type_ : string option;
  }

  type 'a reply = { data : 'a option; errors : error list }
  type t = Jsont.json reply

  let location_jsont =
    Jsont.Object.map ~kind:"location" (fun line column -> { line; column })
    |> Jsont.Object.mem "line" Jsont.int ~dec_absent:0 ~enc:(fun l -> l.line)
    |> Jsont.Object.mem "column" Jsont.int ~dec_absent:0 ~enc:(fun l -> l.column)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish

  let path_item_jsont =
    let field = Jsont.map ~kind:"path item" ~dec:(fun s -> Field s) Jsont.string in
    let index = Jsont.map ~kind:"path item" ~dec:(fun i -> Index i) Jsont.int in
    Jsont.any ~kind:"path item" ~dec_string:field ~dec_number:index
      ~enc:(function
        | Field _ -> Jsont.map ~enc:(function Field s -> s | Index i -> string_of_int i) Jsont.string
        | Index _ -> Jsont.map ~enc:(function Index i -> i | Field _ -> 0) Jsont.int)
      ()

  (* Lenient: absent or null lists are empty. *)
  let list t = Jsont.map ~dec:(Option.value ~default:[]) ~enc:Option.some (Jsont.option (Jsont.list t))

  let error_jsont =
    Jsont.Object.map ~kind:"GraphQL error" (fun message type_ path locations extensions ->
        { message; type_ = Option.join type_; path; locations; extensions = Option.join extensions })
    |> Jsont.Object.mem "message" Jsont.string ~dec_absent:"" ~enc:(fun e -> e.message)
    |> Jsont.Object.opt_mem "type" (Jsont.option Jsont.string) ~enc:(fun e -> Some e.type_)
    |> Jsont.Object.mem "path" (list path_item_jsont) ~dec_absent:[] ~enc:(fun e -> e.path)
    |> Jsont.Object.mem "locations" (list location_jsont) ~dec_absent:[] ~enc:(fun e -> e.locations)
    |> Jsont.Object.opt_mem "extensions" (Jsont.option Jsont.json) ~enc:(fun e -> Some e.extensions)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish

  let errors_jsont =
    Jsont.Object.map ~kind:"GraphQL response" Fun.id
    |> Jsont.Object.mem "errors" (list error_jsont) ~dec_absent:[] ~enc:Fun.id
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish

  let reply_jsont data =
    Jsont.Object.map ~kind:"GraphQL response" (fun data errors -> { data = Option.join data; errors })
    |> Jsont.Object.opt_mem "data" (Jsont.option data) ~enc:(fun r -> Some r.data)
    |> Jsont.Object.mem "errors" (list error_jsont) ~dec_absent:[] ~enc:(fun r -> r.errors)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish

  let path_to_string path = String.concat "." (List.map (function Field f -> f | Index i -> string_of_int i) path)

  let code e =
    let ext =
      match e.extensions with
      | Some (Object (mems, _)) -> (
          match Jsont.Json.find_mem "code" mems with Some (_, String (c, _)) -> Some c | _ -> None)
      | _ -> None
    in
    match ext with Some _ -> ext | None -> e.type_

  let pp_error ppf e =
    Format.fprintf ppf "%s%s%s" e.message
      (match code e with Some k -> " (" ^ k ^ ")" | None -> "")
      (match e.path with [] -> "" | p -> " at " ^ path_to_string p)
end

module G = Response

type path = G.path_item list
type query
type mutation
type (+'node, +'self) connection

let path_to_string = G.path_to_string

module Error = struct
  type t =
    [ `Rejected of G.error list
    | `Field of path * G.error list
    | `Null of path
    | `Decode of path * string ]

  let errors : t -> _ = function `Rejected l | `Field (_, l) -> l | `Null _ | `Decode _ -> []

  let at = function [] -> "" | p -> " at " ^ path_to_string p
  let pp_errors ppf l = Format.pp_print_list ~pp_sep:(fun ppf () -> Format.fprintf ppf ";@ ") G.pp_error ppf l

  let pp ppf : t -> unit = function
    | `Rejected l -> Format.fprintf ppf "@[<hov 2>rejected:@ %a@]" pp_errors l
    | `Field ([], errors) -> Format.fprintf ppf "@[<hov 2>errors:@ %a@]" pp_errors errors
    | `Field (path, errors) -> Format.fprintf ppf "@[<hov 2>null%s:@ %a@]" (at path) pp_errors errors
    | `Null path -> Format.fprintf ppf "null%s" (at path)
    | `Decode (path, message) -> Format.fprintf ppf "cannot decode%s: %s" (at path) message
end

exception Fail of Error.t

(* The AST. *)

type arg = { a_name : string; a_type : string; a_value : Jsont.json }

type node =
  | Fld of fld
  | Typename
  | Cond of string * node list  (** [... on T { ... }] *)

and fld = { name : string; args : arg list; typ : string; sub : node list option }

(* Resolutions: the response key of each field, aligned with the nodes
   (the sub-selection's, for a field; the fragment's, for a type
   condition). *)
type res = Key of string * res array | Frag of res array

(* The errors of a reply, and those already attributed to a [null]. *)
type env = { errors : G.error array; used : bool array }

type 'a dec = env -> G.path_item list -> Jsont.object' -> res array -> int -> 'a
(* [dec env rpath obj rs off]: [rpath] is the object's path, reversed,
   [obj] its members, [rs.(off)...] the resolutions of the selection's
   nodes. *)

module Selection = struct
  type (+'a, +'k) t = { nodes : node list; len : int; dec : 'a dec }

  let pure x = { nodes = []; len = 0; dec = (fun _ _ _ _ _ -> x) }
  let map f s = { s with dec = (fun env rp obj rs off -> f (s.dec env rp obj rs off)) }

  let both a b =
    {
      nodes = a.nodes @ b.nodes;
      len = a.len + b.len;
      dec =
        (fun env rp obj rs off ->
          let x = a.dec env rp obj rs off in
          (x, b.dec env rp obj rs (off + a.len)));
    }

  let ( let+ ) s f = map f s
  let ( and+ ) = both

  let list l =
    {
      nodes = List.concat_map (fun s -> s.nodes) l;
      len = List.fold_left (fun n s -> n + s.len) 0 l;
      dec =
        (fun env rp obj rs off ->
          let _, l = List.fold_left (fun (off, acc) s -> (off + s.len, s.dec env rp obj rs off :: acc)) (off, []) l in
          List.rev l);
    }

  let key = function Key (k, _) -> k | Frag _ -> assert false
  let children = function Key (_, c) -> c | Frag _ -> assert false
  let fragment = function Frag c -> c | Key _ -> assert false

  let required s =
    {
      s with
      dec =
        (fun env rp obj rs off ->
          match s.dec env rp obj rs off with
          | Some v -> v
          | None ->
              let rp = match s.nodes with [ Fld _ ] -> G.Field (key rs.(off)) :: rp | _ -> rp in
              raise (Fail (`Null (List.rev rp))));
    }

  let catch s = { s with dec = (fun env rp obj rs off -> try Ok (s.dec env rp obj rs off) with Fail e -> Error e) }
  let fail rp message = raise (Fail (`Decode (List.rev rp, message)))

  let member rp (obj : Jsont.object') k =
    match List.find_opt (fun ((n, _), _) -> n = k) obj with Some (_, v) -> v | None -> fail rp ("no member " ^ k)

  let read_typename rp obj k =
    let rp = G.Field k :: rp in
    match member rp obj k with String (s, _) -> s | _ -> fail rp "__typename: not a string"

  let typename = { nodes = [ Typename ]; len = 1; dec = (fun _ rp obj rs off -> read_typename rp obj (key rs.(off))) }
end

let rec is_prefix p l = match (p, l) with [], _ -> true | x :: p, y :: l -> x = y && is_prefix p l | _ :: _, [] -> false

(* A [null] at [rpath]: fails with the errors at or under it, if any. *)
let null env rpath =
  let path = List.rev rpath in
  let owned = ref [] in
  Array.iteri
    (fun i (e : G.error) ->
      if is_prefix path e.path then (
        env.used.(i) <- true;
        owned := e :: !owned))
    env.errors;
  match !owned with [] -> () | l -> raise (Fail (`Field (path, List.rev l)))

module Field = struct
  type ('a, 'b) typ = {
    wrap : string -> string;
    dec : (env -> G.path_item list -> Jsont.json -> 'a) -> env -> G.path_item list -> Jsont.json -> 'b;
  }

  let named =
    {
      wrap = Fun.id;
      dec =
        (fun f env rp j ->
          match j with
          | Null _ ->
              null env rp;
              None
          | _ -> Some (f env rp j));
    }

  let non_null t =
    {
      wrap = (fun s -> t.wrap s ^ "!");
      dec = (fun f env rp j -> match t.dec f env rp j with Some v -> v | None -> raise (Fail (`Null (List.rev rp))));
    }

  let list t =
    {
      wrap = (fun s -> "[" ^ t.wrap s ^ "]");
      dec =
        (fun f env rp j ->
          match j with
          | Null _ ->
              null env rp;
              None
          | Array (l, _) -> Some (List.mapi (fun i x -> t.dec f env (G.Index i :: rp) x) l)
          | _ -> Selection.fail rp "not a list");
    }

  type arg = { name : string; typ : string; value : Jsont.json option }

  let opt name typ codec v =
    let value =
      Option.map
        (fun v ->
          match Jsont.Json.encode codec v with
          | Ok j -> j
          | Error e -> invalid_arg (Printf.sprintf "argument %s: %s" name e))
        v
    in
    { name; typ; value }

  let arg name typ codec v = opt name typ codec (Some v)

  let present (l : arg list) =
    List.filter_map (fun (a : arg) -> Option.map (fun a_value -> { a_name = a.name; a_type = a.typ; a_value }) a.value) l

  let field ?(args = []) name tname ty sub dec : (_, _) Selection.t =
    let f = { name; args = present args; typ = ty.wrap tname; sub } in
    {
      nodes = [ Fld f ];
      len = 1;
      dec =
        (fun env rp obj rs off ->
          let k = Selection.key rs.(off) in
          let rp = G.Field k :: rp in
          ty.dec (dec (Selection.children rs.(off))) env rp (Selection.member rp obj k));
    }

  let scalar ?args name tname ty codec =
    field ?args name tname ty None (fun _ _ rp j ->
        match Jsont.Json.decode codec j with Ok v -> v | Error e -> Selection.fail rp e)

  let obj ?args name tname ty (sel : (_, _) Selection.t) =
    field ?args name tname ty (Some sel.nodes) (fun rs env rp j ->
        match j with Object (obj, _) -> sel.dec env rp obj rs 0 | _ -> Selection.fail rp "not an object")

  let on tname possible (sel : (_, _) Selection.t) : (_, _) Selection.t =
    {
      nodes = [ Typename; Cond (tname, sel.nodes) ];
      len = 2;
      dec =
        (fun env rp obj rs off ->
          if List.mem (Selection.read_typename rp obj (Selection.key rs.(off))) possible then
            Some (sel.dec env rp obj (Selection.fragment rs.(off + 1)) 0)
          else None);
    }

  type ('a, 'k) case = { tname : string; possible : string list; nodes : node list; cdec : 'a dec }

  let case tname possible (sel : (_, _) Selection.t) = { tname; possible; nodes = sel.nodes; cdec = sel.dec }

  let cases l ~other : (_, _) Selection.t =
    let l = List.filter_map Fun.id l in
    {
      nodes = Typename :: List.map (fun c -> Cond (c.tname, c.nodes)) l;
      len = 1 + List.length l;
      dec =
        (fun env rp obj rs off ->
          let t = Selection.read_typename rp obj (Selection.key rs.(off)) in
          let rec find i = function
            | [] -> other t
            | c :: _ when List.mem t c.possible -> c.cdec env rp obj (Selection.fragment rs.(off + 1 + i)) 0
            | _ :: l -> find (i + 1) l
          in
          find 0 l);
    }
end

module Scalar = struct
  let fail fmt = Printf.ksprintf (fun e -> Jsont.Error.msg Jsont.Meta.none e) fmt

  (* A number as written: the shortest form that reads back the same. *)
  let number_text f =
    let short = Printf.sprintf "%.15g" f in
    if float_of_string_opt short = Some f then short else Printf.sprintf "%.17g" f

  (* A decimal integer, with an optional sign: no other syntax (hex,
     underscores), unlike Int64.of_string. *)
  let of_decimal s =
    let n = String.length s in
    let start = if n > 0 && (s.[0] = '-' || s.[0] = '+') then 1 else 0 in
    let rec digits i = i >= n || (match s.[i] with '0' .. '9' -> digits (i + 1) | _ -> false) in
    if n > start && digits start then Int64.of_string_opt (if s.[0] = '+' then String.sub s 1 (n - 1) else s) else None

  (* Integral only; beyond 2^53, jsont's float is not exact: its value. *)
  let of_number f =
    if Float.is_integer f && f >= -9.223372036854775808e18 && f < 9.223372036854775808e18 then Some (Int64.of_float f)
    else None

  let integer ~kind ~enc =
    Jsont.any ~kind
      ~dec_number:
        (Jsont.map ~kind
           ~dec:(fun f -> match of_number f with Some v -> v | None -> fail "%s is not %s" (number_text f) kind)
           Jsont.number)
      ~dec_string:
        (Jsont.map ~kind ~dec:(fun s -> match of_decimal s with Some v -> v | None -> fail "%S is not %s" s kind) Jsont.string)
      ~enc:(fun _ -> enc) ()

  let int = integer ~kind:"Int" ~enc:Jsont.int64
  let big_int = integer ~kind:"BigInt" ~enc:Jsont.int64_as_string

  let one_line s =
    String.concat " " (List.filter (( <> ) "") (String.split_on_char ' ' (String.map (function '\n' -> ' ' | c -> c) s)))

  (* Without an offset, UTC. *)
  let date_time_of_string s =
    match (Ptime.of_rfc3339 ~strict:false s, lazy (Ptime.of_rfc3339 ~strict:false (s ^ "Z"))) with
    | Ok (t, _, _), _ | Error _, (lazy (Ok (t, _, _))) -> Ok t
    | Error (`RFC3339 (_, e)), _ ->
        Error (Printf.sprintf "%S is not a date-time: %s" s (one_line (Format.asprintf "%a" Ptime.pp_rfc3339_error e)))

  (* The fractional digits needed, at most 9. *)
  let frac_digits t =
    let _, ps = Ptime.Span.to_d_ps (Ptime.frac_s t) in
    let ns = Int64.to_int (Int64.div ps 1000L) in
    if ns = 0 then 0
    else
      let rec strip n d = if n mod 10 = 0 then strip (n / 10) (d - 1) else d in
      strip ns 9

  let date_time_to_string t = Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:(frac_digits t) t

  let digits s i n =
    let rec go k acc =
      if k = n then Some acc
      else match s.[i + k] with '0' .. '9' as c -> go (k + 1) ((acc * 10) + Char.code c - 48) | _ -> None
    in
    go 0 0

  let date_of_string s =
    let parsed =
      if String.length s <> 10 || s.[4] <> '-' || s.[7] <> '-' then None
      else
        match (digits s 0 4, digits s 5 2, digits s 8 2) with
        | Some y, Some m, Some d when Ptime.of_date (y, m, d) <> None -> Some (y, m, d)
        | _ -> None
    in
    match parsed with Some d -> Ok d | None -> Error (Printf.sprintf "%S is not a date (YYYY-MM-DD)" s)

  let date_to_string (y, m, d) = Printf.sprintf "%04d-%02d-%02d" y m d

  (* A string codec; other kinds of values fail with the expected kind. *)
  let of_string ~kind ~enc of_string =
    let t = Jsont.map ~kind ~dec:(fun s -> match of_string s with Ok v -> v | Error e -> fail "%s" e) ~enc Jsont.string in
    Jsont.any ~kind ~dec_string:t ~enc:(fun _ -> t) ()

  let date_time = of_string ~kind:"DateTime" ~enc:date_time_to_string date_time_of_string
  let date = of_string ~kind:"Date" ~enc:date_to_string date_of_string
end

module Id = struct
  type 'k t = string

  let of_string s = s
  let to_string s = s
  let jsont = Jsont.string
  let equal = String.equal
  let compare = String.compare
  let pp = Format.pp_print_string
end

module Connection = struct
  type page_info = { has_next_page : bool; end_cursor : string option }

  (* [[T]] whatever the schema says ([[T!]!] would print the same): the
     type only tells the [nodes] fields of one object apart, which are
     all of the same type. *)
  let nodes_typ : ('a, 'a list) Field.typ =
    {
      wrap = (fun s -> "[" ^ s ^ "]");
      dec =
        (fun f env rp j ->
          match j with
          | Null _ ->
              null env rp;
              []
          | Array (l, _) ->
              List.concat
                (List.mapi
                   (fun i x ->
                     let rp = G.Index i :: rp in
                     match x with
                     | Jsont.Null _ ->
                         null env rp;
                         []
                     | _ -> [ f env rp x ])
                   l)
          | _ -> Selection.fail rp "not a list");
    }

  let nodes sel = Field.obj "nodes" "Node" nodes_typ sel

  let page_info =
    let open Selection in
    Field.obj "pageInfo" "PageInfo"
      Field.(non_null named)
      (let+ has_next_page = Field.scalar "hasNextPage" "Boolean" Field.(non_null named) Jsont.bool
       and+ end_cursor = Field.scalar "endCursor" "String" Field.named Jsont.string in
       { has_next_page; end_cursor })

  let page_info_jsont =
    Jsont.Object.map ~kind:"pageInfo" (fun has_next_page end_cursor -> { has_next_page; end_cursor = Option.join end_cursor })
    |> Jsont.Object.mem "hasNextPage" Jsont.bool ~dec_absent:false ~enc:(fun p -> p.has_next_page)
    |> Jsont.Object.opt_mem "endCursor" (Jsont.option Jsont.string) ~enc:(fun p -> Some p.end_cursor)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish

  let jsont node =
    Jsont.Object.map ~kind:"connection" (fun nodes page_info -> (List.filter_map Fun.id nodes, page_info))
    |> Jsont.Object.mem "nodes" (G.list (Jsont.option node)) ~dec_absent:[] ~enc:(fun (n, _) -> List.map Option.some n)
    |> Jsont.Object.mem "pageInfo" page_info_jsont ~dec_absent:{ has_next_page = false; end_cursor = None } ~enc:snd
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
end

module Input = struct
  type 'k t = (string * Jsont.json) list
  type field = (string * Jsont.json) option

  let field name codec v =
    match Jsont.Json.encode codec v with
    | Ok j -> Some (name, j)
    | Error e -> invalid_arg (Printf.sprintf "input field %s: %s" name e)
  let opt name codec = function None -> None | Some v -> field name codec v
  let make l = List.filter_map Fun.id l
  let clear name t = List.filter (fun (n, _) -> n <> name) t @ [ (name, Jsont.Json.null ()) ]
  let to_json t = Jsont.Json.object' (List.map (fun (n, v) -> Jsont.Json.mem (Jsont.Json.name n) v) t)
  let jsont = Jsont.map ~kind:"input object" ~enc:to_json Jsont.json
end

(* Resolution: merging, aliases, and the blocks to print. *)

type group = {
  gid : int;
  gname : string;
  gargs : arg list;
  gtyp : string;
  leaf : bool;
  conds : string list;  (** The type conditions it is under, innermost first. *)
  mutable key : string;
  mutable occs : (node list * res array ref) list;  (** Reversed. *)
  mutable block : block option;  (** The merged sub-selection. *)
  mutable vars : string list option;  (** Assigned when printed. *)
}

and block = { mutable items : item list  (** Reversed. *) }
and item = I_group of group | I_typename | I_cond of string * block

type skeleton = S_field of group * res array ref | S_typename | S_cond of skeleton array

let same_args a b =
  List.length a = List.length b
  && List.for_all2 (fun x y -> x.a_name = y.a_name && x.a_type = y.a_type && Jsont.Json.equal x.a_value y.a_value) a b

let rec resolve ~merge nodes =
  let groups = ref [] and n = ref 0 in
  (* Leaves merge across type conditions (they are the same field), and
     fields with a sub-selection only under the same ones: elsewhere, they
     get their own response key rather than the sub-selections of the
     others. *)
  let group conds (f : fld) =
    let leaf = f.sub = None in
    match
      if merge then
        List.find_opt
          (fun g ->
            g.gname = f.name && g.gtyp = f.typ && g.leaf = leaf && same_args g.gargs f.args && (leaf || g.conds = conds))
          !groups
      else None
    with
    | Some g -> g
    | None ->
        incr n;
        let g =
          {
            gid = !n;
            gname = f.name;
            gargs = f.args;
            gtyp = f.typ;
            leaf;
            conds;
            key = f.name;
            occs = [];
            block = None;
            vars = None;
          }
        in
        groups := g :: !groups;
        g
  in
  let add block item =
    let present =
      List.exists
        (fun i -> match (i, item) with I_group g, I_group g' -> g.gid = g'.gid | I_typename, I_typename -> true | _ -> false)
        block.items
    in
    if not present then block.items <- item :: block.items
  in
  let cond block t =
    match List.find_map (function I_cond (t', b) when t' = t -> Some b | _ -> None) block.items with
    | Some b -> b
    | None ->
        let b = { items = [] } in
        block.items <- I_cond (t, b) :: block.items;
        b
  in
  let rec walk conds block nodes =
    Array.of_list
      (List.map
         (function
           | Fld f ->
               let g = group conds f in
               let r = ref [||] in
               g.occs <- (Option.value f.sub ~default:[], r) :: g.occs;
               add block (I_group g);
               S_field (g, r)
           | Typename ->
               add block I_typename;
               S_typename
           | Cond (t, nodes) -> S_cond (walk (t :: conds) (cond block t) nodes))
         nodes)
  in
  let top = { items = [] } in
  let sk = walk [] top nodes in
  let groups = List.rev !groups in
  (* Response keys: a field's name, unless several groups have it. *)
  let count name = List.length (List.filter (fun g -> g.gname = name) groups) in
  let used = Hashtbl.create 17 in
  Hashtbl.replace used "__typename" ();
  List.iter (fun g -> if count g.gname = 1 then Hashtbl.replace used g.gname ()) groups;
  let next = Hashtbl.create 17 in
  List.iter
    (fun g ->
      if count g.gname > 1 then begin
        let rec fresh i =
          let k = Printf.sprintf "%s_%d" g.gname i in
          if Hashtbl.mem used k then fresh (i + 1) else (k, i)
        in
        let k, i = fresh (Option.value (Hashtbl.find_opt next g.gname) ~default:1) in
        Hashtbl.replace used k ();
        Hashtbl.replace next g.gname (i + 1);
        g.key <- k
      end)
    groups;
  (* Sub-selections: those of a group's occurrences, resolved together. *)
  List.iter
    (fun g ->
      if not g.leaf then begin
        let occs = List.rev g.occs in
        let res, block = resolve ~merge:true (List.concat_map fst occs) in
        g.block <- Some block;
        ignore
          (List.fold_left
             (fun off (sub, r) ->
               let len = List.length sub in
               r := Array.sub res off len;
               off + len)
             0 occs)
      end)
    groups;
  let rec res = function
    | S_field (g, r) -> Key (g.key, !r)
    | S_typename -> Key ("__typename", [||])
    | S_cond a -> Frag (Array.map res a)
  in
  (Array.map res sk, top)

(* Printing. *)

(* [compact]: no newlines or indentation, and spaces only between names. *)
type printer = {
  buf : Buffer.t;
  compact : bool;
  mutable vars : (string * string * Jsont.json) list;
  var_names : (string, unit) Hashtbl.t;
}

let rec items block =
  List.filter (function I_cond (_, b) -> items b <> [] | I_group _ | I_typename -> true) (List.rev block.items)

let rec print_set p indent block =
  let b = p.buf in
  let items = match items block with [] -> [ I_typename ] | l -> l in
  if p.compact then begin
    Buffer.add_char b '{';
    List.iteri
      (fun i item ->
        (* A space between two names only: not after [}] or [)], nor
           before [...]. *)
        (match item with
        | I_cond _ -> ()
        | I_group _ | I_typename ->
            if i > 0 then
              match Buffer.nth b (Buffer.length b - 1) with
              | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> Buffer.add_char b ' '
              | _ -> ());
        print_item p indent item)
      items;
    Buffer.add_char b '}'
  end
  else begin
    Buffer.add_string b "{\n";
    List.iter
      (fun item ->
        Buffer.add_string b (String.make (2 * (indent + 1)) ' ');
        print_item p (indent + 1) item;
        Buffer.add_char b '\n')
      items;
    Buffer.add_string b (String.make (2 * indent) ' ' ^ "}")
  end

and print_item p indent item =
  let b = p.buf in
  let sep = if p.compact then "" else " " in
  match item with
  | I_typename -> Buffer.add_string b "__typename"
  | I_cond (t, block) ->
      Buffer.add_string b ("..." ^ sep ^ "on " ^ t ^ sep);
      print_set p indent block
  | I_group g ->
      if g.key <> g.gname then Buffer.add_string b (g.key ^ ":" ^ sep);
      Buffer.add_string b g.gname;
      let vars =
        match g.vars with
        | Some v -> v
        | None ->
            let v = List.map (fun a -> variable p a) g.gargs in
            g.vars <- Some v;
            v
      in
      if g.gargs <> [] then begin
        Buffer.add_char b '(';
        Buffer.add_string b (String.concat ("," ^ sep) (List.map2 (fun a v -> a.a_name ^ ":" ^ sep ^ "$" ^ v) g.gargs vars));
        Buffer.add_char b ')'
      end;
      Option.iter
        (fun block ->
          Buffer.add_string b sep;
          print_set p indent block)
        g.block

(* A variable for an argument: named after it, numbered from 2 if the
   name is taken. *)
and variable p a =
  let rec fresh i =
    let v = if i = 1 then a.a_name else Printf.sprintf "%s_%d" a.a_name i in
    if Hashtbl.mem p.var_names v then fresh (i + 1) else v
  in
  let v = fresh 1 in
  Hashtbl.replace p.var_names v ();
  p.vars <- (v, a.a_type, a.a_value) :: p.vars;
  v

module Request = struct
  type t = { query : string; variables : (string * Jsont.json) list; operation_name : string option }

  let to_json r =
    let mem n v = Jsont.Json.mem (Jsont.Json.name n) v in
    Jsont.Json.object'
      ([ mem "query" (Jsont.Json.string r.query) ]
      @ (match r.variables with [] -> [] | l -> [ mem "variables" (Jsont.Json.object' (List.map (fun (n, v) -> mem n v) l)) ])
      @ match r.operation_name with Some o -> [ mem "operationName" (Jsont.Json.string o) ] | None -> [])

  let is_mutation query =
    let n = String.length query in
    let rec skip i =
      if i >= n then i
      else
        match query.[i] with
        | ' ' | '\t' | '\n' | '\r' | ',' -> skip (i + 1)
        | '#' -> ( match String.index_from_opt query i '\n' with Some j -> skip (j + 1) | None -> n)
        | _ -> i
    in
    let i = skip 0 in
    i + 8 <= n && String.sub query i 8 = "mutation"
end

type plan = { request : Request.t; res : res array }

let plan ~mutation ?(compact = false) ?operation_name (sel : (_, _) Selection.t) =
  let res, block = resolve ~merge:(not mutation) sel.nodes in
  let p = { buf = Buffer.create 256; compact; vars = []; var_names = Hashtbl.create 17 } in
  print_set p 0 block;
  let body = Buffer.contents p.buf in
  let vars = List.rev p.vars in
  let sep = if compact then "" else " " in
  let query =
    String.concat ""
      [
        (if mutation then "mutation" else "query");
        (match operation_name with Some o -> " " ^ o | None -> "");
        (match vars with
        | [] -> ""
        | l -> "(" ^ String.concat ("," ^ sep) (List.map (fun (v, t, _) -> "$" ^ v ^ ":" ^ sep ^ t) l) ^ ")");
        sep;
        body;
        (if compact then "" else "\n");
      ]
  in
  { request = { query; variables = List.map (fun (v, _, j) -> (v, j)) vars; operation_name }; res }

let decode_plan plan (sel : (_, _) Selection.t) (reply : Jsont.json G.reply) =
  match reply.data with
  | None -> (
      match reply.errors with
      | [] -> Error (`Decode ([], "no data"))
      | l -> Error (`Rejected l))
  | Some (Object (obj, _)) -> (
      let errors = Array.of_list reply.errors in
      let env = { errors; used = Array.make (Array.length errors) false } in
      match sel.dec env [] obj plan.res 0 with
      | v -> (
          match List.filteri (fun i _ -> not env.used.(i)) reply.errors with
          | [] -> Ok v
          | errors -> Error (`Field ([], errors)))
      | exception Fail e -> Error e)
  | Some _ -> Error (`Decode ([], "data: not an object"))

module Root (M : sig
  type k

  val mutation : bool
end) =
struct
  type 'a t = ('a, M.k) Selection.t

  let request ?compact ?operation_name sel = (plan ~mutation:M.mutation ?compact ?operation_name sel).request
  let decode sel reply = decode_plan (plan ~mutation:M.mutation sel) sel reply

  let prepare ?compact ?operation_name sel =
    let p = plan ~mutation:M.mutation ?compact ?operation_name sel in
    (p.request, decode_plan p sel)
end

module Query = Root (struct
  type k = query

  let mutation = false
end)

module Mutation = Root (struct
  type k = mutation

  let mutation = true
end)
