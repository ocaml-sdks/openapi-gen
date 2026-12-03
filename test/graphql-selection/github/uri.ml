(* scalar URI: an RFC 3986, RFC 3987, and RFC 6570 (level 4) compliant URI string. *)

type t = Types.uri = Uri of string [@@unboxed]

let of_string s = Uri s
let to_string (Uri s) = s
let jsont : t Jsont.t = Jsont.map ~kind:"URI" ~dec:of_string ~enc:to_string Jsont.string
