(* openapi-gen-diff [-v] [-name NAME] OLD NEW: what changed between two
   directories of generated modules, such as the bindings of two versions
   of a specification, in their interfaces: the modules (files) removed or
   added, and, per module, the values ([val], or [let] in a module without
   an interface) and the types (top-level modules) removed or added. A
   type removed and another added in the same module is usually a rename.
   The modules whose interface changed otherwise (fields, documentation)
   are counted, and listed with -v, which also gives the names. The last
   line gives the totals, after NAME.

   The directories are read recursively, without _build and the
   directories whose name starts with a dot. A module is an .mli file, or
   an .ml file without one, such as graphql-gen writes. *)

let read_lines f =
  In_channel.with_open_bin f In_channel.input_all |> String.split_on_char '\n'

(* The top-level items of an interface ("module X", "module rec X",
   "and X", "val f") or of a module without one ("let f", "let rec f"):
   those that start a line. *)
let items f =
  List.fold_left
    (fun (mods, vals) l ->
      let word prefix =
        if String.starts_with ~prefix l then
          let rest =
            String.sub l (String.length prefix)
              (String.length l - String.length prefix)
          in
          let n =
            try String.index_from rest 0 ' '
            with Not_found -> String.length rest
          in
          Some (String.sub rest 0 n)
        else None
      in
      match List.find_map word [ "module rec "; "module "; "and " ] with
      | Some m -> (m :: mods, vals)
      | None -> (
          match List.find_map word [ "val "; "let rec "; "let " ] with
          | Some v -> (mods, v :: vals)
          | None -> (mods, vals)))
    ([], []) (read_lines f)

(* The modules under [root], by their path relative to it. *)
let modules root =
  let rec walk rel =
    let dir = if rel = "" then root else Filename.concat root rel in
    let entries = Sys.readdir dir |> Array.to_list |> List.sort compare in
    List.concat_map
      (fun e ->
        let r = if rel = "" then e else Filename.concat rel e in
        if Sys.is_directory (Filename.concat dir e) then
          if e = "_build" || e.[0] = '.' then [] else walk r
        else if
          Filename.check_suffix e ".mli"
          || (Filename.check_suffix e ".ml" && not (List.mem (e ^ "i") entries))
        then [ r ]
        else [])
      entries
  in
  walk ""

let diff a b = List.filter (fun x -> not (List.mem x b)) a

let () =
  let verbose = ref false and name = ref "" and dirs = ref [] in
  let usage = "openapi-gen-diff [-v] [-name NAME] OLD_DIR NEW_DIR" in
  Arg.parse
    [
      ("-v", Arg.Set verbose, " List the names");
      ("-name", Arg.Set_string name, "NAME Start the totals with NAME");
    ]
    (fun d -> dirs := !dirs @ [ d ])
    usage;
  let verbose = !verbose in
  let old_dir, new_dir =
    match !dirs with
    | [ o; n ] -> (o, n)
    | _ ->
        prerr_endline usage;
        exit 2
  in
  let old_files = modules old_dir and new_files = modules new_dir in
  let removed_files = diff old_files new_files
  and added_files = diff new_files old_files in
  let count what l =
    if l <> [] then Printf.printf "%s: %d\n" what (List.length l)
  in
  count "modules removed" removed_files;
  if verbose then List.iter (Printf.printf "  - %s\n") removed_files;
  count "modules added" added_files;
  if verbose then List.iter (Printf.printf "  + %s\n") added_files;
  let totals = Array.make 4 0 and changed = ref 0 and other = ref [] in
  List.iter
    (fun f ->
      if List.mem f new_files then (
        let om, ov = items (Filename.concat old_dir f)
        and nm, nv = items (Filename.concat new_dir f) in
        let l = [ diff ov nv; diff nv ov; diff om nm; diff nm om ] in
        if
          (not (List.exists (( <> ) []) l))
          && read_lines (Filename.concat old_dir f)
             <> read_lines (Filename.concat new_dir f)
        then other := f :: !other;
        if List.exists (( <> ) []) l then (
          incr changed;
          Printf.printf "%s:%s\n" f
            (String.concat ""
               (List.map2
                  (fun what x ->
                    if x = [] then ""
                    else Printf.sprintf " %s %d" what (List.length x))
                  [ "-val"; "+val"; "-module"; "+module" ]
                  l));
          List.iteri (fun i x -> totals.(i) <- totals.(i) + List.length x) l;
          if verbose then
            List.iter2
              (fun sign x ->
                List.iter (Printf.printf "    %s %s\n" sign) (List.rev x))
              [ "-val"; "+val"; "-module"; "+module" ]
              l)))
    old_files;
  if verbose && !other <> [] then (
    print_endline "fields or documentation changed:";
    List.iter (Printf.printf "  %s\n") (List.rev !other));
  Printf.printf
    "%smodules: %d removed, %d added, %d with values or types changed, %d with \
     fields or documentation changed (of %d); values: %d removed, %d added; \
     types: %d removed, %d added\n"
    (if !name = "" then "" else !name ^ ": ")
    (List.length removed_files)
    (List.length added_files) !changed (List.length !other)
    (List.length old_files) totals.(0) totals.(1) totals.(2) totals.(3)
