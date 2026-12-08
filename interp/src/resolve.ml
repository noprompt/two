(* Name resolution (doc/two.md §5.4).

   A file is a module, named by its path from the project root. A name
   written without a module (.word, :sym, @kind) belongs to the file's own
   module (a kind may also come from the prelude). A name with a module
   (json.decode, std/io!read) must name the file's own module or one it
   requires with req. After resolution every name_ref is absolute. *)
open Syntax

module SMap = Map.Make (String)
module SSet = Set.Make (String)

exception Error of string

type kind = { knew : ctl option; kset : ctl option; kget : ctl option; kend : ctl option }
type program = { words : body SMap.t; kinds : kind SMap.t }

(* A loaded file: its module path, the modules it requires, its declarations. *)
type source = { spath : string list; reqs : string list list; decls : decl list }

type tables = {
  mutable modules : SSet.t;
  mutable visible : SSet.t SMap.t;   (* module → the modules its file may name *)
  mutable raw_words : (string list * body) SMap.t;
  mutable raw_kinds : (string list * ctl option * ctl option * ctl option * ctl option) SMap.t;
  mutable raw_sets : (string list * pat) SMap.t;
}

(* The top level (the command line's --main and --input) sees every module. *)
let top = [ "" ]

let collect t m decls =
  List.iter
    (function
      | DWord (n, b) ->
          let k = word_key { absolute = true; path = m; name = n } in
          if SMap.mem k t.raw_words then raise (Error ("word " ^ k ^ " is defined twice"));
          t.raw_words <- SMap.add k (m, b) t.raw_words
      | DKind (n, a, b, c, d, _) ->
          let k = kind_key { absolute = true; path = m; name = n } in
          if SMap.mem k t.raw_kinds then raise (Error ("kind " ^ k ^ " is defined twice"));
          t.raw_kinds <- SMap.add k (m, a, b, c, d) t.raw_kinds
      | DSet (n, p) ->
          let k = set_key { absolute = true; path = m; name = n } in
          if SMap.mem k t.raw_sets then raise (Error ("set " ^ k ^ " is declared twice"));
          t.raw_sets <- SMap.add k (m, p) t.raw_sets
      | DComment _ | DReq _ -> ())
    decls

let show_ref r =
  let sep = if String.length r.name > 0 && r.name.[0] = '!' then "" else "." in
  (if r.path = [] then "" else path_key r.path) ^ sep ^ r.name

let find_in t m r ~exists ~what =
  let show_ref = if what = "kind" then kind_key else show_ref in
  let own = { absolute = true; path = (if r.path = [] then m else r.path); name = r.name } in
  if r.path = [] then
    if exists own then own
    else
      let prelude = { own with path = [] } in
      if exists prelude then prelude
      else raise (Error (Printf.sprintf "unknown %s %s in module %s" what r.name (path_key m)))
  else
    let p = path_key r.path in
    let may = m = top || p = path_key m || SSet.mem p (try SMap.find (path_key m) t.visible with Not_found -> SSet.empty) in
    if not may then
      raise (Error (Printf.sprintf "module %s uses %s without requiring it: add req %s" (path_key m) p p))
    else if not (SSet.mem p t.modules) then
      raise (Error (Printf.sprintf "unknown module %s (in %s)" p (show_ref r)))
    else if exists own then own
    else raise (Error (Printf.sprintf "unknown %s %s" what (show_ref r)))

let resolve_word t m r =
  find_in t m r ~what:"word" ~exists:(fun c -> SMap.mem (word_key c) t.raw_words)

let resolve_kind t m r =
  find_in t m r ~what:"kind" ~exists:(fun c -> SMap.mem (kind_key c) t.raw_kinds)

(* The character sets used to be global names: say where they went. *)
let moved =
  [ ("utf8", "std/unicode^char"); ("unicode", "std/unicode^char"); ("ascii", "std/ascii^char"); ("latin1", "std/latin1^char");
    ("digit", "std/ascii^digit or std/unicode^digit"); ("lower", "std/ascii^lower or std/unicode^lower");
    ("upper", "std/ascii^upper or std/unicode^upper"); ("alpha", "std/ascii^alpha or std/unicode^letter");
    ("alnum", "std/ascii^alnum"); ("space", "std/ascii^space or std/unicode^space");
    ("punct", "std/ascii^punct or std/unicode^punct"); ("control", "std/ascii^control or std/unicode^control") ]

let resolve_set t m r =
  try
    find_in t m r ~what:"set" ~exists:(fun c ->
        SMap.mem (set_key c) t.raw_sets || Obj.builtin_set (set_key c) <> None)
  with Error msg when r.path = [] && List.mem_assoc r.name moved ->
    raise (Error (msg ^ "; the character sets live in modules now: " ^ List.assoc r.name moved ^ " (with req)"))

let resolve_sym t m r =
  if r.path = [] then { r with absolute = true; path = m }
  else find_in t m r ~what:"module for symbol" ~exists:(fun _ -> true)

let rec res_pat ?(inside = false) t m p =
  let deeper = res_pat in
  let res_pat = res_pat ~inside in
  match p with
  | PLang q -> PLang (deeper ~inside:true t m q)
  | PRep (q, lo, hi) -> PRep (res_pat t m q, res_pat t m lo, res_pat t m hi)
  | PCustom _ when inside -> raise (Error "^(…) cannot contain a custom variable")
  | PSym r -> PSym (resolve_sym t m r)
  | PWord _ -> assert false
  | PSetRef r -> PSetRef (resolve_set t m r)
  | PCustom (k, x) -> PCustom (resolve_kind t m k, x)
  | PList1 q -> PList1 (res_pat t m q)
  | PSet1 q -> PSet1 (res_pat t m q)
  | PEntry (k, v) -> PEntry (res_pat t m k, res_pat t m v)
  | PVec ps -> PVec (List.map (res_pat t m) ps)
  | POp (o, qs) -> POp (o, List.map (res_pat t m) qs)
  | PWidth (q, n) -> PWidth (res_pat t m q, n)
  | PFWidth (q, f) -> PFWidth (res_pat t m q, f)
  | PFlt _ | PFType _ -> p
  | PChar q -> PChar (res_pat t m q)
  | PByte q -> PByte (res_pat t m q)
  | PPack (f, q) -> PPack (f, res_pat t m q)
  | PSized (n, q) -> PSized (res_pat t m n, res_pat t m q)
  | PBytes _ -> p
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
  | PByte q -> PByte (unpack q)
  | PPack (f, q) -> PPack (f, unpack q)
  | PSized (n, q) -> PSized (unpack n, unpack q)
  | PWidth (q, w) -> PWidth (unpack q, w)
  | PFWidth (q, f) -> PFWidth (unpack q, f)
  | PEntry (k, v) -> PEntry (unpack k, unpack v)
  | PVec ps -> PVec (List.map unpack ps)
  | POp (o, qs) -> POp (o, List.map unpack qs)
  | _ -> p

let rec res_ctl t m c =
  match c with
  | Get p -> Get (unpack (res_pat t m p))
  | Set p -> Set (res_pat t m p)
  | Comment _ -> c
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
  | All a -> All (res_ctl t m a)
  | Job a -> Job (res_ctl t m a)

let is_effect name = String.length name > 0 && name.[0] = '!'

let rec effect_calls = function
  | Exe r when is_effect r.name -> [ word_key r ]
  | Seq (a, b) | Alt (a, b) | Soft (a, b) -> effect_calls a @ effect_calls b
  | Group a | Block a | One a | Any a | All a -> effect_calls a
  | Job a -> "job (starting a job is an effect)" :: effect_calls a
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

(* The declared sets: resolved, checked, and handed to Build. A set's
   pattern has no variables, and a set may refer to itself (directly or
   through others) only inside an element, so membership always looks at a
   smaller piece of the object. *)
let resolve_sets t =
  Hashtbl.reset Build.set_patterns;
  Hashtbl.reset Build.set_cache;
  let resolved = SMap.mapi (fun _ (m, p) -> res_pat t m p) t.raw_sets in
  let rec vars = function
    | (PVar _ | PCustom _) as p -> [ Format.pat p ]
    | PList1 q | PSet1 q | PChar q | PIn q | PLang q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> vars q
    | PSized (a, b) -> vars a @ vars b
    | PEntry (a, b) -> vars a @ vars b
    | PRep (a, b, c) -> vars a @ vars b @ vars c
    | POp (_, qs) -> List.concat_map vars qs
    | _ -> []
  in
  SMap.iter
    (fun k p -> match vars p with v :: _ -> raise (Error (Printf.sprintf "the set %s has the variable %s; a set's pattern has none" k v)) | [] -> ())
    resolved;
  (* A declaration names a set, so its body is one: a set written out, a
     width, another set, ^(p) for everything p builds, or a union of
     these. Inside, a set is kept as the pattern of one member. *)
  let rec is_set = function
    | PEmpty | PSet1 _ | PType _ | PFType _ | PSetRef _ | PLang _ -> true
    | POp ((Cat | Disj), qs) -> List.for_all is_set qs
    | _ -> false
  in
  let resolved =
    SMap.mapi
      (fun k p ->
        match p with
        | PLang q -> q
        | PIn _ -> raise (Error (Printf.sprintf "the set %s is declared as %s; a declaration gives the set itself, without in( )" k (Format.pat p)))
        | _ when is_set p -> PIn p
        | _ ->
            raise
              (Error
                 (Printf.sprintf "the set %s is declared as %s, which is not a set; for the set of everything that pattern builds write ^(%s)"
                    k (Format.pat p) (Format.pat p))))
      resolved
  in
  (* references not inside an element *)
  let rec unguarded = function
    | PSetRef r -> [ set_key r ]
    | PIn q | PLang q | PWidth (q, _) | PFWidth (q, _) -> unguarded q
    | PRep (q, _, _) -> unguarded q
    | POp (_, qs) -> List.concat_map unguarded qs
    | _ -> []
  in
  let rec visit path k =
    if List.mem k path then
      raise (Error ("the set " ^ k ^ " refers to itself without consuming anything: " ^ String.concat " → " (List.rev (k :: path))))
    else match SMap.find_opt k resolved with Some p -> List.iter (visit (k :: path)) (unguarded p) | None -> ()
  in
  SMap.iter (fun k _ -> visit [] k) resolved;
  SMap.iter (Hashtbl.replace Build.set_patterns) resolved

let program ~prelude (sources : source list) =
  let t = { modules = SSet.empty; visible = SMap.empty; raw_words = SMap.empty; raw_kinds = SMap.empty; raw_sets = SMap.empty } in
  List.iter (fun m -> t.modules <- SSet.add (path_key m) t.modules) Obj.builtin_set_modules;
  List.iter
    (fun (b : Builtins.t) ->
      t.modules <- SSet.add (path_key b.path) t.modules;
      let k = word_key { absolute = true; path = b.path; name = b.name } in
      t.raw_words <- SMap.add k (b.path, BNative k) t.raw_words)
    Builtins.all;
  collect t [] prelude;
  let results = Parser.parse_program Prelude.result_source in
  List.iter (fun m -> collect t ["std"; m] results) Prelude.result_modules;
  List.iter
    (fun src ->
      let k = path_key src.spath in
      if SSet.mem k t.modules then raise (Error ("module " ^ k ^ " is loaded twice"));
      t.modules <- SSet.add k t.modules)
    sources;
  List.iter
    (fun src ->
      List.iter
        (fun r ->
          if not (SSet.mem (path_key r) t.modules) then
            raise (Error (Printf.sprintf "module %s requires %s, which does not exist" (path_key src.spath) (path_key r))))
        src.reqs;
      t.visible <- SMap.add (path_key src.spath) (SSet.of_list (List.map path_key src.reqs)) t.visible;
      collect t src.spath src.decls)
    sources;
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
  resolve_sets t;
  ({ words; kinds }, t)

(* Resolve something written at the top level, such as the input object or
   the entry word. *)
let pattern t p = res_pat t top p
let word t r = resolve_word t top r
