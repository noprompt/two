(* Matching (doc/two.md §4): all substitutions under which [get p] would
   rebuild the object. Answers are produced lazily, in canonical order for
   listed sets and in seeded swap-or-not order for large ranges. Custom
   variables must already have been replaced by fresh ? variables. *)
open Syntax

module SMap = Map.Make (String)

type sub = Obj.t SMap.t

let ( let* ) s f = Seq.flat_map f s
let guard b x = if b then Seq.return x else Seq.empty
let var_key x = "?" ^ x

(* Weak compositions of r into f parts, as lists of lengths. *)
let rec compositions r f =
  if f = 0 then if r = 0 then Seq.return [] else Seq.empty
  else if f = 1 then Seq.return [ r ]
  else
    Seq.flat_map
      (fun a -> Seq.map (fun rest -> a :: rest) (compositions (r - a) (f - 1)))
      (Seq.init (r + 1) Fun.id)

let zcount r = Seq.unfold (fun v -> if Z.gt v r then None else Some (v, Z.succ v)) Z.zero

let rec zcompositions r f =
  if f = 0 then if Z.equal r Z.zero then Seq.return [] else Seq.empty
  else if f = 1 then Seq.return [ r ]
  else
    Seq.flat_map
      (fun a -> Seq.map (fun rest -> a :: rest) (zcompositions (Z.sub r a) (f - 1)))
      (zcount r)

let rec fixed_len s = function
  | PNil -> Some 0
  | PList1 _ -> Some 1
  | PVar x -> (
      match SMap.find_opt (var_key x) s with
      | Some (Obj.List l) -> Some (List.length l)
      | _ -> None)
  | POp (_, ps) ->
      List.fold_left
        (fun acc p ->
          match (acc, fixed_len s p) with Some a, Some b -> Some (a + b) | _ -> None)
        (Some 0) ps
  | _ -> None

let rec fixed_num s = function
  | PNum n -> Some n
  | PWidth (p, _) -> fixed_num s p
  | PVar x -> (
      match SMap.find_opt (var_key x) s with Some (Obj.Num v) -> Some v | _ -> None)
  | POp (_, ps) ->
      List.fold_left
        (fun acc p ->
          match (acc, fixed_num s p) with
          | Some a, Some b -> Some (Z.add a b)
          | _ -> None)
        (Some Z.zero) ps
  | _ -> None

(* Elements of a set, in canonical order or (for a large range) in seeded
   order. *)
let candidates key set =
  match set with
  | Obj.Set xs -> List.to_seq xs
  | Obj.Range (lo, hi, ex) ->
      let n = Z.succ (Z.sub hi lo) in
      Seq.filter_map
        (fun i ->
          let v = Z.add lo (Prp.permute key n i) in
          if List.exists (Z.equal v) ex then None else Some (Obj.Num v))
        (Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero)
  | _ -> Seq.empty

(* All subsets of a list, as lists. *)
let rec subsets = function
  | [] -> Seq.return []
  | x :: xs -> let* s = subsets xs in List.to_seq [ s; x :: s ]

(* Assign each element a value from [choices]; returns the assignments. *)
let rec assignments elems choices =
  match elems with
  | [] -> Seq.return []
  | e :: es ->
      let* c = List.to_seq choices in
      let* rest = assignments es choices in
      Seq.return ((e, c) :: rest)

let rec m key p w s : sub Seq.t =
  match (p, w) with
  | PNum n, Obj.Num v -> guard (Z.equal n v) s
  | PSym r, Obj.Sym x -> guard (String.equal (sym_key r) x) s
  | PVar x, _ -> (
      match SMap.find_opt (var_key x) s with
      | Some v -> guard (Obj.equal v w) s
      | None -> Seq.return (SMap.add (var_key x) w s))
  | PType n, _ -> guard (Obj.equal (Obj.utype n) w) s
  | PNil, Obj.List [] -> Seq.return s
  | PList1 q, Obj.List [ x ] -> m key q x s
  | PEmpty, (Obj.Set _ | Obj.Range _) -> guard (Obj.is_empty w) s
  | PSet1 q, Obj.Set [ x ] -> m key q x s
  | PWidth (q, n), Obj.Num v ->
      if Z.sign v >= 0 && Z.lt v (Z.shift_left Z.one n) then m key q w s else Seq.empty
  | POp (_, ps), Obj.List xs -> m_list key ps (Array.of_list xs) s
  | POp (_, ps), Obj.Num v -> m_num key ps v s
  | POp (op, ps), (Obj.Set _ | Obj.Range _) -> m_set key op ps w s
  | PCustom _, _ -> invalid_arg "Matcher: custom variable not abstracted"
  | _ -> Seq.empty

(* Lists: each operand takes one contiguous piece. *)
and m_list key ps arr s =
  let n = Array.length arr in
  let fixed = List.map (fixed_len s) ps in
  let total = List.fold_left (fun a f -> a + Option.value f ~default:0) 0 fixed in
  let free = List.length (List.filter Option.is_none fixed) in
  let r = n - total in
  if r < 0 then Seq.empty
  else
    let* comp = compositions r free in
    let rec go ps fixed comp pos s =
      match (ps, fixed) with
      | [], _ -> guard (pos = n) s
      | p :: ps', f :: fixed' ->
          let len, comp' =
            match f with Some l -> (l, comp) | None -> (List.hd comp, List.tl comp)
          in
          let piece = Obj.List (Array.to_list (Array.sub arr pos len)) in
          let* s' = m key p piece s in
          go ps' fixed' comp' (pos + len) s'
      | _ -> assert false
    in
    go ps fixed comp 0 s

(* Numbers: a number n is a list of n identical items, so . is +. *)
and m_num key ps v s =
  let fixed = List.map (fixed_num s) ps in
  let total = List.fold_left (fun a f -> Z.add a (Option.value f ~default:Z.zero)) Z.zero fixed in
  let free = List.length (List.filter Option.is_none fixed) in
  let r = Z.sub v total in
  if Z.sign r < 0 then Seq.empty
  else
    let* comp = zcompositions r free in
    let rec go ps fixed comp s =
      match (ps, fixed) with
      | [], _ -> Seq.return s
      | p :: ps', f :: fixed' ->
          let x, comp' =
            match f with Some x -> (x, comp) | None -> (List.hd comp, List.tl comp)
          in
          let* s' = m key p (Obj.Num x) s in
          go ps' fixed' comp' s'
      | _ -> assert false
    in
    go ps fixed comp s

(* Sets: singleton operands pick elements (the Pick rules); the remaining
   operands share what is left. *)
and m_set key op ps w s =
  let singles = List.filter_map (function PSet1 q -> Some q | _ -> None) ps in
  let rests = List.filter (function PSet1 _ | PEmpty -> false | _ -> true) ps in
  match op with
  | Disj ->
      let rec pick i qs set s =
        match qs with
        | [] -> share_disjoint key rests set s
        | q :: qs' ->
            let* e = candidates (Hashtbl.hash (key, i)) set in
            let* s' = m key q e s in
            pick (i + 1) qs' (Obj.remove e set) s'
      in
      pick 0 singles w s
  | Cat ->
      let rec pick i qs covered s =
        match qs with
        | [] -> share_union key rests w covered s
        | q :: qs' ->
            let* e = candidates (Hashtbl.hash (key, i)) w in
            let* s' = m key q e s in
            let covered = if List.exists (Obj.equal e) covered then covered else e :: covered in
            pick (i + 1) qs' covered s'
      in
      pick 0 singles [] s

(* \. : every remaining element goes to exactly one rest operand. *)
and share_disjoint key rests set s =
  match rests with
  | [] -> guard (Obj.is_empty set) s
  | [ r ] -> m key r set s
  | _ ->
      let elems = Obj.elements set in
      let idx = List.init (List.length rests) Fun.id in
      let* asg = assignments elems idx in
      let part j = Obj.set_of_list (List.filter_map (fun (e, c) -> if c = j then Some e else None) asg) in
      match_all key rests part s

(* . : uncovered elements go to a non-empty set of rest operands, covered
   elements to any set of them. *)
and share_union key rests set covered s =
  match rests with
  | [] -> guard (Z.equal (Obj.size set) (Z.of_int (List.length covered))) s
  | [ r ] ->
      let uncovered = List.fold_left (fun acc e -> Obj.remove e acc) set covered in
      let* extra = subsets covered in
      m key r (Obj.union uncovered (Obj.set_of_list extra)) s
  | _ ->
      let elems = Obj.elements set in
      let k = List.length rests in
      let masks lo = List.init ((1 lsl k) - lo) (fun i -> i + lo) in
      let rec go = function
        | [] -> Seq.return []
        | e :: es ->
            let choices = if List.exists (Obj.equal e) covered then masks 0 else masks 1 in
            let* c = List.to_seq choices in
            let* rest = go es in
            Seq.return ((e, c) :: rest)
      in
      let* asg = go elems in
      let part j =
        Obj.set_of_list (List.filter_map (fun (e, c) -> if c land (1 lsl j) <> 0 then Some e else None) asg)
      in
      match_all key rests part s

and match_all key ps part s =
  let rec go j ps s =
    match ps with
    | [] -> Seq.return s
    | p :: ps' ->
        let* s' = m key p (part j) s in
        go (j + 1) ps' s'
  in
  go 0 ps s

let match_pat = m
