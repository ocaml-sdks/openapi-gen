(* Schemas shared by two groups (library mode, here in units of one schema:
   --chunk 1): one type each, under the groups and the main module; a
   recursive pair, each used by one group; a shared enum as a query
   parameter and as a part; a schema sent by one group. *)
module S = Shared_test_api

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

(* The same types under the groups and the main module. *)
let _ : S.Pets.Pet.t -> S.Owners.Pet.t = Fun.id
let _ : S.Pet.t -> S.Pets.Pet.t = Fun.id
let _ : S.Owners.Team.t -> S.Team.t = Fun.id
let _ : S.Pets.Person.t -> S.Person.t = Fun.id

(* Owners uses Person only through Team. *)
let _ : S.Owners.Person.t -> S.Pets.Person.t = Fun.id
let _ : S.Pets_schema.t -> S.Pets.Pets.t = Fun.id

let () =
  let owner =
    {|{"name":"Ann","pets":[{"id":1,"name":"Rex","status":"sold","tag":null},{"id":2,"name":"Fido","status":"lost"}]}|}
  in
  (match R.of_http (S.Owners.get ~id:1 ()) ~status:200 owner with
  | Ok (o : S.Owner.t) ->
      Printf.printf "%s: %s\n" o.name
        (String.concat ", "
           (List.map
              (fun (p : S.Pet.t) ->
                Printf.sprintf "%s (%s)" p.name
                  (match p.status with
                  | Some s -> S.Status.to_string s
                  | None -> "-"))
              (Option.value ~default:[] o.pets)))
  | Error e -> Format.printf "error: %a@." R.pp_error e);
  let person =
    {|{"name":"Bob","team":{"name":"Core","members":[{"name":"Bob"},{"name":"Cy"}]}}|}
  in
  (match R.of_http (S.Pets.get_keeper ~id:1 ()) ~status:200 person with
  | Ok { name; team = Some { name = team; members = Some m } } ->
      Printf.printf "%s, of team %s: %s\n" name team
        (String.concat ", " (List.map (fun (p : S.Person.t) -> p.name) m))
  | Ok _ -> print_endline "no team?"
  | Error e -> Format.printf "error: %a@." R.pp_error e);
  (match
     R.of_http (S.Owners.get_favourite ~id:1 ()) ~status:200 {|{"name":"Ann"}|}
   with
  | Ok (Owner o) -> Printf.printf "favourite: owner %s\n" o.name
  | Ok (Pet p) -> Printf.printf "favourite: pet %s\n" p.name
  | Ok (Other _) -> print_endline "favourite: other"
  | Error e -> Format.printf "error: %a@." R.pp_error e);
  let show op =
    let r =
      R.to_http ~base_url:"https://pets.example/v1" ~auth:(R.Token "k") op
    in
    Printf.printf "%s %s\n" r.meth r.url;
    (* A multipart body's boundary is random. *)
    Option.iter
      (fun b ->
        List.iter
          (fun l ->
            let l = String.trim l in
            print_endline
              (if String.starts_with ~prefix:"--" l then "--BOUNDARY" else l))
          (String.split_on_char '\n' b))
      r.body
  in
  show (S.Pets.list ~status:Pending ());
  (* Sent by group pets: a null tag is kept. *)
  show
    (S.Pets.create
       ~body:{ (S.Pet.make ~name:"Rex" ()) with tag = Some None }
       ());
  show
    (S.Owners.upload_photo ~id:1
       ~body:
         (S.Owners.Upload_photo_body.make ~photo:(R.Multipart.file "jpeg")
            ~status:Available ())
       ())
