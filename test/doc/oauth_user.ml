module Lock = struct
  type t = unit

  let create () = ()
  let with_lock () f = f ()
  let protect f = f ()
end

module Runner = struct
  module Io = struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail e = raise e
    let catch f h = try f () with e -> h e
    let protect f ~finally = Fun.protect ~finally f
  end

  type client = unit

  let run () _ = Error (Openapi_runner.Runtime "not sent")
  let with_ ?timeout:_ ?retry:_ ?headers:_ ?follow_redirects:_ ?base_url:_ c = c
end

module Oauth = Openapi_oauth2.Make (Runner) (Lock)
