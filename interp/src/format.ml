(* A formatter: prints a program one control per line, with | and ; lined
   up under the opening bracket, which is on the left, and the closing
   bracket at the end of the last line, on the right:

     .word
     {  get 10
        set ?/x
     |  get 11
        set ?/y }

   It prints the parsed (unresolved) syntax, so names stay as written. *)
open Syntax

let name_ref sep r =
  (* an effect word's name carries its own ! *)
  let sep = if String.length r.name > 0 && r.name.[0] = '!' then "" else sep in
  let path = String.concat "/" r.path in
  if r.path = [] then sep ^ r.name
  else path ^ sep ^ r.name

let quote a = Obj.quote (Obj.str_of_array a)

(* the counts of many(p n m), leaving out the defaults *)
let rep_counts lo hi =
  match (lo, hi) with
  | PNum l, PNum h when Z.equal l Z.zero && Z.equal h rep_max -> []
  | _, PNum h when Z.equal h rep_max -> [ lo ]
  | _ -> [ lo; hi ]
let width w = (if w.signed then "^i" else "^u") ^ string_of_int w.bits

let rec pat p =
  match p with
  | POp (op, ps) ->
      let sep = match op with Cat -> " . " | Disj -> " \\. " | Mul -> " * " | Add -> " + " | Max | Min -> " " in
      (match op with
       | Max -> "max(" ^ items ps ^ ")"
       | Min -> "min(" ^ items ps ^ ")"
       | Mul -> String.concat sep (List.map (fun p -> if compound p then "(" ^ pat p ^ ")" else pat p) ps)
       | Add -> String.concat sep (List.map (fun p -> operand (`Pat p)) ps)
       | Cat -> String.concat sep (List.map operand (literals ps))
       (* Under \. singletons must stay separate: {a} \. {b} is not {a b}. *)
       | Disj -> String.concat sep (List.map (fun p -> operand (`Pat p)) ps))
  | _ -> atom p

(* Runs of [p] or {p} singletons inside . are printed as one literal. *)
and literals ps =
  let rec go acc = function
    | [] -> List.rev acc
    | PList1 _ :: _ as l ->
        let run, rest = span (function PList1 _ -> true | _ -> false) l in
        go (`List (List.map (function PList1 q -> q | q -> q) run) :: acc) rest
    | PSet1 _ :: _ as l ->
        let run, rest = span (function PSet1 _ -> true | _ -> false) l in
        go (`Set (List.map (function PSet1 q -> q | q -> q) run) :: acc) rest
    | p :: rest -> go (`Pat p :: acc) rest
  in
  go [] ps

and span f l =
  let rec go acc = function
    | x :: xs when f x -> go (x :: acc) xs
    | rest -> (List.rev acc, rest)
  in
  go [] l

and operand = function
  | `List qs -> "[" ^ items qs ^ "]"
  | `Set qs -> "{" ^ items qs ^ "}"
  | `Pat (POp (Mul, _) as p) -> pat p
  | `Pat p when compound p -> "(" ^ pat p ^ ")"
  | `Pat p -> atom p

(* Items of a literal: compound items get parentheses, so [?/l (?/c . 1) ?/r]
   reads unambiguously. *)
and items ps = String.concat " " (List.map item ps)

and compound = function
  | POp (Cat, ps) -> (
      match literals ps with [ `List _ ] | [ `Set _ ] -> false | _ -> true)
  | POp (Disj, _) -> true
  | POp ((Mul | Add), _) -> true
  | _ -> false

and item p = if compound p then "(" ^ pat p ^ ")" else pat p

and atom p =
  match p with
  | PNum n -> Z.to_string n
  | PStr a -> quote a
  | PChar q -> "char(" ^ pat q ^ ")"
  | PBytes b -> Obj.to_string (Obj.bytes_of_string b)
  | PByte q -> "byte(" ^ pat q ^ ")"
  | PPack (f, q) -> f ^ "(" ^ pat q ^ ")"
  | PSized (n, q) -> "sized(" ^ items [ n; q ] ^ ")"
  | PIn q -> "in(" ^ pat q ^ ")"
  | PLang q -> "^(" ^ pat q ^ ")"
  | PRep (q, lo, hi) -> "many(" ^ items (q :: rep_counts lo hi) ^ ")"
  | PSym r -> name_ref ":" r
  | PVar x -> "?/" ^ x
  | PCustom (k, x) -> "@" ^ k.name ^ "/" ^ x
  | PType w -> width w
  | PSetRef r -> name_ref "^" r
  | PNil -> "[]"
  | PList1 q -> "[" ^ item q ^ "]"
  | PEmpty -> "{}"
  | PSet1 q -> "{" ^ item q ^ "}"
  | PEntry (k, v) -> "(" ^ item k ^ " " ^ item v ^ ")"
  | PVec ps -> "<" ^ items ps ^ ">"
  | PFlt t -> t
  | PFType f -> "^" ^ f
  | PFWidth (q, f) ->
      let inner = if compound q then "(" ^ pat q ^ ")" else pat q in
      inner ^ "^" ^ f
  | PWidth (q, w) ->
      let inner = if compound q then "(" ^ pat q ^ ")" else pat q in
      inner ^ width w
  | POp _ -> pat p

(* Controls, as lists of lines. *)
let rec arms_of = function
  | Alt (a, b) -> (match arms_of a with "|", xs -> ("|", xs @ [ b ]) | _ -> ("|", [ a; b ]))
  | Soft (a, b) -> (match arms_of a with ";", xs -> (";", xs @ [ b ]) | _ -> (";", [ a; b ]))
  | c -> ("", [ c ])

let rec seq_items = function Seq (a, b) -> seq_items a @ seq_items b | c -> [ c ]

let comment text = if text = "" then "///" else "/// " ^ text
let is_comment l = let t = String.trim l in String.length t >= 3 && String.sub t 0 3 = "///"

let indent k lines = List.map (fun l -> String.make k ' ' ^ l) lines

let prefix p = function
  | [] -> [ p ]
  | l :: ls -> (p ^ l) :: indent (String.length p) ls

let rec body opening closing c =
  let op, arms = arms_of c in
  match arms with
  | [ a ]
    when match List.concat_map ctl (seq_items a) with [ l ] -> not (is_comment l) | _ -> false ->
      [ opening ^ " " ^ List.hd (List.concat_map ctl (seq_items a)) ^ " " ^ closing ]
  | _ ->
  let arm i a =
    let lines = List.concat_map ctl (seq_items a) in
    prefix ((if i = 0 then opening else op) ^ "  ") lines
  in
  close closing (List.concat (List.mapi arm arms))

(* The closing bracket goes at the end of the last line, unless that line
   is a comment, which would swallow it. *)
and close closing lines =
  match List.rev lines with
  | last :: _ when is_comment last -> lines @ [ closing ]
  | last :: rest -> List.rev ((last ^ " " ^ closing) :: rest)
  | [] -> [ closing ]

and ctl c =
  match c with
  | Get p -> [ "get " ^ pat p ]
  | Set p -> [ "set " ^ pat p ]
  | Nop p -> [ "nop " ^ pat p ]
  | Die p -> [ "die " ^ pat p ]
  | Exe r -> [ "exe " ^ name_ref "." r ]
  | New p -> [ "new " ^ pat p ]
  | Comment text -> [ comment text ]
  | Group a -> body "(" ")" a
  | Block a -> body "{" "}" a
  | One a -> prefix "one " (ctl a)
  | Any a -> prefix "any " (ctl a)
  | Every a -> prefix "every " (ctl a)
  | Job a -> prefix "job " (ctl a)
  | Seq _ | Alt _ | Soft _ -> body "(" ")" c

and word n = if String.length n > 0 && n.[0] = '!' then n else "." ^ n

and decl d =
  match d with
  | DComment text -> [ comment text ]
  | DReq path -> [ "req " ^ String.concat "/" path ]
  | DSet (n, p) -> [ "^" ^ n ^ " " ^ pat p ]
  | DWord (n, BBlock c) -> word n :: body "{" "}" c
  | DWord (n, BInline c) -> word n :: body "(" ")" c
  | DWord (_, BNative _) -> []
  | DKind (n, a, b, c, d) ->
      let rule r = function Some c -> r :: body "{" "}" c | None -> [] in
      ("@" ^ n) :: block_lines [ rule "new" a; rule "set" b; rule "get" c; rule "end" d ]

(* A comment stays attached to the declaration after it. *)
and block ds = block_lines (attach ds)

and attach ds =
  let rec go pending acc = function
    | [] -> List.rev (if pending = [] then acc else pending :: acc)
    | DComment t :: rest -> go (pending @ [ comment t ]) acc rest
    | d :: rest -> go [] ((pending @ decl d) :: acc) rest
  in
  go [] [] ds

and block_lines parts =
  let parts = List.filter (fun p -> p <> []) parts in
  let joined = List.concat (List.mapi (fun i p -> if i = 0 then p else "" :: p) parts) in
  match joined with
  | [] -> [ "{}" ]
  | _ -> close "}" (prefix "{  " joined |> List.map (fun l -> if String.trim l = "" then "" else l))

(* The reqs come first, one per line, then the declarations. *)
let program ds =
  let reqs = List.filter (function DReq _ -> true | _ -> false) ds in
  let rest = List.filter (function DReq _ -> false | _ -> true) ds in
  let parts = (if reqs = [] then [] else [ List.concat_map decl reqs ]) @ attach rest in
  String.concat "\n\n" (List.map (String.concat "\n") parts) ^ "\n"
