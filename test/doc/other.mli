(** Another module: {!f} raises {!Front_end.Error} (or
    {!Front_end.exception-Error}), {!g} {!Both.Error}; see also
    {!Front_end.Retry.val-classify}, {!Both.Retry.val-classify},
    {!Front_end.auth}, {!Both.auth}, {!Both.Log.to_stderr}. *)

val f : unit -> unit
val g : unit -> unit
