(** Convert the CommonMark found in OpenAPI descriptions to odoc markup.

   Design notes:
   - Raw HTML is printed as literal text: in the Cloudflare spec it is almost
     always a placeholder such as [<zone_id>] or [<n>], not markup.
   - Soft line breaks become spaces, so that no line of the output starts
     with odoc's lightweight list markers ([-], [+]).
   - Headings become bold paragraphs: odoc headings make no sense inside
     the doc comment of a value or type. *)

open Cmarkit

(* Plain text. In odoc's text, a backslash escapes only the markup
   characters { } [ ] @ (and |, but \| still shows the backslash), which
   are escaped; any other backslash stands for itself (\\ shows as two),
   and is written as it is: before an escaped character, it shows as
   itself too (\\{ is \{). A final backslash would escape the markup
   that may follow the text ({e ...}'s closing brace, a code span): it is
   written as [final_backslash], which [resolve] replaces, once the text
   around it is known. Markdown turns NUL into U+FFFD, and the names given
   to [escape] have none. *)
let final_backslash = '\000'

let buf_add_escaped b s =
  let n = String.length s in
  String.iteri
    (fun i c ->
      match c with
      | '{' | '}' | '[' | ']' | '@' ->
          Buffer.add_char b '\\';
          Buffer.add_char b c
      | '\\' -> Buffer.add_char b (if i = n - 1 then final_backslash else '\\')
      | '\n' | '\r' | '\t' -> Buffer.add_char b ' '
      | c -> Buffer.add_char b c)
    s

(* A final backslash, followed by a markup character, is followed by a
   space: nothing else keeps it from escaping that character. *)
let resolve s =
  if not (String.contains s final_backslash) then s
  else
    let n = String.length s in
    let b = Buffer.create (n + 8) in
    String.iteri
      (fun i c ->
        if c <> final_backslash then Buffer.add_char b c
        else (
          Buffer.add_char b '\\';
          if i + 1 < n then
            match s.[i + 1] with
            | '{' | '}' | '[' | ']' | '@' -> Buffer.add_char b ' '
            | _ -> ()))
      s;
    Buffer.contents b

(* Plain text in odoc: its markup characters escaped. A final backslash is
   kept as it is: what follows it must not be a markup character. *)
let escape s =
  let b = Buffer.create (String.length s) in
  buf_add_escaped b s;
  resolve (Buffer.contents b)

(* Code spans: [...]. In them, odoc reads only [\[] and [\]] as escapes: any
   other backslash stands for itself, and is written as it is. Brackets
   must be balanced: escape the unbalanced ones, and those that follow a
   backslash (which would otherwise escape them, so that they do not
   nest). A final backslash would escape the closing bracket: a space
   follows it. *)
let code_span s =
  let s = String.map (function '\n' | '\r' | '\t' -> ' ' | c -> c) s in
  let n = String.length s in
  let b = Buffer.create (n + 3) in
  let after_backslash i = i > 0 && s.[i - 1] = '\\' in
  let depth = ref 0 in
  (* closing brackets with no opening one before them *)
  let unbalanced_close = Array.make n false in
  String.iteri
    (fun i c ->
      if not (after_backslash i) then
        match c with
        | '[' -> incr depth
        | ']' -> if !depth = 0 then unbalanced_close.(i) <- true else decr depth
        | _ -> ())
    s;
  (* opening brackets never closed: scan from the right *)
  let unbalanced_open = Array.make n false in
  let depth = ref 0 in
  for i = n - 1 downto 0 do
    if not (after_backslash i) then
      match s.[i] with
      | ']' when not unbalanced_close.(i) -> incr depth
      | '[' -> if !depth = 0 then unbalanced_open.(i) <- true else decr depth
      | _ -> ()
  done;
  Buffer.add_char b '[';
  String.iteri
    (fun i c ->
      if
        (c = '[' || c = ']')
        && (unbalanced_close.(i) || unbalanced_open.(i) || after_backslash i)
      then Buffer.add_char b '\\';
      Buffer.add_char b c)
    s;
  if n > 0 && s.[n - 1] = '\\' then Buffer.add_char b ' ';
  Buffer.add_char b ']';
  Buffer.contents b

let is_blank s =
  String.for_all (function ' ' | '\n' | '\t' | '\r' -> true | _ -> false) s

(* Verbatim block: pick a delimiter not occurring in the text. *)
let code_block lines =
  let s = String.concat "\n" lines in
  let contains sub =
    let n = String.length sub and m = String.length s in
    let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
    go 0
  in
  if not (contains "]}") then "{[\n" ^ s ^ "\n]}"
  else if not (contains "v}") then "{v\n" ^ s ^ "\nv}"
  else
    (* give up on layout rather than produce broken markup *)
    let b = Buffer.create 80 in
    buf_add_escaped b s;
    Buffer.contents b

type ctx = {
  defs : Label.defs;
  in_link : bool;
  page : (string -> string option) option;
      (** for whole pages ({!val-page}): maps links to other pages (".md") to
          odoc references *)
  url : string -> string;
      (** the URL of a relative link that is not to another page *)
  reference : string -> bool;
      (** whether a code span names something to refer to *)
}

(* What a reference may name: no spaces, braces or brackets. *)
let reference_safe s =
  s <> ""
  && not
       (String.exists
          (function
            | ' ' | '\t' | '\n' | '\r' | '{' | '}' | '[' | ']' -> true
            | _ -> false)
          s)

let url_safe url =
  url <> ""
  && not
       (String.exists
          (function '}' | ' ' | '\t' | '\n' | '\r' -> true | _ -> false)
          url)

let rec inline ctx b (i : Inline.t) =
  match i with
  | Inline.Text (t, _) -> buf_add_escaped b t
  | Inline.Inlines (l, _) -> List.iter (inline ctx b) l
  | Inline.Break (br, _) -> (
      match Inline.Break.type' br with `Soft | `Hard -> Buffer.add_char b ' ')
  | Inline.Code_span (c, _) ->
      let code = Inline.Code_span.code c in
      if (not ctx.in_link) && reference_safe code && ctx.reference code then
        Buffer.add_string b ("{!" ^ code ^ "}")
      else Buffer.add_string b (code_span code)
  | Inline.Emphasis (e, _) -> wrap ctx b "{e " (Inline.Emphasis.inline e)
  | Inline.Strong_emphasis (e, _) -> wrap ctx b "{b " (Inline.Emphasis.inline e)
  | Inline.Link (l, _) | Inline.Image (l, _) -> link ctx b l
  | Inline.Autolink (a, _) ->
      let url, _ = Inline.Autolink.link a in
      let url = if Inline.Autolink.is_email a then "mailto:" ^ url else url in
      if ctx.in_link || not (url_safe url) then buf_add_escaped b url
      else (
        Buffer.add_string b ("{{:" ^ url ^ "} ");
        buf_add_escaped b url;
        Buffer.add_char b '}')
  | Inline.Raw_html (lines, _) ->
      List.iter
        (fun l -> buf_add_escaped b (Block_line.tight_to_string l))
        lines
  | Inline.Ext_strikethrough (s, _) ->
      inline ctx b (Inline.Strikethrough.inline s)
  | Inline.Ext_math_span (m, _) ->
      Buffer.add_string b (code_span (Inline.Math_span.tex m))
  | _ -> ()

and wrap ctx b opening i =
  let inner = Buffer.create 16 in
  inline ctx inner i;
  let s = Buffer.contents inner in
  if is_blank s then Buffer.add_string b s
  else (
    Buffer.add_string b opening;
    Buffer.add_string b s;
    Buffer.add_char b '}')

and link ctx b l =
  let dest =
    match Inline.Link.reference l with
    | `Inline (ld, _) -> Option.map fst (Link_definition.dest ld)
    | `Ref _ -> (
        match Inline.Link.reference_definition ctx.defs l with
        | Some (Link_definition.Def (ld, _)) ->
            Option.map fst (Link_definition.dest ld)
        | _ -> None)
  in
  let page_ref =
    match (ctx.page, dest) with
    | Some f, Some url when not (String.contains url ':') -> f url
    | _ -> None
  in
  (* A relative link to what is not a page, other than to a section of
     this one. *)
  let dest =
    match dest with
    | Some url
      when page_ref = None && url <> ""
           && (not (String.contains url ':'))
           && url.[0] <> '#' ->
        Some (ctx.url url)
    | d -> d
  in
  let text_buf = Buffer.create 32 in
  inline { ctx with in_link = true } text_buf (Inline.Link.text l);
  let text = Buffer.contents text_buf in
  match dest with
  | _ when page_ref <> None && (not ctx.in_link) && not (is_blank text) ->
      Buffer.add_string b ("{{!" ^ Option.get page_ref ^ "} " ^ text ^ "}")
  | Some url when (not ctx.in_link) && url_safe url && not (is_blank text) ->
      Buffer.add_string b ("{{:" ^ url ^ "} " ^ text ^ "}")
  | _ -> Buffer.add_string b text

let inline_to_string ctx i =
  let b = Buffer.create 64 in
  inline ctx b i;
  String.trim (Buffer.contents b)

let rec block ctx (bl : Block.t) : string list =
  match bl with
  | Block.Blank_line _ | Block.Link_reference_definition _
  | Block.Ext_footnote_definition _ ->
      []
  | Block.Blocks (l, _) -> List.concat_map (block ctx) l
  | Block.Paragraph (p, _) ->
      let s = inline_to_string ctx (Block.Paragraph.inline p) in
      if s = "" then []
      else
        (* Avoid odoc shorthand list markers at the start of a paragraph. *)
        let s =
          if String.length s >= 2 && (s.[0] = '-' || s.[0] = '+') && s.[1] = ' '
          then "\\" ^ s
          else s
        in
        [ s ]
  | Block.Heading (h, _) -> (
      let s = inline_to_string ctx (Block.Heading.inline h) in
      if s = "" then []
      else
        match ctx.page with
        | Some _ ->
            [ Printf.sprintf "{%d %s}" (min 5 (Block.Heading.level h - 1)) s ]
        | None -> [ "{b " ^ s ^ "}" ])
  | Block.Thematic_break _ -> []
  | Block.Code_block (c, _)
    when ctx.page <> None
         && Block.Code_block.language_of_info_string
              (Option.value ~default:("", Meta.none)
                 (Block.Code_block.info_string c)
              |> fst)
            |> Option.map fst = Some "ocaml" ->
      let lines = List.map Block_line.to_string (Block.Code_block.code c) in
      let body = String.concat "\n" lines in
      let has_close =
        let m = String.length body in
        let rec go i =
          i + 2 <= m && ((body.[i] = ']' && body.[i + 1] = '}') || go (i + 1))
        in
        go 0
      in
      if has_close then [ code_block lines ]
      else [ "{@ocaml[\n" ^ body ^ "\n]}" ]
  | Block.Code_block (c, _) | Block.Ext_math_block (c, _) ->
      [ code_block (List.map Block_line.to_string (Block.Code_block.code c)) ]
  | Block.Html_block (lines, _) ->
      let b = Buffer.create 64 in
      buf_add_escaped b
        (String.concat " " (List.map Block_line.to_string lines));
      let s = String.trim (Buffer.contents b) in
      if s = "" then [] else [ s ]
  | Block.Block_quote (q, _) -> (
      (* GitHub's alerts, [> [!NOTE]], start with their kind. *)
      match block ctx (Block.Block_quote.block q) with
      | first :: rest -> (
          let alert =
            List.find_map
              (fun (kind, label) ->
                let marker = "\\[!" ^ kind ^ "\\]" in
                if String.starts_with ~prefix:marker first then
                  Some
                    ("{b " ^ label ^ ":} "
                    ^ String.trim
                        (String.sub first (String.length marker)
                           (String.length first - String.length marker)))
                else None)
              [
                ("NOTE", "Note");
                ("TIP", "Tip");
                ("IMPORTANT", "Important");
                ("WARNING", "Warning");
                ("CAUTION", "Caution");
              ]
          in
          match alert with Some a -> a :: rest | None -> first :: rest)
      | [] -> [])
  | Block.List (l, _) ->
      let tag =
        match Block.List'.type' l with
        | `Unordered _ -> "{ul"
        | `Ordered _ -> "{ol"
      in
      let items =
        List.map
          (fun (it, _) ->
            "{- "
            ^ String.concat "\n\n" (block ctx (Block.List_item.block it))
            ^ "}")
          (Block.List'.items l)
      in
      [ tag ^ "\n" ^ String.concat "\n" items ^ "}" ]
  | Block.Ext_table (t, _) when ctx.page <> None ->
      let cells cs =
        "| "
        ^ String.concat " | "
            (List.map (fun (i, _) -> inline_to_string ctx i) cs)
        ^ " |"
      in
      let rows =
        List.map
          (fun (((row, _) : Block.Table.row node), _) ->
            match row with
            | `Data cs | `Header cs -> cells cs
            | `Sep seps ->
                "|" ^ String.concat "|" (List.map (fun _ -> "---") seps) ^ "|")
          (Block.Table.rows t)
      in
      [ "{t\n" ^ String.concat "\n" rows ^ "\n}" ]
  | Block.Ext_table (t, _) ->
      (* Rare in the spec: flatten each row to a paragraph. *)
      List.filter_map
        (fun (((row, _) : Block.Table.row node), _) ->
          match row with
          | `Data cells | `Header cells ->
              Some
                (String.concat " | "
                   (List.map (fun (i, _) -> inline_to_string ctx i) cells))
          | `Sep _ -> None)
        (Block.Table.rows t)
  | _ -> []

(** [convert md] is the odoc markup for the CommonMark text [md], or [None]
    if it is empty. *)
let convert md =
  let doc = Doc.of_string ~strict:false md in
  let ctx =
    {
      defs = Doc.defs doc;
      in_link = false;
      page = None;
      url = Fun.id;
      reference = (fun _ -> false);
    }
  in
  match block ctx (Doc.block doc) with
  | [] -> None
  | paragraphs -> Some (resolve (String.concat "\n\n" paragraphs))

(** [page ~link md] is an odoc page ([.mld]) for the Markdown document
    [md]: headings become sections ([#] is the title), tables tables, OCaml
    code blocks highlighted, and [link] maps links to other pages (their
    destinations) to odoc references. [url] gives the URL of the other
    relative links, such as one to the file in the repository, since a
    relative URL does not lead where it did once the page is on another
    site; by default they stay as they are. A code span that [reference]
    accepts, such as [`Openapi_runner.Error`], becomes a reference to what
    it names. *)
let page ?(url = Fun.id) ?(reference = fun _ -> false) ~link md =
  let doc = Doc.of_string ~strict:false md in
  let ctx =
    { defs = Doc.defs doc; in_link = false; page = Some link; url; reference }
  in
  resolve (String.concat "\n\n" (block ctx (Doc.block doc))) ^ "\n"

(* Doc comments vs attributes. A doc comment is lexed by OCaml: "(*" opens
   a nested comment and string literals are lexed too. When the text
   contains such tokens we use an attribute instead; odoc renders both the
   same way. Well-formed string literals are fine (balanced quotes: "male"
   or "female"), unless a character literal ('"') hides a quote. *)
let comment_safe s =
  let n = String.length s in
  let is_quoted_open i =
    let rec skip_id j =
      if j < n && ((s.[j] >= 'a' && s.[j] <= 'z') || s.[j] = '_') then
        skip_id (j + 1)
      else j
    in
    let j = skip_id (i + 1) in
    j < n && s.[j] = '|'
  in
  let rec go i =
    i >= n - 1
    || (match (s.[i], s.[i + 1]) with
         | '(', '*' | '*', ')' -> false
         | '{', _ when is_quoted_open i -> false
         | _ -> true)
       && go (i + 1)
  in
  (* Quotes close the strings they open, a backslash escaping a character in
     them, as the lexer reads strings in comments. *)
  let rec strings i in_string =
    if i >= n then not in_string
    else
      match s.[i] with
      | '"' -> strings (i + 1) (not in_string)
      | '\\' when in_string -> strings (i + 2) in_string
      | _ -> strings (i + 1) in_string
  in
  let contains sub =
    try
      ignore (Str.search_forward (Str.regexp_string sub) s 0);
      true
    with Not_found -> false
  in
  strings 0 false
  && (not (contains "'\"'" || contains "'\\\"'"))
  && go 0
  && not (String.length s > 0 && s.[n - 1] = '*')
