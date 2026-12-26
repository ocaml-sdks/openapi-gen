(* A transfer that sends nothing. The last segment of the request's path
   says how its attempts go, one word each, separated by dots: [not_sent]
   fails as a request that was not sent, [reset] as one that may have
   been, and the attempts beyond the script succeed. A failure's message
   and a success's body give the attempt's number. *)
open Async_kernel

type t = unit
type chunk = Chunk of string | End | Failed

type failure =
  [ `Transport of string | `Not_sent of string | `Unsendable of string ]

let attempts = Hashtbl.create 8
let times_attempts = false

let start ?upload:_ ?idempotent:_ ?decode:_ ?timeout:_ ~on_head ~on_data
    ~on_done (r : Openapi_runner.http_request) =
  let path = List.hd (String.split_on_char '?' r.url) in
  let script =
    String.split_on_char '.'
      (List.nth
         (String.split_on_char '/' path)
         (List.length (String.split_on_char '/' path) - 1))
  in
  let n = 1 + Option.value (Hashtbl.find_opt attempts path) ~default:0 in
  Hashtbl.replace attempts path n;
  upon (return ()) (fun () ->
      match List.nth_opt script (n - 1) with
      | Some "not_sent" ->
          on_done (Error (`Not_sent (Printf.sprintf "refused (attempt %d)" n)))
      | Some "reset" ->
          on_done
            (Error
               (`Transport (Printf.sprintf "connection reset (attempt %d)" n)))
      | _ ->
          on_head (200, [ ("content-type", "text/plain") ]);
          on_data (Printf.sprintf "attempt %d" n) (fun () -> on_done (Ok ())))

let abort () = ()
