(* Graphql_select without a transport: fields defined as generated code
   would, a document printed, canned responses decoded. *)
open Graphql_select
open Selection

type repository
type issue
type union

let name : (string, repository) Selection.t = Field.scalar "name" "String" Field.(non_null named) Jsont.string
let title : (string, issue) Selection.t = Field.scalar "title" "String" Field.(non_null named) Jsont.string
let state : (string, issue) Selection.t = Field.scalar "state" "IssueState" Field.(non_null named) Jsont.string
let pr_state : (string, union) Selection.t = Field.scalar "state" "PullRequestState" Field.(non_null named) Jsont.string

let repository ~owner ~name (sel : ('a, repository) Selection.t) : ('a option, query) Selection.t =
  Field.obj "repository" "Repository" Field.named
    ~args:[ Field.arg "owner" "String!" Jsont.string owner; Field.arg "name" "String!" Jsont.string name ]
    sel

let issues ?first (sel : ('a, issue) Selection.t) : ('a list, repository) Selection.t =
  Field.obj "issues" "IssueConnection" Field.(non_null named) ~args:[ Field.opt "first" "Int" Jsont.int first ] (Connection.nodes sel)

let item (sel : ('a, union) Selection.t) : ('a option, issue) Selection.t = Field.obj "item" "Item" Field.named sel

let q =
  let+ a = catch (repository ~owner:"ocaml" ~name:"dune" (let+ n = name and+ i = issues ~first:2 title in (n, i)))
  and+ b = catch (repository ~owner:"ocaml" ~name:"nope" name)
  and+ c = repository ~owner:"ocaml" ~name:"dune" (issues ~first:2 (let+ s = state and+ k = item (Field.on "PullRequest" [ "PullRequest" ] pr_state) in (s, k))) in
  (a, b, c)

let pp_error_t ppf e = Error.pp ppf e

let () =
  print_endline "compact:";
  print_endline (Query.request ~compact:true q).query;
  let r = Query.request q in
  print_string r.query;
  List.iter (fun (v, j) -> Printf.printf "  $%s = %s\n" v (Result.get_ok (Jsont_bytesrw.encode_string Jsont.json j))) r.variables;
  let decode body =
    match Jsont_bytesrw.decode_string (Response.reply_jsont Jsont.json) body with
    | Error e -> print_endline ("cannot parse: " ^ e)
    | Ok reply -> (
        match Query.decode q reply with
        | Ok (a, b, c) ->
            let res pp ppf = function Ok v -> pp ppf v | Error e -> Format.fprintf ppf "Error (%a)" pp_error_t e in
            let opt pp ppf = function Some v -> pp ppf v | None -> Format.fprintf ppf "None" in
            Format.printf "ok: %a; %a; %d issue(s)@."
              (res (opt (fun ppf (n, l) -> Format.fprintf ppf "%s [%s]" n (String.concat ", " l))))
              a
              (res (opt Format.pp_print_string))
              b
              (match c with Some l -> List.length l | None -> 0)
        | Error e -> Format.printf "error: %a@." pp_error_t e)
  in
  decode
    {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":"A","state":"OPEN","item":{"__typename":"PullRequest","state":"MERGED"}},null]}},
       "repository_2":null},
       "errors":[{"type":"NOT_FOUND","path":["repository_2"],"message":"no such repository"}]}|};
  decode
    {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":"A","state":"OPEN","item":null}]}},"repository_2":{"name":"x"}},
       "errors":[{"message":"boom","path":["repository_1","issues","nodes",0,"item","state"]}]}|};
  decode {|{"data":null,"errors":[{"message":"Field 'x' doesn't exist","path":["query","x"]}]}|};
  decode {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":1}]}},"repository_2":null}}|}

(* jsont styles its messages with ANSI escapes when it thinks the output
   is a terminal (it depends on the environment): drop them. *)
let strip_styles s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      if s.[i] = '\027' && i + 1 < n && s.[i + 1] = '[' then (
        let j = ref (i + 2) in
        while !j < n && not (s.[!j] >= '@' && s.[!j] <= '~') do incr j done;
        go (!j + 1))
      else (Buffer.add_char b s.[i]; go (i + 1))
  in
  go 0;
  Buffer.contents b

(* Scalars: Int and BigInt as int64, DateTime and Date as Ptime values. *)
let () =
  print_endline "scalars:";
  let dec name codec pp s =
    match Jsont_bytesrw.decode_string codec s with
    | Ok v -> Format.printf "  %s %s: %a@." name s pp v
    | Error e -> Format.printf "  %s %s: error: %s@." name s (String.concat " " (String.split_on_char '\n' (strip_styles e)))
  in
  let enc name codec v = Printf.printf "  %s written: %s\n" name (Result.get_ok (Jsont_bytesrw.encode_string codec v)) in
  let i64 ppf = Format.fprintf ppf "%Ld" in
  List.iter (dec "Int" Scalar.int i64) [ "42"; {|"-3000000001"|}; "1.5"; {|"0x10"|}; "true" ];
  List.iter (dec "BigInt" Scalar.big_int i64) [ {|"9223372036854775807"|}; "3000000001" ];
  enc "Int" Scalar.int 3000000001L;
  enc "BigInt" Scalar.big_int 9223372036854775807L;
  let time = Ptime.pp_rfc3339 ~frac_s:9 () in
  List.iter (dec "DateTime" Scalar.date_time time)
    [
      {|"2026-12-02T10:15:40Z"|};
      {|"2026-12-02T10:15:40.123Z"|};
      {|"2026-12-02T11:15:40.123456789+01:00"|};
      {|"2026-12-02T10:15:40"|};
      {|"2026-12-02 10:15:40z"|};
      {|"2026-12-02"|};
      "0";
    ];
  enc "DateTime" Scalar.date_time (Option.get (Ptime.of_date_time ((2026, 12, 2), ((10, 15, 40), 3600))));
  enc "DateTime (ms)" Scalar.date_time
    (Option.get (Ptime.add_span (Ptime.of_date (2026, 12, 2) |> Option.get) (Ptime.Span.of_float_s 0.25 |> Option.get)));
  let date ppf (y, m, d) = Format.fprintf ppf "(%d, %d, %d)" y m d in
  List.iter (dec "Date" Scalar.date date) [ {|"2026-12-02"|}; {|"2026-02-30"|}; {|"2026-12-2"|} ];
  enc "Date" Scalar.date (2026, 1, 9)

(* Error codes: extensions.code, else a top-level type. *)
let () =
  print_endline "codes:";
  List.iter
    (fun body ->
      match Jsont_bytesrw.decode_string Response.error_jsont body with
      | Ok e -> Format.printf "  %s: %s (%a)@." body (Option.value (Response.code e) ~default:"-") Response.pp_error e
      | Error e -> print_endline e)
    [
      {|{"message":"m","extensions":{"code":"RATELIMITED"}}|};
      {|{"message":"m","type":"NOT_FOUND","path":["repository"]}|};
      {|{"message":"m","type":"NOT_FOUND","extensions":{"code":"GRAPHQL_VALIDATION_FAILED"}}|};
      {|{"message":"m","extensions":{"code":42,"cost":1}}|};
      {|{"message":"m"}|};
    ]
