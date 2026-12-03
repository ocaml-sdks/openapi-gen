(* enum IssueState *)

type t = Types.issue_state

let to_string : t -> string = function
  | `CLOSED -> "CLOSED"
  | `OPEN -> "OPEN"
  | `Unknown s -> s

let of_string : string -> t = function
  | "CLOSED" -> `CLOSED
  | "OPEN" -> `OPEN
  | s -> `Unknown s

let jsont : t Jsont.t = Jsont.map ~kind:"IssueState" ~dec:of_string ~enc:to_string Jsont.string
