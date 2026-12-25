(* Openapi_oauth2's credentials provider with Lwt: requests that need the
   token while it is being refreshed wait for that refresh, rather than
   start their own, which would fail since GitHub's refresh tokens work
   once. Also: a refresh that fails, then one that works. *)
module O = Openapi_oauth2
open Lwt.Syntax

(* The answer to the next refresh, sent once [gate] is resolved. *)
let gate = ref Lwt.return_unit
let answer = ref (200, "")
let refreshes = ref 0

module Runner = struct
  module Io = struct
    type 'a t = 'a Lwt.t

    let return = Lwt.return
    let bind = Lwt.bind
    let map = Lwt.map
    let fail = Lwt.fail
    let catch = Lwt.catch
  end

  type client = unit

  let run () op =
    incr refreshes;
    let* () = !gate in
    let status, body = !answer in
    Lwt.return (Openapi_runner.of_http op ~status body)
end

module Lock = struct
  type t = Lwt_mutex.t

  let create = Lwt_mutex.create
  let with_lock = Lwt_mutex.with_lock
  let protect f = Lwt.no_cancel (f ())
end

module M = O.Make (Runner) (Lock)

let clock = ref 1_800_000_000.
let now () = Option.get (Ptime.of_float_s !clock)

let app =
  O.client ~now ~token_endpoint:"https://github.com/login/oauth/access_token"
    "Iv1.CLIENT"

let token n =
  Printf.sprintf
    {|{"access_token":"ghu_%d","expires_in":28800,"refresh_token":"ghr_%d","token_type":"bearer"}|}
    n n

let main () =
  let t0 : O.token =
    {
      access_token = "ghu_0";
      token_type = "bearer";
      expires_at = Ptime.add_span (now ()) (Ptime.Span.of_int_s 3600);
      refresh_token = Some "ghr_0";
      refresh_token_expires_at = None;
      scope = None;
      id_token = None;
    }
  in
  let saved = ref [] in
  let on_refresh (t : O.token) =
    saved := t.access_token :: !saved;
    Lwt.return_unit
  in
  let provider = M.credentials ~on_refresh () app t0 in
  let auth h = List.assoc "Authorization" h in
  clock := !clock +. 3400.;
  print_endline "Three requests at once, when the token is due:";
  let wait, go = Lwt.wait () in
  gate := wait;
  answer := (200, token 1);
  let all =
    Lwt_list.map_p
      (fun i -> Lwt.map (fun h -> (i, h)) (provider ()))
      [ 1; 2; 3 ]
  in
  let* () = Lwt.pause () in
  Lwt.wakeup go ();
  gate := Lwt.return_unit;
  let* results = all in
  List.iter
    (fun (i, h) -> Printf.printf "  request %d: %s\n" i (auth h))
    results;
  Printf.printf "  refreshes: %d, saved: %s\n" !refreshes
    (String.concat ", " (List.rev !saved));
  print_endline "Three requests rejected with the same token, at once:";
  refreshes := 0;
  let wait, go = Lwt.wait () in
  gate := wait;
  answer := (200, token 2);
  let all =
    Lwt_list.map_p
      (fun i ->
        Lwt.map
          (fun h -> (i, h))
          (provider ~rejected:[ ("Authorization", "Bearer ghu_1") ] ()))
      [ 1; 2; 3 ]
  in
  let* () = Lwt.pause () in
  Lwt.wakeup go ();
  gate := Lwt.return_unit;
  let* results = all in
  List.iter
    (fun (i, h) -> Printf.printf "  request %d: %s\n" i (auth h))
    results;
  Printf.printf "  refreshes: %d\n" !refreshes;
  print_endline
    "Three requests rejected with the same token, at once, and the refresh \
     fails:";
  refreshes := 0;
  let wait, go = Lwt.wait () in
  gate := wait;
  answer :=
    ( 400,
      {|{"error":"invalid_grant","error_description":"The refresh token is invalid."}|}
    );
  let all =
    Lwt_list.map_p
      (fun i ->
        Lwt.catch
          (fun () ->
            Lwt.map
              (fun h -> (i, auth h))
              (provider ~rejected:[ ("Authorization", "Bearer ghu_2") ] ()))
          (function
            | Openapi_runner.Error _ -> Lwt.return (i, "failed")
            | e -> Lwt.reraise e))
      [ 1; 2; 3 ]
  in
  let* () = Lwt.pause () in
  Lwt.wakeup go ();
  gate := Lwt.return_unit;
  let* results = all in
  List.iter (fun (i, h) -> Printf.printf "  request %d: %s\n" i h) results;
  Printf.printf "  refreshes: %d\n" !refreshes;
  print_endline "The refresh fails, then the next request tries again:";
  answer :=
    ( 400,
      {|{"error":"invalid_grant","error_description":"The refresh token is invalid."}|}
    );
  let* r =
    Lwt.catch
      (fun () ->
        Lwt.map
          (fun h -> Ok h)
          (provider ~rejected:[ ("Authorization", "Bearer ghu_2") ] ()))
      (fun e -> Lwt.return (Error e))
  in
  (match r with
  | Error (Openapi_runner.Error e) ->
      Format.printf "  failed: %a@." Openapi_runner.pp_error e
  | Error e -> raise e
  | Ok h -> Printf.printf "  %s\n" (auth h));
  answer := (200, token 3);
  let* h = provider ~rejected:[ ("Authorization", "Bearer ghu_2") ] () in
  Printf.printf "  %s\n" (auth h);
  print_endline
    "The request that started a refresh is cancelled while the token request \
     is in flight:";
  refreshes := 0;
  saved := [];
  (* A token request that a cancellation reaches, as a real one does. *)
  let wait, go = Lwt.task () in
  gate := wait;
  answer := (200, token 4);
  let p = provider ~rejected:[ ("Authorization", "Bearer ghu_3") ] () in
  let* () = Lwt.pause () in
  Lwt.cancel p;
  Printf.printf "  token request cancelled: %b\n"
    (Lwt.state wait = Lwt.Fail Lwt.Canceled);
  Lwt.wakeup go ();
  gate := Lwt.return_unit;
  let* () = Lwt.pause () in
  Printf.printf "  saved: %s\n" (String.concat ", " (List.rev !saved));
  let* h = provider () in
  Printf.printf "  the next request: %s, refreshes: %d\n" (auth h) !refreshes;
  Lwt.return_unit

(* The example of Openapi_oauth2.Jwt.input, word for word. *)
let encode_lwt sign claims =
  match Openapi_oauth2.Jwt.input claims with
  | Error m -> Lwt.return (Error m)
  | Ok input ->
      Lwt.map
        (Result.map (fun signature ->
             Openapi_oauth2.Jwt.signed input ~signature))
        (sign input)

(* A signer to wait for gives the JWT that [encode] gives with the same
   signature. *)
let jwt_in_two_steps () =
  let claims =
    Jsont.Json.object'
      [ Jsont.Json.mem (Jsont.Json.name "iss") (Jsont.Json.string "app") ]
  in
  let* two = encode_lwt (fun _ -> Lwt.return (Ok "sig")) claims in
  Printf.printf "a JWT in two steps, as encode's: %b\n"
    (two = O.Jwt.encode (fun _ -> Ok "sig") claims);
  let+ e = encode_lwt (fun _ -> Lwt.return (Ok "sig")) (Jsont.Json.int 1) in
  print_endline
    (match e with
    | Ok _ -> "claims not an object: ok?!"
    | Error m -> "claims not an object: " ^ m)

let () =
  Lwt_main.run
    (let* () = main () in
     jwt_in_two_steps ())
