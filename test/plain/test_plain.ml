(* Error messages of the runtime, with jsont styling its own (see dune):
   none holds an ANSI escape. *)
module R = Openapi_runtime

let styled s = String.contains s '\027'

let show name s =
  Printf.printf "%-28s %s: %s\n" name
    (if styled s then "STYLED" else "plain")
    (R.plain s)

let invalid name f =
  match f () with
  | _ -> Printf.printf "%-28s no error\n" name
  | exception Invalid_argument m -> show name m

(* A codec that cannot encode. *)
let refused =
  Jsont.map ~kind:"refused" ~dec:Fun.id
    ~enc:(fun _ -> Jsont.Error.msg Jsont.Meta.none "cannot encode")
    Jsont.string

type thing = { name : string }

(* An object with a member that cannot be encoded: jsont adds the path to
   the member to the message, styled. *)
let refused =
  Jsont.Object.map ~kind:"box" Fun.id
  |> Jsont.Object.mem "inside" refused ~enc:Fun.id
  |> Jsont.Object.finish

let thing =
  Jsont.Object.map ~kind:"thing" (fun name -> { name })
  |> Jsont.Object.mem "name" Jsont.string ~enc:(fun t -> t.name)
  |> Jsont.Object.finish

let () =
  (* That jsont styles its messages here, else this test checks nothing. *)
  Printf.printf "jsont styles its messages: %b\n"
    (match Jsont_bytesrw.decode_string thing {|{"name": 1}|} with
    | Error e -> styled e
    | Ok _ -> false);
  (match R.decode_json thing {|{"name": 1}|} with
  | Error e -> show "decode_json" e
  | Ok _ -> print_endline "decoded?");
  (match R.decode_json R.date_time {|"yesterday"|} with
  | Error e -> show "decode_json, a date" e
  | Ok _ -> print_endline "decoded?");
  (* A string that the optional value's codec refuses (a nested decoding). *)
  (match R.decode_json (R.optional thing) {|"{}"|} with
  | Error e -> show "decode_json, optional" e
  | Ok _ -> print_endline "decoded?");
  invalid "Query.json" (fun () -> R.Query.json refused "x");
  invalid "Query.deep" (fun () -> R.Query.deep "q" refused "x");
  invalid "Multipart.json" (fun () -> R.Multipart.json "p" refused "x");
  invalid "to_http, a JSON body" (fun () ->
      Openapi_runner.to_http ~base_url:"https://example.com"
        ~auth:(Openapi_runner.Headers [])
        (R.make ~meth:`POST ~path:"/x"
           ~body:(R.Json_body (refused, "x"))
           ~response:R.Text ()))
