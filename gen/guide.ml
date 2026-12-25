(* openapi-gen-guide [OPTIONS] FILE.md: the odoc page (.mld) of a guide
   written in Markdown, on the standard output, for an SDK whose guides
   are read on GitHub and in its odoc documentation alike.

   --guide NAME[=PAGE]  NAME.md is a guide, whose page is PAGE (by
                        default NAME with its dashes as underscores):
                        links to it become references to that page. All
                        the pages are in one package, since references
                        across packages do not resolve in dune's doc
                        builds.
   --repository URL     other relative links become URLs under URL, such
                        as https://github.com/ORG/REPO/blob/main/, since
                        they would lead nowhere from the odoc page.
                        Without it, they stay as they are.
   --dir DIR            FILE's directory in the repository, from which
                        relative links start ("" by default: its root).
   --reference NAME     a code span that is exactly NAME, such as
                        `Openapi_runner.Error`, becomes a reference to it. *)

let usage =
  "openapi-gen-guide [--guide NAME[=PAGE]]... [--repository URL] [--dir DIR] \
   [--reference NAME]... FILE.md"

(* [dest], relative to [dir], as a path from the repository's root, with
   its "." and ".." resolved. *)
let resolve dir dest =
  let parts =
    List.fold_left
      (fun acc p ->
        match (p, acc) with
        | ".", _ -> acc
        | "..", _ :: rest -> rest
        | "..", [] -> acc
        | p, _ -> p :: acc)
      (List.rev (List.filter (( <> ) "") (String.split_on_char '/' dir)))
      (String.split_on_char '/' dest)
  in
  String.concat "/" (List.rev parts)

let () =
  let guides = ref [] and references = ref [] in
  let repository = ref None and dir = ref "" and file = ref None in
  let guide g =
    let name, page =
      match String.index_opt g '=' with
      | Some i ->
          (String.sub g 0 i, String.sub g (i + 1) (String.length g - i - 1))
      | None -> (g, String.map (function '-' -> '_' | c -> c) g)
    in
    let name = Filename.remove_extension name in
    guides := (name, page) :: !guides
  in
  Arg.parse
    [
      ("--guide", Arg.String guide, "NAME[=PAGE] a guide, NAME.md, and its page");
      ( "--repository",
        Arg.String
          (fun u ->
            repository :=
              Some (if String.ends_with ~suffix:"/" u then u else u ^ "/")),
        "URL where the other relative links lead" );
      ("--dir", Arg.Set_string dir, "DIR the file's directory in the repository");
      ( "--reference",
        Arg.String (fun r -> references := r :: !references),
        "NAME a code span that becomes a reference" );
    ]
    (fun f ->
      if !file <> None then raise (Arg.Bad "one file only");
      file := Some f)
    usage;
  match !file with
  | None ->
      prerr_endline usage;
      exit 2
  | Some file ->
      let path dest =
        match String.index_opt dest '#' with
        | Some i -> String.sub dest 0 i
        | None -> dest
      in
      let link dest =
        let p = path dest in
        if Filename.check_suffix p ".md" then
          Option.map
            (fun page -> "page-" ^ page)
            (List.assoc_opt
               (Filename.remove_extension (Filename.basename p))
               !guides)
        else None
      in
      let url dest =
        match !repository with None -> dest | Some r -> r ^ resolve !dir dest
      in
      let reference r = List.mem r !references in
      print_string
        (Openapi_gen.Markdown_odoc.page ~url ~reference ~link
           (In_channel.with_open_bin file In_channel.input_all))
