(** The httpc client of openapi-lwt's default backend.

    Every request of the program goes through one httpc client, made at
    the first request with httpc's defaults: ocaml-tls with the system's
    CA certificates, the proxies of the environment ([HTTPS_PROXY] and
    the like), and a pool of at most 8 connections to each host. A
    program that wants other settings, or that sends requests of its own
    with httpc, gives its client before the first request:
    {[
      let () =
        Openapi_lwt_navette.set_client
          (Httpc_lwt.create
             ~config:{ Httpc.Client.default_config with max_connections = 16 }
             ())
    ]}
    It then links [openapi-lwt.navette], which has this module.

    TLS is done by ocaml-tls, whose [Logs] source ["tls.tracing"] shows
    every decrypted record at debug level, credentials and bodies
    included: keep it above debug in production. *)

val client : unit -> Httpc_lwt.t
(** The client that sends the requests: the one given to {!set_client},
    or else one made now with httpc's defaults. It raises [Failure] when
    it makes one and cannot read the system's CA certificates. *)

val set_client : Httpc_lwt.t -> unit
(** [set_client c] makes [c] the client of the requests made from now
    on. *)
