(* A front end with a profile of its own, as generator.md shows it (the
   guide includes its parts): writes custom_notes.ml, custom_api.ml and
   their interfaces, which dune compiles. *)

[@@@part "profile"]

open Openapi_gen

let profile =
  {
    Profile.default with
    api = "the Notes API";
    (* Every request carries the API version. *)
    client_headers = [ ("notes-version", "2026-01-01") ];
    (* NOTES_API_KEY, sent in the X-API-Key header. *)
    env = Some "NOTES";
    credentials = Some [ ("NOTES_API_KEY", Header "x-api-key") ];
    (* The API's SDKs retry every request, POST included. *)
    retry_rules = Some "{ Retry.default_rules with retry_all_methods = true }";
  }

[@@@part "generate"]

let write file s = Out_channel.with_open_bin file (fun oc -> output_string oc s)

let load file =
  Alternatives.lists (Openapi31.apply (Yojson.Safe.from_file file))

let generate_group ~spec ~group ~module_name =
  let ir =
    Normalise.run ~strip_area:false ~profile ~spec ~group ~prefix:"" ()
  in
  let mli, ml = Emit.generate ~profile ~title:group ~group ir in
  write (module_name ^ ".mli") mli;
  write (module_name ^ ".ml") ml

let generate_api ~spec ~library ~module_name =
  let mli, ml = Api_emit.generate ~profile ~spec ~library in
  write (module_name ^ ".mli") mli;
  write (module_name ^ ".ml") ml

[@@@part "end"]

let () =
  let spec = load Sys.argv.(1) in
  generate_group ~spec ~group:"notes" ~module_name:"custom_notes";
  generate_api ~spec ~library:"notes_api" ~module_name:"custom_api"
