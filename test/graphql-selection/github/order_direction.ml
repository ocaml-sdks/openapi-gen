(* enum OrderDirection *)

type t = Types.order_direction

let to_string : t -> string = function
  | `ASC -> "ASC"
  | `DESC -> "DESC"
  | `Unknown s -> s

let of_string : string -> t = function
  | "ASC" -> `ASC
  | "DESC" -> `DESC
  | s -> `Unknown s

let jsont : t Jsont.t = Jsont.map ~kind:"OrderDirection" ~dec:of_string ~enc:to_string Jsont.string
