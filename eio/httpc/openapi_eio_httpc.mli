(** openapi-eio's requests sent by httpc: connections kept and reused,
    shared by the clients that share an [Httpc_eio.t].

    {[
      Eio.Switch.run @@ fun sw ->
      let http =
        Httpc_eio.create ~sw ~net:(Eio.Stdenv.net env)
          ~clock:(Eio.Stdenv.clock env) ()
      in
      let conn =
        Openapi_eio.make
          ~transport:(Openapi_eio_httpc.transport http)
          ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) ()
      in
      ...
    ]}

    The connections belong to [sw]: they close when it ends. A request
    that httpc did not send, or that the server refused without processing
    it (an HTTP/2 server does so as it closes connections), is retried
    whatever its method ({!Openapi_eio.Transport.Not_sent}). For the
    operations whose response the runner decodes ([run]), httpc asks for
    gzip, and decompresses the body. *)

val transport : Httpc_eio.t -> Openapi_eio.Transport.t
