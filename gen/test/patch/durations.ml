(* Durations as Google's APIs write them ("90s", "1.5s"), for the test
   profile's [duration] format. *)

let to_string d =
  let s = Ptime.Span.to_float_s d in
  if Float.is_integer s then Printf.sprintf "%.0fs" s
  else Printf.sprintf "%gs" s

let of_string s =
  let n = String.length s in
  match
    if n > 1 && s.[n - 1] = 's' then
      float_of_string_opt (String.sub s 0 (n - 1))
    else None
  with
  | Some f -> (
      match Ptime.Span.of_float_s f with
      | Some d -> Ok d
      | None -> Error ("duration out of range: " ^ s))
  | None -> Error ("not a duration: " ^ s)

let jsont =
  Jsont.of_of_string ~kind:"duration" (fun s -> of_string s) ~enc:to_string
