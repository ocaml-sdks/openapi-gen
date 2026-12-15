(* [or_skip expected] returns if this process may listen on 127.0.0.1.
   When the system refuses with EPERM, as opam's sandbox on macOS does,
   which denies the network to the tests of a package, it says so on
   stderr, prints the file [expected], the test's expected output, so that
   dune's diff passes, and exits. *)
let or_skip expected =
  match
    let s = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect
      ~finally:(fun () -> Unix.close s)
      (fun () -> Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0)))
  with
  | () -> ()
  | exception Unix.Unix_error (Unix.EPERM, _, _) ->
      Printf.eprintf "%s: SKIPPED: not allowed to listen on 127.0.0.1\n%!"
        (Filename.basename Sys.executable_name);
      let ic = open_in_bin expected in
      print_string (really_input_string ic (in_channel_length ic));
      close_in ic;
      exit 0
