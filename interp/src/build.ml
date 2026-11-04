(* Substitution (doc/two.md §3.4): build the object a pattern describes
   under a substitution. None when it is undefined (an unbound variable, an
   overlap under \., an overflow, or a mix of kinds). *)
open Syntax

module SMap = Map.Make (String)

let var_key x = "?" ^ x
let in_width n v = Z.sign v >= 0 && Z.lt v (Z.shift_left Z.one n)

let rec build p s = try build_ p s with Obj.Conflict -> None

and build_ p (s : Obj.t SMap.t) =
  let open Obj in
  match p with
  | PNum n -> Some (Num n)
  | PSym r -> Some (Sym (sym_key r))
  | PVar x -> SMap.find_opt (var_key x) s
  | PType n -> Some (utype n)
  | PNil -> Some (List [])
  | PList1 q -> Option.map (fun v -> List [ v ]) (build q s)
  | PEmpty -> Some (Set [||])
  | PSet1 q -> Option.map (fun v -> set_of_list [ v ]) (build q s)
  | PEntry (k, v) -> (
      match (build k s, build v s) with Some k, Some v -> Some (Entry (k, v)) | _ -> None)
  | PWidth (q, n) -> (
      match build q s with Some (Num v) when in_width n v -> Some (Num v) | _ -> None)
  | POp (op, qs) -> (
      let vs = List.map (fun q -> build q s) qs in
      if List.exists Option.is_none vs then None
      else
        let vs = List.map Option.get vs in
        match vs with
        | List _ :: _ when List.for_all (function List _ -> true | _ -> false) vs ->
            Some (List (List.concat_map (function List l -> l | _ -> []) vs))
        | Num _ :: _ when op = Max && List.for_all (function Num _ -> true | _ -> false) vs ->
            Some (Num (List.fold_left (fun a -> function Num v -> Z.max a v | _ -> a) Z.zero vs))
        | _ when op = Max -> None
        | Num _ :: _ when List.for_all (function Num _ -> true | _ -> false) vs ->
            Some (Num (List.fold_left (fun a -> function Num v -> Z.add a v | _ -> a) Z.zero vs))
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
  | PCustom _ -> invalid_arg "build: custom variable not abstracted"
