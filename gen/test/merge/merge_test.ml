open Openapi_gen

let spec s = Yojson.Safe.from_string s

let a =
  spec
    {|{"openapi":"3.0.3","info":{"title":"A","version":"1"},
       "servers":[{"url":"https://a.example"}],
       "security":[{"token":[]}],
       "tags":[{"name":"pods","description":"Pods, from a"}],
       "paths":{"/pods":{"get":{"operationId":"listPods","tags":["pods"],
                 "responses":{"200":{"description":"ok"}}}}},
       "components":{"schemas":{
         "Meta":{"type":"object","properties":{"name":{"type":"string"}}},
         "Delete":{"type":"object","x-kinds":["a"]}},
         "securitySchemes":{"token":{"type":"http","scheme":"bearer"}}}}|}

let b =
  spec
    {|{"openapi":"3.0.1","info":{"title":"B","version":"2"},
       "servers":[{"url":"https://a.example"}],
       "security":[{"token":[]}],
       "tags":[{"name":"pods","description":"Pods, from b"},{"name":"jobs"}],
       "paths":{"/pods":{"post":{"operationId":"createPod","tags":["pods"],
                  "responses":{"201":{"description":"ok"}}}},
                "/jobs":{"get":{"operationId":"listJobs","tags":["jobs"],
                  "responses":{"200":{"description":"ok"}}}}},
       "components":{"schemas":{
         "Meta":{"properties":{"name":{"type":"string"}},"type":"object"},
         "Delete":{"type":"object","x-kinds":["b"]}},
         "securitySchemes":{"token":{"scheme":"bearer","type":"http"}}}}|}

let c =
  spec
    {|{"openapi":"3.0.3","info":{"title":"C","version":"3"},
       "servers":[{"url":"https://c.example"}],
       "x-logo":"c.png",
       "paths":{"/version":{"get":{"operationId":"version",
                  "responses":{"200":{"description":"ok"}}}},
                "/own":{"servers":[{"url":"https://own.example"}],
                  "get":{"operationId":"own","responses":{"200":{"description":"ok"}}}}},
       "components":{"schemas":{"Delete":{"type":"object","x-kinds":["c"]}}}}|}

(* Kubernetes's way: the lists of the two definitions, together. *)
let resolve ~section ~name x y =
  Printf.printf "resolve %s %s\n" section name;
  let kinds j =
    match Yojson.Safe.Util.member "x-kinds" j with `List l -> l | _ -> []
  in
  match (x, y) with
  | `Assoc xs, `Assoc _ ->
      Some
        (`Assoc
           (List.map
              (fun (k, v) ->
                if k = "x-kinds" then (k, `List (kinds x @ kinds y)) else (k, v))
              xs))
  | _ -> None

let () =
  let m =
    Merge.specs ~resolve [ ("a.json", a); ("b.json", b); ("c.json", c) ]
  in
  print_endline (Yojson.Safe.pretty_to_string m);
  (match Merge.specs [ ("a.json", a); ("b.json", b) ] with
  | _ -> print_endline "no failure?"
  | exception Failure m -> print_endline m);
  match
    Merge.specs
      [ ("a.json", a); ("d.json", spec {|{"openapi":"3.1.0","paths":{}}|}) ]
  with
  | _ -> print_endline "no failure?"
  | exception Failure m -> print_endline m
