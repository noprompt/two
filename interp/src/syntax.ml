(* Abstract syntax of two (doc/two.md §3, §5). *)

(* A reference to a module, word, symbol or kind. After resolution every
   reference is absolute and [path] is the full module path. *)
type name_ref = { absolute : bool; path : string list; name : string }

(* A width: ^uN (0 .. 2^N - 1) or ^iN (-2^(N-1) .. 2^(N-1) - 1). *)
type width = { signed : bool; bits : int }

let width_lo w = if w.signed then Z.neg (Z.shift_left Z.one (w.bits - 1)) else Z.zero

let width_hi w =
  if w.signed then Z.pred (Z.shift_left Z.one (w.bits - 1)) else Z.pred (Z.shift_left Z.one w.bits)

let in_width w v = Z.leq (width_lo w) v && Z.leq v (width_hi w)

type op = Cat (* . *) | Disj (* \. *) | Max (* max( *) | Min (* min( *) | Mul (* * *) | Add (* + : . on numbers only *)

type pat =
  | PNum of Z.t
  | PStr of int array               (* "text": code points *)
  | PChar of pat                    (* char(p): a one-character string with code point p *)
  | PIn of pat                      (* in(S): any element of the set S; S is an input *)
  | PSym of name_ref                (* :x  m:x  /a/b:x *)
  | PWord of name_ref               (* a word reference, allowed only in comment operands *)
  | PVar of string                  (* ?'x *)
  | PCustom of name_ref * string    (* @kind'name *)
  | PType of width                  (* ^uN, ^iN *)
  | PNil                            (* [] *)
  | PList1 of pat                   (* [p] *)
  | PEmpty                          (* {} *)
  | PSet1 of pat                    (* {p} *)
  | PEntry of pat * pat             (* (k v) *)
  | PVec of pat list                (* <p₁ … pₙ>: a vector of fixed size *)
  | PBytes of string                (* x"89504e47", b"PNG": bytes *)
  | PByte of pat                    (* byte(p): one byte whose value is the number p *)
  | PPack of string * pat           (* u32le(p), utf8(p), f64le(p), …: p encoded as bytes *)
  | PSized of pat * pat             (* sized(n p): p, which has exactly n elements *)
  | PFlt of string                  (* 1.5, 1e-3, inf, -inf, nan: a float literal, rounded in the width in force *)
  | PFType of string                (* ^f8, ^f16, ^f32, ^f64, ^f8e4m3, ^f8e5m2: every value of the format *)
  | PFWidth of pat * string         (* p^f32: floats in p are rounded to, and checked against, the format *)
  | POp of op * pat list            (* p . p . ...   flattened *)
  | PWidth of pat * width           (* p^uN, p^iN *)
  | PLang of pat                    (* ^(p): the set of every object p can build *)
  | PSetRef of name_ref             (* ^name, mod^name: a declared set *)
  | PRep of pat * pat * pat         (* many(p n m): n to m copies joined by .; the counts are patterns *)

(* The default counts of many(p n m): 0 and the top of u64. *)
let rep_max = Z.pred (Z.shift_left Z.one 64)


type ctl =
  | Get of pat
  | Set of pat
  | Die of pat                      (* die p: the program cannot run; stop with the message p *)
  | Seq of ctl * ctl
  | Alt of ctl * ctl                (* | *)
  | Soft of ctl * ctl               (* ; *)
  | Group of ctl                    (* ( o ) *)
  | Block of ctl                    (* { o } *)
  | Exe of name_ref
  | New of pat                      (* new p: initialize the custom variables in p *)
  | One of ctl                      (* one o: the first answer, by the seed *)
  | Any of ctl                      (* any ( a | b ): the answers of one arm *)
  | Job of ctl                      (* job o: run o as a new job; the object becomes its handle *)
  | All of ctl                    (* all o: all answers; in an effect word, the rest runs once per answer *)
  | Comment of pat                    (* /// p: does nothing *)

type body = BBlock of ctl | BInline of ctl | BNative of string  (* a builtin, by word key *)

(* Effect words and effectful kinds keep a leading ! in their name:
   !main, /io!read, @!stdout. *)
type decl =
  | DReq of string list               (* req a/b: this file uses the module a/b *)
  | DSet of string * pat              (* ^name p: the set of every object p can build *)
  | DComment of pat                   (* /// p *)
  | DWord of string * body
  | DKind of string * ctl option * ctl option * ctl option * ctl option * (string * pat list) list   (* new, set, get, end, rule docs *)


let rep_lo = PNum Z.zero
let rep_hi = PNum rep_max

(* Flatten nested uses of the same operator (§3.2). *)
let mk_op op ps =
  let flat =
    List.concat_map (function POp (o, qs) when o = op -> qs | p -> [ p ]) ps
  in
  match flat with [ p ] -> p | _ -> POp (op, flat)

let path_key path = String.concat "/" path
let word_key r = path_key r.path ^ "." ^ r.name
let sym_key r = path_key r.path ^ ":" ^ r.name
let kind_key r = path_key r.path ^ "@" ^ r.name
let set_key r = path_key r.path ^ "^" ^ r.name
