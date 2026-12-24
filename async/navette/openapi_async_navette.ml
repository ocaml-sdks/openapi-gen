let current = ref None

let client () =
  match !current with
  | Some c -> c
  | None ->
      let c = Httpc_async.create () in
      current := Some c;
      c

let set_client c = current := Some c
