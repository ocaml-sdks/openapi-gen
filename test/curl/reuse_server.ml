(* A local HTTP/1.1 server, keeping connections alive: each response's body
   is the number of the connection it came on (1, 2, ...). Under /pages/,
   it answers pages instead (see [page]). *)

(* A page of /pages/end or /pages/cycle, for the cursor of the request's
   query: the next cursor is A, then B, then none (end) or A again
   (cycle). *)
let page target =
  let path, cursor =
    match String.index_opt target '?' with
    | None -> (target, "")
    | Some i ->
        let q = String.sub target (i + 1) (String.length target - i - 1) in
        let c =
          List.find_map
            (fun kv -> match String.split_on_char '=' kv with [ "cursor"; v ] -> Some v | _ -> None)
            (String.split_on_char '&' q)
        in
        (String.sub target 0 i, Option.value c ~default:"")
  in
  let next = match (cursor, path) with "", _ -> "\"A\"" | "A", _ -> "\"B\"" | _, "/pages/cycle" -> "\"A\"" | _ -> "null" in
  Printf.sprintf {|{"data":["%s"],"next":%s}|} (if cursor = "" then "-" else cursor) next

(* A job under /jobs/: /jobs/done-N is done from its N-th request on,
   /jobs/never never, and /jobs/slow never, answering after 2 s. Each
   answer says how many requests it has had. *)
let jobs = Hashtbl.create 8
let jobs_lock = Mutex.create ()

let job target =
  Mutex.lock jobs_lock;
  let n = 1 + Option.value (Hashtbl.find_opt jobs target) ~default:0 in
  Hashtbl.replace jobs target n;
  Mutex.unlock jobs_lock;
  if Filename.basename target = "slow" then Thread.delay 2.;
  let done_ =
    match String.split_on_char '-' (Filename.basename target) with
    | [ "done"; k ] -> n >= int_of_string k
    | _ -> false
  in
  Printf.sprintf {|{"requests":%d,"done":%b}|} n done_

(* A streamed answer under /stream/: server-sent events ending with
   [DONE], then an event that must not be read; a whole JSON answer; JSON
   Lines, one ending with CRLF, a blank one, the last without a newline;
   an event whose data does not decode; a 404. *)
let stream target =
  match Filename.basename target with
  | "sse" ->
      ( "200 OK",
        "text/event-stream",
        "data: {\"n\":1}\n\nevent: two\ndata: {\"n\":2}\n\ndata: [DONE]\n\ndata: {\"n\":100}\n\n" )
  | "whole" -> ("200 OK", "application/json", {|{"n":42}|})
  | "lines" -> ("200 OK", "application/jsonl", "{\"n\":1}\r\n\n{\"n\":2}\n{\"n\":3}")
  | "bad" -> ("200 OK", "text/event-stream", "data: {\"n\":\"one\"}\n\n")
  | _ -> ("404 Not Found", "application/json", {|{"message":"no such stream"}|})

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
      let request_line = input_line ic in
      (match headers (Some 0) with Some len -> ignore (really_input_string ic len) | None -> chunked ());
      let target = match String.split_on_char ' ' request_line with _ :: t :: _ -> t | _ -> "/" in
      let status, content_type, body =
        if String.starts_with ~prefix:"/pages/" target then ("200 OK", "application/json", page target)
        else if String.starts_with ~prefix:"/jobs/" target then ("200 OK", "application/json", job target)
        else if String.starts_with ~prefix:"/stream/" target then stream target
        else ("200 OK", "text/plain", string_of_int n)
      in
      Printf.fprintf oc "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n%s" status content_type
        (String.length body) body;
      flush oc
    done
  with End_of_file | Sys_error _ | Failure _ -> ( try Unix.close fd with Unix.Unix_error _ -> ())

(* [start ()] starts the server, on a port of its own: its base URL. *)
let start () =
  (* An answer written after the client gave up must not kill the test. *)
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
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
