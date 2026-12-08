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
let vars s = String.concat ", " (List.map (fun x -> "?'" ^ x) (S.elements s))
let is s = if S.cardinal s = 1 then " is" else " are"

(* Variables a pattern binds when matched, and those its in(…) arguments need. *)
let rec binds = function
  | PVar x -> S.singleton x
  | PIn _ -> S.empty
  | PRep (q, lo, hi) -> S.union (binds q) (S.union (binds lo) (binds hi))
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) -> binds q
  | PSized (a, b) -> S.union (binds a) (binds b)
  | PEntry (k, v) -> S.union (binds k) (binds v)
  | PVec ps -> List.fold_left (fun a q -> S.union a (binds q)) S.empty ps
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (binds q)) S.empty qs
  | _ -> S.empty

(* every variable in a pattern, for the inside of ^(…), where all are inputs *)
let rec all_vars = function
  | PVar x -> S.singleton x
  | PIn q | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) | PLang q -> all_vars q
  | PSized (a, b) -> S.union (all_vars a) (all_vars b)
  | PRep (q, lo, hi) -> S.union (all_vars q) (S.union (all_vars lo) (all_vars hi))
  | PEntry (k, v) -> S.union (all_vars k) (all_vars v)
  | PVec ps -> List.fold_left (fun a q -> S.union a (all_vars q)) S.empty ps
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (all_vars q)) S.empty qs
  | _ -> S.empty

let rec needs = function
  | PIn q -> S.union (binds q) (needs q)
  | PLang q -> all_vars q
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) -> needs q
  | PSized (a, b) -> S.union (needs a) (needs b)
  | PEntry (k, v) -> S.union (needs k) (needs v)
  | PVec ps -> List.fold_left (fun a q -> S.union a (needs q)) S.empty ps
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (needs q)) S.empty qs
  | _ -> S.empty

(* variables needed by the in(…) arguments only *)
let rec binds_in = function
  | PIn q -> S.union (binds q) (needs q)
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) -> binds_in q
  | PSized (a, b) -> S.union (binds_in a) (binds_in b)
  | PEntry (k, v) -> S.union (binds_in k) (binds_in v)
  | PVec ps -> List.fold_left (fun a q -> S.union a (binds_in q)) S.empty ps
  | POp (_, qs) -> List.fold_left (fun a q -> S.union a (binds_in q)) S.empty qs
  | _ -> S.empty

let rec syms = function
  | PSym r -> [ sym_key r ]
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) | PIn q -> syms q
  | PSized (a, b) -> syms a @ syms b
  | PEntry (k, v) -> syms k @ syms v
  | PVec ps -> List.concat_map syms ps
  | POp (_, qs) -> List.concat_map syms qs
  | _ -> []

let rec ctl_syms = function
  | Set p | Get p -> syms p
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> ctl_syms a @ ctl_syms b
  | Group a | Block a | One a | Any a | All a | Job a -> ctl_syms a
  | _ -> []

(* Variables a control reads before binding them itself (in get, and in
   in(…) arguments), given those bound before it. *)
let rec reads bound c =
  match c with
  | Get p -> S.diff (S.union (binds p) (needs p)) bound
  | Set p -> S.diff (needs p) (S.union bound (binds p))
  | Seq (a, b) -> S.union (reads bound a) (reads (S.union bound (after bound a)) b)
  | Alt (a, b) | Soft (a, b) -> S.union (reads bound a) (reads bound b)
  | Group a | One a | Any a | All a | Job a -> reads bound a
  | _ -> S.empty

(* Variables definitely bound after a control (no warnings). *)
and after bound c =
  match c with
  | Set p -> S.union bound (binds p)
  | Seq (a, b) -> after (after bound a) b
  | Alt (a, b) | Soft (a, b) -> S.inter (after bound a) (after bound b)
  | Group a | One a | Any a | All a -> after bound a
  | _ -> bound

let compound = function PVar _ | PNum _ | PSym _ | PStr _ | PType _ | PNil | PEmpty -> false | _ -> true

let rec items = function Seq (a, b) -> items a @ items b | c -> [ c ]
let rec arms = function Alt (a, b) | Soft (a, b) -> arms a @ arms b | c -> [ c ]

type ctx = {
  prog : Resolve.program;
  where : string;
  open_scope : bool;
  stack : string list;
  in_effect : bool;  (* in an effect word, outside one/any/all: a step must have one answer *)
}

(* Can matching p give several answers, given the bound variables? A
   syntactic over-approximation: two open parts of a split, picking an
   unknown element of a set, or an unknown operand of max/min. *)
let rec several bound p =
  let unbound q = not (S.is_empty (S.diff (binds q) bound)) in
  match p with
  | POp ((Cat | Disj), ps) ->
      let open_parts = List.filter (fun q -> match q with PVar x -> not (S.mem x bound) | POp _ -> unbound q | _ -> false) ps in
      List.length open_parts >= 2
      || List.exists (function PSet1 q -> unbound q && List.length ps > 1 | _ -> false) ps
      || List.exists (several bound) ps
  | POp ((Max | Min), ps) -> List.exists unbound ps
  | PRep _ -> unbound p
  | POp ((Add | Mul), ps) -> List.length (List.filter unbound ps) >= 2 || List.exists (several bound) ps
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) -> several bound q
  | PSized (a, b) -> several bound a || several bound b
  | PEntry (k, v) -> several bound k || several bound v
  | PVec ps -> List.exists (several bound) ps
  | _ -> false

(* in(^(…)) with an unbounded repetition: listing its members never ends *)
let rec lists_infinite = function
  | PIn (PLang q) -> unbounded q
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) -> lists_infinite q
  | PSized (a, b) -> lists_infinite a || lists_infinite b
  | PEntry (k, v) -> lists_infinite k || lists_infinite v
  | PVec ps -> List.exists lists_infinite ps
  | POp (_, ps) -> List.exists lists_infinite ps
  | _ -> false

and unbounded = function
  | PRep (q, _, hi) -> (match hi with PNum h -> Z.gt h (Z.of_int 4096) | _ -> false) && not (empty_only q) || unbounded q
  | PList1 q | PChar q | PLang q -> unbounded q
  | POp (_, ps) -> List.exists unbounded ps
  | _ -> false

and empty_only = function PStr [||] | PNil -> true | _ -> false

let warn ctx c msg = found := { where = ctx.where; msg; at = show c } :: !found

(* Patterns that can never match or build: operands of conflicting kinds. *)
let rec kinds ctx c p =
  (match p with
   | POp (op, ps) ->
       let ks = List.sort_uniq compare (List.filter_map Matcher.kind_of ps) in
       let numeric = match op with Add | Mul | Max | Min -> true | _ -> false in
       (* numbers, or vectors (rank 7) under + and .; * may scale a vector by numbers *)
       let ok =
         match op with
         | Mul ->
             (* integers or floats, not both; at most one vector *)
             List.for_all (fun k -> k = 0 || k = 7 || k = 8) ks
             && List.length (List.filter (( = ) 7) ks) <= 1
             && not (List.mem 0 ks && List.mem 8 ks)
         | Add -> ks = [] || ks = [ 0 ] || ks = [ 7 ] || ks = [ 8 ]
         | Cat -> List.length ks <= 1
         | _ -> not (numeric && List.exists (fun k -> k <> 0 && k <> 8) ks) && List.length ks <= 1
       in
       if not ok then
         warn ctx c "this pattern mixes kinds of objects, so it can never match or build"
   | _ -> ());
  match p with
  | PList1 q | PSet1 q | PChar q | PByte q | PPack (_, q) | PWidth (q, _) | PFWidth (q, _) | PIn q -> kinds ctx c q
  | PSized (a, b) -> kinds ctx c a; kinds ctx c b
  | PEntry (k, v) -> kinds ctx c k; kinds ctx c v
  | PVec ps -> List.iter (kinds ctx c) ps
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

(* Standard effect words whose result tables include an exception answer. *)
let exception_module r =
  let m = path_key r.path in
  let words =
    match m with
    | "std/io" -> ["!open"; "!read"; "!read-bytes"; "!unread"; "!write"; "!flush"; "!close"]
    | "std/fs" -> ["!list"; "!info"; "!read-file"; "!write-file"; "!append-file"; "!read-bytes"; "!write-bytes"; "!mkdir"; "!remove"; "!rename"; "!temp-dir"]
    | "std/net" -> ["!connect"; "!listen"; "!accept"]
    | "std/proc" -> ["!run"]
    | _ -> []
  in
  if List.mem r.name words then Some m else None

let rejects_kind expected p =
  match Matcher.kind_of p with Some k -> k <> expected | None -> false

(* A fixed list has a known length. For a split, count only required
   singleton elements and inspect the head only if it is fixed. *)
let rec rejects_exception m p =
  let rejects_head = function
    | PSym r -> sym_key r <> m ^ ":error"
    | p -> rejects_kind 1 p
  in
  match p with
  | PNil | PList1 _ -> true
  | PSized (n, q) ->
      (match n with PNum n -> not (Z.equal n (Z.of_int 2)) | _ -> false)
      || rejects_exception m q
  | POp ((Cat | Disj), parts) ->
      let parts = List.filter ((<>) PNil) parts in
      let count = List.length (List.filter (function PList1 _ -> true | _ -> false) parts) in
      count > 2 || (count = List.length parts && count <> 2)
      || (match parts with PList1 head :: _ -> rejects_head head | _ -> false)
      || rejects_kind 3 p
  | _ -> rejects_kind 3 p

let rec drops_exception prog m depth seen = function
  | Set p -> rejects_exception m p
  | Seq (a, _) | Group a | Block a -> drops_exception prog m depth seen a
  | Alt (a, b) | Soft (a, b) ->
      drops_exception prog m depth seen a && drops_exception prog m depth seen b
  | Exe r when depth > 0 && not (Resolve.is_effect r.name) ->
      let key = word_key r in
      not (List.mem key seen)
      && (match SMap.find_opt key prog.Resolve.words with
          | Some (BBlock body | BInline body) ->
              drops_exception prog m (depth - 1) (key :: seen) body
          | _ -> false)
  | _ -> false

(* Analyse a control, given the variables definitely bound before it;
   return those definitely bound after it. *)
let rec ctl ctx bound c =
  match c with
  | Comment _ -> bound
  | Die p ->
      let missing = S.diff (S.union (binds p) (needs p)) bound in
      if (not ctx.open_scope) && not (S.is_empty missing) then
        warn ctx c (vars missing ^ is missing ^ " not bound here, so this die cannot build its message");
      bound
  | Get p ->
      kinds ctx c p;
      if lists_infinite p then
        warn ctx c "this lists the members of an infinite ^(…) set, which never finishes: test membership with set in(…) instead";
      let missing = S.diff (S.union (binds p) (needs p)) bound in
      if (not ctx.open_scope) && not (S.is_empty missing) then
        warn ctx c (vars missing ^ is missing ^ " not bound here, so this get never succeeds");
      bound
  | Set p ->
      kinds ctx c p;
      pick_union ctx c p;
      if ctx.in_effect && several bound p then
        warn ctx c
          "this set can match in several ways inside an effect word, which stops the program when it does: choose with one ( … ) or all ( … )";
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
            (match x, rest with
             | Exe r, next :: _ ->
                 (match exception_module r with
                  | Some m when drops_exception ctx.prog m 8 [] next ->
                      warn ctx x
                        (Printf.sprintf "the [%s:error why] answer of %s%s is dropped here: handle it, or exe %s.ok"
                           m m r.name m)
                  | _ -> ())
             | _ -> ());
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
  | Any a | One a | All a -> ctl { ctx with in_effect = false } bound a
  | Job a ->
      (* a job has its own copy of the variables: what it binds stays there *)
      ignore (ctl ctx bound a);
      bound
  | Group a -> ctl ctx bound a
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
  | Group a | One a | Any a | All a -> calls k a
  | _ -> false

let rec sets = function
  | Set p -> binds p
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> S.union (sets a) (sets b)
  | Group a | One a | Any a | All a -> sets a
  | _ -> S.empty

let word_name k = match String.rindex_opt k '.' with Some i -> String.sub k (i + 1) (String.length k - i - 1) | None -> k

let program (prog : Resolve.program) =
  found := [];
  SMap.iter
    (fun k b ->
      let ctx = { prog; where = k; open_scope = false; stack = [ k ]; in_effect = Resolve.is_effect (word_name k) } in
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
          ignore (ctl { prog; where = k ^ " " ^ name; open_scope = false; stack = []; in_effect = false } S.empty c))
        (List.filter_map (fun (n, c) -> Option.map (fun c -> (n, c)) c)
           [ ("new", r.knew); ("set", r.kset); ("get", r.kget); ("end", r.kend) ]))
    prog.kinds;
  List.rev !found
