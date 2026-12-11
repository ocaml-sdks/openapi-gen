(* The JSON of a few values of the guides' examples, printed by a test
   (see dune): generator.md includes the parts of this file and what they
   print. *)

let write file s =
  match s with
  | Ok s ->
      Out_channel.with_open_bin file (fun oc -> output_string oc (s ^ "\n"))
  | Error e -> failwith e

[@@@part "note"]

let note =
  {
    (Notes_api.Note.make ~title:"Shopping" ~colour:Yellow ()) with
    body = Some None;
  }

let note_json = Jsont_bytesrw.encode_string Notes_api.Note.jsont note

[@@@part "patch"]

let edit = Notes_patch.Note.patch ~title:(Some "Groceries") ~body:None ()
let edit_json = Jsont_bytesrw.encode_string Jsont.json (edit :> Jsont.json)

[@@@part "end"]

let () =
  write "note.json.txt" note_json;
  write "patch.json.txt" edit_json
