(* A big-step interpreter for Two (doc/two.md §5, §6). [eval] returns the
   lazy stream of answers (object, substitution) of a control. *)
open Syntax

module SMap = Matcher.SMap

type sub = Matcher.sub

(* At most this many answers of a single [set] are collected and shuffled
   (an exact, fair plan). Larger matches are passed on in the order the
   matcher produces them, which is seeded for large ranges. *)
let shuffle_limit = 2000

let child key tag j = Hashtbl.hash (key, tag, j)

(* Replace each custom variable occurrence by a fresh ? variable, keeping
   the occurrences in left-to-right order (§5.3). *)
let abstract p =
  let occs = ref [] and n = ref 0 in
  let rec go p =
    match p with
    | PCustom (r, inst) ->
        let f = "#" ^ string_of_int !n in
        incr n;
        occs := (f, kind_key r, inst) :: !occs;
        PVar f
    | PList1 q -> PList1 (go q)
    | PSet1 q -> PSet1 (go q)
    | POp (o, qs) -> POp (o, List.map go qs)
    | PWidth (q, w) -> PWidth (go q, w)
    | _ -> p
  in
  let p' = go p in
  (p', List.rev !occs)

let clean occs s = List.fold_left (fun s (f, _, _) -> SMap.remove (Matcher.var_key f) s) s occs

let in_width n v = Z.sign v >= 0 && Z.lt v (Z.shift_left Z.one n)

(* Substitution (§3.4): None when undefined. *)
let rec build p s =
  let open Obj in
  match p with
  | PNum n -> Some (Num n)
  | PSym r -> Some (Sym (sym_key r))
  | PVar x -> SMap.find_opt (Matcher.var_key x) s
  | PType n -> Some (utype n)
  | PNil -> Some (List [])
  | PList1 q -> Option.map (fun v -> List [ v ]) (build q s)
  | PEmpty -> Some (Set [])
  | PSet1 q -> Option.map (fun v -> set_of_list [ v ]) (build q s)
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
        | Num _ :: _ when List.for_all (function Num _ -> true | _ -> false) vs ->
            Some (Num (List.fold_left (fun a -> function Num v -> Z.add a v | _ -> a) Z.zero vs))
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

(* Collect up to [shuffle_limit] matches and shuffle them; pass larger
   matches on lazily. *)
let fair key (sq : sub Seq.t) =
  let rec take n sq acc =
    if n = 0 then `More (List.rev acc, sq)
    else
      match sq () with
      | Seq.Nil -> `All (List.rev acc)
      | Seq.Cons (x, r) -> take (n - 1) r (x :: acc)
  in
  match take (shuffle_limit + 1) sq [] with
  | `All l -> Stream.of_list (Prp.shuffle key l)
  | `More (l, rest) -> Stream.of_seq (Seq.append (List.to_seq l) rest)

exception Runtime of string

let find_kind (prog : Resolve.program) k =
  match Resolve.SMap.find_opt k prog.kinds with
  | Some x -> x
  | None -> raise (Runtime ("unknown kind " ^ k))

let rec eval (prog : Resolve.program) c w s key : (Obj.t * sub) Stream.t =
  match c with
  | Nop _ -> Stream.single (w, s)
  | Get p ->
      let p', occs = abstract p in
      Stream.bind_i (reads prog occs s key) (fun _ s' ->
          match build p' s' with
          | Some v -> Stream.single (v, clean occs s')
          | None -> Stream.Nil)
  | Set p ->
      let p', occs = abstract p in
      let matches = fair key (Matcher.match_pat key p' w s) in
      Stream.bind_i matches (fun j s' ->
          Stream.map (fun s'' -> (w, clean occs s'')) (writes prog occs s' (child key 7 j)))
  | Seq (a, b) ->
      Stream.bind_i (eval prog a w s (child key 1 0)) (fun j (w', s') ->
          eval prog b w' s' (child key 2 j))
  | Alt (a, b) ->
      let (x, kx), (y, ky) =
        if key land 1 = 0 then ((a, child key 3 0), (b, child key 3 1))
        else ((b, child key 3 1), (a, child key 3 0))
      in
      Stream.mplus (eval prog x w s kx) (lazy (eval prog y w s ky))
  | Soft (a, b) ->
      Stream.ifte (eval prog a w s (child key 4 0)) (lazy (eval prog b w s (child key 4 1)))
  | Group a -> eval prog a w s key
  | Block a -> Stream.map (fun (w', _) -> (w', s)) (eval prog a w SMap.empty key)
  | Exe r ->
      Stream.delay (fun () ->
          match Resolve.SMap.find_opt (word_key r) prog.words with
          | Some (BBlock a) -> eval prog (Block a) w s (child key 5 0)
          | Some (BInline a) -> eval prog a w s (child key 5 1)
          | Some (BNative k) ->
              Stream.of_list (List.map (fun o -> (o, s)) ((Builtins.find k).run w))
          | None -> raise (Runtime ("unknown word " ^ word_key r)))

(* get: run each occurrence's get rule, left to right. *)
and reads prog occs s key =
  match occs with
  | [] -> Stream.single s
  | (f, kind, inst) :: rest -> (
      let ik = kind ^ "/" ^ inst in
      match SMap.find_opt ik s with
      | None -> Stream.Nil
      | Some cur ->
          let k = find_kind prog kind in
          Stream.bind_i (eval prog (Block k.kget) cur s (child key 8 0)) (fun j (r, _) ->
              match r with
              | Obj.List [ out; st ] ->
                  reads prog rest (SMap.add (Matcher.var_key f) out (SMap.add ik st s)) (child key 9 j)
              | _ -> Stream.Nil))

(* set: run each occurrence's new or set rule, left to right. *)
and writes prog occs s key =
  match occs with
  | [] -> Stream.single s
  | (f, kind, inst) :: rest ->
      let ik = kind ^ "/" ^ inst in
      let v = SMap.find (Matcher.var_key f) s in
      let k = find_kind prog kind in
      let rule, input =
        match SMap.find_opt ik s with
        | None -> (k.knew, v)
        | Some cur -> (k.kset, Obj.List [ v; cur ])
      in
      Stream.bind_i (eval prog (Block rule) input s (child key 10 0)) (fun j (st, _) ->
          writes prog rest (SMap.add ik st s) (child key 11 j))
