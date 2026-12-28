(** The httpc client of openapi-async's default backend.

    Every request of the program goes through one httpc client, made at
    the first request with httpc's defaults: ocaml-tls with the system's
    CA certificates, read at the first https connection, the proxies of
    the environment ([HTTPS_PROXY] and the like), and a pool of at most 8
    connections to each host. Plain http may go to any host
    ([Cleartext_anywhere]), where httpc's default is this machine and its
    local link: each SDK client says whether it allows plain http, with
    its [allow_http] ({!Openapi_runner.Config.t}). A program that wants
    other settings, or that sends requests of its own with httpc, gives
    its client before the first request:
    {[
      let () =
        Openapi_async_navette.set_client
          (Httpc_async.create
             ~config:{ Httpc.Client.default_config with max_connections = 16 }
             ())
    ]}
    It then links [openapi-async.navette], which has this module. The
    client's own [cleartext] applies on top of the SDK clients'
    [allow_http]: with httpc's default, as here, plain http only reaches
    local hosts, whatever [allow_http] says.

    TLS is done by ocaml-tls, whose [Logs] source ["tls.tracing"] would
    show every decrypted record at debug level, credentials and bodies
    included. httpc keeps it above debug, unless the client's config says
    [tls_tracing = true]. *)

val client : unit -> Httpc_async.t
(** The client that sends the requests: the one given to {!set_client},
    or else one made now with httpc's defaults, but for [cleartext]. *)

val set_client : Httpc_async.t -> unit
(** [set_client c] makes [c] the client of the requests made from now
    on. *)

val transport : Httpc_async.t -> Openapi_async_transport.t
(** [transport c] sends the requests of the clients that have it with the
    httpc client [c], rather than the program's: with its own TLS, such as
    a CA certificate of its own and a client certificate, its own proxies,
    and its own pool of connections, which the clients made from them
    share. Give it to a client with [Client.make ~transport]:
    {[
      let http =
        Httpc_async.create
          ~tls:(Httpc.Client.Ocaml_tls authenticator)
          ~certificate ()
      in
      Client.make ~transport:(Openapi_async_navette.transport http) auth
    ]} *)

val default : Openapi_async_transport.t
(** The transport of the default backend: httpc with the program's client
    ({!client}), at the time of each request. *)
