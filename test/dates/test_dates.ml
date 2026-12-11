(* Openapi_runtime's dates and times (date_time, date, optional), run
   natively, and with js_of_ocaml and wasm_of_ocaml under node (31-bit
   ints): the output must be the same. Round trips compare instants, not
   text. *)
module R = Openapi_runtime

let decode t s = R.decode_json t s

let () =
  print_endline "date-time:";
  List.iter
    (fun s ->
      match decode R.date_time (Printf.sprintf "%S" s) with
      | Ok t ->
          let s' = R.date_time_to_string t in
          let back =
            match R.date_time_of_string s' with
            | Ok t' -> Ptime.equal t t'
            | Error _ -> false
          in
          let _, ps = Ptime.Span.to_d_ps (Ptime.frac_s t) in
          Printf.printf
            "  %-38s -> %-32s frac %012Ld ps, same instant back: %b\n" s s' ps
            back
      | Error e -> Printf.printf "  %-38s -> error: %s\n" s e)
    [
      "2026-12-02T10:15:40Z";
      "2026-12-02T10:15:40.5+01:00";
      "2026-12-02T10:15:40.123456789-07:30";
      "2026-12-02T10:15:40.000000001Z";
      "2026-12-02T10:15:40.120Z";
      "2026-12-02T10:15:40.123456789123Z";
      "2026-12-02t10:15:40z";
      "2026-12-02 10:15:40-00:00";
      "1970-01-01T00:00:00Z";
      "1969-12-31T23:59:59.999Z";
      "0001-01-01T00:00:00Z";
      "9999-12-31T23:59:59.999999999Z";
      "2016-12-31T23:59:60Z";
      "2038-01-19T03:14:08Z";
      "2026-12-02T10:15:40";
      "2021-03-09T00:58:59.045655";
      "2021-03-09 00:58:59";
      "2026-12-02T10:15";
      "2026-12-02T10:15:40.";
      "2026-12-02";
      "2026-13-02T10:15:40Z";
      "";
    ];
  print_endline "date:";
  List.iter
    (fun s ->
      match decode R.date (Printf.sprintf "%S" s) with
      | Ok d -> Printf.printf "  %-12s -> %s\n" s (R.date_to_string d)
      | Error e -> Printf.printf "  %-12s -> error: %s\n" s e)
    [
      "2026-12-02";
      "2024-02-29";
      "0001-01-01";
      "2023-02-29";
      "2026-12-2";
      "2026-12-02T00:00:00Z";
      "";
    ];
  print_endline "optional date-time member:";
  let codec =
    Jsont.Object.map (fun at -> at)
    |> Jsont.Object.mem "at" (R.optional R.date_time) ~dec_absent:None
         ~enc_omit:Option.is_none ~enc:Fun.id
    |> Jsont.Object.finish
  in
  List.iter
    (fun s ->
      match decode codec s with
      | Ok v ->
          Printf.printf "  %-34s -> %s, encoded %s\n" s
            (match v with Some t -> R.date_time_to_string t | None -> "None")
            (Result.get_ok (Jsont_bytesrw.encode_string codec v))
      | Error e -> Printf.printf "  %-34s -> error: %s\n" s e)
    [
      {|{}|};
      {|{"at":null}|};
      {|{"at":""}|};
      {|{"at":"2026-12-02T10:15:40.25Z"}|};
      {|{"at":"yesterday"}|};
      {|{"at":3}|};
      (* Seconds since 1970, as GitHub's webhooks send some. *)
      {|{"at":1525109898}|};
      {|{"at":1e300}|};
      {|{"at":true}|};
    ];
  print_endline "encoding:";
  let t =
    Option.get (Ptime.of_date_time ((2026, 12, 2), ((10, 15, 40), 3600)))
  in
  List.iter
    (fun ps ->
      let t = Option.get (Ptime.add_span t (Ptime.Span.v (0, ps))) in
      Printf.printf "  +%Ld ps -> %s\n" ps (R.date_time_to_string t))
    [ 0L; 500_000_000_000L; 10_000_000L; 1_000L; 999L; 123_456_789_000L ]
