(* A front end with Anthropic's profile, as Anthropic's SDK has
   (ocaml-sdks/anthropic): the version header, the key from
   ANTHROPIC_API_KEY in x-api-key, the beta features that operations
   require, the events of streamed messages, retry
   rules as its official SDKs' and a 10-minute timeout. gen SPEC writes
   messages.ml(i), models.ml(i), files.ml(i) and api.ml(i). *)

open Openapi_gen

let profile =
  {
    Profile.default with
    api = "the Anthropic API";
    spec = "Anthropic's OpenAPI specification";
    client_headers = [ ("anthropic-version", "2023-06-01") ];
    (* The beta features an operation requires, before those given in its
       anthropic-beta parameter. *)
    operation_headers =
      (fun o ->
        match Profile.member "x-anthropic-beta-required" o.operation with
        | Some (`List (_ :: _ as l)) ->
            [
              ( "anthropic-beta",
                String.concat ","
                  (List.filter_map
                     (function `String f -> Some f | _ -> None)
                     l) );
            ]
        | _ -> []);
    env = Some "ANTHROPIC";
    credentials = Some [ ("ANTHROPIC_API_KEY", Header "x-api-key") ];
    (* The events of streamed messages (stream: true), which the
       specification describes but no operation returns. *)
    extra_schemas =
      (function
      | "messages" -> [ "MessageStreamEvent" ]
      | "beta_messages" -> [ "BetaMessageStreamEvent" ]
      | _ -> []);
    (* As its official SDKs: 409 retried, and every method. *)
    retry_rules =
      Some
        "{ Retry.default_rules with classify = Retry.classify ~conflict:true; \
         retry_all_methods = true }";
    (* A message that is not streamed may take minutes. *)
    timeout = Some 600.;
  }

let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let () =
  let spec = Library.prepare (Yojson.Safe.from_file Sys.argv.(1)) in
  List.iter
    (fun group ->
      let ir =
        Normalise.run ~strip_area:false ~profile ~spec ~group ~prefix:"" ()
      in
      let mli, ml = Emit.generate ~profile ~title:group ~group ir in
      write (group ^ ".mli") mli;
      write (group ^ ".ml") ml)
    [ "messages"; "models"; "files" ];
  let mli, ml =
    Api_emit.generate ~profile ~spec ~library:"anthropic_test_api"
  in
  write "api.mli" mli;
  write "api.ml" ml
