(* A front end with Discord's lists: each page is the array of items, and
   the next one starts after the last item's id, or its user's id;
   messages come newest first, and the next page starts before the last
   one (operation_pages); archived threads are an object, whose last
   thread has the cursor in its metadata. gen SPEC writes chat.ml(i). *)

open Openapi_gen

let after next_in =
  {
    Profile.items = "";
    any_items = false;
    next = "id";
    next_in;
    more = None;
    param = "after";
    backward = None;
    in_last_item = true;
    next_url = false;
  }

let profile =
  {
    Profile.default with
    api = "a Discord-like API";
    pages =
      [
        after [ "user" ];
        after [];
        (* Archived threads: the next page starts before the last thread's
           archive_timestamp, while has_more. *)
        {
          (after [ "thread_metadata" ]) with
          items = "threads";
          next = "archive_timestamp";
          more = Some "has_more";
          param = "before";
        };
      ];
    operation_pages =
      (function
      | `Assoc o
        when List.assoc_opt "operationId" o = Some (`String "list_messages") ->
          Some [ { (after []) with param = "before" } ]
      | _ -> None);
  }

let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let () =
  let spec = Library.prepare (Yojson.Safe.from_file Sys.argv.(1)) in
  let ir =
    Normalise.run ~strip_area:false ~profile ~spec ~group:"Chat" ~prefix:"" ()
  in
  let mli, ml = Emit.generate ~profile ~title:"chat" ~group:"Chat" ir in
  write "chat.mli" mli;
  write "chat.ml" ml
