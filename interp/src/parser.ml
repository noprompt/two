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
  | LBRACE when not (peek s).ws ->
      (* p{n,m}, p{n,}, p{,m}, p{n}, p{,}: a repetition *)
      advance s;
      let num () = match (peek s).tok with NUM n -> advance s; Some n | _ -> None in
      let lo = num () in
      let lo, hi =
        match (peek s).tok with
        | COMMA -> advance s; let hi = num () in (Option.value lo ~default:Z.zero, Option.value hi ~default:rep_max)
        | _ -> (match lo with Some n -> (n, n) | None -> fail s "a repetition is p{n,m}, p{n,}, p{,m}, p{n} or p{,}")
      in
      expect s RBRACE "} (a repetition is p{n,m})";
      if Z.lt lo Z.zero || Z.gt lo hi || Z.gt hi rep_max then fail s "a repetition p{n,m} needs 0 ≤ n ≤ m ≤ the top of u64";
      PRep (b, lo, hi)
  | _ -> b

and base s =
  match (peek s).tok with
  | NUM n -> advance s; PNum n
  | STR str -> advance s; string_pat s str
  | QVAR x -> advance s; PVar x
  | CVAR (k, x) -> advance s; PCustom (k, x)
  | SYM r -> advance s; PSym r
  | TYPE (signed, bits) -> advance s; PType { signed; bits }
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
  | FUNC "many" -> fail s "many( is written p{,} (or p{n,m} for n to m copies)"
  | FUNC f -> fail s ("unknown pattern function " ^ f ^ "(")
  | LANGLE ->
      advance s;
      let k = pattern s in
      let v = pattern s in
      expect s RANGLE "> (an entry is <key value>)";
      PEntry (k, v)
  | LPAREN ->
      advance s;
      let p = pattern s in
      expect s RPAREN ")";
      p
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
  | IDENT ("get" | "set" | "nop" | "die" | "exe" | "new" | "all" | "any" | "one" | "every") | LPAREN | LBRACE | COMMENT _ -> true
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

let keywords = [ "get"; "set"; "nop"; "die"; "exe"; "new"; "all"; "any"; "one"; "every"; "max"; "min"; "char"; "in" ]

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
  | IDENT n when not (List.mem n keywords) ->
      advance s;
      expect s LBRACE "{ after a module name";
      let ds = decls s RBRACE in
      advance s;
      DModule (n, ds)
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
  | _ -> fail s "expected a module, .word or @kind declaration"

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
  | _ -> raise (Error (1, "expected a word such as app.main: " ^ src))
