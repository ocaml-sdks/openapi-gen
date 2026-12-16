(* openapi-eio over a fake transport, which fails as each case says: a
   request that was not sent ([Transport.Not_sent]) is retried whatever its
   method; after another failure, only an idempotent request is. *)

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let print fmt = Printf.printf (fmt ^^ "\n%!")

let ok_jsont =
  Jsont.Object.map Fun.id
  |> Jsont.Object.mem "ok" Jsont.bool ~enc:Fun.id
  |> Jsont.Object.finish

(* A transport whose attempts go as [script] says, then succeed. *)
let fake script =
  let attempts = ref 0 in
  let exchange ~sw:_ ~idempotent:_ ~decode:_ (_ : R.http_request) _ =
    incr attempts;
    match List.nth_opt script (!attempts - 1) with
    | Some `Not_sent -> raise (Openapi_eio.Transport.Not_sent "refused")
    | Some `Reset -> failwith "connection reset"
    | Some `Ok | None ->
        let body = ref (Some {|{"ok":true}|}) in
        {
          Openapi_eio.Transport.status = 200;
          headers = [ ("content-type", "application/json") ];
          next =
            (fun () ->
              let b = !body in
              body := None;
              b);
        }
  in
  (attempts, { Openapi_eio.Transport.exchange })

let () =
  Eio_main.run @@ fun env ->
  let case name meth script =
    let attempts, transport = fake script in
    let conn =
      Openapi_eio.make ~transport ~net:(Eio.Stdenv.net env)
        ~clock:(Eio.Stdenv.clock env) ()
    in
    let client =
      Openapi_eio.Client.with_
        ~retry:
          {
            Openapi_eio.default_retry with
            initial_delay = 0.01;
            max_delay = 0.01;
          }
        (Openapi_eio.Client.make ~base_url:"https://example.test"
           (R.Token "unused") conn)
    in
    let op = R.make ~meth ~path:"/x" ~response:(R.Json ok_jsont) () in
    match Openapi_eio.run client op with
    | _ -> print "%s: ok after %d attempt(s)" name !attempts
    | exception R.Error e ->
        print "%s: error after %d attempt(s): %s" name !attempts
          (Format.asprintf "%a" R.pp_error e)
  in
  case "POST, not sent, then sent" `POST [ `Not_sent ];
  case "POST, reset" `POST [ `Reset ];
  case "GET, reset, then sent" `GET [ `Reset ];
  case "POST, never sent" `POST (List.init 10 (fun _ -> `Not_sent))
