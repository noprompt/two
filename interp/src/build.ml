(* Substitution (doc/two.md §3.4): build the object a pattern describes
   under a substitution. None when it is undefined (an unbound variable, an
   overlap under \., an overflow, or a mix of kinds). *)
open Syntax

module SMap = Map.Make (String)

let var_key x = "?" ^ x
(* A number is checked against its innermost enclosing width. With none
   written it may be anything that fits in 64 bits, signed or unsigned
   (doc/two.md §2). Numbers that matching has to discover are unsigned
   unless a width says otherwise: see [discover]. *)
let default_bits = 64
let default_lo = Z.neg (Z.shift_left Z.one (default_bits - 1))
let default_hi = Z.pred (Z.shift_left Z.one default_bits)
let fits_default v = Z.leq default_lo v && Z.leq v default_hi

(* The range a number found by matching may take, given its operand. *)
let discover = function
  | PWidth (_, w) -> (width_lo w, width_hi w)
  | _ -> (Z.zero, default_hi)

(* Declared sets (^name p), by full name: their resolved patterns, and their
   values once computed. *)
let set_patterns : (string, pat) Hashtbl.t = Hashtbl.create 16
let set_cache : (string, Obj.t) Hashtbl.t = Hashtbl.create 16
let in_progress : (string, unit) Hashtbl.t = Hashtbl.create 16

(* Floats are added and multiplied left to right, rounding at each step in
   the format in force: float addition is not associative, so the order
   written is the order computed. max and min follow totalOrder. *)
let fold_floats fw op xs =
  match (op, xs) with
  | _, [] -> None
  | (Add | Cat), x :: rest -> Some (List.fold_left (Fl.add fw) (Fl.fit fw x) rest)
  | Mul, x :: rest -> Some (List.fold_left (Fl.mul fw) (Fl.fit fw x) rest)
  | Max, x :: rest -> Some (List.fold_left (fun a b -> if Fl.compare a b >= 0 then a else b) x rest)
  | Min, x :: rest -> Some (List.fold_left (fun a b -> if Fl.compare a b <= 0 then a else b) x rest)
  | Disj, _ -> None

let rec build p s = try build_ None Fl.f64 p s with Obj.Conflict -> None

(* Build with a float format in force, as p^f32 does. *)
and build_in fw p s = try build_ None fw p s with Obj.Conflict -> None

and build_ width fw p (s : Obj.t SMap.t) =
  let build q s = build_ width fw q s in
  let fits v =
    let ok = match width with Some w -> in_width w v | None -> fits_default v in
    if ok then Some (Obj.Num v) else None
  in
  (* numbers of one kind, combined: integers checked against the width,
     floats rounded in the format *)
  let scal op parts =
    if parts <> [] && List.for_all (function Obj.Num _ -> true | _ -> false) parts then
      let zs = List.map (function Obj.Num v -> v | _ -> Z.zero) parts in
      match op with
      | Add | Cat -> fits (List.fold_left Z.add Z.zero zs)
      | Mul -> fits (List.fold_left Z.mul Z.one zs)
      | _ -> None
    else if parts <> [] && List.for_all (function Obj.Float _ -> true | _ -> false) parts then
      Option.map (fun x -> Obj.Float x) (fold_floats fw op (List.map (function Obj.Float x -> x | _ -> 0.0) parts))
    else None
  in
  let open Obj in
  match p with
  | PWord _ -> assert false
  | PNum n -> fits n
  | PStr a -> Some (Str (str_of_array a))
  | PChar q -> (
      match build q s with
      | Some (Num c) when Z.fits_int c && is_char (Z.to_int c) ->
          Some (Str (str_of_array [| Z.to_int c |]))
      | _ -> None)
  | PSym r -> Some (Sym (sym_key r))
  | PVar x -> SMap.find_opt (var_key x) s
  | PType w -> Some (range (width_lo w) (width_hi w) [])
  | PSetRef r -> set_value (set_key r)
  | PNil -> Some (List [])
  | PList1 q -> Option.map (fun v -> List [ v ]) (build q s)
  | PEmpty -> Some (Set [||])
  | PSet1 q -> Option.map (fun v -> set_of_list [ v ]) (build q s)
  | PEntry (k, v) -> (
      match (build k s, build v s) with Some k, Some v -> Some (Entry (k, v)) | _ -> None)
  | PVec ps ->
      let vs = List.map (fun q -> build q s) ps in
      if List.mem None vs then None else Some (Vec (Array.of_list (List.map Option.get vs)))
  | PWidth (q, w) -> (
      match build_ (Some w) fw q s with Some (Num v) when in_width w v -> Some (Num v) | _ -> None)
  | PFlt t -> Option.map (fun x -> Float x) (Fl.of_literal fw t)
  | PBytes b -> Some (bytes_of_string b)
  | PByte q -> (
      match build q s with
      | Some (Num z) when Z.sign z >= 0 && Z.leq z (Z.of_int 255) -> Some (bytes_of_string (String.make 1 (Char.chr (Z.to_int z))))
      | _ -> None)
  | PPack (f, q) -> Option.bind (build q s) (fun v -> Option.map bytes_of_string (Pack.encode f v))
  | PSized (n, q) -> (
      (* the count must already be known, and right *)
      match (build n s, build q s) with
      | Some (Num k), Some v ->
          let len = match v with Str t -> Some t.len | List l -> Some (List.length l) | Bytes b -> Some b.blen | _ -> None in
          if len = Some (try Z.to_int k with Z.Overflow -> -1) then Some v else None
      | _ -> None)
  | PFType f -> Some (float_set f)
  | PFWidth (q, f) -> (
      (* floats inside are rounded in the format; a vector's components are checked too *)
      let f = Option.get (Fl.find f) in
      let rec ok = function Float x -> Fl.representable f x | Vec a -> Array.for_all ok a | _ -> false in
      match build_ width f q s with Some v when ok v -> Some v | _ -> None)
  | POp (op, qs) -> (
      let vs = List.map (fun q -> build q s) qs in
      if List.exists Option.is_none vs then None
      else
        let vs = List.map Option.get vs in
        if List.exists (function Vec _ -> true | _ -> false) vs then vec_op op vs scal
        else if List.for_all (function Float _ -> true | _ -> false) vs then scal op vs
        else if op = Add && not (List.for_all (function Num _ -> true | _ -> false) vs) then None
        else
        match vs with
        | Bytes _ :: _ when List.for_all (function Bytes _ -> true | _ -> false) vs && (op = Cat || op = Disj) ->
            Some (bytes_of_string (String.concat "" (List.map (function Bytes b -> bytes_to_string b | _ -> "") vs)))
        | Str _ :: _ when List.for_all (function Str _ -> true | _ -> false) vs ->
            Some (Str (str_concat (List.filter_map (function Str v -> Some v | _ -> None) vs)))
        | List _ :: _ when List.for_all (function List _ -> true | _ -> false) vs ->
            Some (List (List.concat_map (function List l -> l | _ -> []) vs))
        | Num v0 :: _ when (op = Max || op = Min) && List.for_all (function Num _ -> true | _ -> false) vs ->
            let pick = if op = Max then Z.max else Z.min in
            fits (List.fold_left (fun a -> function Num v -> pick a v | _ -> a) v0 vs)
        | _ when op = Max || op = Min -> None
        | Num _ :: _ when op = Mul && List.for_all (function Num _ -> true | _ -> false) vs ->
            fits (List.fold_left (fun a -> function Num v -> Z.mul a v | _ -> a) Z.one vs)
        | _ when op = Mul -> None
        | Num _ :: _ when List.for_all (function Num _ -> true | _ -> false) vs ->
            fits (List.fold_left (fun a -> function Num v -> Z.add a v | _ -> a) Z.zero vs)
        | _ when vs <> [] && List.for_all (function Set _ -> true | _ -> false) vs ->
            (* All listed: one sort instead of repeated unions. *)
            let all = List.concat_map (function Set a -> Array.to_list a | _ -> []) vs in
            let u = set_of_list all in
            if op = Disj && size u <> Z.of_int (List.length all) then None else Some u
        | v :: rest when List.for_all is_set vs ->
            List.fold_left
              (fun acc b ->
                match acc with
                | None -> None
                | Some a ->
                    if op = Disj && not (disjoint a b) then None else Some (union a b))
              (Some v) rest
        | _ -> None)
  | PIn _ -> None
  | PRep _ -> None (* get uses in(^(many(…))): see Resolve.unpack *)
  | PLang q -> lang q s
  | PCustom _ -> invalid_arg "build: custom variable not abstracted"

(* Vectors behave like numbers, one component at a time (doc/two.md §2):
   + and . add vectors of one size elementwise, and * scales one vector by
   numbers. Each component is checked against the width in force. *)
and vec_op op vs scal =
  let open Obj in
  let comps = function Vec a -> Some a | _ -> None in
  let scalar = function Num _ | Float _ -> true | _ -> false in
  match op with
  | Add | Cat -> (
      match List.map comps vs with
      | Some a :: rest when List.for_all (function Some b -> Array.length b = Array.length a | None -> false) rest ->
          let all = List.map Option.get (Some a :: rest) in
          let out =
            Array.init (Array.length a) (fun j ->
                let parts = List.map (fun b -> b.(j)) all in
                if List.for_all scalar parts then scal Add parts
                else if List.for_all (function Vec _ -> true | _ -> false) parts then vec_op op parts scal
                else None)
          in
          if Array.exists Option.is_none out then None else Some (Vec (Array.map Option.get out))
      | _ -> None)
  | Mul -> (
      match List.partition (function Vec _ -> true | _ -> false) vs with
      | [ Vec a ], scalars when List.for_all scalar scalars ->
          let out =
            Array.map
              (function Vec _ as v -> vec_op Mul (v :: scalars) scal | x when scalar x -> scal Mul (scalars @ [ x ]) | _ -> None)
              a
          in
          if Array.exists Option.is_none out then None else Some (Vec (Array.map Option.get out))
      | _ -> None)
  | _ -> None

(* The value of a declared set: a built-in set of characters; in(S) alone
   is S; strings or lists are a language, like ^(p); a pattern with no
   choices is the set of its one object. Anything else, and any set that
   refers to itself, is a Named set, whose membership is a match against its
   pattern (Matcher installs that). *)
and set_value key =
  match Obj.builtin_set key with
  | Some v -> Some v
  | None -> (
      match Hashtbl.find_opt set_cache key with
      | Some v -> Some v
      | None when Hashtbl.mem in_progress key -> Some (Obj.Named key)
      | None -> (
          match Hashtbl.find_opt set_patterns key with
          | None -> None
          | Some p ->
              Hashtbl.add in_progress key ();
              let attempt f = try f () with Obj.Unsupported _ | Obj.Conflict -> None in
              let v =
                match p with
                | PIn q -> attempt (fun () -> match build q SMap.empty with Some v when Obj.is_set v -> Some v | _ -> None)
                | _ -> (
                    match attempt (fun () -> build p SMap.empty) with
                    | Some v -> Some (Obj.set_of_list [ v ])
                    | None -> attempt (fun () -> lang p SMap.empty))
              in
              Hashtbl.remove in_progress key;
              (* a value computed while a self-reference stood in as Named would
                 be inconsistent with the self-reference: use Named for both *)
              let v = match v with Some v when not (mentions key v) -> v | _ -> Obj.Named key in
              (* a union keeps its name: its membership is its pattern's *)
              let v = match v with Obj.Lang l -> Obj.Lang { l with lname = Some key } | Obj.Union _ -> Obj.Named key | v -> v in
              Hashtbl.replace set_cache key v;
              Some v))

and mentions key v =
  let rec rx = function
    | Obj.RAtom s | Obj.RIn (s, _) -> obj s
    | Obj.RCat (a, b) | Obj.RAlt (a, b) -> rx a || rx b
    | Obj.RRep (r, _, _) -> rx r
    | _ -> false
  and obj = function
    | Obj.Named k -> k = key
    | Obj.Lang l -> rx l.rx
    | Obj.Set xs -> Array.exists obj xs
    | Obj.List xs -> List.exists obj xs
    | Obj.Entry (a, b) -> obj a || obj b
    | _ -> false
  in
  obj v

(* ^(p): the strings or lists p describes, as a regular language. Pieces
   that are not many(…) or in(…) are built as usual, so bound variables
   may appear; an unbound one makes the whole pattern undefined. A finite
   language with few members is listed, like a small range. *)
and lang q s =
  let open Obj in
  let ( let* ) = Option.bind in
  let bad m = raise (Unsupported m) in
  let kind_of_obj = function Str _ -> Some `Str | List _ -> Some `List | _ -> None in
  let word v =
    match v with
    | Str a -> List.fold_left (fun r i -> rcat r (RAtom (Set [| Num (Z.of_int (str_get a i)) |]))) REps (List.init a.len Fun.id)
    | List xs -> List.fold_left (fun r x -> rcat r (RAtom (Set [| x |]))) REps xs
    | _ -> bad ("^(…) describes strings or lists, so it cannot contain " ^ to_string v)
  in
  let agree k1 k2 =
    match (k1, k2) with
    | None, k | k, None -> k
    | Some a, Some b when a = b -> k1
    | _ -> bad "^(…) mixes strings and lists"
  in
  let of_set set =
    match set with
    (* one character from a set of characters: one atom, tested by code point *)
    | Set xs when Array.length xs > 0 && Array.for_all (fun x -> code_of x <> None) xs ->
        (Some `Str, RIn (set, RAtom (Set (Array.map (fun x -> Num (Z.of_int (Option.get (code_of x)))) xs))))
    | Chars _ -> (Some `Str, RIn (set, RAtom set))
    | Set xs ->
        let k = Array.fold_left (fun k x -> agree k (match kind_of_obj x with Some k -> Some k | None -> ignore (word x); None)) None xs in
        (k, RIn (set, Array.fold_left (fun r x -> ralt r (word x)) RNone xs))
    | Lang l when l.ex = [] -> (Some l.lkind, RIn (set, l.rx))
    | Lang _ -> bad "in(…) inside ^(…) cannot use a set with members removed"
    | Range _ -> bad "in(…) inside ^(…) needs a set of strings or lists (char(in(^u21)) for characters)"
    | _ -> bad "in(…) needs a set"
  in
  let rec compile q =
    match q with
    | PStr _ -> let* v = build q s in Some (Some `Str, word v)
    | PChar (PIn sp) ->
        let* set = build sp s in
        if is_set set then Some (Some `Str, RAtom set) else None
    | PChar c -> let* v = build c s in Some (Some `Str, RAtom (Set [| v |]))
    | PNil -> Some (Some `List, REps)
    | PList1 (PIn sp) ->
        let* set = build sp s in
        if is_set set then Some (Some `List, RAtom set) else None
    | PList1 e -> let* v = build e s in Some (Some `List, RAtom (Set [| v |]))
    | POp (Cat, ps) ->
        List.fold_left
          (fun acc p ->
            let* k1, r1 = acc in
            let* k2, r2 = compile p in
            Some (agree k1 k2, rcat r1 r2))
          (Some (None, REps)) ps
    | PRep (p, lo, hi) -> (
        let* k, r = compile p in
        match (build lo s, build hi s) with
        | Some (Num l), Some (Num h) when Z.geq l Z.zero && Z.leq l h -> Some (k, rrep r l (Z.min h rep_max))
        | Some (Num _), Some (Num _) -> Some (k, RNone)
        | _ -> None)
    | PIn sp -> let* set = build sp s in Some (of_set set)
    | _ -> (
        let* v = build q s in
        match v with Lang _ | Set _ -> Some (of_set v) | _ -> Some (kind_of_obj v, word v))
  in
  let* k, r = compile q in
  let k =
    match k with
    | Some k -> k
    | None -> bad "^(…) must show whether it describes strings or lists: begin it with \"\" . or [] ."
  in
  (* list a finite language with few members *)
  let limit = 4096 in
  let rec words r =
    match r with
    | RNone -> Some []
    | REps -> Some [ [] ]
    | RAtom (Set xs) -> Some (List.map (fun x -> [ x ]) (Array.to_list xs))
    | RAtom _ -> None
    | RIn (_, r) -> words r
    | RRep (r, lo, hi) ->
        let* ws = words r in
        if ws = [] then Some (if Z.equal lo Z.zero then [ [] ] else [])
        else if Z.gt hi (Z.of_int 64) then None
        else
          (* the words of r, k times over, for every k from lo to hi *)
          let rec power k = if k = 0 then Some [ [] ] else let* p = power (k - 1) in
            if List.length p * List.length ws > limit then None else Some (List.concat_map (fun u -> List.map (fun v -> u @ v) ws) p) in
          List.fold_left
            (fun acc k -> let* acc = acc in let* p = power k in if List.length acc + List.length p > limit then None else Some (acc @ p))
            (Some []) (List.init (Z.to_int hi - Z.to_int lo + 1) (fun i -> Z.to_int lo + i))
    | RAlt (a, b) -> let* x = words a in let* y = words b in Some (x @ y)
    | RCat (a, b) ->
        let* x = words a in
        let* y = words b in
        if List.length x * List.length y > limit then None
        else Some (List.concat_map (fun u -> List.map (fun v -> u @ v) y) x)
  in
  let obj atoms =
    match k with
    | `List -> List atoms
    | `Str -> (
        let cps = List.map (function Num c when Z.fits_int c && is_char (Z.to_int c) -> Some (Z.to_int c) | _ -> None) atoms in
        if List.mem None cps then raise Conflict else Str (str_of_array (Array.of_list (List.map Option.get cps))))
  in
  match words r with
  | Some ws when List.length ws <= limit -> Some (set_of_list (List.filter_map (fun w -> try Some (obj w) with Conflict -> None) ws))
  | _ -> Some (Lang { lkind = k; rx = r; ex = []; lname = None })
