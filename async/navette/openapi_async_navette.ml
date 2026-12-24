let current = ref None

let client () =
  match !current with
  | Some c -> c
  | None ->
      (* Plain http to any host: each client's [allow_http] decides. *)
      let c =
        Httpc_async.create
          ~config:
            {
              Httpc.Client.default_config with
              cleartext = Httpc.Client.Cleartext_anywhere;
            }
          ()
      in
      current := Some c;
      c

let set_client c = current := Some c
