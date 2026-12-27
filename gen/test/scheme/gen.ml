(* The Api module of spec.json, whose token goes in the Authorization
   header after the scheme Bot (Profile.Scheme). *)

open Openapi_gen

let profile =
  {
    Profile.default with
    env = Some "BOTS";
    credentials = Some [ ("BOTS_TOKEN", Scheme "Bot"); ("BOTS_BEARER", Bearer) ];
  }

let () =
  let spec = Library.read_spec "spec.json" in
  let mli, ml = Api_emit.generate ~profile ~spec ~library:"bots_api" in
  Out_channel.with_open_bin "api.mli" (fun oc -> output_string oc mli);
  Out_channel.with_open_bin "api.ml" (fun oc -> output_string oc ml)
