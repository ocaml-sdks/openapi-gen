(* A front end with Hetzner's lists, as Hetzner's SDK has: the items in
   the page's one array member, whatever its name, and the next page's
   number in meta.pagination.next_page. gen SPEC writes servers.ml(i) and
   api.ml(i). *)

open Openapi_gen

let profile =
  {
    Profile.default with
    api = "a Hetzner-like API";
    pages =
      [
        {
          items = "";
          any_items = true;
          next = "next_page";
          next_in = [ "meta"; "pagination" ];
          more = None;
          param = "page";
          backward = None;
          in_last_item = false;
          next_url = false;
        };
      ];
  }

let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let () =
  let spec = Library.prepare (Yojson.Safe.from_file Sys.argv.(1)) in
  let ir =
    Normalise.run ~strip_area:false ~profile ~spec ~group:"Servers" ~prefix:""
      ()
  in
  let mli, ml = Emit.generate ~profile ~title:"servers" ~group:"Servers" ir in
  write "servers.mli" mli;
  write "servers.ml" ml;
  let mli, ml = Api_emit.generate ~profile ~spec ~library:"hetzner_test_api" in
  write "api.mli" mli;
  write "api.ml" ml
