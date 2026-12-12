(* Integers that OCaml's int does not hold on every target (63 bits
   natively, 32 with js_of_ocaml, 31 with wasm_of_ocaml): int64, uint32,
   and Unix times as Ptime values. See Openapi_runtime's interface. *)

let fail fmt = Printf.ksprintf (fun e -> Jsont.Error.msg Jsont.Meta.none e) fmt

(* An exponent with two digits at least, as C99 writes it: Windows' C
   library, under OCaml 4.14, writes three (1e+030). *)
let c99_exponent s =
  match String.index_opt s 'e' with
  | None -> s
  | Some i ->
      let sign_end =
        if i + 1 < String.length s && (s.[i + 1] = '+' || s.[i + 1] = '-') then
          i + 2
        else i + 1
      in
      let digits = String.sub s sign_end (String.length s - sign_end) in
      let rec strip d =
        if String.length d > 2 && d.[0] = '0' then
          strip (String.sub d 1 (String.length d - 1))
        else d
      in
      String.sub s 0 sign_end ^ strip digits

(* A number as written: the shortest form that reads back the same. *)
let number_text f =
  let short = Printf.sprintf "%.15g" f in
  c99_exponent
    (if float_of_string_opt short = Some f then short
     else Printf.sprintf "%.17g" f)

(* A decimal integer, with an optional sign: no other syntax (hex,
   underscores), unlike Int64.of_string. *)
let int64_of_decimal s =
  let n = String.length s in
  let start = if n > 0 && (s.[0] = '-' || s.[0] = '+') then 1 else 0 in
  let rec digits i =
    i >= n || match s.[i] with '0' .. '9' -> digits (i + 1) | _ -> false
  in
  if n > start && digits start then
    Int64.of_string_opt (if s.[0] = '+' then String.sub s 1 (n - 1) else s)
  else None

(* A JSON number as an int64: an integral one only (1.5 is not an
   integer); beyond 2^53 a JSON number is not exact in jsont (a float): the
   nearest one. *)
let int64_of_number f =
  if
    Float.is_integer f
    && f >= -9.223372036854775808e18
    && f < 9.223372036854775808e18
  then Some (Int64.of_float f)
  else None

(* JSON numbers or decimal strings, read with [of_number] and
   [of_decimal] (default: as int64s), then checked by [of_int64]; written
   with [enc]. *)
let integer ~kind ?(of_number = int64_of_number)
    ?(of_decimal = int64_of_decimal) ~of_int64 ~enc () =
  Jsont.any ~kind
    ~dec_number:
      (Jsont.map ~kind
         ~dec:(fun f ->
           match Option.bind (of_number f) of_int64 with
           | Some v -> v
           | None -> fail "%s is not %s" (number_text f) kind)
         Jsont.number)
    ~dec_string:
      (Jsont.map ~kind
         ~dec:(fun s ->
           match Option.bind (of_decimal s) of_int64 with
           | Some v -> v
           | None -> fail "%S is not %s" s kind)
         Jsont.string)
    ~enc:(fun _ -> enc)
    ()

let int64 = integer ~kind:"int64" ~of_int64:Option.some ~enc:Jsont.int64 ()

(* Written as strings (protobuf's JSON mapping, Google's APIs), read as
   [int64]. *)
let int64_string =
  integer ~kind:"int64" ~of_int64:Option.some ~enc:Jsont.int64_as_string ()

(* Unsigned 64-bit integers in int64s (values above Int64.max_int are
   negative), written as unsigned decimal strings. *)
let uint64_to_string = Printf.sprintf "%Lu"

let uint64_string =
  (* Digits only: "0u" then takes the unsigned range. *)
  let of_decimal s =
    if s <> "" && String.for_all (function '0' .. '9' -> true | _ -> false) s
    then Int64.of_string_opt ("0u" ^ s)
    else None
  in
  let of_number f =
    if not (Float.is_integer f) then None
    else if f >= 0. && f < 9.223372036854775808e18 then Some (Int64.of_float f)
    else if f >= 9.223372036854775808e18 && f < 1.8446744073709551616e19 then
      Some (Int64.of_float (f -. 1.8446744073709551616e19))
    else None
  in
  integer ~kind:"uint64" ~of_number ~of_decimal ~of_int64:Option.some
    ~enc:(Jsont.map ~kind:"uint64" ~enc:uint64_to_string Jsont.string)
    ()

module Uint32 = struct
  type t = int64

  let max = 0xFFFF_FFFFL

  let of_int64 v =
    if Int64.compare v 0L >= 0 && Int64.compare v max <= 0 then Some v else None

  let of_int64_exn v =
    match of_int64 v with
    | Some v -> v
    | None ->
        invalid_arg
          (Printf.sprintf "Uint32.of_int64_exn: %Ld is not in [0, 4294967295]" v)

  let of_int i = of_int64 (Int64.of_int i)

  let of_int_exn i =
    match of_int i with
    | Some v -> v
    | None ->
        invalid_arg
          (Printf.sprintf "Uint32.of_int_exn: %d is not in [0, 4294967295]" i)

  let to_int64 v = v
  let to_string = Int64.to_string
  let of_string s = Option.bind (int64_of_decimal s) of_int64
  let zero = 0L
  let compare = Int64.compare
  let equal = Int64.equal
  let pp ppf v = Format.pp_print_string ppf (Int64.to_string v)

  let jsont =
    integer ~kind:"uint32 (0 to 4294967295)" ~of_int64 ~enc:Jsont.int64 ()
end

(* Unix times: seconds since the epoch, a JSON number (or a decimal string,
   leniently); fractions of a second are kept on decoding, dropped on
   encoding. *)
let unix_time_of_float f = Ptime.of_float_s f

let unix_time_to_seconds t =
  let d, ps = Ptime.Span.to_d_ps (Ptime.to_span t) in
  Int64.add
    (Int64.mul (Int64.of_int d) 86_400L)
    (Int64.div ps 1_000_000_000_000L)

let unix_time_to_string t = Int64.to_string (unix_time_to_seconds t)

let unix_time_of_string s =
  match
    Option.bind (int64_of_decimal s) (fun v ->
        unix_time_of_float (Int64.to_float v))
  with
  | Some t -> Ok t
  | None ->
      Error
        (Printf.sprintf "%S is not a Unix time (seconds since 1970-01-01)" s)

let unix_time =
  let kind = "Unix time" in
  Jsont.any ~kind
    ~dec_number:
      (Jsont.map ~kind
         ~dec:(fun f ->
           match unix_time_of_float f with
           | Some t -> t
           | None -> fail "%s is not a Unix time" (number_text f))
         Jsont.number)
    ~dec_string:
      (Jsont.map ~kind
         ~dec:(fun s ->
           match unix_time_of_string s with Ok t -> t | Error e -> fail "%s" e)
         Jsont.string)
    ~enc:(fun _ -> Jsont.map ~enc:unix_time_to_seconds Jsont.int64)
    ()
