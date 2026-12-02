(* The generator as a library, with a profile using the hooks for other
   front ends (gcloud's, from Google's Discovery documents): operations
   with a base URL of their own ([Profile.base_url], here from
   [x-base-url]). *)
open Openapi_gen

let profile =
  {
    Profile.default with
    base_url = (fun ~spec:_ o -> Profile.str "x-base-url" o);
  }

let () =
  let spec = Yojson.Safe.from_file Sys.argv.(1) in
  let ir = Normalise.run ~profile ~spec ~group:"things" ~prefix:"" () in
  let mli, ml = Emit.generate ~profile ~title:"things" ~group:"things" ir in
  Out_channel.with_open_bin "things.mli" (fun oc -> output_string oc mli);
  Out_channel.with_open_bin "things.ml" (fun oc -> output_string oc ml)
