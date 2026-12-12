(* Hand-written lexer. Tokens record whether whitespace preceded them, which
   is how [0^u32] (a width) is told apart from [^u32] (a type). *)
open Syntax

type tok =
  | LBRACK | RBRACK | LBRACE | RBRACE | LPAREN | RPAREN | LANGLE | RANGLE
  | BAR | SEMI | CAT | DISJ | STAR | PLUS
  | QVAR of string                 (* ?'x *)
  | CVAR of name_ref * string      (* @kind'x *)
  | KIND of string                 (* @kind   (declaration) *)
  | TYPE of bool * int             (* ^uN, ^iN: signed?, bits *)
  | SETREF of name_ref             (* ^name, mod^name: a declared set *)
  | FTYPE of string                (* ^f8, ^f16, ^f32, ^f64, ^f8e4m3, ^f8e5m2 *)
  | FLT of string                  (* 1.5, 1e-3, -0.25: a float literal *)
  | BYTES of string                (* x"89504e47", b"PNG\r\n": bytes *)
  | NUM of Z.t
  | STR of string
  | SYM of name_ref                (* :x  a/b:x *)
  | DOTNAME of string              (* .name *)
  | BANGNAME of string             (* !name: an effect word *)
  | WREF of name_ref               (* a/b.name *)
  | IDENT of string
  | FUNC of string                 (* name( with no space: a pattern function *)
  | SLASH3                          (* /// *)
  | EOF

type token = { tok : tok; ws : bool; line : int; offset : int }

exception Error of int * string

let is_ident c =
  match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true | _ -> false

let is_digit c = c >= '0' && c <= '9'

(* The widest ^uN or ^iN (§3.3). *)
let max_width = 1 lsl 24

let split_path p = if p = "" then [] else String.split_on_char '/' p

(* A run of name characters, possibly with '/', ':' or '.' inside. *)
let classify_run line s =
  if String.length s > 0 && s.[0] = '/' then
    raise (Error (line, "paths start at the project root, so there is no leading /: " ^ s));
  let absolute = false in
  let body = if absolute then String.sub s 1 (String.length s - 1) else s in
  let check n = if n = "" then raise (Error (line, "malformed name " ^ s)) in
  match String.index_opt body ':' with
  | Some i ->
      let n = String.sub body (i + 1) (String.length body - i - 1) in
      check n;
      SYM { absolute; path = split_path (String.sub body 0 i); name = n }
  | None when String.contains body '^' ->
      let i = String.rindex body '^' in
      let n = String.sub body (i + 1) (String.length body - i - 1) in
      check n;
      SETREF { absolute; path = split_path (String.sub body 0 i); name = n }
  | None when String.contains body '!' ->
      let i = String.rindex body '!' in
      let n = String.sub body (i + 1) (String.length body - i - 1) in
      check n;
      WREF { absolute; path = split_path (String.sub body 0 i); name = "!" ^ n }
  | None -> (
      match String.rindex_opt body '.' with
      | Some i ->
          let n = String.sub body (i + 1) (String.length body - i - 1) in
          check n;
          WREF { absolute; path = split_path (String.sub body 0 i); name = n }
      | None ->
          if absolute then raise (Error (line, "a path must end in .word or :symbol: " ^ s));
          IDENT body)

let tokenize src =
  let n = String.length src in
  let toks = ref [] and i = ref 0 and line = ref 1 and ws = ref true in
  let start = ref 0 in
  let push t =
    toks := { tok = t; ws = !ws; line = !line; offset = !start } :: !toks;
    ws := false
  in
  let peek k = if !i + k < n then src.[!i + k] else '\000' in
  let read_while p =
    let st = !i in
    while !i < n && p src.[!i] do incr i done;
    String.sub src st (!i - st)
  in
  let err msg = raise (Error (!line, msg)) in
  let name what =
    let s = read_while is_ident in
    if s = "" then err ("expected a name after " ^ what);
    s
  in
  let variable kind =
    let sep = peek 0 in
    incr i;
    if sep = '/' then (
      let x = read_while is_ident in
      err ("write " ^ kind ^ "'" ^ x ^ ", not " ^ kind ^ "/" ^ x));
    name (kind ^ "'")
  in
  let custom path =
    incr i;
    let bang = if peek 0 = '!' then (incr i; "!") else "" in
    let k = bang ^ name "@" in
    let kind = path ^ "@" ^ k in
    match peek 0 with
    | '\'' | '/' ->
        let x = variable kind in
        CVAR ({ absolute = false; path = split_path path; name = k }, x)
    | _ when path = "" -> KIND k
    | _ -> err ("expected an apostrophe after " ^ kind)
  in
  (* digits, then for a float a fraction (.digits) and/or an exponent (e±digits) *)
  let number () =
    let d = read_while is_digit in
    let frac = if peek 0 = '.' && is_digit (peek 1) then (incr i; "." ^ read_while is_digit) else "" in
    let exp =
      if (peek 0 = 'e' || peek 0 = 'E') && (is_digit (peek 1) || ((peek 1 = '-' || peek 1 = '+') && is_digit (peek 2))) then (
        incr i;
        let sign = if peek 0 = '-' then (incr i; "-") else if peek 0 = '+' then (incr i; "") else "" in
        "e" ^ sign ^ read_while is_digit)
      else ""
    in
    if !i < n && is_ident src.[!i] then (
      ignore (read_while is_ident);
      err ("malformed number " ^ String.sub src !start (!i - !start)));
    if frac = "" && exp = "" then `Int d else `Flt (d ^ frac ^ exp)
  in
  while !i < n do
    let c = src.[!i] in
    if c = '\n' then (incr line; incr i; ws := true)
    else if c = ' ' || c = '\t' || c = '\r' then (incr i; ws := true)
    else begin
      start := !i;
      match c with
      | '[' -> incr i; push LBRACK
      | ']' -> incr i; push RBRACK
      | '{' -> incr i; push LBRACE
      | '}' -> incr i; push RBRACE
      | '(' -> incr i; push LPAREN
      | '<' -> incr i; push LANGLE
      | '>' -> incr i; push RANGLE
      | ')' -> incr i; push RPAREN
      | '|' -> incr i; push BAR
      | '*' -> incr i; push STAR
      | '+' -> incr i; push PLUS
      | ';' -> incr i; push SEMI
      | '\\' when peek 1 = '.' -> i := !i + 2; push DISJ
      | '/' when peek 1 = '/' && peek 2 = '/' ->
          i := !i + 3;
          push SLASH3
      | '.' when is_ident (peek 1) -> incr i; push (DOTNAME (name "."))
      | '!' when is_ident (peek 1) -> incr i; push (BANGNAME (name "!"))
      | '-' when is_digit (peek 1) -> (
          incr i;
          match number () with `Int d -> push (NUM (Z.neg (Z.of_string d))) | `Flt t -> push (FLT ("-" ^ t)))
      | '-' when peek 1 = 'i' && peek 2 = 'n' && peek 3 = 'f' && not (is_ident (peek 4)) -> i := !i + 4; push (FLT "-inf")
      | '.' -> incr i; push CAT
      | '?' when peek 1 = '\'' || peek 1 = '/' -> incr i; push (QVAR (variable "?"))
      | '@' -> push (custom "")
      | '^' when peek 1 = '(' -> i := !i + 2; push (FUNC "^")
      | '^' when peek 1 >= 'a' && peek 1 <= 'z' && not ((peek 1 = 'u' || peek 1 = 'i') && is_digit (peek 2)) ->
          incr i;
          let name = read_while is_ident in
          if Fl.find name <> None then push (FTYPE name) else push (SETREF { absolute = false; path = []; name })
      | '^' when (peek 1 = 'u' || peek 1 = 'i') && is_digit (peek 2) ->
          let signed = peek 1 = 'i' in
          i := !i + 2;
          let digits = read_while is_digit in
          (* A width's bounds are exact integers of that many bits, so a
             wider one than max_width would not fit in memory. *)
          (match int_of_string_opt digits with
           | Some bits when bits <= max_width -> push (TYPE (signed, bits))
           | _ ->
               let w = if signed then "^i" else "^u" in
               err (Printf.sprintf "width too large: %s%s (at most %s%d)" w digits w max_width))
      | 'x' when peek 1 = '"' ->
          (* hex bytes: two digits per byte, spaces allowed *)
          i := !i + 2;
          let b = Buffer.create 16 and half = ref (-1) in
          let hex c = match c with '0' .. '9' -> Char.code c - 48 | 'a' .. 'f' -> Char.code c - 87 | 'A' .. 'F' -> Char.code c - 55 | _ -> -1 in
          let rec go () =
            if !i >= n then err "unterminated bytes"
            else
              match src.[!i] with
              | '"' -> incr i
              | ' ' -> incr i; go ()
              | c when hex c >= 0 ->
                  if !half < 0 then half := hex c else (Buffer.add_char b (Char.chr ((!half * 16) + hex c)); half := -1);
                  incr i;
                  go ()
              | c -> err (Printf.sprintf "x\"…\" holds hex digits, not %C" c)
          in
          go ();
          if !half >= 0 then err "x\"…\" needs two hex digits for every byte";
          push (BYTES (Buffer.contents b))
      | 'b' when peek 1 = '"' ->
          (* ASCII bytes, with escapes *)
          i := !i + 2;
          let b = Buffer.create 16 in
          let hex c = match c with '0' .. '9' -> Char.code c - 48 | 'a' .. 'f' -> Char.code c - 87 | 'A' .. 'F' -> Char.code c - 55 | _ -> -1 in
          let rec go () =
            if !i >= n then err "unterminated bytes"
            else
              match src.[!i] with
              | '"' -> incr i
              | '\\' when !i + 1 < n ->
                  (match src.[!i + 1] with
                   | 'n' -> Buffer.add_char b '\n'; i := !i + 2
                   | 't' -> Buffer.add_char b '\t'; i := !i + 2
                   | 'r' -> Buffer.add_char b '\r'; i := !i + 2
                   | '0' -> Buffer.add_char b '\000'; i := !i + 2
                   | 'x' when !i + 3 < n && hex src.[!i + 2] >= 0 && hex src.[!i + 3] >= 0 ->
                       Buffer.add_char b (Char.chr ((hex src.[!i + 2] * 16) + hex src.[!i + 3]));
                       i := !i + 4
                   | ch -> Buffer.add_char b ch; i := !i + 2);
                  go ()
              | ch when Char.code ch > 127 -> err "b\"…\" holds ASCII; write other bytes as \\xHH, or use utf8(\"…\")"
              | ch ->
                  if ch = '\n' then incr line;
                  Buffer.add_char b ch;
                  incr i;
                  go ()
          in
          go ();
          push (BYTES (Buffer.contents b))
      | '"' ->
          incr i;
          let b = Buffer.create 16 in
          let rec go () =
            if !i >= n then err "unterminated string"
            else
              match src.[!i] with
              | '"' -> incr i
              | '\\' when !i + 1 < n ->
                  (match src.[!i + 1] with
                   | 'n' -> Buffer.add_char b '\n'
                   | 't' -> Buffer.add_char b '\t'
                   | 'r' -> Buffer.add_char b '\r'
                   | ch -> Buffer.add_char b ch);
                  i := !i + 2;
                  go ()
              | ch ->
                  if ch = '\n' then incr line;
                  Buffer.add_char b ch;
                  incr i;
                  go ()
          in
          go ();
          push (STR (Buffer.contents b))
      | ':' -> incr i; push (SYM { absolute = false; path = []; name = name ":" })
      | c when is_digit c -> ( match number () with `Int d -> push (NUM (Z.of_string d)) | `Flt t -> push (FLT t))
      | c when is_ident c || c = '/' ->
          let s =
            read_while (fun c -> is_ident c || (c = '/' && not (peek 1 = '/' && peek 2 = '/'))
                                || c = ':' || c = '.' || c = '!' || c = '^')
          in
          if peek 0 = '@' && s.[0] <> '/' && String.for_all (fun c -> is_ident c || c = '/') s then
            push (custom s)
          else (match classify_run !line s with
           | IDENT f when peek 0 = '(' -> incr i; push (FUNC f)
           | t -> push t)
      | c -> err (Printf.sprintf "unexpected character %C" c)
    end
  done;
  start := n;
  push EOF;
  Array.of_list (List.rev !toks)
