(* enum IssueOrderField *)

type t = Types.issue_order_field

let to_string : t -> string = function
  | `COMMENTS -> "COMMENTS"
  | `CREATED_AT -> "CREATED_AT"
  | `UPDATED_AT -> "UPDATED_AT"
  | `Unknown s -> s

let of_string : string -> t = function
  | "COMMENTS" -> `COMMENTS
  | "CREATED_AT" -> `CREATED_AT
  | "UPDATED_AT" -> `UPDATED_AT
  | s -> `Unknown s

let jsont : t Jsont.t = Jsont.map ~kind:"IssueOrderField" ~dec:of_string ~enc:to_string Jsont.string
