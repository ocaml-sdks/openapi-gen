(* converted.mli and converted.ml: Markdown descriptions that Markdown_odoc
   converts, as generated documentation, so that odoc checks them (its
   warnings are fatal here). Code spans that end with a backslash, as in
   Google's descriptions ([`customerAuthToken\`]), once left the span
   open: odoc reads [\]] as an escape. *)
let cases =
  [
    "A code span of a backslash alone: `\\`.";
    "A code span that ends with one: `customerAuthToken\\`, then text.";
    "In a link: [`C:\\`](https://example.com), and in **bold `x\\`**.";
    "Brackets after backslashes: `a\\[`, `b\\]`, `c[\\`, `d]\\`.";
    "Two: `\\\\`, and `a regex \\d+\\`.";
    "Plain text that ends with one: C:\\";
  ]

let () =
  let mli = Array.length Sys.argv > 1 && Sys.argv.(1) = "mli" in
  List.iteri
    (fun i md ->
      if mli then
        Printf.printf "(** %s *)\nval case_%d : unit\n\n"
          (Option.get (Openapi_gen.Markdown_odoc.convert md))
          i
      else Printf.printf "let case_%d = ()\n" i)
    cases
