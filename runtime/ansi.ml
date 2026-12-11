(* Error messages without ANSI escapes. *)

(* [s] without ANSI escapes: jsont styles its messages when it believes
   it writes to a terminal (TERM set and NO_COLOR unset, or under
   js_of_ocaml, as in workerd), and they end up in error values and
   logs, which must read the same everywhere. *)
let plain s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      if s.[i] = '\027' && i + 1 < n && s.[i + 1] = '[' then (
        let j = ref (i + 2) in
        while !j < n && not (s.[!j] >= '@' && s.[!j] <= '~') do
          incr j
        done;
        go (!j + 1))
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
  in
  go 0;
  Buffer.contents b

(* A decoding or encoding error on one line: jsont's message, then the
   path to the value, as [.member[2].other]. *)
let json_error ((context, _, kind) : Jsont.Error.t) =
  let path =
    String.concat ""
      (List.map
         (fun (_, (i : Jsont.Path.index)) ->
           match i with
           | Mem (n, _) -> "." ^ n
           | Nth (k, _) -> Printf.sprintf "[%d]" k)
         context)
  in
  let msg =
    String.map
      (function '\n' -> ' ' | c -> c)
      (plain (Jsont.Error.kind_to_string kind))
  in
  if path = "" then msg else Printf.sprintf "%s (at %s)" msg path
