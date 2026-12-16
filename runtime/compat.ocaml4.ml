type 'a key = { make : unit -> 'a; mutable value : 'a option }

let new_key make = { make; value = None }

let get k =
  match k.value with
  | Some v -> v
  | None ->
      let v = k.make () in
      k.value <- Some v;
      v

type lock = unit

let lock () = ()
let cpu_relax () = ()
let locked () f = f ()
