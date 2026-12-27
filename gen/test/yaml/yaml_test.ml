(* Specifications in YAML (see Spec_file): the same as in JSON, scalars
   by YAML 1.2's core schema, and the errors. *)

open Openapi_gen

let read s = Spec_file.of_yaml_string s

(* JSON has no infinity and no NaN. *)
let show = function
  | `Float f when Float.is_integer f || Float.is_finite f ->
      Yojson.Safe.to_string (`Float f)
  | `Float f -> Printf.sprintf "%F" f
  | v -> Yojson.Safe.to_string v

let file f = In_channel.with_open_bin f In_channel.input_all

let () =
  let yaml = Library.read_spec "spec.yaml" in
  let json = Library.read_spec "spec.json" in
  Printf.printf "spec.yaml reads as spec.json: %b\n"
    (Yojson.Safe.equal yaml json);
  Printf.printf "the module generated from each is the same: %b\n"
    (file "pets_yaml.ml" = file "pets_json.ml"
    && file "pets_yaml.mli" = file "pets_json.mli")

(* Plain scalars are null, booleans or numbers only when spelt as YAML 1.2
   says; quoted and block scalars are strings, unless a tag says
   otherwise. *)
let scalars =
  {|null: ~
empty:
true: True
false: FALSE
yes: yes
no: no
on: on
off: Off
leading zero: 012
octal: 0o17
hexadecimal: 0xff
underscores: 1_000
float: 1.5
dot: .5
exponent: 1e3
plus: +4
minus infinity: -.inf
not a number: .nan
date: 2024-01-01
version: 1.0.0
too large for an int: 92233720368547758070
double quoted: "12"
single quoted: '12'
literal: |
  12
string tag: !!str 12
int tag: !!int "12"
float tag: !!float 1
200: a numeric key
|}

let () =
  match read scalars with
  | `Assoc l ->
      List.iter (fun (k, v) -> Printf.printf "%-22s %s\n" k (show v)) l
  | _ -> assert false

(* Aliases and the merge key: explicit entries win, and the first merged
   mapping wins over the next. An anchored key can be an alias too. *)
let () =
  print_endline
    (Yojson.Safe.to_string
       (read
          {|a: &a {x: 1, y: 2}
b: &b {y: 3, z: 4}
c:
  <<: [*a, *b]
  x: 0
d: *a
&k key: 1
e: {*k : 2}
|}))

let error s =
  match read s with
  | v -> print_endline ("no error: " ^ Yojson.Safe.to_string v)
  | exception Failure m -> print_endline ("error: " ^ m)

let () =
  error "a: *nope";
  error "? [1, 2]\n: x";
  error "a: [1, 2";
  error "<<: 3";
  error "a: &a {x: 1}\n*a : 2";
  (* Billions of nodes from a few lines. *)
  let b = Buffer.create 1000 in
  Buffer.add_string b "a0: &a0 [x, x, x, x, x, x, x, x, x, x]\n";
  for i = 1 to 9 do
    Printf.bprintf b "a%d: &a%d [%s]\n" i i
      (String.concat ", "
         (List.init 10 (fun _ -> Printf.sprintf "*a%d" (i - 1))))
  done;
  error (Buffer.contents b)
