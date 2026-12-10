(* openapi-eio's stream_with against the local server (see dune): streams,
   cancellation and deadlines. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let base_url = Reuse_server.start ()
let n_codec = Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
let stream_op path = R.make ~meth:`GET ~path ~response:(R.Json n_codec) ()
let summed d () = R.Stream.fold ( + ) 0 (d ())
let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec
let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped

let stream_case name f =
  let seen = ref [] in
  match f (fun n -> seen := n :: !seen) with
  | r ->
      let items = if !seen = [] then "none" else String.concat " " (List.rev_map string_of_int !seen) in
      Printf.printf "%-50s items %s, %s\n%!" name items r
  | exception R.Error (R.Unexpected { status; _ }) -> Printf.printf "%-50s Unexpected, status %d\n%!" name status
  | exception R.Error (R.Status { status; _ }) -> Printf.printf "%-50s Status %d\n%!" name status
  | exception Failure m -> Printf.printf "%-50s Failure %s\n%!" name m

let () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env in
  let conn = Openapi_eio.make ~net:(Eio.Stdenv.net env) ~clock () in
  let c = Openapi_eio.Client.make ~base_url (R.Token "unused") conn in
  let sleep = Eio.Time.sleep clock in
  stream_case "stream, events up to [DONE]" (fun on_item ->
      sum (Openapi_eio.stream_with ~on_item c (summed sse) (stream_op "/stream/sse")));
  stream_case "stream, a whole answer (~whole)" (fun on_item ->
      sum (Openapi_eio.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/whole")));
  stream_case "stream, events, with ~whole" (fun on_item ->
      sum (Openapi_eio.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/sse")));
  stream_case "stream, JSON Lines" (fun on_item ->
      let s, () = Openapi_eio.stream_with ~on_item c (summed (fun () -> R.Stream.json_lines n_codec)) (stream_op "/stream/lines") in
      Printf.sprintf "sum %d" s);
  stream_case "stream, data that does not decode" (fun on_item ->
      sum (Openapi_eio.stream_with ~on_item c (summed sse) (stream_op "/stream/bad")));
  stream_case "stream, a 404" (fun on_item -> sum (Openapi_eio.stream_with ~on_item c (summed sse) (stream_op "/stream/no")));
  stream_case "stream, on_item fails" (fun _ ->
      sum (Openapi_eio.stream_with ~on_item:(fun _ -> failwith "on_item") c (summed sse) (stream_op "/stream/sse")));
  stream_case "stream of a bound client" (fun on_item ->
      sum ((Openapi_eio.bound c).stream_with ~on_item (summed sse) (stream_op "/stream/sse")));
  let ask path = (Openapi_eio.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())).body in
  (* Whether the server saw the connection closed, within 1 s. *)
  let closed name =
    sleep 0.5;
    let gone = ask ("/gone/" ^ name) in
    match String.split_on_char ' ' gone with
    | [ "closed,"; "at"; "event"; i ] when int_of_string i <= 10 -> "the connection closed"
    | _ -> gone
  in
  (* Cancelling the fiber closes the connection, also while on_item waits. *)
  let cancelled name ~wait =
    let r =
      Eio.Fiber.first
        (fun () ->
          ignore (Openapi_eio.stream_with c ~on_item:(fun _ -> if wait then sleep 10.) (summed sse) (stream_op ("/slow/" ^ name)));
          "not cancelled?!")
        (fun () ->
          sleep 0.35;
          "cancelled")
    in
    Printf.printf "%-50s %s, %s\n%!" ("stream_with, cancelled" ^ if wait then ", on_item waiting" else "") r (closed name)
  in
  cancelled "eio-1" ~wait:false;
  cancelled "eio-2" ~wait:true;
  let outcome f = match f () with _ -> "succeeded?!" | exception R.Error (R.Deadline _) -> "Deadline" in
  (* A deadline of 0.35 s: the call fails with Deadline, no item comes after
     it, and the server sees the connection closed. *)
  let deadline label name on_item =
    let over = ref false and late = ref 0 in
    let r =
      outcome (fun () ->
          Openapi_eio.stream_with ~deadline:0.35 c
            ~on_item:(fun i ->
              if !over then incr late;
              on_item i)
            (summed sse)
            (stream_op ("/slow/" ^ name)))
    in
    over := true;
    Printf.printf "%-50s %s, %s, %s\n%!" ("stream_with ~deadline, " ^ label) r
      (if !late = 0 then "no item after it" else "items after it?!")
      (closed name)
  in
  deadline "during the body" "eio-d1" ignore;
  deadline "on_item waiting" "eio-d2" (fun _ -> sleep 10.);
  let r = outcome (fun () -> Openapi_eio.stream_with ~deadline:0.35 c (summed sse) (stream_op "/late/eio-d4")) in
  Printf.printf "%-50s %s, requests: %s\n%!" "stream_with ~deadline, before the headers" r (ask "/hits/eio-d4");
  let r =
    outcome (fun () ->
        Openapi_eio.download ~deadline:0.35 c (stream_op "/slow/eio-d5") (fun d -> ignore (Eio.Flow.read_all d.body)))
  in
  Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r;
  stream_case "stream_with ~deadline, ended in time" (fun on_item ->
      sum (Openapi_eio.stream_with ~deadline:5. ~on_item c (summed sse) (stream_op "/stream/sse")))
