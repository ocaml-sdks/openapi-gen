(* Dates and times (OpenAPI's [date-time] and [date] formats): Ptime values,
   in JSON and in text (parameters, form fields) as RFC 3339 strings. See
   Openapi_runtime's interface. *)

(* An error message on one line. *)
let one_line s =
  String.concat " "
    (List.filter (( <> ) "")
       (String.split_on_char ' '
          (String.map (function '\n' -> ' ' | c -> c) s)))

(* Without a UTC offset (2021-03-09T00:58:59.045655, in Cloudflare Pages'
   examples), a date-time is read as UTC. *)
let date_time_of_string s =
  match
    ( Ptime.of_rfc3339 ~strict:false s,
      lazy (Ptime.of_rfc3339 ~strict:false (s ^ "Z")) )
  with
  | Ok (t, _, _), _ | Error _, (lazy (Ok (t, _, _))) -> Ok t
  | Error (`RFC3339 (_, e)), _ ->
      Error
        (Printf.sprintf "%S is not an RFC 3339 date-time: %s" s
           (one_line (Format.asprintf "%a" Ptime.pp_rfc3339_error e)))

(* The fractional digits needed, at most 9 (nanoseconds; finer is
   truncated). *)
let frac_digits t =
  let _, ps = Ptime.Span.to_d_ps (Ptime.frac_s t) in
  let ns = Int64.to_int (Int64.div ps 1000L) in
  if ns = 0 then 0
  else
    let rec strip n d = if n mod 10 = 0 then strip (n / 10) (d - 1) else d in
    strip ns 9

let date_time_to_string t =
  Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:(frac_digits t) t

let digits s i n =
  let rec go k acc =
    if k = n then Some acc
    else
      match s.[i + k] with
      | '0' .. '9' as c -> go (k + 1) ((acc * 10) + Char.code c - 48)
      | _ -> None
  in
  go 0 0

let date_of_string s =
  let parsed =
    if String.length s <> 10 || s.[4] <> '-' || s.[7] <> '-' then None
    else
      match (digits s 0 4, digits s 5 2, digits s 8 2) with
      | Some y, Some m, Some d when Ptime.of_date (y, m, d) <> None ->
          Some (y, m, d)
      | _ -> None
  in
  match parsed with
  | Some d -> Ok d
  | None -> Error (Printf.sprintf "%S is not a date (YYYY-MM-DD)" s)

let date_to_string (y, m, d) = Printf.sprintf "%04d-%02d-%02d" y m d

(* A string codec; decoding errors name the value. *)
let of_string ?dec_number ~kind ~enc of_string =
  let t =
    Jsont.map ~kind
      ~dec:(fun s ->
        match of_string s with
        | Ok v -> v
        | Error e -> Jsont.Error.msg Jsont.Meta.none e)
      ~enc Jsont.string
  in
  (* Other kinds of values fail with the expected kind in the message. *)
  Jsont.any ~kind ~dec_string:t ?dec_number ~enc:(fun _ -> t) ()

(* A date-time may also be a number of seconds since 1970: GitHub's
   webhooks send some so, such as an installation's [created_at]. *)
let unix_seconds =
  Jsont.map ~kind:"date-time"
    ~dec:(fun f ->
      match Ptime.of_float_s f with
      | Some t -> t
      | None ->
          Jsont.Error.msg Jsont.Meta.none
            (Integers.number_text f ^ " is not a time in seconds since 1970"))
    Jsont.number

let date_time =
  of_string ~dec_number:unix_seconds ~kind:"date-time" ~enc:date_time_to_string
    date_time_of_string

let date = of_string ~kind:"date" ~enc:date_to_string date_of_string

(* An optional member: absent (the member's [dec_absent]), [null] and [""]
   are [None]; other values decode with [t]. *)
let optional t =
  let some = Jsont.map ~kind:(Jsont.kind t) ~dec:Option.some t in
  Jsont.any ~kind:(Jsont.kind t) ~dec_null:(Jsont.null None) ~dec_number:some
    ~dec_bool:some ~dec_array:some ~dec_object:some
    ~dec_string:
      (Jsont.map ~kind:(Jsont.kind t)
         ~dec:(fun s ->
           if s = "" then None
           else
             match Jsont.Json.decode' t (Jsont.Json.string s) with
             | Ok v -> Some v
             | Error e -> Jsont.Error.msg Jsont.Meta.none (Ansi.json_error e))
         Jsont.string)
    ~enc:(function
      | None -> Jsont.null None | Some _ -> Jsont.map ~enc:Option.get t)
    ()
