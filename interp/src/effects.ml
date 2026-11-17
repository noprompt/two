(* Effect inference (two --effects).

   The effect of a word is a set of entries <In Out>: In describes inputs
   the word can accept and Out what it gives back for them. Both sides are
   patterns that share variables, so `<[?/a ?/b] [?/b ?/a]>` says the word
   swaps a pair. Nothing is declared; effects are traced from the code:
   objects come only from constants, from parts of the input bound by `set`,
   and from native words, so following `get` and `set` is enough.

   The analysis is an abstract interpretation. A state holds symbolic terms
   for the word's input and the current object, built from variables; each
   variable has a shape (which kinds it can be, and for numbers a range).
   `set p` unifies p into the current term, refining the input as it goes,
   `get p` builds a new term, `|` and `;` take both sides, and a call
   applies the callee's entries. Recursion is a fixpoint over all words;
   terms are truncated and similar entries generalized so it terminates.
   The result over-approximates: every real answer is covered by an entry,
   but an entry can cover objects the word never gives. *)
open Syntax
module IMap = Map.Make (Int)
module SMap = Map.Make (String)
module SSet = Set.Make (String)

(* ---------- shapes ---------- *)

type syms = NoSym | Syms of SSet.t | AnySym

type shape = {
  num : (Z.t * Z.t) option;
  str : bool;
  list : bool;
  set : bool;
  entry : bool;
  sym : syms;
  handle : bool;
  vec : bool;
  flt : bool;
  byt : bool;
  member : string list;    (* declared sets it is known to belong to (set in(^s)) *)
  chars : (Z.t * Z.t) option;  (* for a string: the range of its code points (None: only "") *)
  elem : shape option;     (* for a list: the shape of its elements (None: any) *)
}

let full = (Build.default_lo, Build.default_hi)
let all_chars = Some (Z.zero, Z.of_int 0x10FFFF)

let top =
  { num = Some full; str = true; list = true; set = true; entry = true; sym = AnySym; handle = true; vec = true; flt = true; byt = true; member = []; chars = all_chars; elem = None }

let none =
  { num = None; str = false; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; member = []; chars = all_chars; elem = None }
let only_num lo hi = { none with num = Some (lo, hi) }
let any_num = only_num (fst full) (snd full)
let code_point = only_num Z.zero (Z.of_int 0x10FFFF)
let is_none s = s.num = None && (not s.str) && (not s.list) && (not s.set) && (not s.entry) && s.sym = NoSym && (not s.handle) && (not s.vec) && (not s.flt) && not s.byt

let max_elem_depth = 3

let rec cap d s =
  if d >= max_elem_depth then { s with elem = None }
  else { s with elem = Option.map (cap (d + 1)) s.elem }

let rec meet a b =
  {
    chars =
      (match (a.chars, b.chars) with
      | Some (l1, h1), Some (l2, h2) when Z.leq (Z.max l1 l2) (Z.min h1 h2) -> Some (Z.max l1 l2, Z.min h1 h2)
      | _ -> None);
    elem = (match (a.elem, b.elem) with None, x | x, None -> x | Some x, Some y -> Some (meet x y));
    num =
      (match (a.num, b.num) with
      | Some (l1, h1), Some (l2, h2) ->
          let l = Z.max l1 l2 and h = Z.min h1 h2 in
          if Z.leq l h then Some (l, h) else None
      | _ -> None);
    str = a.str && b.str;
    list = a.list && b.list;
    set = a.set && b.set;
    entry = a.entry && b.entry;
    sym =
      (match (a.sym, b.sym) with
      | NoSym, _ | _, NoSym -> NoSym
      | AnySym, x | x, AnySym -> x
      | Syms x, Syms y ->
          let z = SSet.inter x y in
          if SSet.is_empty z then NoSym else Syms z);
    handle = a.handle && b.handle;
    vec = a.vec && b.vec;
    flt = a.flt && b.flt;
    byt = a.byt && b.byt;
    member = List.sort_uniq compare (a.member @ b.member);
  }

let rec join a b =
  {
    chars =
      (if not a.str then b.chars
       else if not b.str then a.chars
       else
         match (a.chars, b.chars) with
         | None, x | x, None -> x
         | Some (l1, h1), Some (l2, h2) -> Some (Z.min l1 l2, Z.max h1 h2));
    elem =
      (if not a.list then b.elem
       else if not b.list then a.elem
       else match (a.elem, b.elem) with Some x, Some y -> Some (join x y) | _ -> None);
    num =
      (match (a.num, b.num) with
      | Some (l1, h1), Some (l2, h2) -> Some (Z.min l1 l2, Z.max h1 h2)
      | x, None | None, x -> x);
    str = a.str || b.str;
    list = a.list || b.list;
    set = a.set || b.set;
    entry = a.entry || b.entry;
    sym =
      (match (a.sym, b.sym) with
      | NoSym, x | x, NoSym -> x
      | AnySym, _ | _, AnySym -> AnySym
      | Syms x, Syms y ->
          let z = SSet.union x y in
          if SSet.cardinal z > 8 then AnySym else Syms z);
    handle = a.handle || b.handle;
    vec = a.vec || b.vec;
    flt = a.flt || b.flt;
    byt = a.byt || b.byt;
    member = List.filter (fun m -> List.mem m b.member) a.member;
  }

(* Widening with thresholds: a range that grows jumps to the next standard
   width, so a fixpoint climbs a short ladder instead of one number at a
   time. *)
let ladder =
  List.map
    (fun (signed, bits) -> (width_lo { signed; bits }, width_hi { signed; bits }))
    [ (false, 1); (false, 8); (false, 21); (false, 32); (false, 64); (true, 8); (true, 32); (true, 64) ]
  @ [ full ]

let widen a b =
  let j = cap 0 (join a b) in
  match (a.num, b.num, j.num) with
  | Some x, Some y, Some (l, u) when x <> y ->
      let fits (l', u') = Z.leq l' l && Z.leq u u' in
      { j with num = (match List.find_opt fits ladder with Some r -> Some r | None -> Some (l, u)) }
  | _ -> j

(* ---------- terms ---------- *)

type kind = KStr | KList

type term =
  | V of int
  | Num of Z.t
  | Sym of string
  | Seq of kind * seg list       (* a string (atoms are code points) or a list *)
  | Entry of term * term
  | SetLit of term list          (* a set with these elements, which may coincide *)
  | Vt of term list              (* a vector with these components *)
  | Op of op * term list         (* Add, Mul, Max or Min, not all constant *)

and seg = A of term | S of int   (* one atom, or a variable for a run of atoms *)

type cell = Free of shape | Link of term
type heap = cell IMap.t
type st = { heap : heap; cur : term; inp : term; env : term SMap.t }

let counter = ref 0
let new_var h s = incr counter; (IMap.add !counter (Free s) h, V !counter)
let kind_shape = function KStr -> { none with str = true } | KList -> { none with list = true }
let atom_shape = function KStr -> code_point | KList -> top

let rec resolve h t =
  match t with V i -> (match IMap.find_opt i h with Some (Link t') -> resolve h t' | _ -> t) | _ -> t

let rec flat h ss =
  List.concat_map
    (function
      | A a -> [ A a ]
      | S v -> (
          match resolve h (V v) with V j -> [ S j ] | Seq (_, ss') -> flat h ss' | _ -> [ S v ]))
    ss

let combine o zs =
  match (o, zs) with
  | _, [] -> None
  | Add, _ -> Some (List.fold_left Z.add Z.zero zs)
  | Mul, _ -> Some (List.fold_left Z.mul Z.one zs)
  | Max, z :: r -> Some (List.fold_left Z.max z r)
  | Min, z :: r -> Some (List.fold_left Z.min z r)
  | _ -> None

let rec norm h t =
  match resolve h t with
  | Op (o, ts) -> (
      let ts = List.concat_map (fun t -> match norm h t with Op (o', us) when o' = o -> us | u -> [ u ]) ts in
      let consts, rest = List.partition (function Num _ -> true | _ -> false) ts in
      let c = combine o (List.map (function Num z -> z | _ -> Z.zero) consts) in
      let unit = match (o, c) with (Add, Some z) -> Z.equal z Z.zero | (Mul, Some z) -> Z.equal z Z.one | _ -> false in
      match (rest, c) with
      | [], Some z -> Num z
      | [ x ], None -> x
      | [ x ], Some _ when unit -> x
      | _, Some z when not unit -> Op (o, rest @ [ Num z ])
      | _ -> Op (o, rest))
  | Seq (k, ss) -> ( match flat h ss with [ S v ] -> V v | ss -> Seq (k, ss))
  | t -> t

let clamp (l, h) =
  let l = Z.max l (fst full) and h = Z.min h (snd full) in
  if Z.leq l h then Some (l, h) else None

let rec interval h t =
  match norm h t with
  | Num z -> Some (z, z)
  | V i -> ( match IMap.find_opt i h with Some (Free s) -> s.num | _ -> None)
  | Op (o, ts) -> (
      let is = List.map (interval h) ts in
      if List.mem None is then None
      else
        let is = List.map Option.get is in
        let lo = List.map fst is and hi = List.map snd is in
        let fold f = function [] -> Z.zero | x :: r -> List.fold_left f x r in
        match o with
        | Add -> clamp (fold Z.add lo, fold Z.add hi)
        | Max -> Some (fold Z.max lo, fold Z.max hi)
        | Min -> Some (fold Z.min lo, fold Z.min hi)
        | Mul ->
            List.fold_left
              (fun acc (l, u) ->
                match acc with
                | None -> None
                | Some (a, b) ->
                    let cs = [ Z.mul a l; Z.mul a u; Z.mul b l; Z.mul b u ] in
                    clamp (fold Z.min cs, fold Z.max cs))
              (Some (Z.one, Z.one)) is
        | _ -> Some full)
  | _ -> None

let rec shape_of h t =
  match norm h t with
  | V i -> ( match IMap.find_opt i h with Some (Free s) -> s | _ -> top)
  | (Num _ | Op _) as t -> ( match interval h t with Some (l, u) -> only_num l u | None -> none)
  | Sym s -> { none with sym = Syms (SSet.singleton s) }
  | Seq (KStr, ss) ->
      (* the code points of the atoms and of the runs *)
      let chars =
        List.fold_left
          (fun acc sg ->
            let r =
              match sg with
              | A a -> ( match interval h a with Some r -> Some r | None -> all_chars)
              | S v -> (shape_of h (V v)).chars
            in
            match (acc, r) with
            | None, x | x, None -> x
            | Some (l1, u1), Some (l2, u2) -> Some (Z.min l1 l2, Z.max u1 u2))
          None (flat h ss)
      in
      { none with str = true; chars }
  | Seq (KList, ss) ->
      let elem =
        List.fold_left
          (fun acc sg ->
            match (acc, sg) with
            | None, _ -> None
            | Some e, A a -> Some (join e (shape_of h a))
            | Some e, S v -> ( match (shape_of h (V v)).elem with Some e' -> Some (join e e') | None -> None))
          (Some none) (flat h ss)
      in
      cap 0 { none with list = true; elem }
  | Entry _ -> { none with entry = true }
  | SetLit _ -> { none with set = true }
  | Vt _ -> { none with vec = true }

let rec occurs h i t =
  match norm h t with
  | V j -> i = j
  | Num _ | Sym _ -> false
  | Seq (_, ss) -> List.exists (function A a -> occurs h i a | S v -> v = i) ss
  | Entry (a, b) -> occurs h i a || occurs h i b
  | SetLit ts | Vt ts | Op (_, ts) -> List.exists (occurs h i) ts

let ( >>= ) o f = match o with None -> None | Some x -> f x

(* Narrow a term to a shape. A variable's shape is met with it (a single
   number or symbol becomes that constant); sums and maxima pass the bound
   on to their variables; other terms are only checked. *)
let rec refine h t s =
  match norm h t with
  | V i ->
      let s' = meet (shape_of h (V i)) s in
      if is_none s' then None
      else
        let single =
          match s' with
          | { num = Some (l, u); str = false; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ }
            when Z.equal l u -> Some (Num l)
          | { num = None; str = false; list = false; set = false; entry = false; sym = Syms x; handle = false; vec = false; flt = false; byt = false; _ }
            when SSet.cardinal x = 1 -> Some (Sym (SSet.choose x))
          | _ -> None
        in
        Some (IMap.add i (match single with Some c -> Link c | None -> Free s') h)
  | Op (o, ts) as t -> (
      match (s.num, interval h t) with
      | None, _ | _, None -> None
      | Some (l, u), Some (l', u') when Z.gt l u' || Z.gt l' u -> None
      | Some (l, u), _ -> (
          let consts, vars = List.partition (function Num _ -> true | _ -> false) ts in
          let c = List.fold_left (fun a -> function Num z -> Z.add a z | _ -> a) Z.zero consts in
          match (o, vars) with
          | Add, [ x ] -> refine h x (only_num (Z.sub l c) (Z.sub u c))
          | Max, _ ->
              List.fold_left (fun h x -> h >>= fun h -> refine h x (only_num (fst full) u)) (Some h) vars
          | Min, _ ->
              List.fold_left (fun h x -> h >>= fun h -> refine h x (only_num l (snd full))) (Some h) vars
          | _ -> Some h))
  | Seq (k, ss) ->
      if not ((k = KStr && s.str) || (k = KList && s.list)) then None
      else
        List.fold_left
          (fun h sg ->
            h >>= fun h ->
            match (sg, k) with
            | A a, KStr -> ( match s.chars with Some (l, u) -> refine h a (only_num l u) | None -> None)
            | A a, KList -> ( match s.elem with Some e -> refine h a e | None -> Some h)
            | S v, _ -> refine h (V v) { (kind_shape k) with chars = s.chars; elem = s.elem })
          (Some h) (flat h ss)
  | t -> if is_none (meet (shape_of h t) s) then None else Some h

let rec unify h a b =
  let a = norm h a and b = norm h b in
  match (a, b) with
  | V i, V j when i = j -> Some h
  | V i, V j -> refine h (V j) (shape_of h (V i)) >>= fun h -> Some (IMap.add i (Link (V j)) h)
  | V i, Op (((Max | Min) as o), ts) | Op (((Max | Min) as o), ts), V i when List.mem (V i) ts -> (
      (* x = max(x, ...) means x is at least the others; min, at most *)
      let others = List.filter (fun t -> t <> V i) ts in
      match others with
      | [] -> Some h
      | _ -> (
          match interval h (Op (o, others)) with
          | Some (l, u) -> refine h (V i) (if o = Max then only_num l (snd full) else only_num (fst full) u)
          | None -> None))
  | V i, (Op (_, ts) as o) | (Op (_, ts) as o), V i
    when List.length (List.filter (function Num _ -> false | _ -> true) ts) > 1 ->
      (* a sum of several unknowns says little about x: keep only its range *)
      ( match interval h o with Some (l, u) -> refine h (V i) (only_num l u) | None -> None )
  | V i, t | t, V i ->
      if occurs h i t then Some h
      else refine h t (shape_of h (V i)) >>= fun h -> Some (IMap.add i (Link t) h)
  | Num x, Num y -> if Z.equal x y then Some h else None
  | Sym x, Sym y -> if x = y then Some h else None
  | Entry (k1, v1), Entry (k2, v2) -> unify h k1 k2 >>= fun h -> unify h v1 v2
  | SetLit [], SetLit (_ :: _) | SetLit (_ :: _), SetLit [] -> None
  | SetLit _, SetLit _ -> Some h
  | Vt xs, Vt ys ->
      if List.length xs <> List.length ys then None
      else List.fold_left2 (fun h x y -> h >>= fun h -> unify h x y) (Some h) xs ys
  | Seq (k1, s1), Seq (k2, s2) -> if k1 <> k2 then None else unify_segs h k1 s1 s2
  | Num z, (Op _ as o) | (Op _ as o), Num z -> refine h o (only_num z z)
  | Op _, Op _ -> ( match interval h b with Some (l, u) -> refine h a (only_num l u) | None -> Some h)
  | _ -> None

and unify_segs h k s1 s2 =
  let empty h ss =
    List.fold_left
      (fun h sg -> h >>= fun h -> match sg with A _ -> None | S v -> unify h (V v) (Seq (k, [])))
      (Some h) ss
  in
  let rec go h s1 s2 =
    let s1 = flat h s1 and s2 = flat h s2 in
    match (s1, s2) with
    | A a :: r1, A b :: r2 -> unify h a b >>= fun h -> go h r1 r2
    | [], [] -> Some h
    | [], r | r, [] -> empty h r
    | _ -> (
        match (List.rev s1, List.rev s2) with
        | A a :: r1, A b :: r2 -> unify h a b >>= fun h -> go h (List.rev r1) (List.rev r2)
        | _ -> (
            match (s1, s2) with
            | [ S v ], r | r, [ S v ] ->
                let t = Seq (k, r) in
                if occurs h v t then Some h else Some (IMap.add v (Link t) h)
            | _ -> Some h (* both sides have unknown runs: approximate *)))
  in
  go h s1 s2

(* ---------- states ---------- *)

let max_states = 24
let with_heap st h = { st with heap = h }
let unify_st st a b = match unify st.heap a b with Some h -> [ with_heap st h ] | None -> []
let refine_st st t s = match refine st.heap t s with Some h -> [ with_heap st h ] | None -> []
let fresh_st st s = let h, v = new_var st.heap s in (with_heap st h, v)
let bind f sts = List.concat_map f sts

let lenient = ref false

(* in(S) where S is a set of single characters: one character, whose code
   point lies in this range *)
let char_range = function
  | PSetRef r -> (
      match (try Build.set_value (set_key r) with _ -> None) with
      | Some (Obj.Chars ivs) when Array.length ivs > 0 ->
          Some (Z.of_int (fst ivs.(0)), Z.of_int (snd ivs.(Array.length ivs - 1)))
      | Some (Obj.Set xs) when Array.length xs > 0 && Array.for_all (fun x -> Obj.code_of x <> None) xs ->
          let cs = Array.map (fun x -> Option.get (Obj.code_of x)) xs in
          Some (Z.of_int (Array.fold_left min max_int cs), Z.of_int (Array.fold_left max 0 cs))
      | _ -> None)
  | q -> (
      let rec singles = function
        | PSet1 (PStr [| c |]) -> Some [ c ]
        | POp (Cat, qs) ->
            List.fold_left (fun acc q -> match (acc, singles q) with Some a, Some b -> Some (a @ b) | _ -> None) (Some []) qs
        | _ -> None
      in
      match singles q with
      | Some (_ :: _ as cs) -> Some (Z.of_int (List.fold_left min max_int cs), Z.of_int (List.fold_left max 0 cs))
      | _ -> None)

let rec pkind = function
  | PFlt _ | PFWidth _ -> Some `Flt
  | PBytes _ | PByte _ | PPack _ -> Some `Byt
  | PSized (_, q) -> pkind q
  | PVec _ -> Some `Vec
  | PIn q when char_range q <> None -> Some `Str
  | PNum _ | PWidth _ | POp ((Add | Mul | Max | Min), _) -> Some `Num
  | PStr _ | PChar _ -> Some `Str
  | PNil | PList1 _ -> Some `List
  | PEmpty | PSet1 _ | PType _ -> Some `Set
  | POp ((Cat | Disj), ps) -> List.find_map pkind ps
  | _ -> None

let tkind h t =
  match norm h t with
  | Seq (KStr, _) -> Some `Str
  | Seq (KList, _) -> Some `List
  | Num _ | Op _ -> Some `Num
  | SetLit _ -> Some `Set
  | Vt _ -> Some `Vec
  | V _ as v -> (
      match shape_of h v with
      | { str = true; list = false; set = false; num = None; vec = false; flt = false; byt = false; _ } -> Some `Str
      | { str = false; list = true; set = false; num = None; vec = false; flt = false; byt = false; _ } -> Some `List
      | { str = false; list = false; set = true; num = None; vec = false; flt = false; byt = false; _ } -> Some `Set
      | { str = false; list = false; set = false; num = Some _; vec = false; flt = false; byt = false; _ } -> Some `Num
      | _ -> None)
  | _ -> None

let var_name x = "?" ^ x
let custom_name k x = "@" ^ kind_key k ^ "/" ^ x

(* get: the terms a pattern can build. *)
let rec build p st : (term * st) list =
  match p with
  | PVar x -> (
      match SMap.find_opt (var_name x) st.env with
      | Some t -> [ (t, st) ]
      | None when !lenient ->
          (* analysing a ( ) word on its own: the caller may have bound x *)
          let st, v = fresh_st st top in
          [ (v, { st with env = SMap.add (var_name x) v st.env }) ]
      | None -> [])
  | PCustom _ ->
      (* reading runs the kind's get rule, which is not modelled: any object *)
      let st, v = fresh_st st top in [ (v, st) ]
  | PNum z -> [ (Num z, st) ]
  | PSym r -> [ (Sym (sym_key r), st) ]
  | PStr a -> [ (Seq (KStr, Array.to_list (Array.map (fun c -> A (Num (Z.of_int c))) a)), st) ]
  | PChar q -> bind (fun (t, st) -> List.map (fun st -> (Seq (KStr, [ A t ]), st)) (refine_st st t code_point)) (build q st)
  | PNil -> [ (Seq (KList, []), st) ]
  | PList1 q -> List.map (fun (t, st) -> (Seq (KList, [ A t ]), st)) (build q st)
  | PEmpty -> [ (SetLit [], st) ]
  | PSet1 q -> List.map (fun (t, st) -> (SetLit [ t ], st)) (build q st)
  | PEntry (a, b) ->
      bind (fun (ta, st) -> List.map (fun (tb, st) -> (Entry (ta, tb), st)) (build b st)) (build a st)
  | PType _ | PLang _ | PSetRef _ | PFType _ -> let st, v = fresh_st st { none with set = true } in [ (v, st) ]
  | PFlt _ -> let st, v = fresh_st st { none with flt = true } in [ (v, st) ]
  | PFWidth (q, _) -> build q st
  | PBytes _ -> let st, v = fresh_st st { none with byt = true } in [ (v, st) ]
  | PByte q | PPack (_, q) ->
      (* the value is built for its constraints; the bytes are not tracked *)
      List.map (fun (_, st) -> let st, v = fresh_st st { none with byt = true } in (v, st)) (build q st)
  | PSized (n, q) -> bind (fun (_, st) -> build q st) (build n st)
  | PVec ps ->
      let rec all ps st =
        match ps with
        | [] -> [ ([], st) ]
        | q :: rest -> bind (fun (t, st) -> List.map (fun (ts, st) -> (t :: ts, st)) (all rest st)) (build q st)
      in
      List.map (fun (ts, st) -> (Vt ts, st)) (all ps st)
  | PRep _ -> []
  | PWidth (q, w) ->
      bind (fun (t, st) -> List.map (fun st -> (t, st)) (refine_st st t (only_num (width_lo w) (width_hi w)))) (build q st)
  | PIn s ->
      bind
        (fun (t, st) ->
          match norm st.heap t with
          | SetLit es -> List.map (fun e -> (e, st)) es
          | _ -> let st, v = fresh_st st top in [ (v, st) ])
        (build s st)
  | POp (op, ps) ->
      let rec all ps st =
        match ps with
        | [] -> [ ([], st) ]
        | q :: rest -> bind (fun (t, st) -> List.map (fun (ts, st) -> (t :: ts, st)) (all rest st)) (build q st)
      in
      bind (fun (ts, st) -> combine_terms op (pkind p) ts st) (all ps st)

and combine_terms op pk ts st =
  match op with
  | Add | Mul | Max | Min ->
      let sts = List.fold_left (fun sts t -> bind (fun st -> refine_st st t any_num) sts) [ st ] ts in
      let numeric = List.map (fun st -> (norm st.heap (Op (op, ts)), st)) sts in
      (* + and * of vectors give a vector: component by component when the
         vectors are known terms, otherwise some vector *)
      let vts = List.map (fun t -> match norm st.heap t with Vt cs -> Some cs | _ -> None) ts in
      let vector =
        match (op, List.filter_map Fun.id vts) with
        | Add, (cs :: _ as all) when List.for_all Option.is_some vts && List.for_all (fun c -> List.length c = List.length cs) all ->
            let comps = List.init (List.length cs) (fun j -> Op (Add, List.map (fun c -> List.nth c j) all)) in
            let rec go comps st =
              match comps with
              | [] -> [ ([], st) ]
              | c :: rest -> bind (fun (t, st) -> List.map (fun (r, st) -> (t :: r, st)) (go rest st)) (combine_terms Add None (match c with Op (_, xs) -> xs | x -> [ x ]) st)
            in
            List.map (fun (r, st) -> (Vt r, st)) (go comps st)
        | Mul, [ cs ] when List.length (List.filter Option.is_some vts) = 1 ->
            let scalars = List.filteri (fun i _ -> List.nth vts i = None) ts in
            let rec go comps st =
              match comps with
              | [] -> [ ([], st) ]
              | c :: rest -> bind (fun (t, st) -> List.map (fun (r, st) -> (t :: r, st)) (go rest st)) (combine_terms Mul None (scalars @ [ c ]) st)
            in
            List.map (fun (r, st) -> (Vt r, st)) (go cs st)
        | _ ->
            if (op = Add || op = Mul) && List.exists (fun t -> (shape_of st.heap t).vec) ts then
              let st, v = fresh_st st { none with vec = true } in [ (v, st) ]
            else []
      in
      (* floats: the result is some float *)
      let floaty =
        if List.for_all (fun t -> (shape_of st.heap t).flt) ts then
          let sts = List.fold_left (fun sts t -> bind (fun st -> refine_st st t { none with flt = true }) sts) [ st ] ts in
          List.map (fun st -> let st, v = fresh_st st { none with flt = true } in (v, st)) sts
        else []
      in
      numeric @ vector @ floaty
  | Cat | Disj -> (
      let k = match pk with Some k -> Some k | None -> List.find_map (tkind st.heap) ts in
      match k with
      | Some ((`Str | `List) as k) ->
          let k = if k = `Str then KStr else KList in
          let rec segs st = function
            | [] -> [ ([], st) ]
            | t :: rest -> (
                match norm st.heap t with
                | Seq (k', ss) when k' = k -> List.map (fun (r, st) -> (ss @ r, st)) (segs st rest)
                | V i ->
                    bind (fun st -> List.map (fun (r, st) -> (S i :: r, st)) (segs st rest)) (refine_st st (V i) (kind_shape k))
                | _ -> [])
          in
          List.map (fun (ss, st) -> (norm st.heap (Seq (k, ss)), st)) (segs st ts)
      | Some `Num -> combine_terms Add None ts st
      | Some `Vec | Some `Flt -> combine_terms Add None ts st
      | Some `Byt -> let st, v = fresh_st st { none with byt = true } in [ (v, st) ]
      | Some `Set ->
          let lits = List.map (fun t -> match norm st.heap t with SetLit es -> Some es | _ -> None) ts in
          if List.mem None lits then let st, v = fresh_st st { none with set = true } in [ (v, st) ]
          else [ (SetLit (List.concat_map Option.get lits), st) ]
      | None -> let st, v = fresh_st st top in [ (v, st) ])

(* set: the states in which p matches the term t. *)
and am p t st : st list =
  match p with
  | PVar x -> (
      match SMap.find_opt (var_name x) st.env with
      | Some u -> unify_st st u t
      | None -> [ { st with env = SMap.add (var_name x) t st.env } ])
  | PCustom _ -> [ st ] (* writing runs the kind's set rule: no constraint *)
  | PNum z -> unify_st st (Num z) t
  | PSym r -> unify_st st (Sym (sym_key r)) t
  | PType _ | PLang _ | PSetRef _ | PFType _ -> refine_st st t { none with set = true }
  | PFlt _ -> refine_st st t { none with flt = true }
  | PFWidth (q, _) -> am q t st
  | PBytes _ -> refine_st st t { none with byt = true }
  | PByte q | PPack (_, q) ->
      (* some bytes; what they decode to is some object *)
      bind (fun st -> let st, v = fresh_st st top in am q v st) (refine_st st t { none with byt = true })
  | PSized (n, q) -> bind (fun st -> am q t st) (let st, k = fresh_st st (only_num Z.zero Build.default_hi) in am n k st)
  | PVec ps -> (
      let each st cs = List.fold_left2 (fun sts q c -> bind (am q c) sts) [ st ] ps cs in
      match norm st.heap t with
      | Vt cs -> if List.length cs = List.length ps then each st cs else []
      | V _ as v ->
          bind
            (fun st ->
              let st, cs = List.fold_left (fun (st, cs) _ -> let st, c = fresh_st st top in (st, cs @ [ c ])) (st, []) ps in
              bind (fun st -> each st cs) (unify_st st v (Vt cs)))
            (refine_st st v { none with vec = true })
      | _ -> [])
  | PRep (q, lo, hi) ->
      (* each piece is a string or list like the whole; the counts are numbers *)
      bind
        (fun st ->
          let piece = meet (shape_of st.heap t) { none with str = true; list = true; set = true; chars = all_chars } in
          let st, v = fresh_st st piece in
          let st, n1 = fresh_st st (only_num Z.zero Build.default_hi) in
          let st, n2 = fresh_st st (only_num Z.zero Build.default_hi) in
          bind (fun st -> bind (am hi n2) (am lo n1 st)) (am q v st))
        (refine_st st t { none with str = true; list = true; set = true; chars = all_chars })
  | PWidth (q, w) -> bind (am q t) (refine_st st t (only_num (width_lo w) (width_hi w)))
  | PEntry (kp, vp) -> (
      match norm st.heap t with
      | Entry (a, b) -> bind (am vp b) (am kp a st)
      | V _ as v ->
          bind
            (fun st ->
              let st, a = fresh_st st top in
              let st, b = fresh_st st top in
              bind (fun st -> bind (am vp b) (am kp a st)) (unify_st st v (Entry (a, b))))
            (refine_st st v { none with entry = true })
      | _ -> [])
  | PIn (PSetRef r) when char_range (PSetRef r) = None && Obj.builtin_set (set_key r) = None ->
      (* a declared set: remember that the object belongs to it *)
      refine_st st t { top with member = [ set_key r ] }
  | PIn s when char_range s <> None ->
      (* a character from a known set: a string whose code points lie in its range *)
      let lo, hi = Option.get (char_range s) in
      refine_st st t { none with str = true; chars = Some (lo, hi) }
  | PIn s -> (
      match build s st with
      | [] -> [ st ] (* the set is bound later in the pattern: the check waits; no constraint *)
      | sets ->
          bind
            (fun (set, st) ->
              match norm st.heap set with SetLit es -> bind (fun e -> unify_st st e t) es | _ -> [ st ])
            sets)
  | PEmpty -> unify_st st (SetLit []) t
  | PSet1 _ -> am_set Disj [ p ] t st
  | PNil | PList1 _ -> am_seq KList [ p ] t st
  | PStr _ | PChar _ -> am_seq KStr [ p ] t st
  | POp (((Add | Mul | Max | Min) as o), ps) -> am_num o ps t st @ vec_alt o p t st @ flt_alt p t st
  | POp (((Cat | Disj) as o), ps) -> (
      let k = match pkind p with Some k -> Some k | None -> tkind st.heap t in
      match k with
      | Some `Str -> am_seq KStr ps t st
      | Some `List -> am_seq KList ps t st
      | Some `Num -> am_num Add ps t st @ vec_alt Add p t st @ flt_alt p t st
      | Some `Vec -> vec_alt Add p t st
      | Some `Flt -> flt_alt p t st @ vec_alt Add p t st
      | Some `Byt ->
          (* bytes: each part is some bytes *)
          bind
            (fun st -> List.fold_left (fun sts q -> bind (fun st -> let st, v = fresh_st st { none with byt = true } in am q v st) sts) [ st ] ps)
            (refine_st st t { none with byt = true })
      | Some `Set -> am_set o ps t st
      | None ->
          (* unknown kind: each part is some object *)
          List.fold_left (fun sts q -> bind (fun st -> let st, v = fresh_st st top in am q v st) sts) [ st ] ps)

(* + . * against something that may be a vector: the object is a vector,
   and every variable the pattern binds is some object (coarse, but sound) *)
and vec_alt o p t st =
  if o = Max || o = Min || not (shape_of st.heap t).vec then []
  else
    let rec vars = function
      | PVar x -> [ x ]
      | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> vars q
      | PSized (a, b) -> vars a @ vars b
      | PEntry (a, b) -> vars a @ vars b
      | PVec qs | POp (_, qs) -> List.concat_map vars qs
      | _ -> []
    in
    List.map
      (fun st ->
        List.fold_left
          (fun st x ->
            if SMap.mem (var_name x) st.env then st
            else let st, v = fresh_st st top in { st with env = SMap.add (var_name x) v st.env })
          st (vars p))
      (refine_st st t { none with vec = true })

(* arithmetic against something that may be a float: the object is a float,
   and every variable the pattern binds is some object *)
and flt_alt p t st =
  (* an integer constant or width in the arithmetic rules floats out *)
  let rec has_int = function
    | PNum _ | PWidth _ -> true
    | PFWidth (q, _) -> has_int q
    | POp (_, qs) -> List.exists has_int qs
    | _ -> false
  in
  if has_int p || not (shape_of st.heap t).flt then []
  else
    let rec vars = function
      | PVar x -> [ x ]
      | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> vars q
      | PSized (a, b) -> vars a @ vars b
      | PEntry (a, b) -> vars a @ vars b
      | PVec qs | POp (_, qs) -> List.concat_map vars qs
      | _ -> []
    in
    List.map
      (fun st ->
        List.fold_left
          (fun st x ->
            if SMap.mem (var_name x) st.env then st
            else let st, v = fresh_st st top in { st with env = SMap.add (var_name x) v st.env })
          st (vars p))
      (refine_st st t { none with flt = true })

and am_num o ps t st =
  let sts = refine_st st t any_num in
  bind
    (fun st ->
      (* parts that can be built are known; the others get fresh variables *)
      let rec parts ps st =
        match ps with
        | [] -> [ ([], [], st) ]
        | q :: rest -> (
            match build q st with
            | [ (u, st') ] -> List.map (fun (ts, fs, st) -> (u :: ts, fs, st)) (parts rest st')
            | _ ->
                let lo, hi = Build.discover q in
                let st, d = fresh_st st (only_num lo hi) in
                List.map (fun (ts, fs, st) -> (d :: ts, (q, d) :: fs, st)) (parts rest st))
      in
      bind
        (fun (ts, fs, st) ->
          List.fold_left (fun sts (q, d) -> bind (am q d) sts) (unify_st st t (Op (o, ts))) fs)
        (parts ps st))
    sts

and am_set o ps t st =
  let rec pieces = function
    | PSet1 q -> [ `One q ]
    | PEmpty -> []
    | POp ((Cat | Disj), qs) -> List.concat_map pieces qs
    | q -> [ `Flex q ]
  in
  let pcs = List.concat_map pieces ps in
  let ones = List.filter_map (function `One q -> Some q | _ -> None) pcs in
  let flex = List.filter_map (function `Flex q -> Some q | _ -> None) pcs in
  match norm st.heap t with
  | SetLit es ->
      (* each singleton takes an element; the rest go to the other parts *)
      let rec pick ones es st =
        match ones with
        | [] -> [ (es, st) ]
        | q :: rest ->
            List.concat
              (List.mapi
                 (fun i e ->
                   let others = List.filteri (fun j _ -> j <> i) es in
                   let others = if o = Cat then es else others in
                   bind (fun st -> pick rest others st) (am q e st))
                 es)
      in
      bind
        (fun (rest, st) ->
          match flex with
          | [] -> if rest = [] || o = Cat then [ st ] else []
          | q :: qs ->
              List.fold_left
                (fun sts q -> bind (fun st -> let st, v = fresh_st st { none with set = true } in am q v st) sts)
                (am q (SetLit rest) st) qs)
        (pick ones es st)
  | V _ as v ->
      bind
        (fun st ->
          let st, elems =
            List.fold_left (fun (st, es) _ -> let st, e = fresh_st st top in (st, es @ [ e ])) (st, []) ones
          in
          let sts = if flex = [] then unify_st st v (SetLit elems) else [ st ] in
          let sts = bind (fun st -> List.fold_left (fun sts (q, e) -> bind (am q e) sts) [ st ] (List.combine ones elems)) sts in
          List.fold_left
            (fun sts q -> bind (fun st -> let st, s = fresh_st st { none with set = true } in am q s st) sts)
            sts flex)
        (refine_st st v { none with set = true })
  | _ -> []

and am_seq k ps t st =
  let rec classify = function
    | PStr a -> List.map (fun c -> `Lit (Num (Z.of_int c))) (Array.to_list a)
    | PChar q | PList1 q -> [ `Pat q ]
    | PIn q when k = KStr && char_range q <> None -> [ `Range (Option.get (char_range q)) ]
    | PNil -> []
    | POp (Cat, qs) -> List.concat_map classify qs
    | q -> [ `Flex q ]
  in
  let pcs = List.concat_map classify ps in
  let start =
    match norm st.heap t with
    | Seq (k', ss) when k' = k -> [ (ss, st) ]
    | V _ as v ->
        bind
          (fun st ->
            let st, r = fresh_st st (meet (shape_of st.heap v) (kind_shape k)) in
            match r with
            | V j -> List.map (fun st -> ([ S j ], st)) (unify_st st v (Seq (k, [ S j ])))
            | _ -> [])
          (refine_st st v (kind_shape k))
    | _ -> []
  in
  let atom f a st =
    let sts = if k = KStr then refine_st st a code_point else [ st ] in
    match f with
    | `Lit c -> bind (fun st -> unify_st st c a) sts
    | `Pat q -> bind (am q a) sts
    | `Range (lo, hi) -> bind (fun st -> refine_st st a (only_num lo hi)) sts
  in
  (* take one atom from the front (or back) of a run *)
  let rec take rev ss st =
    let ss = flat st.heap ss in
    let ss' = if rev then List.rev ss else ss in
    match ss' with
    | [] -> []
    | A a :: r -> [ (a, (if rev then List.rev r else r), st) ]
    | S v :: r ->
        let rest = if rev then List.rev r else r in
        let empty = bind (fun st -> take rev rest st) (unify_st st (V v) (Seq (k, []))) in
        let sv = meet (shape_of st.heap (V v)) (kind_shape k) in
        let ashape =
          match k with
          | KStr -> ( match sv.chars with Some (l, u) -> only_num l u | None -> none)
          | KList -> ( match sv.elem with Some e -> e | None -> top)
        in
        if is_none ashape then empty
        else
        let st, a = fresh_st st ashape in
        let st, w = fresh_st st sv in
        let wj = match w with V j -> j | _ -> assert false in
        let parts = if rev then [ S wj; A a ] else [ A a; S wj ] in
        let nonempty =
          List.map
            (fun st -> (a, (if rev then rest @ [ S wj ] else S wj :: rest), st))
            (unify_st st (V v) (Seq (k, parts)))
        in
        empty @ nonempty
  in
  let rec ends rev pcs ss st =
    match pcs with
    | ((`Lit _ | `Pat _ | `Range _) as f) :: rest ->
        bind (fun (a, ss, st) -> bind (fun st -> ends rev rest ss st) (atom f a st)) (take rev ss st)
    | _ -> if rev then middle (List.rev pcs) ss st else ends true (List.rev pcs) ss st
  and middle pcs ss st =
    match pcs with
    | [] -> unify_st st (Seq (k, ss)) (Seq (k, []))
    | [ `Flex q ] -> am q (norm st.heap (Seq (k, ss))) st
    | pcs ->
        (* several open parts: each fixed item is one of the atoms there,
           and each open part is some run *)
        let ss = flat st.heap ss in
        let atoms = if List.for_all (function A _ -> true | S _ -> false) ss then Some (List.map (function A a -> a | S _ -> assert false) ss) else None in
        List.fold_left
          (fun sts pc ->
            bind
              (fun st ->
                match pc with
                | `Flex q -> let st, v = fresh_st st (kind_shape k) in am q v st
                | (`Lit _ | `Pat _ | `Range _) as f -> (
                    match atoms with
                    | Some az -> bind (fun a -> atom f a st) az
                    | None -> let st, a = fresh_st st (atom_shape k) in atom f a st))
              sts)
          [ st ] pcs
  in
  bind (fun (ss, st) -> ends false pcs ss st) start

(* ---------- entries ---------- *)

type entry = { eh : heap; ein : term; eout : term }

let max_depth = 6
let max_atoms = 32

(* Copy terms from one heap into another with fresh variables. With
   [trunc], terms deeper than max_depth become variables of their shape and
   runs longer than max_atoms are cut off with a variable for the rest. *)
(* The constructor shape of a term, for spotting recursion: a list whose
   element is a list of the same form is cut off there. *)
let signature = function
  | Seq (k, ss) when List.exists (function S _ -> true | A _ -> false) ss ->
      (if k = KStr then "s" else "l") ^ String.concat "" (List.map (function A _ -> "A" | S _ -> "S") ss)
  | _ -> "fixed"

let copier ?(trunc = false) src =
  let map = Hashtbl.create 8 in
  let rec go d h t =
    let t = norm src t in
    match t with
    | V i -> (
        match Hashtbl.find_opt map i with
        | Some j -> (h, V j)
        | None ->
            let h, v = new_var h (shape_of src t) in
            (match v with V j -> Hashtbl.add map i j | _ -> ());
            (h, v))
    | Num _ | Sym _ -> (h, t)
    | _ when trunc && (List.length d > max_depth || (signature t <> "fixed" && List.mem (signature t) d)) ->
        let s = match t with Op _ -> any_num | _ -> shape_of src t in
        new_var h s
    | Op (_, ts)
      when trunc
           && (List.length d > 2 || List.length (List.filter (fun t -> match norm src t with Num _ -> false | _ -> true) ts) > 1) ->
        let s =
          match interval src t with
          | Some (l, u) -> (
              let w = widen (only_num l u) (only_num l (Z.succ u)) in
              match Option.bind w.num clamp with Some r -> { w with num = Some r } | None -> any_num)
          | None -> any_num
        in
        new_var h s
    | Seq (k, ss) ->
        let ss = if trunc && List.length ss > max_atoms then List.filteri (fun i _ -> i < max_atoms) ss else ss in
        let cut = trunc && List.length (flat src (match t with Seq (_, s) -> s | _ -> [])) > max_atoms in
        let h, segs =
          List.fold_left
            (fun (h, acc) sg ->
              match sg with
              | A a -> let h, a = go (signature t :: d) h a in (h, acc @ [ A a ])
              | S v -> (
                  match go (signature t :: d) h (V v) with
                  | h, V j -> (h, acc @ [ S j ])
                  | h, Seq (_, s) -> (h, acc @ s)
                  | h, _ -> (h, acc)))
            (h, []) ss
        in
        if cut then
          let h, r = new_var h (kind_shape k) in
          (h, Seq (k, segs @ [ (match r with V j -> S j | _ -> assert false) ]))
        else (h, Seq (k, segs))
    | Entry (a, b) ->
        let h, a = go (signature t :: d) h a in
        let h, b = go (signature t :: d) h b in
        (h, Entry (a, b))
    | SetLit ts ->
        let h, ts = List.fold_left (fun (h, acc) t -> let h, t = go (signature t :: d) h t in (h, acc @ [ t ])) (h, []) ts in
        (h, SetLit ts)
    | Vt ts ->
        let h, ts = List.fold_left (fun (h, acc) t -> let h, t = go (signature t :: d) h t in (h, acc @ [ t ])) (h, []) ts in
        (h, Vt ts)
    | Op (o, ts) ->
        let h, ts = List.fold_left (fun (h, acc) t -> let h, t = go (signature t :: d) h t in (h, acc @ [ t ])) (h, []) ts in
        (h, norm h (Op (o, ts)))
  in
  go []

let entry_of ?(trunc = true) st =
  let cp = copier ~trunc st.heap in
  let h, i = cp IMap.empty st.inp in
  let h, o = cp h st.cur in
  { eh = h; ein = i; eout = o }

let apply e st =
  let cp = copier e.eh in
  let h, i = cp st.heap e.ein in
  let h, o = cp h e.eout in
  List.map (fun st -> { st with cur = o }) (unify_st (with_heap st h) st.cur i)

(* Least general generalization of two pairs of terms, each in its own
   heap: equal parts are kept, differing parts become variables, and the
   same pair of parts always becomes the same variable, so links between
   the two sides survive. *)
let lgg h1 ts1 h2 ts2 =
  let memo = Hashtbl.create 16 in
  let h = ref IMap.empty in
  let fresh s = let h', v = new_var !h s in h := h'; v in
  let rec g a b =
    let a = norm h1 a and b = norm h2 b in
    match Hashtbl.find_opt memo (a, b) with
    | Some v -> v
    | None ->
        let r =
          match (a, b) with
          | Num x, Num y when Z.equal x y -> a
          | Sym x, Sym y when x = y -> a
          | Entry (k1, v1), Entry (k2, v2) -> Entry (g k1 k2, g v1 v2)
          | SetLit l1, SetLit l2 when List.length l1 = List.length l2 -> SetLit (List.map2 g l1 l2)
          | Vt l1, Vt l2 when List.length l1 = List.length l2 -> Vt (List.map2 g l1 l2)
          | Seq (_, s1), Seq (_, s2)
            when List.for_all (function A x -> (match norm h1 x with Num _ -> true | _ -> false) | S _ -> false) s1
                 && List.for_all (function A x -> (match norm h2 x with Num _ -> true | _ -> false) | S _ -> false) s2 ->
              (* two different constant strings or lists *)
              fresh (widen (shape_of h1 a) (shape_of h2 b))
          | Seq (k1, s1), Seq (k2, s2)
            when k1 = k2 && List.length s1 = List.length s2
                 && List.for_all2 (fun x y -> match (x, y) with A _, A _ | S _, S _ -> true | _ -> false) s1 s2 ->
              Seq
                ( k1,
                  List.map2
                    (fun x y ->
                      match (x, y) with
                      | A a, A b -> A (g a b)
                      | S v, S w -> ( match g (V v) (V w) with V j -> S j | _ -> S (match fresh (kind_shape k1) with V j -> j | _ -> 0))
                      | _ -> assert false)
                    s1 s2 )
          | Op (o1, l1), Op (o2, l2) when o1 = o2 && List.length l1 = List.length l2 -> Op (o1, List.map2 g l1 l2)
          | _ -> fresh (widen (shape_of h1 a) (shape_of h2 b))
        in
        Hashtbl.add memo (a, b) r;
        r
  in
  let ts = List.map2 g ts1 ts2 in
  (!h, ts)

let merge_entries a b =
  match lgg a.eh [ a.ein; a.eout ] b.eh [ b.ein; b.eout ] with
  | h, [ i; o ] -> { eh = h; ein = i; eout = o }
  | _ -> assert false

(* ---------- printing ---------- *)

let names = "abcdefghijklmnopqrstuvwxyz"

let sym_ref s =
  match String.index_opt s ':' with
  | Some i ->
      let path = String.sub s 0 i and name = String.sub s (i + 1) (String.length s - i - 1) in
      { absolute = false; path = String.split_on_char '/' path; name }
  | None -> { absolute = false; path = []; name = s }

let width_of (l, u) =
  let rec go n =
    if n > 128 then None
    else if Z.equal l Z.zero && Z.equal u (Z.pred (Z.shift_left Z.one n)) then Some { signed = false; bits = n }
    else if Z.equal l (Z.neg (Z.shift_left Z.one (n - 1))) && Z.equal u (Z.pred (Z.shift_left Z.one (n - 1))) then
      Some { signed = true; bits = n }
    else go (n + 1)
  in
  go 1

let rec cover_width (l, u) n =
  let w = { signed = Z.lt l Z.zero; bits = n } in
  if in_width w l && in_width w u then w else cover_width (l, u) (n + 1)

(* A pattern, without variables, for a set holding every object of shape s:
   ^u8 for bytes, {0 1 2} for a few numbers, ^(many(char(in(…)))) for
   strings, ^(many([in(…)])) for lists. None when no such set can be
   written (any list, any object, sets of sets). *)
let rec elem_set s =
  let num_set (l, u) =
    if Z.leq (Z.sub u l) (Z.of_int 15) then
      Some (mk_op Cat (List.map (fun z -> PSet1 (PNum z)) (Obj.zrange l u)))
    else Some (PType (match width_of (l, u) with Some w -> w | None -> cover_width (l, u) 1))
  in
  match s with
  | { num = Some r; str = false; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ } -> num_set r
  | { str = true; num = None; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; chars; _ } -> (
      match chars with
      | None -> Some (PSet1 (PStr [||]))
      | Some (l, u) ->
          let one =
            if Z.leq (Z.sub u l) (Z.of_int 15) && List.for_all (fun z -> Obj.is_char (Z.to_int z)) (Obj.zrange l u) then
              Some (PIn (mk_op Cat (List.map (fun z -> PSet1 (PStr [| Z.to_int z |])) (Obj.zrange l u))))
            else if Z.gt u (Z.of_int 255) then Some (PChar (PIn (PType { signed = false; bits = 21 })))
            else Option.map (fun p -> PChar (PIn p)) (num_set (l, u))
          in
          Option.map (fun p -> PLang (POp (Cat, [ PStr [||]; PRep (p, rep_lo, rep_hi) ]))) one)
  | { list = true; str = false; num = None; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; elem; _ } -> (
      match elem with
      | None -> None
      | Some e when is_none e -> Some (PSet1 PNil)
      | Some e -> Option.map (fun p -> PLang (POp (Cat, [ PNil; PRep (PList1 (PIn p), rep_lo, rep_hi) ]))) (elem_set e))
  | { sym = Syms xs; num = None; str = false; list = false; set = false; entry = false; handle = false; vec = false; flt = false; byt = false; _ } ->
      Some (mk_op Cat (List.map (fun x -> PSet1 (PSym (sym_ref x))) (SSet.elements xs)))
  | _ -> None

(* A term as a pattern. A variable's shape is written where it first
   occurs, as the set pattern that matches exactly that shape. *)
let to_pats h ts =
  let in_op = Hashtbl.create 8 in
  let rec mark under t =
    match norm h t with
    | V i -> if under then Hashtbl.replace in_op i ()
    | Num _ | Sym _ -> ()
    | Seq (_, ss) -> List.iter (function A a -> mark false a | S _ -> ()) ss
    | Entry (a, b) -> mark false a; mark false b
    | SetLit ts | Vt ts -> List.iter (mark false) ts
    | Op (_, ts) -> List.iter (mark true) ts
  in
  List.iter (mark false) ts;
  (* how often each variable occurs: one that occurs once needs no name *)
  let count = Hashtbl.create 8 in
  let bump i = Hashtbl.replace count i (1 + try Hashtbl.find count i with Not_found -> 0) in
  let rec tally t =
    match norm h t with
    | V i -> bump i
    | Num _ | Sym _ -> ()
    | Seq (_, ss) -> List.iter (function A a -> tally a | S v -> bump v) (flat h ss)
    | Entry (a, b) -> tally a; tally b
    | SetLit ts | Vt ts | Op (_, ts) -> List.iter tally ts
  in
  List.iter tally ts;
  let once i = (try Hashtbl.find count i with Not_found -> 0) = 1 in
  let seen = Hashtbl.create 8 in
  let next = ref 0 in
  let name i =
    match Hashtbl.find_opt seen i with
    | Some n -> (n, false)
    | None ->
        let k = !next in
        incr next;
        let n = if k < 26 then String.make 1 names.[k] else "v" ^ string_of_int k in
        Hashtbl.add seen i n;
        (n, true)
  in
  let decorate n s =
    let v = PVar n in
    match s with
    | { str = true; list = false; set = false; entry = false; num = None; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ } -> POp (Cat, [ v; PStr [||] ])
    | { list = true; str = false; set = false; entry = false; num = None; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ } -> POp (Cat, [ v; PNil ])
    | { set = true; str = false; list = false; entry = false; num = None; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ } -> POp (Cat, [ v; PEmpty ])
    | { num = Some (l, u); str = false; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; flt = false; byt = false; _ } -> (
        if Z.equal l Z.zero && Z.equal u (snd full) then POp (Add, [ v; PNum Z.zero ])
        else
          match width_of (l, u) with
          | Some w -> PWidth (v, w)
          | None when Z.equal l Z.zero -> POp (Max, [ v; PNum u ])
          | None when Z.equal u (snd full) && Z.gt l Z.zero -> POp (Min, [ v; PNum l ])
          | None -> PWidth (v, cover_width (l, u) 1))
    | { flt = true; num = None; str = false; list = false; set = false; entry = false; sym = NoSym; handle = false; vec = false; _ } -> PFWidth (v, "f64")
    | { sym = Syms xs; num = None; str = false; list = false; set = false; entry = false; handle = false; vec = false; flt = false; byt = false; _ } ->
        PIn (mk_op Cat (List.map (fun s -> PSet1 (PSym (sym_ref s))) (SSet.elements xs)))
    | _ -> v
  in
  (* a string or list variable used once, whose atoms are known, as the
     set it belongs to: in(^(many(…))) *)
  let as_lang i =
    if not (once i) then None
    else
      let s = shape_of h (V i) in
      match s with
      | { str = true; list = false; set = false; entry = false; num = None; sym = NoSym; handle = false; vec = false; flt = false; byt = false; chars = Some (l, u); _ }
        when Z.leq u (Z.of_int 255) || Z.leq (Z.sub u l) (Z.of_int 15) ->
          (* only a narrow alphabet says more than ?/a . "" *)
          Option.map (fun p -> PIn p) (elem_set s)
      | { list = true; str = false; set = false; entry = false; num = None; sym = NoSym; handle = false; vec = false; flt = false; byt = false; elem = Some _; _ } ->
          Option.map (fun p -> PIn p) (elem_set s)
      | _ -> None
  in
  let as_member i =
    if not (once i) then None
    else
      match (shape_of h (V i)).member with
      | k :: _ -> (
          match String.rindex_opt k '^' with
          | Some j ->
              let path = String.split_on_char '/' (String.sub k 0 j) and name = String.sub k (j + 1) (String.length k - j - 1) in
              Some (PIn (PSetRef { absolute = false; path; name }))
          | None -> None)
      | [] -> None
  in
  let rec go t =
    match norm h t with
    | V i when as_member i <> None -> Option.get (as_member i)
    | V i when as_lang i <> None -> Option.get (as_lang i)
    | V i ->
        let n, first = name i in
        let s = shape_of h (V i) in
        if first && not (Hashtbl.mem in_op i && s = any_num) then decorate n s else PVar n
    | Num z -> PNum z
    | Sym s -> PSym (sym_ref s)
    | Seq (KStr, []) -> PStr [||]
    | Seq (KList, []) -> PNil
    | Seq (k, ss) ->
        let rec pieces acc = function
          | [] -> List.rev acc
          | A a :: rest when k = KStr -> (
              match norm h a with
              | Num c when Z.fits_int c ->
                  let run, rest' =
                    let rec span r = function
                      | A b :: more -> ( match norm h b with Num c when Z.fits_int c -> span (Z.to_int c :: r) more | _ -> (List.rev r, A b :: more))
                      | more -> (List.rev r, more)
                    in
                    span [ Z.to_int c ] rest
                  in
                  pieces (PStr (Array.of_list run) :: acc) rest'
              | _ -> pieces (PChar (go a) :: acc) rest)
          | A a :: rest -> pieces (PList1 (go a) :: acc) rest
          | S v :: rest when as_lang v <> None -> pieces (Option.get (as_lang v) :: acc) rest
          | S v :: rest ->
              let n, _ = name v in
              pieces (PVar n :: acc) rest
        in
        mk_op Cat (pieces [] (flat h ss))
    | Entry (a, b) -> let a = go a in PEntry (a, go b)
    | Vt ts -> PVec (List.map go ts)
    | SetLit [] -> PEmpty
    | SetLit ts -> mk_op Cat (List.map (fun t -> PSet1 (go t)) ts)
    | Op (o, ts) -> POp (o, List.map go ts)
  in
  List.map go ts

let show_entry e =
  match to_pats e.eh [ e.ein; e.eout ] with
  | [ i; o ] -> Format.pat (PEntry (i, o))
  | _ -> assert false

(* ---------- natives ---------- *)

let native_entries key =
  let h0 = IMap.empty in
  let h0, inp = new_var h0 top in
  let mk outs = List.map (fun (h, o) -> { eh = h; ein = inp; eout = o }) outs in
  let lst ts = Seq (KList, List.map (fun t -> A t) ts) in
  let ok ts = lst (Sym "std/io:ok" :: ts) in
  let err h = let h, s = new_var h { none with str = true } in (h, lst [ Sym "std/io:error"; s ]) in
  let handle h = let h, v = new_var h { none with handle = true } in (h, ok [ v ]) in
  let ok0 = (h0, ok []) in
  match key with
  | "std/io.!open" | "std/io.!stdin" | "std/io.!stdout" | "std/io.!stderr" -> Some (mk [ handle h0; err h0 ])
  | "std/io.!read" ->
      let h, c = new_var h0 code_point in
      Some (mk [ (h, ok [ Seq (KStr, [ A c ]) ]); (h0, lst [ Sym "std/io:end" ]); err h0 ])
  | "std/io.!unread" | "std/io.!write" | "std/io.!flush" | "std/io.!close" -> Some (mk [ ok0; err h0 ])
  | "std/io.!print" -> Some (mk [ (h0, inp) ])
  | "std/os.!exit" -> Some [] (* never returns *)
  | "std/os.!args" -> let h, l = new_var h0 { none with list = true; elem = Some { none with str = true } } in Some (mk [ (h, l) ])
  | "std/os.!cwd" -> let h, t = new_var h0 { none with str = true } in Some (mk [ (h, t) ])
  | "std/os.!env" ->
      let h, t = new_var h0 { none with str = true } in
      Some (mk [ (h, lst [ Sym "std/os:ok"; t ]); (h0, lst [ Sym "std/os:none" ]) ])
  | "std/proc.!run" ->
      let h, n = new_var h0 (only_num Z.zero (Z.of_int 255)) in
      let h, o = new_var h { none with str = true } in
      let h, e = new_var h { none with str = true } in
      let h', w = new_var h0 { none with str = true } in
      Some (mk [ (h, lst [ Sym "std/proc:ok"; n; o; e ]); (h', lst [ Sym "std/proc:error"; w ]) ])
  | k
    when List.exists
           (fun pre -> String.length k > String.length pre && String.sub k 0 (String.length pre) = pre)
           [ "std/float."; "std/text."; "std/int."; "std/fs."; "std/path."; "std/time."; "std/bytes."; "std/bits."; "std/net."; "std/job." ] ->
      (* pure library words: some object out *)
      let h, x = new_var h0 top in
      Some (mk [ (h, x) ])
  | "std/vec.size" -> let h, n = new_var h0 (only_num Z.zero Build.default_hi) in Some (mk [ (h, n) ])
  | "std/vec.dot" -> let h, n = new_var h0 { any_num with flt = true } in Some (mk [ (h, n) ])
  | "std/vec.at" -> let h, x = new_var h0 top in Some (mk [ (h, x) ])
  | "std/vec.list" -> let h, l = new_var h0 { none with list = true } in Some (mk [ (h, l) ])
  | "std/vec.with" | "std/vec.cross" | "std/vec.matmul" | "std/vec.transpose" | "std/vec.zeros" | "std/vec.identity" | "std/vec.from" ->
      let h, v = new_var h0 { none with vec = true } in
      Some (mk [ (h, v) ])
  | _ -> None

(* ---------- the fixpoint ---------- *)

let max_entries = 12

let dedupe es =
  let seen = Hashtbl.create 8 in
  List.filter
    (fun e ->
      let k = show_entry e in
      if Hashtbl.mem seen k then false else (Hashtbl.add seen k (); true))
    es

let skeleton e =
  let top_of h t =
    match norm h t with
    | V _ as v ->
        let s = shape_of h v in
        "v" ^ (if s.num <> None then "n" else "") ^ (if s.str then "s" else "") ^ (if s.list then "l" else "")
        ^ (if s.set then "S" else "") ^ (if s.sym <> NoSym then "y" else "")
    | Num _ | Op _ -> "n" | Sym s -> s | Seq (KStr, _) -> "s"
    | Seq (KList, ss) -> (
        match flat e.eh ss with A a :: _ -> (match norm e.eh a with Sym s -> "l:" ^ s | _ -> "l") | _ -> "l")
    | Entry _ -> "e" | SetLit _ -> "S" | Vt ts -> "v" ^ string_of_int (List.length ts)
  in
  top_of e.eh e.ein ^ "/" ^ top_of e.eh e.eout

let size e = String.length (show_entry e)

(* b covers a when generalizing the two gives back b *)
(* Shape containment: every object of shape a has shape b. *)
let rec sub a b =
  (match (a.num, b.num) with
   | None, _ -> true
   | Some _, None -> false
   | Some (l1, u1), Some (l2, u2) -> Z.leq l2 l1 && Z.leq u1 u2)
  && ((not a.str)
      || b.str
         && (match (a.chars, b.chars) with
             | None, _ -> true
             | Some _, None -> false
             | Some (l1, u1), Some (l2, u2) -> Z.leq l2 l1 && Z.leq u1 u2))
  && ((not a.list)
      || b.list && (match (a.elem, b.elem) with _, None -> true | None, Some _ -> false | Some x, Some y -> sub x y))
  && ((not a.set) || b.set)
  && ((not a.entry) || b.entry)
  && ((not a.handle) || b.handle)
  && ((not a.vec) || b.vec)
  && ((not a.flt) || b.flt)
  && ((not a.byt) || b.byt)
  && List.for_all (fun m -> List.mem m a.member) b.member
  && (match (a.sym, b.sym) with
      | NoSym, _ | _, AnySym -> true
      | AnySym, _ | Syms _, NoSym -> false
      | Syms x, Syms y -> SSet.subset x y)

(* Does entry b cover entry a? One-way matching: b's variables match parts
   of a (a run of a sequence, for a run variable), each part's shape inside
   the variable's, and a variable used twice matches equal parts. *)
let covers b a =
  let rec deep h t =
    match norm h t with
    | Seq (k, ss) -> Seq (k, List.map (function A x -> A (deep h x) | S v -> S v) (flat h ss))
    | Entry (x, y) -> Entry (deep h x, deep h y)
    | SetLit ts -> SetLit (List.map (deep h) ts)
    | Vt ts -> Vt (List.map (deep h) ts)
    | Op (o, ts) -> Op (o, List.map (deep h) ts)
    | t -> t
  in
  let rec m env pb ta =
    let pb = norm b.eh pb and ta = norm a.eh ta in
    match pb with
    | V i -> (
        let ta = deep a.eh ta in
        match List.assoc_opt i env with
        | Some t -> if t = ta then [ env ] else []
        | None -> if sub (shape_of a.eh ta) (shape_of b.eh pb) then [ (i, ta) :: env ] else [])
    | Num x -> ( match ta with Num y when Z.equal x y -> [ env ] | _ -> [])
    | Sym x -> ( match ta with Sym y when x = y -> [ env ] | _ -> [])
    | Entry (k, v) -> ( match ta with Entry (k', v') -> List.concat_map (fun env -> m env v v') (m env k k') | _ -> [])
    | Vt ps -> (
        match ta with
        | Vt ts when List.length ps = List.length ts ->
            List.fold_left2 (fun envs p t -> List.concat_map (fun env -> m env p t) envs) [ env ] ps ts
        | _ -> [])
    | SetLit ps -> (
        match ta with
        | SetLit ts when List.length ps = List.length ts ->
            List.fold_left2 (fun envs p t -> List.concat_map (fun env -> m env p t) envs) [ env ] ps ts
        | _ -> [])
    | Op (o, ps) -> (
        match ta with
        | Op (o', ts) when o = o' && List.length ps = List.length ts ->
            List.fold_left2 (fun envs p t -> List.concat_map (fun env -> m env p t) envs) [ env ] ps ts
        | _ -> [])
    | Seq (k, ps) -> (
        match ta with
        | Seq (k', ts) when k = k' -> segs env k (flat b.eh ps) (flat a.eh ts)
        | V _ when ps = [] -> []
        | _ -> [])
  and segs env k ps ts =
    match ps with
    | [] -> if ts = [] then [ env ] else []
    | A p :: ps' -> ( match ts with A t :: ts' -> List.concat_map (fun env -> segs env k ps' ts') (m env p t) | _ -> [])
    | S v :: ps' ->
        (* the run variable takes some prefix of what is left *)
        List.concat_map
          (fun n ->
            let pre = List.filteri (fun i _ -> i < n) ts and post = List.filteri (fun i _ -> i >= n) ts in
            let piece = match pre with [ S w ] -> V w | _ -> Seq (k, pre) in
            List.concat_map (fun env -> segs env k ps' post) (m env (V v) piece))
          (List.init (List.length ts + 1) Fun.id)
  in
  m [] (Seq (KList, [ A b.ein; A b.eout ])) (Seq (KList, [ A a.ein; A a.eout ])) <> []

let drop_covered es =
  let arr = Array.of_list es in
  let n = Array.length arr in
  let keep = Array.make n true in
  for i = 0 to n - 1 do
    for j = 0 to n - 1 do
      if i <> j && keep.(i) && keep.(j) && covers arr.(j) arr.(i) then keep.(i) <- false
    done
  done;
  List.filteri (fun i _ -> keep.(i)) es

let per_skeleton = 3

let rec shrink es =
  let es = drop_covered (dedupe es) in
  let crowded =
    let counts = Hashtbl.create 8 in
    List.iter (fun e -> let k = skeleton e in Hashtbl.replace counts k (1 + try Hashtbl.find counts k with Not_found -> 0)) es;
    Hashtbl.fold (fun _ n acc -> acc || n > per_skeleton) counts false
  in
  if List.length es <= max_entries && not crowded then es
  else
    (* merge the pair that keeps the most detail, preferring similar shapes *)
    let arr = Array.of_list es in
    let n = Array.length arr in
    let best = ref None in
    for i = 0 to n - 1 do
      for j = i + 1 to n - 1 do
        let m = merge_entries arr.(i) arr.(j) in
        let score = size m + (if skeleton arr.(i) = skeleton arr.(j) then 100000 else 0) in
        match !best with
        | Some (sc, _, _, _) when sc >= score -> ()
        | _ -> best := Some (score, i, j, m)
      done
    done;
    match !best with
    | Some (_, i, j, m) -> shrink (m :: List.filteri (fun k _ -> k <> i && k <> j) es)
    | None -> es

let shrink_states sts =
  if List.length sts <= max_states then sts
  else
    (* generalize the states into entries over all bound variables *)
    let keys = List.sort_uniq compare (List.concat_map (fun st -> List.map fst (SMap.bindings st.env)) sts) in
    let pack st =
      let h = ref st.heap in
      let vals =
        List.map
          (fun k -> match SMap.find_opt k st.env with Some t -> t | None -> let h', v = new_var !h top in h := h'; v)
          keys
      in
      (!h, st.inp :: st.cur :: vals)
    in
    let key (h, ts) =
      match ts with
      | i :: c :: _ -> skeleton { eh = h; ein = i; eout = c }
      | _ -> ""
    in
    let rec go l =
      if List.length l <= max_states then l
      else
        let arr = Array.of_list l in
        let n = Array.length arr in
        let pair = ref None in
        for i = 0 to n - 1 do
          for j = i + 1 to n - 1 do
            if !pair = None && key arr.(i) = key arr.(j) then pair := Some (i, j)
          done
        done;
        let i, j = match !pair with Some p -> p | None -> (0, 1) in
        let (h1, t1), (h2, t2) = (arr.(i), arr.(j)) in
        go (lgg h1 t1 h2 t2 :: List.filteri (fun k _ -> k <> i && k <> j) l)
    in
    List.map
      (fun (h, ts) ->
        match ts with
        | i :: c :: vals -> { heap = h; inp = i; cur = c; env = List.fold_left2 (fun m k v -> SMap.add k v m) SMap.empty keys vals }
        | _ -> assert false)
      (go (List.map pack sts))

let show_effect es = List.sort compare (List.map show_entry es)

let analyze (prog : Resolve.program) =
  let summaries : (string, entry list) Hashtbl.t = Hashtbl.create 32 in
  let lookup key =
    match Hashtbl.find_opt summaries key with
    | Some es -> es
    | None -> ( match native_entries key with Some es -> es | None -> [])
  in
  (* the ? variables a control can bind in the caller's σ *)
  let rec writes seen c =
    let rec pvars = function
      | PVar x -> [ var_name x ]
      | PChar q | PIn q | PList1 q | PSet1 q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> pvars q
      | PSized (a, b) -> pvars a @ pvars b
      | PEntry (a, b) -> pvars a @ pvars b
      | POp (_, ps) -> List.concat_map pvars ps
      | _ -> []
    in
    match c with
    | Set p -> pvars p
    | Syntax.Seq (a, b) | Alt (a, b) | Soft (a, b) -> writes seen a @ writes seen b
    | Group c | One c | Any c | Every c -> writes seen c
    | Exe r when not (List.mem (word_key r) seen) -> (
        match SMap.find_opt (word_key r) prog.words with
        | Some (BInline c) -> writes (word_key r :: seen) c
        | _ -> [])
    | _ -> []
  in
  let max_inline = 2 in
  let rec exec ?(stack = []) c sts =
    let exec = exec ~stack in
    let sts = shrink_states sts in
    match c with
    | Get p -> bind (fun st -> List.map (fun (t, st) -> { st with cur = t }) (build p st)) sts
    | Set p -> bind (fun st -> am p st.cur st) sts
    | Nop _ | Comment _ | New _ -> sts
    | Die _ -> [] (* the run stops: no answers come out of here *)
    | Syntax.Seq (a, b) -> exec b (exec a sts)
    | Alt (a, b) | Soft (a, b) -> exec a sts @ exec b sts
    | Group c | One c | Any c | Every c -> exec c sts
    | Job c ->
        (* the job runs apart; here the object becomes its handle *)
        ignore (exec c sts);
        List.map (fun st -> let st, v = fresh_st st { none with handle = true } in { st with cur = v }) sts
    | Block c -> bind (fun st -> List.map (fun st' -> { st' with env = st.env }) (exec c [ { st with env = SMap.empty } ])) sts
    | Exe r -> (
        let k = word_key r in
        match SMap.find_opt k prog.words with
        | Some (BInline c) ->
            if List.length (List.filter (( = ) k) stack) < max_inline then exec_inline (k :: stack) c sts
            else
              (* deep enough: the object and whatever the word binds become unknown *)
              let ws = List.sort_uniq compare (writes [ k ] c) in
              List.map
                (fun st ->
                  let st, v = fresh_st st top in
                  let st = List.fold_left (fun st x -> let st, u = fresh_st st top in { st with env = SMap.add x u st.env }) st ws in
                  { st with cur = v })
                sts
        | _ ->
            let es = lookup k in
            bind (fun st -> bind (fun e -> apply e st) es) sts)
  and exec_inline stack c sts = exec ~stack c sts
  in
  let words = SMap.bindings prog.words |> List.filter (fun (_, b) -> match b with BNative _ -> false | _ -> true) in
  let run_word body =
    let h, v = new_var IMap.empty top in
    let st = { heap = h; cur = v; inp = v; env = SMap.empty } in
    let c = match body with BBlock c -> Block c | BInline c -> c | BNative _ -> Nop PNil in
    lenient := (match body with BInline _ -> true | _ -> false);
    let r = List.map (fun st -> entry_of st) (shrink_states (exec c [ st ])) in
    lenient := false;
    r
  in
  let rounds = ref 0 and changed = ref true in
  while !changed && !rounds < 40 do
    changed := false;
    incr rounds;
    List.iter
      (fun (k, body) ->
        let old = try Hashtbl.find summaries k with Not_found -> [] in
        (* recompute from the current summaries; if that has not settled
           after a while, only ever add, which must settle *)
        let es = shrink ((if !rounds > 20 then old else []) @ run_word body) in
        if show_effect es <> show_effect old then (changed := true; Hashtbl.replace summaries k es))
      words
  done;
  (List.map (fun (k, _) -> (k, try Hashtbl.find summaries k with Not_found -> [])) words, not !changed)

(* ---------- checking an answer against an effect ---------- *)

let rec of_obj h (o : Obj.t) =
  match o with
  | Obj.Num z -> (h, Num z)
  | Obj.Sym s -> (h, Sym s)
  | Obj.Str v -> (h, Seq (KStr, List.init v.len (fun i -> A (Num (Z.of_int (Obj.str_get v i))))))
  | Obj.List os ->
      let h, ts = List.fold_left (fun (h, acc) o -> let h, t = of_obj h o in (h, acc @ [ A t ])) (h, []) os in
      (h, Seq (KList, ts))
  | Obj.Entry (a, b) -> let h, a = of_obj h a in let h, b = of_obj h b in (h, Entry (a, b))
  | Obj.Set es ->
      let h, ts = Array.fold_left (fun (h, acc) o -> let h, t = of_obj h o in (h, acc @ [ t ])) (h, []) es in
      (h, SetLit ts)
  | Obj.Range _ | Obj.Chars _ | Obj.Named _ | Obj.Union _ | Obj.Lang _ | Obj.Floats _ -> new_var h { none with set = true }
  | Obj.Float _ -> new_var h { none with flt = true }
  | Obj.Bytes _ -> new_var h { none with byt = true }
  | Obj.Job _ -> new_var h { none with handle = true }
  | Obj.Vec xs ->
      let h, ts = Array.fold_left (fun (h, acc) o -> let h, t = of_obj h o in (h, acc @ [ t ])) (h, []) xs in
      (h, Vt ts)
  | Obj.Handle _ -> new_var h { none with handle = true }

(* Is the answer [output] for [input] covered by one of the entries? *)
let covered es input output =
  List.exists
    (fun e ->
      let h, i = of_obj IMap.empty input in
      let h, o = of_obj h output in
      let cp = copier e.eh in
      let h, ei = cp h e.ein in
      let h, eo = cp h e.eout in
      match unify h i ei with Some h -> unify h o eo <> None | None -> false)
    es
