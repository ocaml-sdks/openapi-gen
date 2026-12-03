(* enum PullRequestState *)

type t = Types.pull_request_state

let to_string : t -> string = function
  | `CLOSED -> "CLOSED"
  | `MERGED -> "MERGED"
  | `OPEN -> "OPEN"
  | `Unknown s -> s

let of_string : string -> t = function
  | "CLOSED" -> `CLOSED
  | "MERGED" -> `MERGED
  | "OPEN" -> `OPEN
  | s -> `Unknown s

let jsont : t Jsont.t = Jsont.map ~kind:"PullRequestState" ~dec:of_string ~enc:to_string Jsont.string
