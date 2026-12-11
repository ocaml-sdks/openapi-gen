(* Every message logged at any level, to check that none carries the token
   or a response body (cohttp-lwt-unix's IO logs both at debug level). *)
let logged = ref []

let () =
  Logs.set_level (Some Logs.Debug);
  Logs.set_reporter
    {
      Logs.report =
        (fun _src _level ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun m ->
                  logged := m :: !logged;
                  over ();
                  k ())
                fmt));
    }

let contains s sub =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
  in
  go 0

let () =
  at_exit (fun () ->
      match
        List.filter
          (fun m -> contains m "Bearer unused" || contains m {|"hits"|})
          !logged
      with
      | [] -> ()
      | m :: _ ->
          Printf.eprintf
            "a log message carries the token or a response body: %s\n%!" m;
          exit 1)

let () =
  print_string
    (Lwt_main.run
       (Check.run ~now:Unix.gettimeofday ~sleep:Lwt_unix.sleep
          ~base_url:Sys.argv.(1)))
