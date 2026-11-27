module R = Cloudflare_runtime

exception Error of R.error

let () =
  Printexc.register_printer (function
    | Error e -> Some (Format.asprintf "Cloudflare error: %a" R.pp_error e)
    | _ -> None)

let run ?base_url ~auth op =
  Lwt.bind (Cloudflare_http.send (R.to_http ?base_url ~auth op)) (function
    | Ok { Cloudflare_http.status; headers; body } -> (
        match R.of_http ~headers op ~status body with Ok v -> Lwt.return v | Error e -> Lwt.fail (Error e))
    | Error msg -> Lwt.fail (Error (R.Transport msg)))

let fold_pages ?base_url ~auth f acc op =
  let rec loop acc op =
    Lwt.bind (run ?base_url ~auth op) (fun page ->
        Lwt.bind (f acc page) (fun acc ->
            match R.next_page op page with Some op -> loop acc op | None -> Lwt.return acc))
  in
  loop acc op

let all ?base_url ~auth op =
  Lwt.map
    (fun l -> List.concat (List.rev l))
    (fold_pages ?base_url ~auth (fun acc (p : _ R.page) -> Lwt.return (p.items :: acc)) [] op)
