(* The generator as a library, with a profile using the hooks for other
   front ends (gcloud's, from Google's Discovery documents): operations
   with a base URL of their own ([Profile.base_url], here from
   [x-base-url]); path parameters keeping their slashes
   ([Profile.reserved_paths]); enum values with docs
   ([x-enum-descriptions], [x-enum-deprecated]); a response the driver
   writes ([Custom_response], here for [x-custom] operations). Members
   whose absence stands for their zero value ([x-zero-default]) need no
   hook. *)
open Openapi_gen

let profile =
  {
    Profile.default with
    base_url = (fun ~spec:_ o -> Profile.str "x-base-url" o);
    reserved_paths = true;
  }

let () =
  let spec = Yojson.Safe.from_file Sys.argv.(1) in
  let entries, ops, skipped = Normalise.run ~profile ~spec ~group:"things" ~prefix:"" () in
  (* things/count answers the count itself. *)
  let custom (op : Normalise.op) =
    if op.fn <> "count" then op
    else
      {
        op with
        response =
          Custom_response
            {
              custom_ty = "int";
              custom_args =
                "~response:(Openapi_runtime.Json (Jsont.map ~kind:\"count\" ~dec:(fun (c : Count.t) -> \
                 Stdlib.Option.value ~default:0 c.count) ~enc:(fun n -> Count.make ~count:n ()) Count.jsont))";
              custom_named = Some "Count";
            };
      }
  in
  let ir = (entries, List.map custom ops, skipped) in
  let mli, ml = Emit.generate ~profile ~title:"things" ~group:"things" ir in
  Out_channel.with_open_bin "things.mli" (fun oc -> output_string oc mli);
  Out_channel.with_open_bin "things.ml" (fun oc -> output_string oc ml)
