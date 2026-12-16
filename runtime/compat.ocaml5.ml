type 'a key = 'a Domain.DLS.key

let new_key f = Domain.DLS.new_key f
let get = Domain.DLS.get

type lock = Mutex.t

let lock = Mutex.create
let cpu_relax = Domain.cpu_relax

let locked m f =
  Mutex.lock m;
  Fun.protect ~finally:(fun () -> Mutex.unlock m) f
