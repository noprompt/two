(* A big-step interpreter for Two (doc/two.md §5, §6). [eval] returns the
   lazy stream of answers (object, substitution) of a control. *)
open Syntax

module SMap = Build.SMap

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
    | PChar q -> PChar (go q)
    | PIn q -> PIn (go q)
    | PEntry (k, v) -> PEntry (go k, go v)
    | POp (o, qs) -> POp (o, List.map go qs)
    | PWidth (q, w) -> PWidth (go q, w)
    | _ -> p
  in
  let p' = go p in
  (p', List.rev !occs)

(* in(S) occurrences inside a pattern used with get. *)
let rec has_in = function
  | PIn _ -> true
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) -> has_in q
  | PEntry (k, v) -> has_in k || has_in v
  | POp (_, qs) -> List.exists has_in qs
  | _ -> false

let abstract_in p =
  let ins = ref [] and n = ref 0 in
  let rec go p =
    match p with
    | PIn sp ->
        let f = "$" ^ string_of_int !n in
        incr n;
        ins := (f, sp) :: !ins;
        PVar f
    | PList1 q -> PList1 (go q)
    | PSet1 q -> PSet1 (go q)
    | PChar q -> PChar (go q)
    | PWidth (q, w) -> PWidth (go q, w)
    | PEntry (k, v) -> PEntry (go k, go v)
    | POp (o, qs) -> POp (o, List.map go qs)
    | _ -> p
  in
  let p' = go p in
  (p', List.rev !ins)

let clean occs s = List.fold_left (fun s (f, _, _) -> SMap.remove (Matcher.var_key f) s) s occs

let build = Build.build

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

let rule kind name = function
  | Some c -> c
  | None -> raise (Runtime ("kind " ^ kind ^ " has no " ^ name ^ " rule"))

let rec eval (prog : Resolve.program) c w s key : (Obj.t * sub) Stream.t =
  match c with
  | Nop _ -> Stream.single (w, s)
  | Get p when has_in p ->
      (* get in(S): each element of S, in seeded order. *)
      let p', ins = abstract_in p in
      let rec bind = function
        | [] -> Seq.return s
        | (f, sp) :: rest -> (
            match Build.build sp s with
            | Some set when Obj.is_set set ->
                Seq.flat_map
                  (fun e -> Seq.map (fun s' -> SMap.add (Matcher.var_key f) e s') (bind rest))
                  (Matcher.candidates (child key 15 0) set (PVar f) s)
            | _ -> Seq.empty)
      in
      let st = fair key (bind ins) in
      Stream.bind_i st (fun j s' -> eval prog (Get p') w s' (child key 16 j))
      |> Stream.map (fun (v, s'') -> (v, List.fold_left (fun s (f, _) -> SMap.remove (Matcher.var_key f) s) s'' ins))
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
  | One a -> Stream.first (eval prog a w s (child key 12 0))
  | Any a ->
      (* The arms of the |s directly inside, tried in a seeded order; the
         first arm with any answer gives all of its answers. *)
      let rec arms = function Alt (x, y) -> arms x @ arms y | c -> [ c ] in
      let body = match a with Group c -> c | c -> c in
      let ordered = Prp.shuffle (child key 13 0) (List.mapi (fun i c -> (i, c)) (arms body)) in
      let rec chain = function
        | [] -> Stream.Nil
        | (i, c) :: rest -> Stream.ifte (eval prog c w s (child key 14 i)) (lazy (chain rest))
      in
      chain ordered
  | Block a -> Stream.map (fun (w', _) -> (w', s)) (eval prog a w SMap.empty key)
  | New _ -> raise (Runtime "new is not implemented yet (doc/two.md §11)")
  | Exe r when Resolve.is_effect r.name ->
      raise (Runtime ("a pure computation reached the effect word " ^ word_key r))
  | Every a -> eval prog a w s key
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
          Stream.bind_i (eval prog (Block (rule kind "get" k.kget)) cur s (child key 8 0)) (fun j (r, _) ->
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
        | None -> (rule kind "new" k.knew, v)
        | Some cur -> (rule kind "set" k.kset, Obj.List [ v; cur ])
      in
      Stream.bind_i (eval prog (Block rule) input s (child key 10 0)) (fun j (st, _) ->
          writes prog rest (SMap.add ik st s) (child key 11 j))

(* Effect words (doc/two.md §5.6) run once, committed, one step after
   another, so each step's answers are a plain list. A step without effects
   is ordinary search, and must have exactly one answer unless it is wrapped
   in one or every. | runs every arm (one after another, in seeded order); a
   failing arm contributes nothing. An empty list is failure, and the last
   step that failed is remembered for the error message. *)

let last_failure = ref ""

(* Whether a control must run step by step: it calls an effect word, or it
   uses every, which hands each answer to the rest of the effect word. *)
let rec effectful = function
  | Exe r -> Resolve.is_effect r.name
  | Every _ -> true
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> effectful a || effectful b
  | Group a | Block a | One a | Any a -> effectful a
  | _ -> false

(* A step, on one line, for error messages. *)
let show c =
  let rec items = function Seq (a, b) -> items a @ items b | c -> [ c ] in
  String.concat "  "
    (List.map (fun c -> String.concat " " (List.map String.trim (Format.ctl c))) (items c))

let rec run prog c w s key : (Obj.t * sub) list =
  let fail c = last_failure := show c; [] in
  match c with
  | Every a when not (effectful a) ->
      (* every over a pure search: all of its answers, one after another *)
      let out = ref [] in
      Stream.iter (fun x -> out := x :: !out) (eval prog a w s key);
      (match List.rev !out with [] -> fail c | xs -> xs)
  | _ when not (effectful c) -> (
      let out = ref [] in
      Stream.iter ~limit:2 (fun x -> out := x :: !out) (eval prog c w s key);
      match List.rev !out with
      | [] -> fail c
      | [ x ] -> [ x ]
      | _ ->
          raise
            (Runtime
               ("this step has several answers inside an effect word; choose with one ( … ) or every ( … ): "
              ^ show c)))
  | Seq (a, b) ->
      List.concat (List.mapi (fun j (w', s') -> run prog b w' s' (child key 2 j)) (run prog a w s (child key 1 0)))
  | Alt _ ->
      let rec arms = function Alt (x, y) -> arms x @ arms y | x -> [ x ] in
      let ordered = Prp.shuffle (child key 13 0) (List.mapi (fun i x -> (i, x)) (arms c)) in
      List.concat_map (fun (i, x) -> run prog x w s (child key 14 i)) ordered
  | Soft (a, b) -> ( match run prog a w s (child key 4 0) with [] -> run prog b w s (child key 4 1) | rs -> rs)
  | Group a | Every a -> run prog a w s key
  | Block a -> List.map (fun (w', _) -> (w', s)) (run prog a w SMap.empty key)
  | One a -> ( match run prog a w s (child key 12 0) with r :: _ -> [ r ] | [] -> [])
  | Any a ->
      let rec arms = function Alt (x, y) -> arms x @ arms y | x -> [ x ] in
      let body = match a with Group x -> x | x -> x in
      let ordered = Prp.shuffle (child key 13 0) (List.mapi (fun i x -> (i, x)) (arms body)) in
      let rec first = function
        | [] -> []
        | (i, x) :: rest -> ( match run prog x w s (child key 14 i) with [] -> first rest | rs -> rs)
      in
      first ordered
  | Exe r -> (
      match Resolve.SMap.find_opt (word_key r) prog.Resolve.words with
      | Some (BBlock a) -> run prog (Block a) w s (child key 5 0)
      | Some (BInline a) -> run prog a w s (child key 5 1)
      | Some (BNative k) -> (
          match (Builtins.find k).run w with [] -> fail c | xs -> List.map (fun o -> (o, s)) xs)
      | None -> raise (Runtime ("unknown word " ^ word_key r)))
  | _ -> raise (Runtime ("unexpected control in an effect word: " ^ show c))
