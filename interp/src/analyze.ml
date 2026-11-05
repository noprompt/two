(* The analyzer: one pass over a resolved program that tracks which ?
   variables are definitely bound at each control, and reports patterns
   that can't do what they look like they do. Warnings never change what a
   program means; they point at places where it probably means something
   else. *)
open Syntax
module S = Set.Make (String)
module SMap = Resolve.SMap

type warning = { where : string; msg : string; at : string }

let found = ref []

(* First line of a control, as the formatter prints it. *)
let show c = match Format.ctl c with l :: _ -> l | [] -> ""
let vars s = String.concat ", " (List.map (fun x -> "?/" ^ x) (S.elements s))
let is s = if S.cardinal s = 1 then " is" else " are"

(* Variables a pattern binds when matched, and those its in(…) arguments need. *)
let rec binds = function
  | PVar x -> S.singleton x
  | PIn _ -> S.empty
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) -> binds q
  | PEntry (k, v) -> S.union (binds k) (binds v)
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (binds q)) S.empty qs
  | _ -> S.empty

(* every variable in a pattern, for the inside of ^(…), where all are inputs *)
let rec all_vars = function
  | PVar x -> S.singleton x
  | PIn q | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PLang q | PMany q -> all_vars q
  | PEntry (k, v) -> S.union (all_vars k) (all_vars v)
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (all_vars q)) S.empty qs
  | _ -> S.empty

let rec needs = function
  | PIn q -> S.union (binds q) (needs q)
  | PLang q -> all_vars q
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) -> needs q
  | PEntry (k, v) -> S.union (needs k) (needs v)
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (needs q)) S.empty qs
  | _ -> S.empty

(* variables needed by the in(…) arguments only *)
let rec binds_in = function
  | PIn q -> S.union (binds q) (needs q)
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) -> binds_in q
  | PEntry (k, v) -> S.union (binds_in k) (binds_in v)
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (binds_in q)) S.empty qs
  | _ -> S.empty

let rec syms = function
  | PSym r -> [ sym_key r ]
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PIn q -> syms q
  | PEntry (k, v) -> syms k @ syms v
  | POp (_, qs) -> List.concat_map syms qs
  | _ -> []

let rec ctl_syms = function
  | Set p | Get p -> syms p
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> ctl_syms a @ ctl_syms b
  | Group a | Block a | One a | Any a | Every a -> ctl_syms a
  | _ -> []

(* Variables a control reads before binding them itself (in get, and in
   in(…) arguments), given those bound before it. *)
let rec reads bound c =
  match c with
  | Get p -> S.diff (S.union (binds p) (needs p)) bound
  | Set p -> S.diff (needs p) (S.union bound (binds p))
  | Seq (a, b) -> S.union (reads bound a) (reads (S.union bound (after bound a)) b)
  | Alt (a, b) | Soft (a, b) -> S.union (reads bound a) (reads bound b)
  | Group a | One a | Any a | Every a -> reads bound a
  | _ -> S.empty

(* Variables definitely bound after a control (no warnings). *)
and after bound c =
  match c with
  | Set p -> S.union bound (binds p)
  | Seq (a, b) -> after (after bound a) b
  | Alt (a, b) | Soft (a, b) -> S.inter (after bound a) (after bound b)
  | Group a | One a | Any a | Every a -> after bound a
  | _ -> bound

let compound = function PVar _ | PNum _ | PSym _ | PStr _ | PType _ | PNil | PEmpty -> false | _ -> true

let rec items = function Seq (a, b) -> items a @ items b | c -> [ c ]
let rec arms = function Alt (a, b) | Soft (a, b) -> arms a @ arms b | c -> [ c ]

type ctx = { prog : Resolve.program; where : string; open_scope : bool; stack : string list }

let warn ctx c msg = found := { where = ctx.where; msg; at = show c } :: !found

(* Patterns that can never match or build: operands of conflicting kinds. *)
let rec kinds ctx c p =
  (match p with
   | POp (op, ps) ->
       let ks = List.sort_uniq compare (List.filter_map Matcher.kind_of ps) in
       let numeric = match op with Add | Mul | Max | Min -> true | _ -> false in
       if List.length ks > 1 || (numeric && List.exists (fun k -> k <> 0) ks) then
         warn ctx c "this pattern mixes kinds of objects, so it can never match or build"
   | _ -> ());
  match p with
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PIn q -> kinds ctx c q
  | PEntry (k, v) -> kinds ctx c k; kinds ctx c v
  | POp (_, qs) -> List.iter (kinds ctx c) qs
  | _ -> ()

let pick_union ctx c p =
  match p with
  | POp (Cat, ps)
    when List.exists (function PSet1 _ -> true | _ -> false) ps
         && List.exists (function PVar _ -> true | _ -> false) ps ->
      warn ctx c
        "with ., each picked element comes out twice (the rest may keep it); \\. takes it out once"
  | _ -> ()

(* Analyse a control, given the variables definitely bound before it;
   return those definitely bound after it. *)
let rec ctl ctx bound c =
  match c with
  | Nop _ | Comment _ -> bound
  | Get p ->
      kinds ctx c p;
      let missing = S.diff (S.union (binds p) (needs p)) bound in
      if (not ctx.open_scope) && not (S.is_empty missing) then
        warn ctx c (vars missing ^ is missing ^ " not bound here, so this get never succeeds");
      bound
  | Set p ->
      kinds ctx c p;
      pick_union ctx c p;
      let b = binds p in
      let again = S.inter b bound in
      if compound p && S.cardinal again >= 2 then
        warn ctx c
          (vars again
         ^ " are already bound, so this set compares them instead of binding new values");
      let after = S.union bound b in
      let missing = S.diff (needs p) after in
      if (not ctx.open_scope) && not (S.is_empty missing) then
        warn ctx c
          (if S.is_empty (S.inter missing (binds_in p)) then
             "^(…) needs " ^ vars missing ^ ", which is never bound: this set never matches"
           else "in(…) needs " ^ vars missing ^ ", which is never bound: this flounders");
      after
  | Seq _ ->
      let xs = items c in
      let rec go bound = function
        | [] -> bound
        | x :: rest ->
            go (ctl ctx bound x) rest
      in
      go bound xs
  | Soft (a, b) ->
      let ra = ctl ctx bound a in
      let left_only = S.diff ra bound in
      let used = S.inter (reads bound b) left_only in
      if not (S.is_empty used) then
        warn ctx b
          (vars used ^ is used
         ^ " bound only by the left arm of ;, but this right arm uses them: ; applies to the whole sequence on its left, so bind them before the parentheses");
      let rb = ctl ctx (S.union bound used) b in
      S.inter ra rb
  | Alt _ ->
      let results = List.map (ctl ctx bound) (arms c) in
      List.fold_left S.inter (List.hd results) (List.tl results)
  | Any a -> ctl ctx bound a
  | Group a | One a | Every a -> ctl ctx bound a
  | Block a -> ignore (ctl ctx S.empty a); bound
  | New p -> S.union bound (binds p)
  | Exe r -> (
      let k = word_key r in
      match SMap.find_opt k ctx.prog.words with
      | Some (BInline body) when not (List.mem k ctx.stack) ->
          (* An inline word runs in our scope: follow it, quietly. *)
          let saved = !found in
          let out = ctl { ctx with stack = k :: ctx.stack } bound body in
          found := saved;
          out
      | _ -> bound)

let rec calls k = function
  | Exe r -> word_key r = k
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> calls k a || calls k b
  | Group a | One a | Any a | Every a -> calls k a
  | _ -> false

let rec sets = function
  | Set p -> binds p
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> S.union (sets a) (sets b)
  | Group a | One a | Any a | Every a -> sets a
  | _ -> S.empty

let program (prog : Resolve.program) =
  found := [];
  SMap.iter
    (fun k b ->
      let ctx = { prog; where = k; open_scope = false; stack = [ k ] } in
      match b with
      | BBlock c -> ignore (ctl ctx S.empty c)
      | BInline c ->
          ignore (ctl { ctx with open_scope = true } S.empty c);
          let loop = sets c in
          if calls k c && not (S.is_empty loop) then
            found :=
              {
                where = k;
                msg =
                  vars loop
                  ^ " bound by set in this recursive ( ) word: they bind once, so later calls compare against the first values (fine if intended; a custom variable such as @mut rebinds)";
                at = "(" ^ k ^ ")";
              }
              :: !found
      | BNative _ -> ())
    prog.words;
  SMap.iter
    (fun k (r : Resolve.kind) ->
      List.iter
        (fun (name, c) ->
          ignore (ctl { prog; where = k ^ " " ^ name; open_scope = false; stack = [] } S.empty c))
        (List.filter_map (fun (n, c) -> Option.map (fun c -> (n, c)) c)
           [ ("new", r.knew); ("set", r.kset); ("get", r.kget); ("end", r.kend) ]))
    prog.kinds;
  List.rev !found
