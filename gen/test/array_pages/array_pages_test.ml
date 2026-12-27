(* Discord's lists, generated with gen.ml's profile, without calling an
   API: the pages are arrays, and the next one starts after, or for
   messages before, an id from the last item. *)
module C = Array_pages_api.Chat

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

(* Pages: the request for the next one, from the last item of this one. *)
let pages name (op : 'a R.page R.op) item_name responses =
  List.fold_left
    (fun op body ->
      match op with
      | None -> None
      | Some op -> (
          let r =
            R.to_http ~base_url:"https://chat.example/api" ~auth:(R.Token "k")
              op
          in
          Printf.printf "%s: %s %s\n" name r.meth r.url;
          match R.of_http op ~status:200 body with
          | Error e ->
              Format.printf "  error: %a@." R.pp_error e;
              None
          | Ok (page : _ R.page) ->
              Printf.printf "  [%s]\n"
                (String.concat ", " (List.map item_name page.items));
              R.next_page op page))
    (Some op) responses
  |> function
  | None -> Printf.printf "%s: no more pages\n" name
  | Some _ -> Printf.printf "%s: more pages\n" name

let () =
  pages "members"
    (C.list_guild_members ~guild_id:"1" ~limit:2 ())
    (fun (m : C.Member.t) -> m.user.id)
    [
      {|[{"user":{"id":"10"}},{"user":{"id":"12"},"nick":"b"}]|};
      {|[{"user":{"id":"15"}}]|};
      {|[]|};
    ];
  pages "guilds" (C.list_guilds ())
    (fun (g : C.Guild.t) -> g.name)
    [ {|[{"id":"5","name":"a"},{"id":"7","name":"b"}]|}; {|[]|} ];
  pages "messages"
    (C.list_messages ~channel_id:"3" ~limit:2 ())
    (fun (m : C.Message.t) -> m.id)
    [
      {|[{"id":"99","content":"new"},{"id":"98","content":"old"}]|};
      {|[{"id":"90","content":"older"}]|};
      {|[]|};
    ];
  let thread id ts =
    Printf.sprintf {|{"id":"%s","thread_metadata":{"archive_timestamp":"%s"}}|}
      id ts
  in
  pages "threads"
    (C.list_archived_threads ~channel_id:"3" ())
    (fun (t : C.Thread.t) -> t.id)
    [
      Printf.sprintf {|{"threads":[%s,%s],"has_more":true}|}
        (thread "8" "2026-12-02T10:00:00Z")
        (thread "7" "2026-12-01T10:00:00Z");
      Printf.sprintf {|{"threads":[%s],"has_more":false}|}
        (thread "6" "2026-11-30T10:00:00Z");
    ];
  (* Not a page: the response's own type, an array. *)
  let (_ : C.Message.t list R.op) = C.list_pins ~channel_id:"3" () in
  print_endline "pins: a list, not a page"
