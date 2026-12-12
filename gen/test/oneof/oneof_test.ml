(* Groups of alternatives (x-oneof): the generated types, values decoded
   and encoded back, constructors, patches, and the bodies the operations
   send (gcloud's cases, from its gen/test/oneof). *)

module P = Oneof_things.Things
module T = P.Thing
module N = P.Node

let encode c v =
  match Jsont_bytesrw.encode_string c v with Ok s -> s | Error _ -> "error"

let body what op =
  match Openapi_runner.to_http ~base_url:"https://x/" ~auth:(Headers []) op with
  | r ->
      Printf.printf "%s: %s %s %s\n" what r.meth r.url
        (Option.value ~default:"(no body)" r.body)
  | exception Invalid_argument _ -> Printf.printf "%s: Invalid_argument\n" what

(* The lines of a file from the one starting with [first], after the one
   starting with [after], to the next one starting with [last]. *)
let section ?(after = "") f first last =
  let lines =
    String.split_on_char '\n' (In_channel.with_open_text f In_channel.input_all)
  in
  let rec drop prefix = function
    | [] -> []
    | l :: r as all ->
        if String.starts_with ~prefix l then all else drop prefix r
  in
  let drop =
    if after = "" then drop first else fun ls -> drop first (drop after ls)
  in
  let rec take = function
    | [] -> []
    | l :: r -> if String.starts_with ~prefix:last l then [ l ] else l :: take r
  in
  List.iter print_endline
    (match drop lines with [] -> [] | l :: r -> l :: take r)

let time s =
  match Ptime.of_rfc3339 s with Ok (t, _, _) -> t | Error _ -> assert false

let opt f = function None -> "-" | Some v -> f v

(* The groups of a decoded Thing, by constructor. *)
let groups (t : T.t) =
  String.concat " "
    [
      "expiration="
      ^ opt
          (function
            | T.Expire_time t -> "Expire_time " ^ Ptime.to_rfc3339 t
            | Ttl s -> "Ttl " ^ s)
          t.expiration;
      "source="
      ^ opt
          (function
            | T.Gcs_uri s -> Printf.sprintf "Gcs_uri %S" s
            | Blob b -> "Blob " ^ encode P.Blob.jsont b
            | Size n -> Printf.sprintf "Size %LdL" n)
          t.source;
      "retries="
      ^ opt
          (function
            | T.Max_retries n -> Printf.sprintf "Max_retries %d" n
            | No_retry b -> Printf.sprintf "No_retry %b" b)
          t.retries;
      "kind="
      ^ opt
          (function
            | T.Null_value -> "Null_value"
            | String_value s -> Printf.sprintf "String_value %S" s
            | List_value l -> Printf.sprintf "List_value (%d)" (List.length l)
            | Struct_value m ->
                Printf.sprintf "Struct_value (%d)"
                  (Openapi_runtime.String_map.cardinal m))
          t.kind;
      "result="
      ^ opt
          (function
            | T.Error s -> "Error " ^ encode P.Status.jsont s
            | Response _ -> "Response")
          t.result;
      "type="
      ^ opt
          (function
            | T.By_user s -> "By_user " ^ s | By_group s -> "By_group " ^ s)
          t.type_;
      "origin="
      ^ opt
          (function
            | T.Created_by s -> "Created_by " ^ s
            | Created_from s -> "Created_from " ^ s)
          t.origin;
      "status="
      ^ opt
          (function
            | T.Code c -> "Code " ^ P.Thing_code.to_string c
            | Detail s -> Printf.sprintf "Detail %S" s)
          t.status;
      "strategy="
      ^ opt
          (function
            | T.None_ b -> Printf.sprintf "None_ %b" b
            | All b -> Printf.sprintf "All %b" b)
          t.strategy;
      "only_one=" ^ opt Fun.id t.only_one;
      Printf.sprintf "priority=%d" t.priority;
      "rank=" ^ opt string_of_int t.rank;
      "unannotated=" ^ opt Fun.id t.unannotated;
    ]

let decode what s =
  match Jsont_bytesrw.decode_string T.jsont s with
  | Ok t ->
      Printf.printf "%s: %s\n  %s\n  encoded back: %s\n" what s (groups t)
        (encode T.jsont t)
  | Error _ -> Printf.printf "%s: %s\n  error (as for any member)\n" what s

let rec node (n : N.t) =
  Printf.sprintf "{%s%s}"
    (match n.label with Some l -> l ^ " " | None -> "")
    (opt
       (function N.Leaf s -> "Leaf " ^ s | Node n -> "Node " ^ node n)
       n.kind)

let () =
  print_endline "== interfaces";
  section "things.mli" "module Thing : sig" "  val jsont";
  section ~after:"module Thing : sig" "things.mli" "  val make :" "    t";
  section ~after:"module Thing : sig" "things.mli" "  val patch :" "    patch";
  section "things.mli" "module Node : sig" "  val jsont"

let () =
  print_endline "== decoding";
  decode "none" {|{"name":"a"}|};
  decode "one" {|{"ttl":"3.5s"}|};
  decode "one" {|{"expireTime":"2026-12-03T10:00:00Z"}|};
  decode "one, a record" {|{"blob":{"contentType":"text/plain"}}|};
  decode "one, int64" {|{"size":"9007199254740993"}|};
  decode "several (invalid): the first in the members' order is kept"
    {|{"ttl":"1s","expireTime":"2026-12-03T10:00:00Z","gcsUri":"gs://b/o","size":1}|};
  decode "null alternatives are absent" {|{"expireTime":null,"ttl":"2s"}|};
  decode "all null" {|{"expireTime":null,"ttl":null}|};
  decode "zeros are values" {|{"maxRetries":0,"gcsUri":""}|};
  decode "false" {|{"noRetry":false}|};
  decode "x-oneof-null: null is the value" {|{"nullValue":null}|};
  decode "x-oneof-null, as a string" {|{"nullValue":"NULL_VALUE"}|};
  decode "a list" {|{"listValue":[1,"a",null]}|};
  decode "an object" {|{"structValue":{"a":1}}|};
  decode "result" {|{"error":{"code":5,"message":"not found"}}|};
  decode "result" {|{"response":{"@type":"x"}}|};
  decode
    "unknown alternative (not in the specification): skipped, as any unknown \
     member"
    {|{"ttlDays":3}|};
  decode "unknown alternative and a known one" {|{"ttlDays":3,"ttl":"4s"}|};
  decode "read-only alternatives" {|{"byGroup":"g","createdFrom":"f"}|};
  decode "an enum alternative" {|{"code":"FAILED"}|};
  decode "an enum alternative at its first value (present: sent back)"
    {|{"code":"CODE_UNSPECIFIED"}|};
  decode "an enum alternative, unknown value" {|{"code":"NEW_CODE"}|};
  decode "constructor None_" {|{"none":true}|};
  decode "outside groups"
    {|{"onlyOne":"o","priority":2,"rank":3,"unannotated":"u"}|};
  decode "wrong type in an alternative" {|{"ttl":true}|};
  List.iter
    (fun s ->
      match Jsont_bytesrw.decode_string N.jsont s with
      | Ok n ->
          Printf.printf "node: %s\n  %s\n  encoded back: %s\n" s (node n)
            (encode N.jsont n)
      | Error _ -> Printf.printf "node: %s\n  error\n" s)
    [
      {|{"label":"a","node":{"label":"b","node":{"leaf":"c"}}}|};
      {|{"leaf":"x","node":{"leaf":"y"}}|};
    ]

let () =
  print_endline "== encoding";
  let show what t = Printf.printf "%s: %s\n" what (encode T.jsont t) in
  show "make" (T.make ());
  show "make ~expiration:(Ttl \"90s\")" (T.make ~expiration:(Ttl "90s") ());
  show "make ~expiration:(Expire_time _)"
    (T.make ~expiration:(Expire_time (time "2026-12-03T10:00:00Z")) ());
  show "make ~retries:(Max_retries 0) ~source:(Gcs_uri \"\")"
    (T.make ~retries:(Max_retries 0) ~source:(Gcs_uri "") ());
  show "make ~kind:Null_value" (T.make ~kind:Null_value ());
  show "make ~status:(Code CODE_UNSPECIFIED)"
    (T.make ~status:(Code CODE_UNSPECIFIED) ());
  show "make ~result:(Error _)"
    (T.make ~result:(Error (P.Status.make ~code:5 ~message:"m" ())) ());
  show "make ~tree:(Node (Leaf _))"
    (T.make ~tree:(N.make ~kind:(Node (N.make ~kind:(Leaf "l") ())) ()) ());
  show "a record literal"
    { (T.make ()) with name = Some "n"; source = Some (Size 3L) }

let () =
  print_endline "== patches";
  let show what (p : T.patch) =
    Printf.printf "%s: %s\n" what (encode Jsont.json (p :> Jsont.json))
  in
  show "patch ~expiration:(Some (Ttl \"3s\"))"
    (T.patch ~expiration:(Some (Ttl "3s")) ());
  show "patch ~expiration:None" (T.patch ~expiration:None ());
  show "patch ~kind:(Some Null_value)" (T.patch ~kind:(Some Null_value) ());
  show "patch ~kind:None" (T.patch ~kind:None ());
  show "patch ~type_:(Some (By_group _)) (read-only: only removes the others)"
    (T.patch ~type_:(Some (By_group "g")) ());
  show "patch ~type_:(Some (By_user _))"
    (T.patch ~type_:(Some (By_user "u")) ());
  let before =
    T.make ~expiration:(Expire_time (time "2026-12-03T10:00:00Z")) ()
  in
  show "patch_of ~before:(Expire_time _) (Ttl _)"
    (T.patch_of ~before { before with expiration = Some (Ttl "3s") });
  show "patch_of ~before:(Expire_time _) (no expiration)"
    (T.patch_of ~before { before with expiration = None });
  show "patch_of, read-only alternatives left out"
    (T.patch_of
       (T.make ~origin:(Created_by "u") ~type_:(By_group "g") ~name:"n" ()));
  show "patch_of ~before:(By_group _) (By_user _)"
    (T.patch_of
       ~before:(T.make ~type_:(By_group "g") ())
       (T.make ~type_:(By_user "u") ()))

let () =
  print_endline "== bodies";
  let name = "t" in
  body "patch (merge patch)"
    (P.patch ~name
       ~body:(T.patch ~expiration:(Some (Ttl "5s")) ~source:None ())
       ());
  body "replace (PUT)"
    (P.replace ~name
       ~body:(T.make ~expiration:(Ttl "5s") ~kind:Null_value ())
       ())
