let f () = raise (Front_end.Error (Front_end.Failed "f"))
let g () = raise (Both.Error (Both.Transport "g"))
