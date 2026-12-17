(* A source's chunks, as httpc's streamed body asks for them. *)
let chunks (source : Eio.Flow.source_ty Eio.Resource.t) =
  let buf = Cstruct.create 65536 in
  fun () ->
    match Eio.Flow.single_read source buf with
    | n -> Some (Cstruct.to_string ~len:n buf)
    | exception End_of_file -> None

let exchange http ~sw ~idempotent ~decode (r : Openapi_runner.http_request)
    (body : Openapi_eio.Transport.body) : Openapi_eio.Transport.response =
  let body : Httpc_eio.body =
    match body with
    | Empty -> Empty
    | String s -> String s
    | Source { length; source } ->
        Stream { length = Option.map Int64.of_int length; next = chunks source }
  in
  match
    (* The runner times each attempt itself. *)
    Httpc_eio.send http ~idempotent ~decompress:decode
      ~response_timeout:infinity ~read_timeout:infinity
      {
        meth = Httpc.Client.meth_of_string r.meth;
        url = r.url;
        headers = r.headers;
        body;
      }
  with
  | Error ({ reason = `Url _ | `Invalid_request _; _ } as e) ->
      (* Sending it again would fail the same way. *)
      failwith (Httpc.Client.error_to_string e)
  | Error e when not e.sent ->
      (* Not performed: retried whatever the method. *)
      raise (Openapi_eio.Transport.Not_sent (Httpc.Client.error_to_string e))
  | Error e -> failwith (Httpc.Client.error_to_string e)
  | Ok resp ->
      (* An attempt that ends before the body's end (a redirect, a timeout)
         closes the connection, as cohttp's connection of its own would
         be. *)
      Eio.Switch.on_release sw (fun () -> Httpc_eio.Body.abort resp.body);
      {
        status = resp.status;
        headers = resp.headers;
        next =
          (fun () ->
            match Httpc_eio.Body.next resp.body with
            | Ok chunk -> chunk
            | Error e -> failwith (Httpc.Client.error_to_string e));
      }

let transport http = { Openapi_eio.Transport.exchange = exchange http }
