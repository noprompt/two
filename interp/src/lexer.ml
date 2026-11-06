(* Hand-written lexer. Tokens record whether whitespace preceded them, which
   is how [0^u32] (a width) is told apart from [^u32] (a type). *)
open Syntax

type tok =
  | LBRACK | RBRACK | LBRACE | RBRACE | LPAREN | RPAREN | LANGLE | RANGLE
  | BAR | SEMI | CAT | DISJ | STAR | PLUS
  | QVAR of string                 (* ?/x *)
  | CVAR of name_ref * string      (* @kind/x *)
  | KIND of string                 (* @kind   (declaration) *)
  | TYPE of bool * int             (* ^uN, ^iN: signed?, bits *)
  | SETREF of name_ref             (* ^name, mod^name: a declared set *)
  | NUM of Z.t
  | STR of string
  | SYM of name_ref                (* :x  a/b:x *)
  | DOTNAME of string              (* .name *)
  | BANGNAME of string             (* !name: an effect word *)
  | WREF of name_ref               (* a/b.name *)
  | IDENT of string
  | FUNC of string                 (* name( with no space: a pattern function *)
  | COMMENT of string              (* /// text, to the end of the line *)
  | EOF

type token = { tok : tok; ws : bool; line : int }

exception Error of int * string

let is_ident c =
  match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true | _ -> false

let is_digit c = c >= '0' && c <= '9'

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
  let push t =
    toks := { tok = t; ws = !ws; line = !line } :: !toks;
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
  while !i < n do
    let c = src.[!i] in
    if c = '\n' then (incr line; incr i; ws := true)
    else if c = ' ' || c = '\t' || c = '\r' then (incr i; ws := true)
    else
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
          let text = read_while (fun c -> c <> '\n') in
          push (COMMENT (String.trim text))
      | '.' when is_ident (peek 1) -> incr i; push (DOTNAME (name "."))
      | '!' when is_ident (peek 1) -> incr i; push (BANGNAME (name "!"))
      | '-' when is_digit (peek 1) ->
          incr i;
          let d = read_while is_digit in
          push (NUM (Z.neg (Z.of_string d)))
      | '.' -> incr i; push CAT
      | '?' when peek 1 = '/' -> i := !i + 2; push (QVAR (name "?/"))
      | '@' ->
          incr i;
          let bang = if peek 0 = '!' then (incr i; "!") else "" in
          let k = bang ^ name "@" in
          if peek 0 = '/' then (
            incr i;
            let x = name ("@" ^ k ^ "/") in
            push (CVAR ({ absolute = false; path = []; name = k }, x)))
          else push (KIND k)
      | '^' when peek 1 = '(' -> i := !i + 2; push (FUNC "^")
      | '^' when peek 1 >= 'a' && peek 1 <= 'z' && not ((peek 1 = 'u' || peek 1 = 'i') && is_digit (peek 2)) ->
          incr i;
          push (SETREF { absolute = false; path = []; name = read_while is_ident })
      | '^' when (peek 1 = 'u' || peek 1 = 'i') && is_digit (peek 2) ->
          let signed = peek 1 = 'i' in
          i := !i + 2;
          push (TYPE (signed, int_of_string (read_while is_digit)))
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
      | c when is_digit c ->
          let d = read_while is_digit in
          if !i < n && is_ident src.[!i] then err ("malformed number " ^ d);
          push (NUM (Z.of_string d))
      | c when is_ident c || c = '/' ->
          let s =
            read_while (fun c -> is_ident c || c = '/' || c = ':' || c = '.' || c = '!' || c = '^')
          in
          (match classify_run !line s with
           | IDENT f when peek 0 = '(' -> incr i; push (FUNC f)
           | t -> push t)
      | c -> err (Printf.sprintf "unexpected character %C" c)
  done;
  push EOF;
  Array.of_list (List.rev !toks)
