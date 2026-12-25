(* Openapi_lwt.Lock under Openapi_oauth2.Make: the requests that wait for
   a refresh, and the one that runs it, return at once when cancelled; the
   refresh goes on, its token is saved, and the next request gets it
   without another refresh. *)
module O = Openapi_oauth2
open Lwt.Syntax

let gate, open_gate = Lwt.wait ()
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
    let* () = gate in
    Lwt.return
      (Openapi_runner.of_http op ~status:200
         {|{"access_token":"ghu_1","expires_in":28800,"refresh_token":"ghr_1","token_type":"bearer"}|})
end

module M = O.Make (Runner) (Openapi_lwt.Lock)

let () =
  let app =
    O.client ~token_endpoint:"https://github.com/login/oauth/access_token"
      "Iv1.CLIENT"
  in
  let t0 : O.token =
    {
      access_token = "ghu_0";
      token_type = "bearer";
      expires_at =
        Some (Ptime.add_span (O.now app) (Ptime.Span.of_int_s 60) |> Option.get);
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
  let state p =
    match Lwt.state p with
    | Lwt.Sleep -> "waiting"
    | Lwt.Fail Lwt.Canceled -> "cancelled"
    | Lwt.Fail e -> Printexc.to_string e
    | Lwt.Return h -> List.assoc "Authorization" h
  in
  Lwt_main.run
    (let first = provider () in
     let second = provider () in
     let* () = Lwt.pause () in
     Printf.printf "two requests, the token due: %s, %s; refreshes: %d\n"
       (state first) (state second) !refreshes;
     Lwt.cancel first;
     Lwt.cancel second;
     Printf.printf "both cancelled, at once: %s, %s\n" (state first)
       (state second);
     Lwt.wakeup open_gate ();
     let* () = Lwt.pause () in
     let* () = Lwt.pause () in
     Printf.printf "the refresh ended: saved %s\n"
       (String.concat ", " (List.rev !saved));
     let* h = provider () in
     Printf.printf "the next request: %s; refreshes: %d\n"
       (List.assoc "Authorization" h)
       !refreshes;
     Lwt.return ())
