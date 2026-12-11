(* Dates and times in generated code (spec.json): decoding, encoding (round
   trips compare instants), parameters and forms. *)
module E = Gen_test_dates.Events

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let ts t = R.date_time_to_string t
let opt f = function Some v -> f v | None -> "-"
let t s = Result.get_ok (R.date_time_of_string s)

let show (e : E.Event.t) =
  Printf.printf
    "  %s: created %s, day %s, modified %s, reminders [%s], deadlines {%s}, \
     when %s\n"
    e.id (opt ts e.created)
    (opt R.date_to_string e.day)
    (match e.modified with
    | Some (Some t) -> ts t
    | Some None -> "null"
    | None -> "-")
    (String.concat "; " (List.map ts (Option.value ~default:[] e.reminders)))
    (String.concat "; "
       (List.map
          (fun (k, d) -> k ^ "=" ^ R.date_to_string d)
          (R.String_map.bindings
             (Option.value ~default:R.String_map.empty e.deadlines))))
    (match e.when_ with
    | Some (At t) -> "at " ^ ts t
    | Some (In_days n) -> Printf.sprintf "in %d days" n
    | Some (Other _) -> "other"
    | None -> "-")

let () =
  print_endline "decoding:";
  List.iter
    (fun s ->
      match R.decode_json E.Event.jsont s with
      | Ok e ->
          show e;
          (* Encoded and decoded again: the same instants. *)
          let back =
            Result.get_ok
              (R.decode_json E.Event.jsont
                 (Result.get_ok (Jsont_bytesrw.encode_string E.Event.jsont e)))
          in
          let same a b =
            match (a, b) with
            | Some a, Some b -> Ptime.equal a b
            | None, None -> true
            | _ -> false
          in
          Printf.printf "    round trip: %b\n"
            (same e.created back.created && e.day = back.day)
      | Error e -> Printf.printf "  error: %s\n" e)
    [
      {|{"id":"a","created":"2026-12-02T10:15:40.5+01:00","day":"2026-12-02","modified":null,
         "reminders":["2026-12-03T08:00:00Z","2026-12-04T08:00:00.000000001Z"],"deadlines":{"draft":"2026-12-10"},
         "when":"2026-12-05T00:00:00-05:00"}|};
      {|{"id":"b","created":"","day":"2026-12-02","modified":"2026-12-02T11:00:00Z","when":3}|};
      {|{"id":"c","day":"2026-12-02","when":"soon"}|};
      {|{"id":"d","created":"2026-12-02","day":"2026-12-02"}|};
      {|{"id":"e","day":"02/12/2026"}|};
      {|{"id":"f"}|};
    ];
  print_endline "encoding:";
  print_endline
    (Result.get_ok
       (Jsont_bytesrw.encode_string E.Event.jsont
          {
            (E.Event.make ~id:"g"
               ~created:(t "2026-12-02T10:15:40.120+01:00")
               ~day:(2026, 12, 2)
               ~reminders:[ t "2026-12-03T08:00:00Z" ]
               ())
            with
            modified = Some None;
          }));
  print_endline "requests:";
  let show_req op =
    let r =
      R.to_http ~base_url:"https://dates.example/v1" ~auth:(R.Headers []) op
    in
    Printf.printf "  %s %s\n" r.meth r.url;
    List.iter
      (fun (k, v) ->
        (* A multipart body's boundary is random. *)
        let v =
          match String.index_opt v ';' with
          | Some i when k = "Content-Type" -> String.sub v 0 i
          | _ -> v
        in
        if k <> "User-Agent" then Printf.printf "  %s: %s\n" k v)
      r.headers;
    Option.iter
      (fun b ->
        List.iter
          (fun l ->
            let l = String.trim l in
            if l <> "" then
              Printf.printf "  | %s\n"
                (if String.starts_with ~prefix:"--" l then "--BOUNDARY" else l))
          (String.split_on_char '\n' b))
      r.body
  in
  show_req
    (E.list ~day:(2026, 12, 2)
       ~since:(t "2026-12-01T00:00:00.25-08:00")
       ~at:[ t "2026-12-02T10:00:00Z"; t "2026-12-02T11:00:00Z" ]
       ~if_modified_since:(t "2026-12-01T00:00:00Z") ());
  show_req
    (E.create ~day:(2026, 2, 28)
       ~body:
         (E.Create_body.make ~start:(t "2026-12-02T10:15:40Z")
            ~until:(2026, 12, 31) ())
       ());
  show_req
    (E.attach ~day:(2026, 12, 2)
       ~body:
         (E.Attach_body.make ~file:(R.Multipart.file "data")
            ~taken:(t "2026-12-02T10:15:40.5Z")
            ())
       ())
