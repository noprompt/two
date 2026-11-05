(* Name resolution (doc/two.md §5.4).

   Words, symbols and kinds are resolved relative to the module they are
   written in: first that module, then each enclosing module. A leading /
   makes a reference absolute. After resolution every name_ref is absolute. *)
open Syntax

module SMap = Map.Make (String)
module SSet = Set.Make (String)

exception Error of string

type kind = { knew : ctl option; kset : ctl option; kget : ctl option; kend : ctl option }
type program = { words : body SMap.t; kinds : kind SMap.t }

let rec ancestors m =
  m :: (match List.rev m with [] -> [] | _ :: rest -> ancestors (List.rev rest))

let show r = (if r.absolute then "/" else "") ^ path_key r.path

type tables = {
  mutable modules : SSet.t;
  mutable raw_words : (string list * body) SMap.t;
  mutable raw_kinds : (string list * ctl option * ctl option * ctl option * ctl option) SMap.t;
}

let collect t ~root_kinds decls =
  let rec go m d =
    match d with
    | DModule (n, ds) ->
        let m' = m @ [ n ] in
        if SSet.mem (path_key m') t.modules then
          raise
            (Error
               (if List.exists (fun (b : Builtins.t) -> path_key b.path = path_key m') Builtins.all
                then "module " ^ path_key m' ^ " is a builtin module"
                else "module " ^ path_key m' ^ " is declared twice"));
        t.modules <- SSet.add (path_key m') t.modules;
        List.iter (go m') ds
    | DWord (n, b) ->
        if m = [] then raise (Error ("word ." ^ n ^ " must be inside a module"));
        let k = word_key { absolute = true; path = m; name = n } in
        if SMap.mem k t.raw_words then raise (Error ("word " ^ k ^ " is defined twice"));
        t.raw_words <- SMap.add k (m, b) t.raw_words
    | DComment _ -> ()
    | DKind (n, a, b, c, d) ->
        if m = [] && not root_kinds then
          raise (Error ("kind @" ^ n ^ " must be inside a module"));
        let k = kind_key { absolute = true; path = m; name = n } in
        if SMap.mem k t.raw_kinds then raise (Error ("kind " ^ k ^ " is defined twice"));
        t.raw_kinds <- SMap.add k (m, a, b, c, d) t.raw_kinds
  in
  List.iter (go []) decls

let find_in t m r ~exists ~what =
  let candidate a = { absolute = true; path = a @ r.path; name = r.name } in
  if r.absolute then
    let c = { r with absolute = true } in
    if exists c then c
    else raise (Error (Printf.sprintf "unknown %s %s" what (show r ^ r.name)))
  else
    match List.find_opt (fun a -> exists (candidate a)) (ancestors m) with
    | Some a -> candidate a
    | None ->
        raise
          (Error
             (Printf.sprintf "unknown %s %s (from module %s)" what
                (path_key r.path ^ (if r.path = [] then "" else "/") ^ r.name)
                (if m = [] then "/" else path_key m)))
  [@@ocaml.warning "-27"]

let resolve_word t m r =
  find_in t m r ~what:"word" ~exists:(fun c -> SMap.mem (word_key c) t.raw_words)

let resolve_kind t m r =
  find_in t m r ~what:"kind" ~exists:(fun c -> SMap.mem (kind_key c) t.raw_kinds)

let resolve_sym t m r =
  if r.path = [] && not r.absolute then { r with absolute = true; path = m }
  else
    let mod_exists c = SSet.mem (path_key c.path) t.modules in
    let c =
      find_in t m { r with name = r.name } ~what:"module for symbol"
        ~exists:mod_exists
    in
    c

let rec res_pat ?(inside = false) t m p =
  let deeper = res_pat in
  let res_pat = res_pat ~inside in
  match p with
  | PLang q -> PLang (deeper ~inside:true t m q)
  | PRep (q, lo, hi) -> PRep (res_pat t m q, res_pat t m lo, res_pat t m hi)
  | PCustom _ when inside -> raise (Error "^(…) cannot contain a custom variable")
  | PSym r -> PSym (resolve_sym t m r)
  | PCustom (k, x) -> PCustom (resolve_kind t m k, x)
  | PList1 q -> PList1 (res_pat t m q)
  | PSet1 q -> PSet1 (res_pat t m q)
  | PEntry (k, v) -> PEntry (res_pat t m k, res_pat t m v)
  | POp (o, qs) -> POp (o, List.map (res_pat t m) qs)
  | PWidth (q, n) -> PWidth (res_pat t m q, n)
  | PChar q -> PChar (res_pat t m q)
  | PIn q -> PIn (res_pat t m q)
  | PNum _ | PStr _ | PVar _ | PType _ | PNil | PEmpty -> p

(* get many(…) gives each member of the set it describes as an answer:
   it is get in(^(many(…))) (doc/two.md §3.3). *)
let rec unpack p =
  match p with
  | PRep _ -> PIn (PLang p)
  | PLang _ | PIn _ -> p
  | PList1 q -> PList1 (unpack q)
  | PSet1 q -> PSet1 (unpack q)
  | PChar q -> PChar (unpack q)
  | PWidth (q, w) -> PWidth (unpack q, w)
  | PEntry (k, v) -> PEntry (unpack k, unpack v)
  | POp (o, qs) -> POp (o, List.map unpack qs)
  | _ -> p

let rec res_ctl t m c =
  match c with
  | Get p -> Get (unpack (res_pat t m p))
  | Set p -> Set (res_pat t m p)
  | Nop _ | Comment _ -> c
  | Die p -> Die (res_pat t m p)
  | Seq (a, b) -> Seq (res_ctl t m a, res_ctl t m b)
  | Alt (a, b) -> Alt (res_ctl t m a, res_ctl t m b)
  | Soft (a, b) -> Soft (res_ctl t m a, res_ctl t m b)
  | Group a -> Group (res_ctl t m a)
  | Block a -> Block (res_ctl t m a)
  | Exe r -> Exe (resolve_word t m r)
  | New p -> New (res_pat t m p)
  | One a -> One (res_ctl t m a)
  | Any a -> Any (res_ctl t m a)
  | Every a -> Every (res_ctl t m a)

let is_effect name = String.length name > 0 && name.[0] = '!'

let rec effect_calls = function
  | Exe r when is_effect r.name -> [ word_key r ]
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> effect_calls a @ effect_calls b
  | Group a | Block a | One a | Any a | Every a -> effect_calls a
  | _ -> []

(* ! is honest both ways: a pure word calls no effect word, and an effect
   word calls at least one (doc/two.md §5.6). *)
let check_effects words kinds =
  SMap.iter
    (fun k b ->
      let name = match String.rindex_opt k '.' with Some i -> String.sub k (i + 1) (String.length k - i - 1) | None -> k in
      match b with
      | BBlock c | BInline c -> (
          match (is_effect name, effect_calls c) with
          | false, e :: _ -> raise (Error (Printf.sprintf "the pure word %s calls the effect word %s; make it an effect word (!%s)" k e name))
          | true, [] -> raise (Error (Printf.sprintf "the effect word %s calls no effect word; make it a pure word (.%s)" k (String.sub name 1 (String.length name - 1))))
          | _ -> ())
      | BNative _ -> ())
    words;
  SMap.iter
    (fun k r ->
      List.iter
        (function
          | Some c -> (
              match effect_calls c with
              | e :: _ -> raise (Error (Printf.sprintf "a rule of the kind %s calls the effect word %s; custom variables are pure" k e))
              | [] -> ())
          | None -> ())
        [ r.knew; r.kset; r.kget; r.kend ])
    kinds

let check_top decls =
  List.iter
    (function
      | DModule _ | DComment _ -> ()
      | _ -> raise (Error "only modules may appear at the top level"))
    decls

let program ~prelude decls =
  check_top decls;
  let t = { modules = SSet.singleton ""; raw_words = SMap.empty; raw_kinds = SMap.empty } in
  List.iter
    (fun (b : Builtins.t) ->
      t.modules <- SSet.add (path_key b.path) t.modules;
      let k = word_key { absolute = true; path = b.path; name = b.name } in
      t.raw_words <- SMap.add k (b.path, BNative k) t.raw_words)
    Builtins.all;
  collect t ~root_kinds:true prelude;
  collect t ~root_kinds:false decls;
  let words =
    SMap.map
      (fun (m, b) ->
        match b with
        | BBlock c -> BBlock (res_ctl t m c)
        | BInline c -> BInline (res_ctl t m c)
        | BNative _ -> b)
      t.raw_words
  in
  let kinds =
    SMap.map
      (fun (m, a, b, c, d) ->
        let r = Option.map (res_ctl t m) in
        { knew = r a; kset = r b; kget = r c; kend = r d })
      t.raw_kinds
  in
  check_effects words kinds;
  ({ words; kinds }, t)

(* Resolve something written at the top level, such as the input object or
   the entry word. *)
let pattern t p = res_pat t [] p
let word t r = resolve_word t [] r
