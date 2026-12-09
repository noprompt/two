(* Matching (doc/two.md §4): all substitutions under which [get p] would
   rebuild the object. Answers are produced lazily, in canonical order for
   listed sets and in seeded swap-or-not order for large ranges. Custom
   variables must already have been replaced by fresh ? variables. *)
open Syntax

module SMap = Build.SMap

type sub = Obj.t SMap.t

(* Combining choices by dovetailing: each round starts the answers of one
   more outer choice and takes one answer from every stream started so far,
   walking the grid of (outer, inner) along diagonals. Every answer comes
   out exactly once, as with flat_map, but no outer choice is stuck while
   the answers of another run out (doc/two.md §8.3). *)
let diagonal (f : 'a -> 'b Seq.t) (outer : 'a Seq.t) : 'b Seq.t =
  let rec round outer active () =
    let outer, active =
      match outer with
      | None -> (None, active)
      | Some o -> ( match o () with Seq.Nil -> (None, active) | Seq.Cons (x, rest) -> (Some rest, active @ [ f x ]))
    in
    (* one answer from each active stream, in order *)
    let rec take acc = function
      | [] -> List.rev acc
      | st :: rest -> ( match st () with Seq.Nil -> take acc rest | Seq.Cons (x, more) -> take ((x, more) :: acc) rest)
    in
    let got = take [] active in
    let active = List.map snd got in
    match (got, outer) with
    | [], None -> Seq.Nil
    | _ -> Seq.append (List.to_seq (List.map fst got)) (round outer active) ()
  in
  round (Some outer) []

let ( let* ) s f = diagonal f s
let guard b x = if b then Seq.return x else Seq.empty
let var_key = Build.var_key

(* Indexing (doc/two.md §2). Listed sets are sorted, kinds come in blocks
   and lists compare element by element, so the elements that can match a
   singleton's pattern form one contiguous run when the pattern is ground,
   or starts with known list elements, or has a known kind. That run is
   found by binary search. [examined] counts candidates tried, for tests. *)
let use_index = ref true
let examined = ref 0

let rec prefix_cmp l p =
  match (l, p) with
  | _, [] -> 0
  | [], _ -> -1
  | x :: l', y :: p' ->
      let c = Obj.compare x y in
      if c <> 0 then c else prefix_cmp l' p'

let rec kind_of = function
  | PWord _ -> assert false
  | PNum _ | PWidth _ -> Some 0
  | PSym _ -> Some 1
  | PStr _ | PChar _ -> Some 2
  | PBytes _ | PByte _ | PPack _ -> Some 9
  | PSized (_, q) -> kind_of q
  | PNil | PList1 _ -> Some 3
  | PEntry _ -> Some 4
  | PEmpty | PSet1 _ | PType _ | PLang _ | PSetRef _ -> Some 5
  | PRep _ -> None
  | PVec _ -> Some 7
  | PFlt _ -> Some 8
  | PFType _ -> Some 5
  | PFWidth (q, _) -> if kind_of q = Some 7 then Some 7 else if kind_of q = None then None else Some 8
  | POp ((Max | Min | Mul | Add), ps) ->
      (* an integer, a float, or a vector when an operand is one *)
      let ks = List.map kind_of ps in
      if List.mem (Some 7) ks then Some 7
      else if List.for_all (fun k -> k = Some 0) ks then Some 0
      else if List.for_all (fun k -> k = Some 8) ks then Some 8
      else None
  | POp (_, ps) -> List.find_map kind_of ps
  | PVar _ | PCustom _ | PIn _ -> None

(* A monotone classifier for the elements that can match [q], if any. *)
let classify q s =
  match Build.build q s with
  | Some v -> Some (fun e -> Obj.compare e v)
  | None -> (
      match q with
      | PEntry (kp, _) when Option.is_some (Build.build kp s) ->
          (* Entries sort by key: a known key is a binary search. *)
          let kv = Option.get (Build.build kp s) in
          Some
            (fun e ->
              match e with
              | Obj.Entry (k, _) -> Obj.compare k kv
              | _ -> Stdlib.compare (Obj.rank e) 4)
      | _ ->
      let items = match q with PList1 _ -> [ q ] | POp (Cat, ps) -> ps | _ -> [] in
      let rec known = function
        | PList1 g :: rest -> (
            match Build.build g s with Some v -> v :: known rest | None -> [])
        | _ -> []
      in
      (* Strings that start with known text form one run too. *)
      let rec text = function
        | PStr a :: rest -> Array.to_list a @ text rest
        | PChar g :: rest -> (
            match Build.build g s with Some (Obj.Num c) when Z.fits_int c -> Z.to_int c :: text rest | _ -> [])
        | _ -> []
      in
      let text_prefix = match q with POp (Cat, ps) -> text ps | PChar _ -> text [ q ] | _ -> [] in
      match known items with
      | [] when text_prefix <> [] ->
          let p = Array.of_list text_prefix in
          let plen = Array.length p in
          Some
            (fun e ->
              match e with
              | Obj.Str v ->
                  let n = min v.len plen in
                  let rec go i =
                    if i = n then if v.len < plen then -1 else 0
                    else
                      let c = Stdlib.compare (Obj.str_get v i) p.(i) in
                      if c <> 0 then c else go (i + 1)
                  in
                  go 0
              | _ -> Stdlib.compare (Obj.rank e) 2)
      | _ :: _ as prefix ->
          Some
            (fun e ->
              match e with
              | Obj.List l -> prefix_cmp l prefix
              | _ -> Stdlib.compare (Obj.rank e) 3)
      | [] -> (
          match kind_of q with
          | Some r -> Some (fun e -> Stdlib.compare (Obj.rank e) r)
          | None -> None))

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
  | PList1 _ | PChar _ | PByte _ -> Some 1
  | PStr a -> Some (Array.length a)
  | PBytes b -> Some (String.length b)
  | PPack (f, _) -> Pack.size f
  | PSized (n, _) -> (
      (* a known count fixes the length *)
      match Build.build n s with Some (Obj.Num k) when Z.sign k >= 0 && Z.fits_int k -> Some (Z.to_int k) | _ -> None)
  | PVar x -> (
      match SMap.find_opt (var_key x) s with
      | Some (Obj.List l) -> Some (List.length l)
      | Some (Obj.Str v) -> Some v.len
      | Some (Obj.Bytes b) -> Some b.blen
      | _ -> None)
  | POp ((Cat | Disj), ps) ->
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
  | POp (op, ps) -> (
      let vs = List.map (fixed_num s) ps in
      if List.exists Option.is_none vs then None
      else
        let vs = List.map Option.get vs in
        match op with
        | Max -> Some (List.fold_left Z.max Z.zero vs)
        | Min -> Some (List.fold_left Z.min (List.hd vs) vs)
        | Mul -> Some (List.fold_left Z.mul Z.one vs)
        | Cat | Disj | Add -> Some (List.fold_left Z.add Z.zero vs))
  | _ -> None

(* The elements of a set that might match [q]: a run found by the index, in
   canonical order, or (for a large range) every element in seeded order. *)
let candidates key set q s =
  let classifier = if !use_index then classify q s else None in
  match set with
  | Obj.Set xs ->
      let lo, hi =
        match classifier with
        | Some c -> (Obj.lower xs c, Obj.upper xs c)
        | None -> (0, Array.length xs)
      in
      Seq.map (fun i -> incr examined; xs.(lo + i)) (Seq.init (hi - lo) Fun.id)
  | Obj.Range _ when !use_index && Option.is_some (Build.build q s) ->
      let v = Option.get (Build.build q s) in
      incr examined;
      if Obj.mem v set then Seq.return v else Seq.empty
  | Obj.Floats (n, _) -> (
      match Build.build q s with
      | Some v -> incr examined; if Obj.mem v set then Seq.return v else Seq.empty
      | None when n = "f8" || n = "f8e5m2" -> List.to_seq (Obj.elements set)
      | None ->
          let count = Obj.size set in
          Seq.map
            (fun i -> incr examined; Obj.unrank set (Prp.permute key count i))
            (Seq.unfold (fun i -> if Z.geq i count then None else Some (i, Z.succ i)) Z.zero))
  | Obj.Named k -> (
      match Build.build q s with
      | Some v -> incr examined; if Obj.mem v set then Seq.return v else Seq.empty
      | None -> raise (Obj.Unsupported ("listing the members of " ^ k ^ ", which is described, not listed")))
  | Obj.Chars _ -> (
      match Build.build q s with
      | Some v -> incr examined; if Obj.mem v set then Seq.return v else Seq.empty
      | None ->
          (* every character, in seeded order *)
          let n = Obj.size set in
          Seq.map
            (fun i -> incr examined; Obj.unrank set (Prp.permute key n i))
            (Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero))
  | Obj.Lang _ -> (
      (* every test is finite: a known element is a membership test, but
         the members cannot be listed *)
      match Build.build q s with
      | Some v -> incr examined; if Obj.mem v set then Seq.return v else Seq.empty
      | None -> raise (Obj.Unsupported "listing the members of an infinite set, which never finishes"))
  | Obj.Range (lo, hi, ex) ->
      let n = Z.succ (Z.sub hi lo) in
      Seq.filter_map
        (fun i ->
          let v = Z.add lo (Prp.permute key n i) in
          incr examined;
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

(* A sum of constants and unbound variables (possibly with widths), as
   (constant, [(variable, coefficient, largest value)]). *)
let linear s ps =
  (* unsigned terms only: a signed one makes the sum go through [m_num_split] *)
  let rec term p =
    match p with
    | PVar x when not (SMap.mem (var_key x) s) -> Some (x, Build.default_hi)
    | PWidth (q, w) when not w.signed -> (
        match term q with Some (x, t) -> Some (x, Z.min t (width_hi w)) | None -> None)
    | _ -> None
  in
  (* c * x: the variable x with coefficient c *)
  let scaled p =
    match p with
    | POp (Mul, qs) -> (
        let fixed = List.map (fixed_num s) qs in
        match List.filter_map (fun (q, f) -> if f = None then Some q else None) (List.combine qs fixed) with
        | [ q ] -> (
            let c = List.fold_left (fun a f -> match f with Some v -> Z.mul a v | None -> a) Z.one fixed in
            match term q with
            | Some (x, t) when Z.fits_int c && Z.sign c > 0 -> Some (x, Z.to_int c, t)
            | _ -> None)
        | _ -> None)
    | _ -> ( match term p with Some (x, t) -> Some (x, 1, t) | None -> None)
  in
  let rec go const terms = function
    | [] -> Some (const, terms)
    | p :: ps -> (
        match fixed_num s p with
        | Some c -> go (Z.add const c) terms ps
        | None -> (
            match scaled p with
            | None -> None
            | Some (x, k, t) ->
                let terms =
                  match List.find_opt (fun (y, _, _) -> y = x) terms with
                  | Some _ -> List.map (fun (y, a, u) -> if y = x then (y, a + k, Z.min u t) else (y, a, u)) terms
                  | None -> (x, k, t) :: terms
                in
                go const terms ps))
  in
  go Z.zero [] ps

(* in(S) whose S is not yet known: the check waits until the rest of the
   match is done. Each waiting check is kept in a table and referenced from
   the substitution, so it travels with its branch. *)
exception Flounder of string

let waiting : (int, pat * Obj.t) Hashtbl.t = Hashtbl.create 16
let next_wait = ref 0
let wait_prefix = "!in"

let defer sp w s =
  incr next_wait;
  Hashtbl.replace waiting !next_wait (sp, w);
  SMap.add (wait_prefix ^ string_of_int !next_wait) (Obj.Num (Z.of_int !next_wait)) s

let member set w = Obj.is_set set && Obj.mem w set

(* Retry the waiting checks once everything else has been matched. *)
let settle s =
  let pending = SMap.filter (fun k _ -> String.length k > 3 && String.sub k 0 3 = wait_prefix) s in
  SMap.fold
    (fun k v acc ->
      match acc with
      | None -> None
      | Some s -> (
          let id = match v with Obj.Num n -> Z.to_int n | _ -> 0 in
          let sp, w = Hashtbl.find waiting id in
          match Build.build sp s with
          | Some set -> if member set w then Some (SMap.remove k s) else None
          | None ->
              raise
                (Flounder
                   "in(…) was used before its set was known: bind it earlier in the program or the pattern")))
    pending (Some s)

let rec m key p w s : sub Seq.t =
  match (p, w) with
  | PNum n, Obj.Num v -> guard (Z.equal n v) s
  | PSym r, Obj.Sym x -> guard (String.equal (sym_key r) x) s
  | PStr a, Obj.Str v -> guard (Obj.compare_str (Obj.str_of_array a) v = 0) s
  | PChar q, Obj.Str v when v.len = 1 -> m key q (Obj.Num (Z.of_int (Obj.str_get v 0))) s
  | PIn sp, _ -> (
      match Build.build sp s with
      | Some set -> guard (member set w) s
      | None -> Seq.return (defer sp w s))
  | PVar x, _ -> (
      match SMap.find_opt (var_key x) s with
      | Some v -> guard (Obj.equal v w) s
      | None -> Seq.return (SMap.add (var_key x) w s))
  | PType t, _ -> guard (Obj.equal (Obj.range (width_lo t) (width_hi t) []) w) s
  | (PLang _ | PSetRef _), _ -> ( match Build.build p s with Some v -> guard (Obj.equal v w) s | None -> Seq.empty)
  | PRep _, (Obj.Str _ | Obj.List _ | Obj.Bytes _) -> m_rep key p w s
  | PBytes b, Obj.Bytes v -> guard (Obj.bytes_to_string v = b) s
  | PByte q, Obj.Bytes v when v.blen = 1 -> m key q (Obj.Num (Z.of_int (Char.code v.buf.[v.boff]))) s
  | PPack (f, q), Obj.Bytes v -> ( match Pack.decode f (Obj.bytes_to_string v) with Some x -> m key q x s | None -> Seq.empty)
  | PSized (n, q), (Obj.Str _ | Obj.List _ | Obj.Bytes _) ->
      (* the count is the number of elements; then p matches as usual *)
      let len = match w with Obj.Str v -> v.len | Obj.List l -> List.length l | Obj.Bytes b -> b.blen | _ -> 0 in
      let* s' = m key n (Obj.Num (Z.of_int len)) s in
      m key q w s'
  | PRep (q, lo, hi), Obj.Set xs -> m_rep_set key q lo hi xs s
  | PRep _, (Obj.Range _ | Obj.Chars _ | Obj.Named _ | Obj.Union _ | Obj.Lang _ | Obj.Floats _) ->
      raise (Obj.Unsupported "many(…) against a large set would look at every element")
  | PRep _, _ -> Seq.empty
  | PNil, Obj.List [] -> Seq.return s
  | PList1 q, Obj.List [ x ] -> m key q x s
  | PEmpty, (Obj.Set _ | Obj.Range _ | Obj.Chars _ | Obj.Named _ | Obj.Union _ | Obj.Lang _ | Obj.Floats _) -> guard (Obj.is_empty w) s
  | PSet1 q, Obj.Set [| x |] -> m key q x s
  | PSet1 q, (Obj.Floats _ as set) when Z.equal (Obj.size set) Z.one ->
      m key q (Obj.unrank set Z.zero) s
  | PEntry (kp, vp), Obj.Entry (k, v) ->
      let* s' = m key kp k s in
      m key vp v s'
  | PWidth (q, t), Obj.Num v -> if in_width t v then m key q w s else Seq.empty
  | PFlt _, Obj.Float _ -> ( match Build.build p s with Some v -> guard (Obj.equal v w) s | None -> Seq.empty)
  | PFType _, _ -> ( match Build.build p s with Some v -> guard (Obj.equal v w) s | None -> Seq.empty)
  | PFWidth (q, f), _ -> m_fw key (Option.get (Fl.find f)) q w s
  | POp (((Add | Cat | Mul) as op), ps), Obj.Float v -> m_float key Fl.f64 op ps v s
  | POp ((Max | Min), _), Obj.Float _ -> (
      match Build.build p s with
      | Some v -> guard (Obj.equal v w) s
      | None -> raise (Obj.Unsupported "matching max( or min( of floats with an unknown operand is not supported yet"))
  | PVec ps, Obj.Vec xs ->
      if List.length ps <> Array.length xs then Seq.empty
      else
        let rec each j ps s =
          match ps with
          | [] -> Seq.return s
          | q :: rest ->
              let* s' = m (Key.child key 3 j) q xs.(j) s in
              each (j + 1) rest s'
        in
        each 0 ps s
  | POp (((Add | Cat | Mul) as op), ps), Obj.Vec xs -> m_vec key op ps xs s
  | POp (Max, ps), Obj.Num v -> m_max key ps v s
  | POp (Min, ps), Obj.Num v -> m_min key ps v s
  | POp (Mul, ps), Obj.Num v -> m_mul key ps v s
  | POp (Add, ps), Obj.Num v -> m_num key ps v s
  | POp ((Max | Min | Mul | Add), _), _ -> Seq.empty
  | POp (_, ps), _
    when List.exists
           (fun p -> match kind_of p with Some r -> r <> Obj.rank w | None -> false)
           ps ->
      (* An operand that can only be a list (say) never matches a number. *)
      Seq.empty
  | POp (_, ps), Obj.List xs -> m_list key ps (Array.of_list xs) s
  | POp (_, ps), Obj.Str v -> m_str key ps v s
  | POp ((Cat | Disj), ps), Obj.Bytes v -> m_bytes key ps v s
  | POp (_, ps), Obj.Num v -> m_num key ps v s
  | POp (op, ps), (Obj.Set _ | Obj.Range _ | Obj.Chars _ | Obj.Named _ | Obj.Union _ | Obj.Lang _ | Obj.Floats _) -> m_set key op ps w s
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

(* Strings: like lists, each operand takes one contiguous piece; pieces
   share the string's storage. *)
and m_str key ps v s =
  let n = v.Obj.len in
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
          let* s' = m key p (Obj.Str (Obj.str_sub v pos len)) s in
          go ps' fixed' comp' (pos + len) s'
      | _ -> assert false
    in
    go ps fixed comp 0 s

(* Bytes split left to right. An operand whose length is known takes
   exactly that many bytes, and lengths are worked out as the match goes,
   so a count bound by an earlier operand (u16be(?'n) . sized(?'n ?'body))
   fixes a later one. Other operands take every length that leaves room for
   what follows. *)
and m_bytes key ps v s =
  let n = v.Obj.blen in
  let rec go ps pos s =
    match ps with
    | [] -> guard (pos = n) s
    | p :: rest -> (
        let later = List.map (fixed_len s) rest in
        let need = List.fold_left (fun a f -> a + Option.value f ~default:0) 0 later in
        let room = n - pos - need in
        if room < 0 then Seq.empty
        else
          let take len =
            let* s' = m key p (Obj.bytes_sub v pos len) s in
            go rest (pos + len) s'
          in
          match fixed_len s p with
          | Some l -> if l <= room then take l else Seq.empty
          | None ->
              (* if everything after has a known length, there is one choice *)
              if List.for_all Option.is_some later then take room
              else
                let* len = Seq.init (room + 1) Fun.id in
                take len)
  in
  go ps 0 s

(* Numbers: a number n is a list of n identical items, so . is +. A sum in
   which the same unbound variable appears more than once is a linear
   equation (10·q + d = n); it is solved directly instead of by trying
   every split. *)
and m_num key ps v s =
  match linear s ps with
  | Some (const, terms) when List.exists (fun (_, a, _) -> a > 1) terms ->
      m_linear (Z.sub v const) terms s
  | _ -> m_num_split key ps v s

(* Enumerate every variable but the one with the largest range, each over
   its possible values, and solve for that one by exact division. *)
and m_linear r terms s =
  if Z.sign r < 0 then Seq.empty
  else
    let terms = List.sort (fun (_, _, t1) (_, _, t2) -> Z.compare t1 t2) terms in
    let solve, rest = (List.nth terms (List.length terms - 1), List.rev (List.tl (List.rev terms))) in
    let rec go terms r s =
      match terms with
      | [] ->
          let x, a, top = solve in
          let a = Z.of_int a in
          if Z.equal (Z.erem r a) Z.zero && Z.leq (Z.ediv r a) top then
            Seq.return (SMap.add (var_key x) (Obj.Num (Z.ediv r a)) s)
          else Seq.empty
      | (x, a, top) :: more ->
          let a = Z.of_int a in
          let hi = Z.min top (Z.ediv r a) in
          let* v = Seq.unfold (fun i -> if Z.gt i hi then None else Some (i, Z.succ i)) Z.zero in
          go more (Z.sub r (Z.mul a v)) (SMap.add (var_key x) (Obj.Num v) s)
    in
    go rest r s

and m_num_split key ps v s =
  let fixed = List.map (fixed_num s) ps in
  let total = List.fold_left (fun a f -> Z.add a (Option.value f ~default:Z.zero)) Z.zero fixed in
  let free = List.filter_map (fun (p, f) -> if f = None then Some p else None) (List.combine ps fixed) in
  (* Each free operand ranges over its own bounds (unsigned unless its width
     is signed), and together they must add up to the remainder. *)
  let rec values r = function
    | [] -> if Z.equal r Z.zero then Seq.return [] else Seq.empty
    | [ p ] ->
        let lo, hi = Build.discover p in
        if Z.leq lo r && Z.leq r hi then Seq.return [ r ] else Seq.empty
    | p :: rest ->
        let lo, hi = Build.discover p in
        let rlo = List.fold_left (fun a q -> Z.add a (fst (Build.discover q))) Z.zero rest in
        let rhi = List.fold_left (fun a q -> Z.add a (snd (Build.discover q))) Z.zero rest in
        let a = Z.max lo (Z.sub r rhi) and b = Z.min hi (Z.sub r rlo) in
        let* x = Seq.unfold (fun i -> if Z.gt i b then None else Some (i, Z.succ i)) a in
        let* xs = values (Z.sub r x) rest in
        Seq.return (x :: xs)
  in
  let* xs = values (Z.sub v total) free in
  let rec go ps xs s =
    match ps with
    | [] -> Seq.return s
    | p :: ps' -> (
        match fixed_num s p with
        | Some x -> let* s' = m key p (Obj.Num x) s in go ps' xs s'
        | None -> (
            match xs with
            | x :: xs' -> let* s' = m key p (Obj.Num x) s in go ps' xs' s'
            | [] -> Seq.empty))
  in
  go ps xs s

(* max: every operand is at most v, and at least one equals v. With one
   operand left free, it ranges over 0 .. v in seeded order (or must be v,
   if no other operand reaches v). *)
and m_max key ps v s =
  let fixed = List.map (fixed_num s) ps in
  if List.exists (function Some x -> Z.gt x v | None -> false) fixed then Seq.empty
  else
    let reached = List.exists (function Some x -> Z.equal x v | None -> false) fixed in
    let free = List.filter_map (fun (p, f) -> if f = None then Some p else None) (List.combine ps fixed) in
    match free with
    | [] -> guard reached s
    | [ p ] ->
        if reached then
          let lo = fst (Build.discover p) in
          let n = Z.succ (Z.sub v lo) in
          let k = Key.child_s key "max" in
          let* i = Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero in
          m key p (Obj.Num (Z.add lo (Prp.permute k n i))) s
        else m key p (Obj.Num v) s
    | _ ->
        let rec tuples = function
          | [] -> Seq.return []
          | p :: rest ->
              let lo = fst (Build.discover p) in
              let* x = Seq.unfold (fun i -> if Z.gt i v then None else Some (i, Z.succ i)) lo in
              let* xs = tuples rest in
              Seq.return (x :: xs)
        in
        let* xs = tuples free in
        if reached || List.exists (Z.equal v) xs then
          let rec go ps xs s =
            match (ps, xs) with
            | [], _ -> Seq.return s
            | p :: ps', x :: xs' -> let* s' = m key p (Obj.Num x) s in go ps' xs' s'
            | _ -> assert false
          in
          go free xs s
        else Seq.empty

(* min: every operand is at least v, and at least one equals v. An operand
   can be no larger than its own width (64 bits by default), which is what
   keeps the answers finite. *)
and m_min key ps v s =
  let top p =
    snd (Build.discover p)
  in
  let fixed = List.map (fixed_num s) ps in
  if List.exists (function Some x -> Z.lt x v | None -> false) fixed then Seq.empty
  else
    let reached = List.exists (function Some x -> Z.equal x v | None -> false) fixed in
    let free = List.filter_map (fun (p, f) -> if f = None then Some p else None) (List.combine ps fixed) in
    let between p = (* v .. top p, in seeded order *)
      let n = Z.succ (Z.sub (top p) v) in
      if Z.sign n <= 0 then Seq.empty
      else
        let k = Key.child_s key "min" in
        Seq.map (fun i -> Z.add v (Prp.permute k n i))
          (Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero)
    in
    match free with
    | [] -> guard reached s
    | [ p ] ->
        if reached then
          let* x = between p in
          m key p (Obj.Num x) s
        else m key p (Obj.Num v) s
    | _ ->
        let rec tuples = function
          | [] -> Seq.return []
          | p :: rest ->
              let* x = between p in
              let* xs = tuples rest in
              Seq.return (x :: xs)
        in
        let* xs = tuples free in
        if reached || List.exists (Z.equal v) xs then
          let rec go ps xs s =
            match (ps, xs) with
            | [], _ -> Seq.return s
            | p :: ps', x :: xs' -> let* s' = m key p (Obj.Num x) s in go ps' xs' s'
            | _ -> assert false
          in
          go free xs s
        else Seq.empty

(* *: every way of writing v as a product of the operands, in order. A
   product of 0 lets the other operands be anything up to their width. *)
and m_mul key ps v s =
  let top p =
    snd (Build.discover p)
  in
  let upto hi = Seq.unfold (fun i -> if Z.gt i hi then None else Some (i, Z.succ i)) Z.zero in
  let divisors r =
    (* the divisors of r > 0, in increasing order *)
    let rec small d acc =
      if Z.gt (Z.mul d d) r then acc
      else small (Z.succ d) (if Z.equal (Z.erem r d) Z.zero then d :: acc else acc)
    in
    let lows = List.rev (small Z.one []) in
    let highs = List.rev_map (fun d -> Z.ediv r d) lows in
    let highs = match (List.rev lows, highs) with
      | d :: _, h :: hs when Z.equal d h -> hs | _ -> highs in
    List.to_seq (lows @ highs)
  in
  let fixed = List.map (fixed_num s) ps in
  let f = List.fold_left (fun a x -> match x with Some v -> Z.mul a v | None -> a) Z.one fixed in
  let free = List.filter_map (fun (p, x) -> if x = None then Some p else None) (List.combine ps fixed) in
  (* tuples for the free operands whose product is r *)
  let rec tuples r = function
    | [] -> if Z.equal r Z.one || (Z.equal r Z.zero && false) then Seq.return [] else Seq.empty
    | [ p ] ->
        if Z.leq r (top p) then Seq.return [ r ] else Seq.empty
    | p :: rest ->
        if Z.equal r Z.zero then
          let* x = upto (top p) in
          if Z.equal x Z.zero then
            let rec anything = function
              | [] -> Seq.return []
              | q :: qs -> let* y = upto (top q) in let* ys = anything qs in Seq.return (y :: ys)
            in
            let* ys = anything rest in
            Seq.return (x :: ys)
          else
            let* ys = tuples Z.zero rest in
            Seq.return (x :: ys)
        else
          let* x = Seq.filter (fun d -> Z.leq d (top p)) (divisors r) in
          let* ys = tuples (Z.ediv r x) rest in
          Seq.return (x :: ys)
  in
  let assign xs =
    let rec go ps xs s =
      match (ps, xs) with
      | [], _ -> Seq.return s
      | p :: ps', x :: xs' -> let* s' = m key p (Obj.Num x) s in go ps' xs' s'
      | _ -> assert false
    in
    go free xs s
  in
  if Z.equal f Z.zero then
    if not (Z.equal v Z.zero) then Seq.empty
    else
      let rec anything = function
        | [] -> Seq.return []
        | q :: qs -> let* y = upto (top q) in let* ys = anything qs in Seq.return (y :: ys)
      in
      let* xs = anything free in
      assign xs
  else if not (Z.equal (Z.erem v f) Z.zero) then Seq.empty
  else if free = [] then guard (Z.equal v f) s
  else
    let* xs = tuples (Z.ediv v f) free in
    assign xs

(* Sets: singleton operands pick elements (the Pick rules); the remaining
   operands share what is left. *)
and m_set key op ps w s =
  let singles = List.filter_map (function PSet1 q -> Some q | _ -> None) ps in
  let rests = List.filter (function PSet1 _ | PEmpty -> false | _ -> true) ps in
  let pick_key key e =
    match w, e with
    | Obj.Floats (("f16" | "f32" | "f64"), _), Obj.Float x ->
        Key.absorb (Key.absorb key 1L) (Int64.bits_of_float (Fl.canon x))
    | _ -> Key.child key 1 (Hashtbl.hash (Obj.to_string e))
  in
  let too_large = match w with
    | Obj.Floats _ -> rests = [] && Z.gt (Obj.size w) (Z.of_int (List.length singles))
    | _ -> false
  in
  if too_large then Seq.empty else
  match op with
  | Disj ->
      let rec pick key i qs set s =
        match qs with
        | [] -> share_disjoint key rests set s
        | q :: qs' ->
            let* e = candidates (Key.child key 0 i) set q s in
            (* the next pick's order depends on this one's element *)
            let key = pick_key key e in
            let* s' = m key q e s in
            pick key (i + 1) qs' (Obj.remove e set) s'
      in
      pick key 0 singles w s
  | Cat ->
      let rec pick key i qs covered s =
        match qs with
        | [] -> share_union key rests w covered s
        | q :: qs' ->
            let* e = candidates (Key.child key 0 i) w q s in
            let key = pick_key key e in
            let* s' = m key q e s in
            let covered = if List.exists (Obj.equal e) covered then covered else e :: covered in
            pick key (i + 1) qs' covered s'
      in
      pick key 0 singles [] s
  | Max | Min | Mul | Add -> Seq.empty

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

(* many(q lo hi) against a string or list (doc/two.md §3.3). With nothing
   unbound it is one membership test. Otherwise the object is cut into
   non-empty pieces, each matching q; variables in q bind once, so every
   piece agrees with the first. A count that is known bounds the number of
   pieces; one that is not is matched against that number. *)
and m_rep key p w s =
  match p with
  | PRep (q, lo, hi) -> (
      let count c = match Build.build c s with Some (Obj.Num k) -> `Known k | Some _ -> `Bad | None -> `Free c in
      let lo' = count lo and hi' = count hi in
      if lo' = `Bad || hi' = `Bad then Seq.empty
      else if
        free q s = []
        && (match (lo', hi') with `Known _, `Known _ -> true | _ -> false)
        && (try Build.build (PLang p) s <> None with Obj.Unsupported _ -> false)
      then
        match Build.build (PLang p) s with Some set -> guard (Obj.mem w set) s | None -> Seq.empty
      else
        let len, piece =
          match w with
          | Obj.Str v -> (v.len, fun a b -> Obj.Str (Obj.str_sub v a (b - a)))
          | Obj.Bytes v -> (v.blen, fun a b -> Obj.bytes_sub v a (b - a))
          | Obj.List xs ->
              let arr = Array.of_list xs in
              (Array.length arr, fun a b -> Obj.List (Array.to_list (Array.sub arr a (b - a))))
          | _ -> (0, fun _ _ -> w)
        in
        let lo_n = match lo' with `Known k -> k | _ -> Z.zero in
        let hi_n = match hi' with `Known k -> k | _ -> Build.default_hi in
        let finish i s =
          let k = Obj.Num (Z.of_int i) in
          let bind c s = match c with `Free c -> m key c k s | _ -> Seq.return s in
          let* s = bind lo' s in
          bind hi' s
        in
        let rec go i pos s =
          let n = Z.of_int i in
          let here = if pos = len && Z.geq n lo_n && Z.leq n hi_n then finish i s else Seq.empty in
          let more =
            if pos < len && Z.lt n hi_n then
              let* e = Seq.init (len - pos) (fun d -> pos + d + 1) in
              let* s' = m (Key.child key i e) q (piece pos e) s in
              go (i + 1) e s'
            else Seq.empty
          in
          Seq.append here more
        in
        go 0 0 s)
  | _ -> Seq.empty

(* many({e} lo hi) against a listed set: the pieces are disjoint and never
   empty, so each is one element, and every element matches e (variables
   bind once, as everywhere). The count is the number of elements. *)
and m_rep_set key q lo hi xs s =
  match q with
  | PSet1 e ->
      let n = Array.length xs in
      let count c s =
        match Build.build c s with
        | Some (Obj.Num k) -> `Known k
        | Some _ -> `Bad
        | None -> `Free c
      in
      let ok_lo = match count lo s with `Known k -> Z.leq k (Z.of_int n) | `Free _ -> true | `Bad -> false in
      let ok_hi = match count hi s with `Known k -> Z.geq k (Z.of_int n) | `Free _ -> true | `Bad -> false in
      if not (ok_lo && ok_hi) then Seq.empty
      else
        let rec each i s =
          if i = n then Seq.return s
          else
            let* s' = m (Key.child key 2 i) e xs.(i) s in
            each (i + 1) s'
        in
        let bind c s = match count c s with `Free c -> m key c (Obj.Num (Z.of_int n)) s | _ -> Seq.return s in
        let* s = each 0 s in
        let* s = bind lo s in
        bind hi s
  | _ -> raise (Obj.Unsupported "many(…) on a set takes one element at a time: write many({p})")

(* A vector against +, . or *: the pattern is projected onto each component
   (a vector pattern gives its j-th item, an unbound variable a temporary
   per component, and in a product the numbers stay scalars), each
   component is matched as a number, and the temporaries are put back
   together as vectors. *)
(* p^f against an object: every float must be a value of the format, and
   arithmetic in p is matched in that format. *)
and m_fw key (f : Fl.fmt) q w s =
  let rec ok = function Obj.Float x -> Fl.representable f x | Obj.Vec a -> Array.for_all ok a | _ -> false in
  if not (ok w) then Seq.empty
  else
    match (q, w) with
    | POp (((Add | Cat | Mul) as op), ps), Obj.Float v -> m_float key f op ps v s
    | PFlt _, _ -> ( match Build.build_in f q s with Some v -> guard (Obj.equal v w) s | None -> Seq.empty)
    | PVec qs, Obj.Vec xs ->
        if List.length qs <> Array.length xs then Seq.empty
        else
          let rec each j qs s =
            match qs with
            | [] -> Seq.return s
            | q :: rest ->
                let* s' = m_fw (Key.child key 5 j) f q xs.(j) s in
                each (j + 1) rest s'
          in
          each 0 qs s
    | POp (((Add | Cat | Mul) as op), ps), Obj.Vec xs -> m_vec ~wrap:(fun c -> PFWidth (c, f.name)) key op ps xs s
    | _ -> m key q w s

(* A float against + . or * (doc/two.md §2). Operands that can be built are
   known. With one unknown operand, the computation is monotone in it, so
   the values that give the target form one run of the format, found by
   binary search; each is an answer, since rounding can send several
   values to the same result. With two or more unknowns, the first is
   tried at every value of its format, which must be small. *)
and m_float key (f : Fl.fmt) op ps v s =
  let parts = List.map (fun q -> match Build.build_in f q s with Some (Obj.Float x) -> `Known x | Some _ -> `Bad | None -> `Free q) ps in
  if List.mem `Bad parts then Seq.empty
  else
    let fold xs = Option.get (Build.fold_floats f op xs) in
    match List.filter_map (function `Free q -> Some q | _ -> None) parts with
    | [] -> guard (Fl.equal (fold (List.map (function `Known x -> x | _ -> 0.0) parts)) v) s
    | [ q ] ->
        let knowns = List.filter_map (function `Known x -> Some x | _ -> None) parts in
        let fn u = fold (List.map (function `Known x -> x | _ -> u) parts) in
        if not (List.for_all Fl.finite knowns) then
          (* not monotone: a small format is tried value by value *)
          if f.bits <= 8 then
            let* u = List.to_seq (List.filter (fun u -> Fl.equal (fn u) v) (Fl.all_values f)) in
            m key (PFWidth (q, f.name)) (Obj.Float u) s
          else raise (Obj.Unsupported "matching float arithmetic whose known operands include inf or nan is not supported yet")
        else
        let specials = (if f.has_inf then [ neg_infinity; infinity ] else []) @ [ nan ] in
        let specials = List.filter (fun u -> Fl.equal (fn u) v) specials in
        let run =
          match Fl.solve f fn v with
          | None -> Seq.empty
          | Some (lo, hi) ->
              let n = Z.succ (Z.sub hi lo) in
              Seq.map
                (fun i -> Fl.value f (Z.add lo (Prp.permute key n i)))
                (Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero)
        in
        let* u = Seq.append run (List.to_seq specials) in
        m key (PFWidth (q, f.name)) (Obj.Float u) s
    | q :: _ ->
        (* the first unknown, at every value of its format *)
        let g = match q with PFWidth (_, g) -> Option.get (Fl.find g) | _ -> f in
        if g.bits > 8 then
          raise (Obj.Unsupported "matching float arithmetic with two unknown operands needs a small format for them, such as ?'a^f8 + ?'b^f8");
        let* u = List.to_seq (Fl.all_values g) in
        let* s' = m key (PFWidth (q, f.name)) (Obj.Float u) s in
        m_float key f op ps v s'

and m_vec ?(wrap = fun c -> c) key op ps xs s =
  let n = Array.length xs in
  let exception Mismatch in
  let rec obj_pat = function
    | Obj.Num z -> PNum z
    | Obj.Float x -> PFlt (if Fl.is_nan x then "nan" else if x = infinity then "inf" else if x = neg_infinity then "-inf" else Printf.sprintf "%h" x)
    | Obj.Vec a -> PVec (Array.to_list (Array.map obj_pat a))
    | _ -> raise Mismatch
  in
  let scalar q =
    kind_of q = Some 0 || kind_of q = Some 8 || (match Build.build q s with Some (Obj.Num _ | Obj.Float _) -> true | _ -> false)
  in
  let temps = ref [] in
  let rec proj j q =
    match q with
    | PVec qs -> if List.length qs = n then List.nth qs j else raise Mismatch
    | PVar x -> (
        match SMap.find_opt (var_key x) s with
        | Some (Obj.Vec a) when Array.length a = n -> obj_pat a.(j)
        | Some _ -> raise Mismatch
        | None ->
            if not (List.mem x !temps) then temps := x :: !temps;
            PVar (x ^ "#" ^ string_of_int j))
    | PWidth (q', w) -> PWidth (proj j q', w)
    | PFWidth (q', f) -> PFWidth (proj j q', f)
    | POp (((Add | Cat) as o), qs) -> POp (o, List.map (proj j) qs)
    | POp (Mul, qs) -> (
        (* the vector is the one factor that is visibly a vector, or else the
           one factor that is not visibly a number *)
        let visibly_vec q = kind_of q = Some 7 || (match Build.build q s with Some (Obj.Vec _) -> true | _ -> false) in
        let vecs = match List.filter visibly_vec qs with [ v ] -> [ v ] | _ -> List.filter (fun q -> not (scalar q)) qs in
        match vecs with
        | [ v ] -> POp (Mul, List.map (fun q -> if q == v then proj j q else q) qs)
        | [] -> raise Mismatch
        | _ -> raise (Obj.Unsupported "in a product with a vector, every factor but the vector must be a number"))
    | _ -> raise Mismatch
  in
  match List.init n (fun j -> proj j (POp (op, ps))) with
  | exception Mismatch -> Seq.empty
  | comps ->
      let rec each j comps s =
        match comps with
        | [] -> Seq.return s
        | c :: rest ->
            let* s' = m (Key.child key 4 j) (wrap c) xs.(j) s in
            each (j + 1) rest s'
      in
      let* s = each 0 comps s in
      (* put the temporaries back together *)
      Seq.return
        (List.fold_left
           (fun s x ->
             let parts = List.init n (fun j -> SMap.find_opt (var_key (x ^ "#" ^ string_of_int j)) s) in
             let s = List.fold_left (fun s j -> SMap.remove (var_key (x ^ "#" ^ string_of_int j)) s) s (List.init n Fun.id) in
             if List.mem None parts then s else SMap.add (var_key x) (Obj.Vec (Array.of_list (List.map Option.get parts))) s)
           s !temps)

(* the variables of q not bound in s *)
and free q s =
  let rec go = function
    | PVar x -> if SMap.mem (var_key x) s then [] else [ x ]
    | PList1 q | PSet1 q | PChar q | PIn q | PLang q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> go q
    | PSized (a, b) -> go a @ go b
    | PEntry (a, b) -> go a @ go b
    | PRep (a, b, c) -> go a @ go b @ go c
    | POp (_, qs) -> List.concat_map go qs
    | _ -> []
  in
  go q

and match_all key ps part s =
  let rec go j ps s =
    match ps with
    | [] -> Seq.return s
    | p :: ps' ->
        let* s' = m key p (part j) s in
        go (j + 1) ps' s'
  in
  go 0 ps s

let match_pat key p w s = Seq.filter_map settle (m key p w s)

(* Membership of a declared set that is not a language (Obj.Named): does
   its pattern match the object? *)
let named_key = lazy (Key.of_seed "two: membership")

let () =
  Obj.named_mem :=
    fun k w ->
      match Hashtbl.find_opt Build.set_patterns k with
      | Some p -> not (Seq.is_empty (match_pat (Lazy.force named_key) p w SMap.empty))
      | None -> false
