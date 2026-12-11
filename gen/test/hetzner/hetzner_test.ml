(* Hetzner's lists, generated with gen.ml's profile, without calling an
   API: the next page's number is in meta.pagination, and the items in a
   member named after them; a response with two arrays is no page. *)
module S = Hetzner_test_api.Servers

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

(* Pages: the request for the next one, from the number in this one. *)
let pages name (op : 'a R.page R.op) item_name responses =
  List.fold_left
    (fun op body ->
      match op with
      | None -> None
      | Some op -> (
          let r =
            R.to_http ~base_url:"https://api.example.com/v1" ~auth:(R.Token "k")
              op
          in
          Printf.printf "%s: %s %s\n" name r.meth r.url;
          match R.of_http op ~status:200 body with
          | Error e ->
              Format.printf "  error: %a@." R.pp_error e;
              None
          | Ok (page : _ R.page) ->
              Printf.printf "  %s\n"
                (String.concat ", " (List.map item_name page.items));
              R.next_page op page))
    (Some op) responses
  |> function
  | None -> Printf.printf "%s: no more pages\n" name
  | Some _ -> Printf.printf "%s: more pages\n" name

let meta ~page ~next =
  Printf.sprintf
    {|"meta":{"pagination":{"page":%d,"per_page":2,"previous_page":null,"next_page":%s,"last_page":3,"total_entries":5}}|}
    page next

let () =
  pages "servers" (S.list ~per_page:2 ())
    (fun (s : S.Server.t) -> Printf.sprintf "%Ld %s" s.id s.name)
    [
      Printf.sprintf
        {|{"servers":[{"id":1,"name":"a"},{"id":2,"name":"b"}],%s}|}
        (meta ~page:1 ~next:"2");
      Printf.sprintf
        {|{"servers":[{"id":3,"name":"c"},{"id":4,"name":"d"}],%s}|}
        (meta ~page:2 ~next:"3");
      Printf.sprintf {|{"servers":[{"id":5,"name":"e"}],%s}|}
        (meta ~page:3 ~next:"null");
    ];
  pages "images" (S.list_images ())
    (fun i -> Option.value i.S.List_images_item.name ~default:"-")
    [
      Printf.sprintf {|{"images":[{"name":"debian-13"}],%s}|}
        (meta ~page:1 ~next:"null");
    ];
  (* Not a page: the response's own type. *)
  let (_ : S.List_response.t R.op) = S.list_2 () in
  print_endline "metrics: not a page"
