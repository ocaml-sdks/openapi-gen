let () = print_string (Lwt_main.run (Check.run ~now:Unix.gettimeofday ~sleep:Lwt_unix.sleep ~base_url:Sys.argv.(1)))
