(* [flatten dir] moves the .ml and .mli files of [dir] to the current
   directory, then removes [dir] and what is left in it. Options:
   - [--dune name]: moves [dir]'s dune file to [name] too;
   - [--only file name]: moves [dir]'s [file] to [name], and nothing
     else (several times for several files). *)
let rec remove path =
  if Sys.is_directory path then (
    Array.iter (fun e -> remove (Filename.concat path e)) (Sys.readdir path);
    Sys.rmdir path)
  else Sys.remove path

let () =
  let dir, opts =
    match Array.to_list Sys.argv with
    | _ :: dir :: opts -> (dir, opts)
    | _ -> failwith "usage: flatten dir [--dune name] [--only file name]..."
  in
  let rec parse dune only = function
    | [] -> (dune, List.rev only)
    | "--dune" :: name :: rest -> parse (Some name) only rest
    | "--only" :: file :: name :: rest -> parse dune ((file, name) :: only) rest
    | a :: _ -> failwith ("flatten: unknown argument " ^ a)
  in
  let dune, only = parse None [] opts in
  let moves =
    if only <> [] then only
    else
      Sys.readdir dir |> Array.to_list
      |> List.filter (fun f ->
          Filename.check_suffix f ".ml" || Filename.check_suffix f ".mli")
      |> List.map (fun f -> (f, f))
  in
  let moves =
    match dune with Some name -> ("dune", name) :: moves | None -> moves
  in
  List.iter (fun (f, name) -> Sys.rename (Filename.concat dir f) name) moves;
  remove dir
