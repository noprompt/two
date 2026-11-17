(* Recursive-descent parser.

   program  ::= decl*
   decl     ::= name { decl* }  |  .name { ctl }  |  .name ( ctl )
              | @kind { new { ctl }  set { ctl }  get { ctl } }
   ctl      ::= seq ( | seq )*   or   seq ( ; seq )*     (mixing needs parentheses)
   seq      ::= atom+
   atom     ::= get pat | set pat | nop pat | exe word | ( ctl ) | { ctl }
              | all atom | any atom | one atom
   pat      ::= term ( . term )*   or   term ( \. term )*   or   term ( + term )*
   term     ::= prim ( * prim )*
   prim     ::= base [ ^uN ]        (no space before ^uN: a width)
   base     ::= num | "str" | ?/x | @k/x | :sym | ^uN | [ pat* ] | { pat* } | < pat pat > | ( pat )
              | max( pat+ ) | min( pat+ ) | char( pat )   (no space before the parenthesis) *)
open Syntax
open Lexer

exception Error of int * string

type st = { toks : token array; mutable pos : int }

let peek s = s.toks.(s.pos)
let advance s = s.pos <- s.pos + 1
let fail s msg = raise (Error ((peek s).line, msg))

let expect s t what =
  if (peek s).tok = t then advance s else fail s ("expected " ^ what)

let string_pat s str =
  match Obj.utf8_decode str with
  | a -> PStr a
  | exception Obj.Bad_utf8 -> fail s "a string literal is not valid UTF-8"

let rec pattern s =
  let first = term s in
  let rec loop op acc =
    match (peek s).tok with
    | (CAT | DISJ | PLUS) as t ->
        let o = match t with CAT -> Cat | DISJ -> Disj | _ -> Add in
        (match op with
         | Some o' when o' <> o -> fail s "mixing ., \\. and + needs parentheses"
         | _ -> ());
        advance s;
        loop (Some o) (term s :: acc)
    | _ -> ( match op with None -> first | Some o -> mk_op o (List.rev acc))
  in
  loop None [ first ]

(* * binds tighter than . and \. *)
and term s =
  let first = prim s in
  let rec loop acc =
    match (peek s).tok with
    | STAR -> advance s; loop (prim s :: acc)
    | _ -> ( match acc with [ p ] -> p | ps -> mk_op Mul (List.rev ps))
  in
  loop [ first ]

and prim s =
  let b = base s in
  match (peek s).tok with
  | TYPE (signed, bits) when not (peek s).ws -> advance s; PWidth (b, { signed; bits })
  | FTYPE f when not (peek s).ws -> advance s; PFWidth (b, f)
  | _ -> b

and base s =
  match (peek s).tok with
  | NUM n -> advance s; PNum n
  | STR str -> advance s; string_pat s str
  | QVAR x -> advance s; PVar x
  | CVAR (k, x) -> advance s; PCustom (k, x)
  | SYM r -> advance s; PSym r
  | TYPE (signed, bits) -> advance s; PType { signed; bits }
  | SETREF r -> advance s; PSetRef r
  | FTYPE f -> advance s; PFType f
  | FLT t -> advance s; PFlt t
  | BYTES b -> advance s; PBytes b
  | IDENT (("inf" | "nan") as t) -> advance s; PFlt t
  | LBRACK ->
      advance s;
      let ps = items s RBRACK in
      advance s;
      if ps = [] then PNil else mk_op Cat (List.map (fun p -> PList1 p) ps)
  | LBRACE ->
      advance s;
      let ps = items s RBRACE in
      advance s;
      if ps = [] then PEmpty else mk_op Cat (List.map (fun p -> PSet1 p) ps)
  | FUNC (("max" | "min") as f) ->
      advance s;
      let ps = items s RPAREN in
      advance s;
      if ps = [] then fail s (f ^ "( needs at least one pattern")
      else mk_op (if f = "max" then Max else Min) ps
  | FUNC "byte" -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with [ p ] -> PByte p | _ -> fail s "byte( takes exactly one pattern")
  | FUNC "sized" -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with [ n; p ] -> PSized (n, p) | _ -> fail s "sized( takes a count and a pattern: sized(n p)")
  | FUNC f when Pack.find f <> None -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with [ p ] -> PPack (f, p) | _ -> fail s (f ^ "( takes exactly one pattern"))
  | FUNC "char" -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with
      | [ p ] -> PChar p
      | _ -> fail s "char( takes exactly one pattern")
  | FUNC "in" -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with
      | [ p ] -> PIn p
      | _ -> fail s "in( takes exactly one pattern")
  | FUNC "^" -> (
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with [] -> fail s "^( needs a pattern" | [ p ] -> PLang p | ps -> PLang (mk_op Cat ps))
  | FUNC "many" -> (
      (* many(p), many(p n), many(p n m): n to m copies of p, joined by . *)
      advance s;
      let ps = items s RPAREN in
      advance s;
      let p, lo, hi =
        match ps with
        | [ p ] -> (p, rep_lo, rep_hi)
        | [ p; n ] -> (p, n, rep_hi)
        | [ p; n; m ] -> (p, n, m)
        | _ -> fail s "many( takes a pattern and up to two counts: many(p n m)"
      in
      (match (lo, hi) with
       | PNum l, PNum h when Z.lt l Z.zero || Z.gt l h || Z.gt h rep_max ->
           fail s "many(p n m) needs 0 ≤ n ≤ m ≤ the top of u64"
       | PNum l, _ when Z.lt l Z.zero -> fail s "many(p n m) needs 0 ≤ n"
       | _ -> ());
      PRep (p, lo, hi))
  | FUNC f -> fail s ("unknown pattern function " ^ f ^ "(")
  | LANGLE ->
      (* <p₁ … pₙ>: a vector *)
      advance s;
      let ps = items s RANGLE in
      advance s;
      PVec ps
  | LPAREN -> (
      (* (p) groups; (k v) is an entry *)
      advance s;
      let ps = items s RPAREN in
      advance s;
      match ps with
      | [ p ] -> p
      | [ k; v ] -> PEntry (k, v)
      | [] -> fail s "() is empty: write (p) to group, or (key value) for an entry"
      | _ -> fail s "( ) holds one pattern (grouping) or two (an entry, (key value)); use <…> for a vector or […] for a list")
  | COMMENT _ -> fail s "a comment can't go inside a pattern"
  | _ -> fail s "expected a pattern"

and items s close =
  let rec go acc =
    if (peek s).tok = close then List.rev acc
    else if (peek s).tok = EOF then fail s "unexpected end of input"
    else go (pattern s :: acc)
  in
  go []

let starts_atom = function
  | IDENT ("get" | "set" | "nop" | "die" | "exe" | "new" | "all" | "any" | "one" | "every" | "job") | LPAREN | LBRACE | COMMENT _ -> true
  | _ -> false

let rec control s =
  let first = sequence s in
  let rec loop op acc =
    match (peek s).tok with
    | (BAR | SEMI) as t ->
        (match op with
         | Some o when o <> t -> fail s "mixing | and ; needs parentheses"
         | _ -> ());
        advance s;
        loop (Some t) (sequence s :: acc)
    | _ -> (
        match op, List.rev acc with
        | None, _ -> first
        | Some t, c :: cs ->
            List.fold_left
              (fun a b -> if t = BAR then Alt (a, b) else Soft (a, b))
              c cs
        | Some _, [] -> assert false)
  in
  loop None [ first ]

and sequence s =
  let a = atom s in
  let rec go acc = if starts_atom (peek s).tok then go (Seq (acc, atom s)) else acc in
  go a

and atom s =
  match (peek s).tok with
  | IDENT "get" -> advance s; Get (pattern s)
  | IDENT "set" -> advance s; Set (pattern s)
  | IDENT "nop" -> advance s; Nop (pattern s)
  | IDENT "die" -> advance s; Die (pattern s)
  | COMMENT text -> advance s; Comment text
  | IDENT "new" -> advance s; New (pattern s)
  | IDENT "all" -> advance s; atom s
  | IDENT "any" -> advance s; Any (atom s)
  | IDENT "one" -> advance s; One (atom s)
  | IDENT "every" -> advance s; Every (atom s)
  | IDENT "job" -> advance s; Job (atom s)
  | IDENT "exe" -> (
      advance s;
      match (peek s).tok with
      | DOTNAME n -> advance s; Exe { absolute = false; path = []; name = n }
      | BANGNAME n -> advance s; Exe { absolute = false; path = []; name = "!" ^ n }
      | WREF r -> advance s; Exe r
      | _ -> fail s "expected a word after exe")
  | LPAREN ->
      advance s;
      let c = control s in
      expect s RPAREN ")";
      Group c
  | LBRACE ->
      advance s;
      let c = control s in
      expect s RBRACE "}";
      Block c
  | _ -> fail s "expected get, set, nop, exe, all, any, one, ( or {"

let keywords = [ "get"; "set"; "nop"; "die"; "exe"; "new"; "all"; "any"; "one"; "every"; "job"; "max"; "min"; "char"; "in" ]

let rec decls s close =
  let rec go acc =
    if (peek s).tok = close then List.rev acc
    else if (peek s).tok = EOF then fail s "unexpected end of input"
    else go (decl s :: acc)
  in
  go []

and decl s =
  match (peek s).tok with
  | COMMENT text -> advance s; DComment text
  | SETREF { path = []; name; _ } ->
      (* ^name p: a set declaration; the pattern runs to the next declaration *)
      advance s;
      DSet (name, pattern s)
  | SETREF _ -> fail s "a set is declared with a plain ^name in its own file"
  | IDENT "req" -> (
      advance s;
      match (peek s).tok with
      | IDENT path -> advance s; DReq (String.split_on_char '/' path)
      | _ -> fail s "expected a module path after req, such as req json or req std/io")
  | IDENT n when not (List.mem n keywords) ->
      fail s
        ("a file is a module, so its declarations go at the top level: remove the wrapper " ^ n
       ^ " { … }")
  | (DOTNAME _ | BANGNAME _) as t -> (
      let n = match t with BANGNAME n -> "!" ^ n | DOTNAME n -> n | _ -> assert false in
      advance s;
      match (peek s).tok with
      | LBRACE ->
          advance s;
          let c = control s in
          expect s RBRACE "}";
          DWord (n, BBlock c)
      | LPAREN ->
          advance s;
          let c = control s in
          expect s RPAREN ")";
          DWord (n, BInline c)
      | _ -> fail s "expected { or ( after a word name")
  | KIND k ->
      advance s;
      expect s LBRACE "{ after a kind name";
      let rules = Hashtbl.create 3 in
      let rec go () =
        match (peek s).tok with
        | RBRACE -> advance s
        | IDENT (("new" | "set" | "get" | "end") as r) ->
            advance s;
            expect s LBRACE "{";
            let c = control s in
            expect s RBRACE "}";
            Hashtbl.replace rules r c;
            go ()
        | COMMENT _ -> fail s "a comment goes before the kind, or inside one of its rules"
        | _ -> fail s "expected new, set, get or end"
      in
      go ();
      let rule r = Hashtbl.find_opt rules r in
      DKind (k, rule "new", rule "set", rule "get", rule "end")
  | _ -> fail s "expected req, a .word, a !word, an @kind or a ^set declaration"

let parse_program src =
  let s = { toks = tokenize src; pos = 0 } in
  decls s EOF

let parse_pattern src =
  let s = { toks = tokenize src; pos = 0 } in
  let p = pattern s in
  if (peek s).tok <> EOF then fail s "trailing input after pattern";
  p

let parse_word src =
  match tokenize src with
  | [| { tok = WREF r; _ }; { tok = EOF; _ } |] -> r
  | [| { tok = DOTNAME n; _ }; { tok = EOF; _ } |] -> { absolute = false; path = []; name = n }
  | [| { tok = BANGNAME n; _ }; { tok = EOF; _ } |] -> { absolute = false; path = []; name = "!" ^ n }
  | _ -> raise (Error (1, "expected a word such as app.main, or .main for a word of the file named: " ^ src))
