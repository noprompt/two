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

let rec build p s = try build_ None p s with Obj.Conflict -> None

and build_ width p (s : Obj.t SMap.t) =
  let build q s = build_ width q s in
  let fits v =
    let ok = match width with Some w -> in_width w v | None -> fits_default v in
    if ok then Some (Obj.Num v) else None
  in
  let open Obj in
  match p with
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
  | PNil -> Some (List [])
  | PList1 q -> Option.map (fun v -> List [ v ]) (build q s)
  | PEmpty -> Some (Set [||])
  | PSet1 q -> Option.map (fun v -> set_of_list [ v ]) (build q s)
  | PEntry (k, v) -> (
      match (build k s, build v s) with Some k, Some v -> Some (Entry (k, v)) | _ -> None)
  | PWidth (q, w) -> (
      match build_ (Some w) q s with Some (Num v) when in_width w v -> Some (Num v) | _ -> None)
  | POp (op, qs) -> (
      let vs = List.map (fun q -> build q s) qs in
      if List.exists Option.is_none vs then None
      else
        let vs = List.map Option.get vs in
        if op = Add && not (List.for_all (function Num _ -> true | _ -> false) vs) then None
        else
        match vs with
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
  | PCustom _ -> invalid_arg "build: custom variable not abstracted"
