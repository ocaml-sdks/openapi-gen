(* The libcurl side of openapi-lwt-curl and openapi-async, copied into
   both libraries (copy_files): it runs a transfer in the calling thread,
   which is a thread of its own for each request (see their [in_thread]).
   A source file rather than a library, so that neither package depends on
   another. *)

let () = Curl.global_init Curl.CURLINIT_GLOBALALL

exception Aborted

(* The message of a failed transfer. *)
let error_message = function
  | Curl.CurlException (code, _, _) -> Curl.strerror code
  | Failure m -> m
  | e -> Printexc.to_string e

let parse_header line =
  match String.index_opt line ':' with
  | Some i -> Some (String.trim (String.sub line 0 i), String.trim (String.sub line (i + 1) (String.length line - i - 1)))
  | None -> None

let parse_status_code line =
  match List.filter (( <> ) "") (String.split_on_char ' ' line) with
  | _ :: code :: _ -> Option.value ~default:0 (int_of_string_opt code)
  | _ -> 0

let format_header (k, v) = if v = "" then k ^ ";" else k ^ ": " ^ v

let has_header name headers =
  List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

(* [perform r] runs the transfer. [on_head] gets the final status and
   headers; [on_data] each chunk of the body, and returns [false] to abort.
   [upload]: the optional length of the request body, and a function giving
   its next chunk ([""] at the end). [abort] aborts the transfer when set
   (checked at least once a second). *)
let perform ?upload ~abort ~on_head ~on_data (r : Openapi_runtime.http_request) =
  let c = Curl.init () and too_long = ref None in
  Fun.protect
    ~finally:(fun () -> Curl.cleanup c)
    (fun () ->
      Curl.set_url c r.url;
      Curl.set_nosignal c true;
      Curl.set_followlocation c false;
      (* HTTP and HTTPS only (not file://, ...), also if a redirect were
         ever followed by curl (the runners follow them, see
         Openapi_runtime.Redirect). *)
      Curl.set_protocols c [ Curl.CURLPROTO_HTTP; Curl.CURLPROTO_HTTPS ];
      Curl.set_redirprotocols c [ Curl.CURLPROTO_HTTP; Curl.CURLPROTO_HTTPS ];
      (* A GET with a body stays a GET (set_postfields would make it a POST). *)
      (match (r.meth, r.body) with "GET", None -> () | m, _ -> Curl.set_customrequest c m);
      let headers = List.map format_header r.headers in
      (match (upload, r.body) with
      | Some (length, next), _ ->
          Curl.set_upload c true;
          Option.iter (fun n -> Curl.set_infilesizelarge c (Int64.of_int n)) length;
          let pending = ref "" and taken = ref 0 in
          Curl.set_readfunction c (fun n ->
              if Atomic.get abort then raise Aborted;
              if !pending = "" then begin
                pending := next ();
                taken := !taken + String.length !pending;
                (* curl would send only the first [length] bytes: a longer
                   body fails, as with the other backends. *)
                match length with
                | Some l when !taken > l ->
                    too_long := Some l;
                    raise Aborted
                | _ -> ()
              end;
              let k = min n (String.length !pending) in
              let out = String.sub !pending 0 k in
              pending := String.sub !pending k (String.length !pending - k);
              out);
          Curl.set_httpheader c (if length = None then "Transfer-Encoding: chunked" :: headers else headers)
      | None, Some b ->
          Curl.set_postfields c b;
          Curl.set_postfieldsize c (String.length b);
          Curl.set_httpheader c headers
      | None, None ->
          let headers =
            if (r.meth = "POST" || r.meth = "PUT" || r.meth = "PATCH") && not (has_header "content-length" r.headers)
            then "Content-Length: 0" :: headers
            else headers
          in
          Curl.set_httpheader c headers);
      (* Headers: a status line starts a new response (100 Continue, proxy
         CONNECT); the blank line ends it. Checking [get_responsecode] skips
         proxy [200 Connection established] headers where only
         [get_httpconnectcode] is set. *)
      let status = ref 0 and hs = ref [] in
      Curl.set_headerfunction c (fun line ->
          let l = String.trim line in
          if String.length l >= 5 && String.sub l 0 5 = "HTTP/" then begin
            hs := [];
            status := parse_status_code l
          end
          else if l = "" then (if !status >= 200 && Curl.get_responsecode c >= 200 then on_head (!status, List.rev !hs))
          else Option.iter (fun h -> hs := h :: !hs) (parse_header l);
          String.length line);
      Curl.set_writefunction c (fun data -> if on_data data then String.length data else 0);
      Curl.set_noprogress c false;
      Curl.set_xferinfofunction c (fun _ _ _ _ -> Atomic.get abort);
      (try Curl.perform c
       with Curl.CurlException _ when !too_long <> None ->
         failwith (Printf.sprintf "upload body longer than its length (%d bytes)" (Option.get !too_long)));
      on_head (Curl.get_responsecode c, List.rev !hs))

