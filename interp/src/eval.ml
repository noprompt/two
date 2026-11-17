(* A big-step interpreter for Two (doc/two.md §5, §6). [eval] returns the
   lazy stream of answers (object, substitution) of a control. *)
open Syntax

module SMap = Build.SMap

type sub = Matcher.sub

(* At most this many answers of a single [set] are collected and shuffled
   (an exact, fair plan). Larger matches are passed on in the order the
   matcher produces them, which is seeded for large ranges. *)
let shuffle_limit = 2000

let child key tag j = Key.child key tag j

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
    | PByte q -> PByte (go q)
    | PPack (f, q) -> PPack (f, go q)
    | PSized (a, b) -> PSized (go a, go b)
    | PIn q -> PIn (go q)
    | PRep (q, lo, hi) -> PRep (go q, go lo, go hi)
    | PEntry (k, v) -> PEntry (go k, go v)
    | PVec ps -> PVec (List.map go ps)
    | POp (o, qs) -> POp (o, List.map go qs)
    | PWidth (q, w) -> PWidth (go q, w)
    | PFWidth (q, f) -> PFWidth (go q, f)
    | _ -> p
  in
  let p' = go p in
  (p', List.rev !occs)

(* in(S) occurrences inside a pattern used with get. *)
let rec has_in = function
  | PIn _ -> true
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> has_in q
  | PSized (a, b) -> has_in a || has_in b
  | PEntry (k, v) -> has_in k || has_in v
  | PVec ps -> List.exists has_in ps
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
    | PByte q -> PByte (go q)
    | PPack (f, q) -> PPack (f, go q)
    | PSized (a, b) -> PSized (go a, go b)
    | PWidth (q, w) -> PWidth (go q, w)
    | PFWidth (q, f) -> PFWidth (go q, f)
    | PEntry (k, v) -> PEntry (go k, go v)
    | PVec ps -> PVec (List.map go ps)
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

(* die p: the program cannot run. Not a failure and not data: the whole run
   stops with the message (doc/two.md §5.1, §6). *)
exception Died of string

let die_message p s =
  match Build.build p s with
  | Some (Obj.Str v) -> Obj.utf8_encode v
  | Some o -> Obj.to_string o
  | None -> "(the message " ^ Format.pat p ^ " could not be built)"

let find_kind (prog : Resolve.program) k =
  match Resolve.SMap.find_opt k prog.kinds with
  | Some x -> x
  | None -> raise (Runtime ("unknown kind " ^ k))

let rule kind name = function
  | Some c -> c
  | None -> raise (Runtime ("kind " ^ kind ^ " has no " ^ name ^ " rule"))

(* Pure words compiled to OCaml (Compile), by word key: a compiled program
   registers them before it starts, and exe uses them instead of the
   word's text. *)
let compiled : (string, Obj.t -> Key.t -> Obj.t Stream.t) Hashtbl.t = Hashtbl.create 16
let register k f = Hashtbl.replace compiled k f

let rec eval (prog : Resolve.program) c w s key : (Obj.t * sub) Stream.t =
  match c with
  | Exe r when Hashtbl.mem compiled (word_key r) ->
      Stream.map (fun o -> (o, s)) ((Hashtbl.find compiled (word_key r)) w (child key 5 0))
  | Nop _ | Comment _ -> Stream.single (w, s)
  | Die p -> raise (Died (die_message p s))
  | Job _ -> raise (Runtime "job ( … ) starts a job, which only an effect word can do")
  | Get p when has_in p ->
      (* get in(S₁) … in(Sₖ): every combination of elements, numbered in
         mixed radix (one digit per set, the last varying fastest). Answer
         i is the combination numbered permute(key, N, i), so the order is
         spread over the whole product from the start, with nothing stored
         (doc/two.md §8.3). *)
      let p', ins = abstract_in p in
      let sets = List.map (fun (f, sp) -> (f, Build.build sp s)) ins in
      let bind =
        if List.exists (function _, Some set -> not (Obj.is_set set) | _, None -> true) sets then Seq.empty
        else
          let sets = List.map (fun (f, o) -> (f, Option.get o)) sets in
          let sizes = List.map (fun (_, set) -> Obj.size set) sets in
          let n = List.fold_left Z.mul Z.one sizes in
          let pkey = child key 15 0 in
          let digits = List.rev (List.combine sets sizes) in
          let decode j =
            fst
              (List.fold_left
                 (fun (acc, j) ((f, set), size) ->
                   (SMap.add (Matcher.var_key f) (Obj.unrank set (Z.erem j size)) acc, Z.ediv j size))
                 (s, j) digits)
          in
          Seq.map
            (fun i -> decode (Prp.permute pkey n i))
            (Seq.unfold (fun i -> if Z.geq i n then None else Some (i, Z.succ i)) Z.zero)
      in
      let st = fair key bind in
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
        if not (Key.bit key) then ((a, child key 3 0), (b, child key 3 1))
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
  | All a -> eval prog a w s key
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
   in one or all. | runs every arm (one after another, in seeded order); a
   failing arm contributes nothing. An empty list is failure, and the last
   step that failed is remembered for the error message. *)

let last_failed : ctl option ref = ref None

(* Whether a control must run step by step: it calls an effect word, or it
   uses all, which hands each answer to the rest of the effect word. *)
let rec effectful = function
  | Exe r -> Resolve.is_effect r.name
  | All _ | Job _ -> true
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> effectful a || effectful b
  | Group a | Block a | One a | Any a -> effectful a
  | _ -> false

(* A step, on one line, for error messages. *)
let show c =
  let rec items = function Seq (a, b) -> items a @ items b | c -> [ c ] in
  String.concat "  "
    (List.map (fun c -> String.concat " " (List.map String.trim (Format.ctl c))) (items c))

(* Effect words run on a work list, not on the OCaml stack, so a loop that
   recurses once per character runs in constant stack. A thread is the list
   of steps it still has to do. Markers record that a block ends (restore the
   outer variables), that the left arm of a ; reached its end, and that a
   one ( … ) found its first answer. The right arm of a ; waits underneath
   its left arm's threads, and runs only if none of them reached the mark. *)
type frame = Do of ctl | Restore of sub | Soft_mark of int | One_mark of int

type thread = { frames : frame list; w : Obj.t; s : sub; key : Key.t; owners : int list }
type pending = Go of thread | Else of int * thread

(* A job is an effect word running on its own work list, with its own
   copy of the variables (doc/two.md §5.6). Jobs take turns: one runs until
   a word would wait (Builtins.Wait) or it finishes, and then the seed
   picks the next among those that can go on. *)
type job = {
  id : int;
  advance : unit -> [ `Waiting of Builtins.wait | `Finished ];
  completed : int ref;
  result : Obj.t option ref;
  mutable state : [ `Ready | `Waiting of Builtins.wait * int | `Done ];
}

let run prog c w s key =
  let jobs : job list ref = ref [] and counter = ref 0 in
  let fail c = last_failed := Some c in
  let arms c = let rec go = function Alt (x, y) -> go x @ go y | x -> [ x ] in go c in
  let rec spawn c w s key =
    let id = !counter in
    incr counter;
    let marked = Hashtbl.create 16 and cancelled = Hashtbl.create 16 and next_id = ref 0 in
    let fresh () = incr next_id; !next_id in
    let work = ref [ Go { frames = [ Do c ]; w; s; key; owners = [] } ] in
    let completed = ref 0 and result = ref None in
    let push t = work := Go t :: !work in
    let push_all ts = List.iter push (List.rev ts) in
    let rec step t =
      if List.exists (Hashtbl.mem cancelled) t.owners then ()
      else
        match t.frames with
        | [] -> incr completed; if !result = None then result := Some t.w
        | Restore s0 :: rest -> step { t with frames = rest; s = s0 }
        | Soft_mark id :: rest -> Hashtbl.replace marked id (); step { t with frames = rest }
        | One_mark id :: rest ->
            Hashtbl.replace cancelled id ();
            step { t with frames = rest; owners = List.filter (( <> ) id) t.owners }
        | Do c :: rest -> (
            let key = child t.key 17 0 in
            let continue_with answers =
              push_all
                (List.mapi (fun j (w', s') -> { t with frames = rest; w = w'; s = s'; key = child key 18 j }) answers)
            in
            match c with
            | All a when not (effectful a) ->
                let out = ref [] in
                Stream.iter (fun x -> out := x :: !out) (eval prog a t.w t.s key);
                if !out = [] then fail c else continue_with (List.rev !out)
            | _ when not (effectful c) -> (
                let out = ref [] in
                Stream.iter ~limit:2 (fun x -> out := x :: !out) (eval prog c t.w t.s key);
                match List.rev !out with
                | [] -> fail c
                | [ (w', s') ] -> step { t with frames = rest; w = w'; s = s'; key }
                | _ ->
                    raise
                      (Runtime
                         ("this step has several answers inside an effect word; choose with one ( … ) or all ( … ): "
                        ^ show c)))
            | Seq (a, b) -> step { t with frames = Do a :: Do b :: rest }
            | Group a | All a -> step { t with frames = Do a :: rest }
            | Job a ->
                (* the new job starts with this one's object and variables *)
                let j = spawn a t.w t.s (child key 20 0) in
                step { t with frames = rest; w = Obj.Job j; key }
            | Block a ->
                (* A block in tail position needs no restore of its own: the
                   enclosing one overwrites it (so loops don't pile them up). *)
                let rest' = match rest with Restore _ :: _ -> rest | _ -> Restore t.s :: rest in
                step { t with frames = Do a :: rest'; s = SMap.empty }
            | Alt _ ->
                let ordered = Prp.shuffle (child key 13 0) (arms c) in
                push_all (List.map (fun a -> { t with frames = Do a :: rest; key = child key 14 (Hashtbl.hash a) }) ordered)
            | Soft (a, b) ->
                let id = fresh () in
                work := Else (id, { t with frames = Do b :: rest; key = child key 4 1 }) :: !work;
                push { t with frames = Do a :: Soft_mark id :: rest; key = child key 4 0 }
            | One a ->
                let id = fresh () in
                step { t with frames = Do a :: One_mark id :: rest; owners = id :: t.owners }
            | Any a ->
                let body = match a with Group x -> x | x -> x in
                let ordered = Prp.shuffle (child key 13 0) (arms body) in
                let chain = List.fold_right (fun x acc -> match acc with None -> Some x | Some y -> Some (Soft (x, y))) ordered None in
                (match chain with Some ch -> step { t with frames = Do ch :: rest } | None -> fail c)
            | Exe r -> (
                match Resolve.SMap.find_opt (word_key r) prog.Resolve.words with
                | Some (BBlock a) -> step { t with frames = Do (Block a) :: rest }
                | Some (BInline a) -> step { t with frames = Do a :: rest }
                | Some (BNative k) -> (
                    match (Builtins.find k).run t.w with
                    | [] -> fail c
                    | [ o ] -> step { t with frames = rest; w = o; key }
                    | os -> continue_with (List.map (fun o -> (o, t.s)) os)
                    | exception Builtins.Wait reason ->
                        (* the word did nothing yet: put this step back and let others run *)
                        push t;
                        raise (Builtins.Wait reason))
                | None -> raise (Runtime ("unknown word " ^ word_key r)))
            | _ -> raise (Runtime ("unexpected control in an effect word: " ^ show c)))
    in
    let rec loop () =
      match !work with
      | [] -> `Finished
      | Go t :: rest -> work := rest; step t; loop ()
      | Else (id, t) :: rest ->
          work := rest;
          if not (Hashtbl.mem marked id) then step t;
          loop ()
    in
    let advance () = try loop () with Builtins.Wait reason -> `Waiting reason in
    jobs := !jobs @ [ { id; advance; completed; result; state = `Ready } ];
    Hashtbl.replace Builtins.mailboxes id (ref []);
    if id > 0 then Builtins.many_jobs := true;
    id
  in
  Hashtbl.reset Builtins.mailboxes;
  Hashtbl.reset Builtins.finished;
  Hashtbl.reset Builtins.sleeping;
  Builtins.many_jobs := false;
  ignore (spawn c w s key);
  let main = List.hd !jobs in
  let sym x = Obj.Sym x and text m = Obj.Str (Obj.str_of_array (try Obj.utf8_decode m with Obj.Bad_utf8 -> [||])) in
  let finish (j : job) answer =
    j.state <- `Done;
    Hashtbl.replace Builtins.finished j.id answer;
    Hashtbl.remove Builtins.mailboxes j.id
  in
  let can_go (j : job) =
    match j.state with
    | `Ready -> true
    | `Done -> false
    | `Waiting (Builtins.Until_message, v) -> !Builtins.mail_version > v
    | `Waiting (Builtins.Until_job k, _) -> Hashtbl.mem Builtins.finished k
    | `Waiting (Builtins.Until_time t, _) -> Unix.gettimeofday () >= t
    | `Waiting (Builtins.Until_readable fd, _) -> ( match Unix.select [ fd ] [] [] 0.0 with [], _, _ -> false | _ -> true)
  in
  let tick = ref 0 in
  let rec schedule () =
    if main.state <> `Done then begin
      let live = List.filter (fun (j : job) -> j.state <> `Done) !jobs in
      Builtins.many_jobs := List.length live > 1;
      match List.filter can_go live with
      | [] ->
          (* nobody can go on: wait for the world, if anyone is waiting for it *)
          let fds = List.filter_map (fun (j : job) -> match j.state with `Waiting (Builtins.Until_readable fd, _) -> Some fd | _ -> None) live in
          let times = List.filter_map (fun (j : job) -> match j.state with `Waiting (Builtins.Until_time t, _) -> Some t | _ -> None) live in
          if fds = [] && times = [] then
            raise (Runtime "every job is waiting for a message or for another job, so none can go on (a deadlock)");
          let timeout = match times with [] -> -1.0 | _ -> Float.max 0.0 (List.fold_left Float.min infinity times -. Unix.gettimeofday ()) in
          (try ignore (Unix.select fds [] [] timeout) with Unix.Unix_error (Unix.EINTR, _, _) -> ());
          schedule ()
      | ready ->
          (* the seed picks whose turn it is *)
          incr tick;
          let n = List.length ready in
          let j = List.nth ready (if n = 1 then 0 else Z.to_int (Z.erem (Key.to_z (Key.child key 21 !tick)) (Z.of_int n))) in
          Builtins.current_job := j.id;
          let died m = if j.id = 0 then None else Some (Obj.List [ sym "std/job:died"; text m ]) in
          (match j.advance () with
           | `Waiting reason -> j.state <- `Waiting (reason, !Builtins.mail_version)
           | `Finished ->
               finish j
                 (match !(j.result) with
                  | Some r -> Obj.List [ sym "std/job:ok"; r ]
                  | None -> Obj.List [ sym "std/job:failed"; text (match !last_failed with Some c -> show c | None -> "") ])
           | exception (Died m as e) -> ( match died m with Some a -> finish j a | None -> raise e)
           | exception ((Runtime m | Matcher.Flounder m | Obj.Unsupported m | Failure m) as e) -> (
               match died m with Some a -> finish j a | None -> raise e));
          schedule ()
    end
  in
  schedule ();
  !(main.completed)

(* Formatted only when the program fails. *)
let last_failure () = match !last_failed with Some c -> show c | None -> ""
