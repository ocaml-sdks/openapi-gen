(** The events of an API's webhooks, as a variant: a module [Event] with
    a case per type of event, and the function that decodes a webhook's
    body into it.

    OpenAPI 3.1 describes the requests that an API sends to webhooks in
    the specification's [webhooks]: a [POST] for each event, whose body's
    schema is the event. {!of_spec} reads them; {!files} writes the
    module, whose cases hold the generated types of these schemas, which
    the bindings must hold: give their names to [Library.generate ~extra].

    {[
      let events = Webhook_events.of_spec spec in
      let r =
        Library.generate ~public_name:"resend-api"
          ~extra:[ ("webhook_events", Webhook_events.schemas events) ]
          ~profile ~spec ~library:"resend_api" ()
      in
      let mli, ml =
        Webhook_events.files ~api:"Resend" ~library:"Resend_api"
          ~module_of:r.schema_module events
      in
      (* write them as event.mli and event.ml *)
    ]} *)

type event = {
  type_ : string;  (** The event's type, such as [email.delivered]. *)
  schema : string;  (** The name of its schema, in [components/schemas]. *)
  doc : string option;  (** What the specification says of it. *)
}

val of_spec : Yojson.Safe.t -> event list
(** [of_spec spec] is the events of [spec]'s [webhooks] whose body's JSON
    schema is a reference to a component, in their order. An event's type
    is the constant of its schema's [type] property, in an [allOf] maybe,
    as OpenAI's are: [batch.completed] for the webhook [batch_completed];
    else the webhook's name, as Resend's are. *)

val schemas : event list -> string list
(** The events' schemas, for [Library.generate ~extra]. *)

val constructor : string -> string
(** [constructor type_] is the variant's constructor for a type:
    [`Email_delivery_delayed] for [email.delivery_delayed]. *)

val files :
  ?generator:string ->
  ?check:string ->
  ?discriminator:string ->
  api:string ->
  library:string ->
  module_of:(string -> string option) ->
  event list ->
  string * string
(** [files ~api ~library ~module_of events] is the interface and the
    implementation of the module, [event.mli] and [event.ml]:
    - [type t], a polymorphic variant with a case per event, which holds
      the whole event, of its schema's type, [library.M.t], where
      [module_of] gives [M] (raises [Failure] for an event with none), and
      [`Other] for a type that the bindings do not know, with its JSON;
    - [decode body], which reads the event's type in its member
      [discriminator] (by default [type]), then decodes the body as the
      event of that type;
    - [type_ e] and [types], the types known.

    [api] names the API in the documentation ("The events that [api]
    sends to webhooks"), [check] is the function that checks a body's
    signature and decodes it, to point to, such as
    ["Resend_webhooks.receive"], and [generator] the command, for the
    header that says the files are generated. *)
