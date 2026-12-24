(* Openapi_navette over Httpc_lwt, with the names of Openapi_lwt that
   check.ml uses, and one httpc client for the program. check_navette.ml is
   check.ml with this module for Openapi_lwt. *)

module D = Openapi_navette.Make_driver (Httpc_lwt)

let the_http = lazy (Httpc_lwt.create ())

type ('i, 'r) reader = ('i, 'r) D.reader = {
  next : unit -> 'i option Lwt.t;
  result : unit -> 'r;
}

(* Openapi_lwt's bodies are Lwt streams; Openapi_navette's, functions. *)
type lwt_download = {
  status : int;
  headers : (string * string) list;
  body : string Lwt_stream.t;
  close : unit -> unit;
}

module Wrap (M : D.S) = struct
  include M

  type nonrec download = lwt_download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }

  module Client = struct
    include M.Client

    let make ?base_url ?timeout ?retry ?log ?user_agent ?allow_http ?cache
        ?headers ?credentials auth =
      M.Client.make ?base_url ?timeout ?retry ?log ?user_agent ?allow_http
        ?cache ?headers ?credentials (Lazy.force the_http) auth

    let from_env ?getenv ?timeout ?retry ?log ?user_agent ?allow_http ?cache
        ?headers () =
      M.Client.from_env ?getenv ?timeout ?retry ?log ?user_agent ?allow_http
        ?cache ?headers (Lazy.force the_http)
  end

  let download ?deadline c op =
    Lwt.map
      (fun (d : M.download) ->
        ({
           status = d.status;
           headers = d.headers;
           body = Lwt_stream.from d.next;
           close = d.close;
         }
          : download))
      (M.download ?deadline c op)

  let upload ?content_type ?length c chunks op =
    M.upload ?content_type ?length c (fun () -> Lwt_stream.get chunks) op

  (* Openapi_lwt's items are an Lwt_seq; Openapi_navette's, a function. *)
  let items c op =
    let next = M.items c op in
    let rec seq () =
      Lwt.map
        (function None -> Lwt_seq.Nil | Some x -> Lwt_seq.Cons (x, seq))
        (next ())
    in
    seq
end

include Wrap (D)

module Make (A : Openapi_runner.API) = struct
  module M = D.Make (A)
  include Wrap (M)
end
