(lang dune 3.18)
(name openapi-gen)
(generate_opam_files true)
(license ISC)
(authors "Jérôme Vouillon")
(maintainers "Jérôme Vouillon <jerome.vouillon@gmail.com>")
(source (github ocaml-sdks/openapi-gen))
(documentation https://ocaml-sdks.github.io/openapi-gen/)
(maintenance_intent "(latest)")

(package
 (name openapi-runtime)
 (synopsis "Runtime of the OCaml code generated from OpenAPI specifications by openapi-gen")
 (description "Operations that describe requests and decode responses with jsont codecs, without performing any I/O; pages, unions, server-sent events (Openapi_runtime, what generated code refers to); and what the runners share, in openapi-runtime.runner (Openapi_runner): errors, credentials, HTTP requests and responses, retries, logs, settings. Run operations with openapi-lwt, openapi-eio or openapi-async.")
 (depends (ocaml (>= 4.14)) dune (jsont (>= 0.4.0)) (bytesrw (>= 0.1.0)) (ptime (>= 1.1.0)) (ppx_devtools-optcomp (and (>= 0.1) :with-test))))

(package
 (name graphql-select)
 (synopsis "Typed GraphQL queries: selections as values, printed as documents, responses decoded")
 (description "An applicative over the fields of a GraphQL type, indexed by a phantom type, from which code generated from a schema builds queries that are valid by construction: documents printed with fields merged or aliased and every argument a variable, responses decoded by response key with errors attributed by path. No I/O; depends only on jsont and ptime (dates and times). graphql-select-openapi sends documents as openapi-runtime operations.")
 (depends (ocaml (>= 4.14)) dune (jsont (>= 0.4.0)) (ptime (>= 1.1.0)) (bytesrw (and (>= 0.1.0) :with-test))))

(package
 (name graphql-select-openapi)
 (synopsis "GraphQL requests and graphql-select's queries as openapi-runtime operations")
 (description "GraphQL over HTTP (GitHub's API v4, or another) as openapi-runtime operations, so that every runner (openapi-lwt, openapi-eio, openapi-async; fetch), retry rule and pacing applies: documents written by hand or graphql-select's typed queries, errors without data, GitHub's rate limits in a 200, connections followed.")
 (depends (ocaml (>= 4.14)) dune (graphql-select (= :version)) (openapi-runtime (= :version)) (jsont (>= 0.4.0)) (bytesrw (and (>= 0.1.0) :with-test)) (ptime (and (>= 1.1.0) :with-test))))

(package
 (name openapi-lwt)
 (synopsis "Run OpenAPI operations with Lwt, natively and in JavaScript")
 (description "A dune virtual library: link one of openapi-lwt-curl, openapi-lwt-cohttp (native) or openapi-lwt-js (js_of_ocaml / wasm_of_ocaml).")
 (depends (ocaml (>= 4.14)) dune (openapi-runtime (= :version)) (lwt (>= 5.7.0))))

(package
 (name openapi-lwt-curl)
 (synopsis "Backend of openapi-lwt using libcurl")
 (depends (ocaml (>= 4.14)) dune (openapi-lwt (= :version)) (curl (>= 0.10.0)) (lwt (>= 5.7.0))))

(package
 (name openapi-lwt-cohttp)
 (synopsis "Backend of openapi-lwt using cohttp-lwt-unix")
 (description "With OpenSSL 4, needs ssl >= 0.8.1.")
 (depends (ocaml (>= 4.14)) dune (openapi-lwt (= :version)) (cohttp (>= 6.0.0)) (cohttp-lwt (>= 6.0.0)) (cohttp-lwt-unix (>= 6.0.0)) (conduit-lwt-unix (>= 6.1.0)) (lwt_ssl (>= 1.2.0)) (lwt (>= 5.7.0)) uri)
 (conflicts (ssl (< 0.8.1))))

(package
 (name openapi-lwt-js)
 (synopsis "Backend of openapi-lwt using fetch (js_of_ocaml / wasm_of_ocaml)")
 (description "Uses Js_of_ocaml.Fetch, Js_of_ocaml.Promise and Js_of_ocaml_lwt.Promise, released in js_of_ocaml 6.4.0.")
 (depends (ocaml (>= 4.14)) dune (openapi-lwt (= :version)) (js_of_ocaml (>= 6.4.0)) (js_of_ocaml-ppx (>= 6.4.0)) (js_of_ocaml-lwt (>= 6.4.0))))

(package
 (name openapi-eio)
 (synopsis "Run OpenAPI operations with Eio (natively)")
 (description "cohttp's HTTP/1.1 codec on Eio flows, with TLS from tls-eio and the system's CA certificates.")
 (depends (ocaml (>= 5.1)) dune (openapi-runtime (= :version)) (eio (>= 1.0)) (cohttp (>= 6.0.0)) (tls (>= 2.0.0)) (tls-eio (>= 2.0.0)) (ca-certs (>= 1.0.0)) (mirage-crypto-rng (>= 2.0.0)) cstruct x509 domain-name uri http))

(package
 (name openapi-async)
 (synopsis "Run OpenAPI operations with Async")
 (description "libcurl, each transfer in a thread of its own.")
 (depends (ocaml (>= 5.1)) dune (openapi-runtime (= :version)) (async_kernel (>= v0.16)) (async_unix (>= v0.16)) (core (>= v0.16)) (curl (>= 0.10.0))))

(package
 (name openapi-gen)
 (synopsis "Generate OCaml bindings from OpenAPI specifications")
 (description "Types with jsont codecs and operations (requests, responses, pages, unions) for each group of operations of an OpenAPI 3.0 or 3.1 specification, calling openapi-runtime; profiles say how an API groups, names and wraps its operations. Also a library, for other front ends.")
 (depends (ocaml (>= 4.14)) dune (cmarkit (>= 0.3.0)) (yojson (>= 2.0.0)) (openapi-runtime (and (= :version) :with-test)) (graphql-select-openapi (and (= :version) :with-test)) (jsont (and (>= 0.4.0) :with-test)) (bytesrw (and (>= 0.1.0) :with-test))))
