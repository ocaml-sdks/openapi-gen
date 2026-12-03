(* A local HTTP/1.1 server, keeping connections alive: each response's body
   is the number of the connection it came on (1, 2, ...). *)

let serve n fd =
  let ic = Unix.in_channel_of_descr fd and oc = Unix.out_channel_of_descr fd in
  (* The body's length, or [None] if chunked. *)
  let rec headers len =
    match String.trim (input_line ic) with
    | "" -> len
    | l -> (
        match String.index_opt l ':' with
        | Some i -> (
            let v = String.trim (String.sub l (i + 1) (String.length l - i - 1)) in
            match String.lowercase_ascii (String.trim (String.sub l 0 i)) with
            | "content-length" -> headers (Option.map (fun _ -> int_of_string v) len)
            | "transfer-encoding" when String.lowercase_ascii v = "chunked" -> headers None
            | _ -> headers len)
        | None -> headers len)
  in
  let rec chunked () =
    let size = int_of_string ("0x" ^ String.trim (input_line ic)) in
    ignore (really_input_string ic size);
    ignore (input_line ic);
    if size > 0 then chunked ()
  in
  try
    while true do
      let _request_line = input_line ic in
      (match headers (Some 0) with Some len -> ignore (really_input_string ic len) | None -> chunked ());
      let body = string_of_int n in
      Printf.fprintf oc "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n\r\n%s" (String.length body)
        body;
      flush oc
    done
  with End_of_file | Sys_error _ | Failure _ -> ( try Unix.close fd with Unix.Unix_error _ -> ())

(* [start ()] starts the server, on a port of its own: its base URL. *)
let start () =
  let sock = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen sock 16;
  let port = match Unix.getsockname sock with Unix.ADDR_INET (_, p) -> p | _ -> assert false in
  let count = ref 0 in
  ignore
    (Thread.create
       (fun () ->
         while true do
           let fd, _ = Unix.accept ~cloexec:true sock in
           incr count;
           ignore (Thread.create (serve !count) fd)
         done)
       ());
  Printf.sprintf "http://127.0.0.1:%d" port

(* The cases, and whether each must come on a connection not seen before. *)
let seen = ref 0

let verdict body =
  let n = int_of_string body in
  let v = if n > !seen then "a new connection" else "a reused connection" in
  seen := max !seen n;
  v
