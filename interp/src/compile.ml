(* Compiling pure words to OCaml (doc/two.md §5.8).

   A word whose every step has at most one answer becomes an OCaml function
   Obj.t -> Obj.t that raises Rt.Fail when it has none: variables are
   OCaml variables, a set is a match, a get is a constructor. Any other
   word becomes a function to a lazy stream of answers, with the same fair
   interleaving as the interpreter, and its one-answer stretches are still
   straight code. Gets and sets the compiler does not translate are handed
   to the interpreter's own build and match, and words it cannot compile
   (effect words, words that use kinds) are left to the interpreter, which
   calls compiled words in turn. So a compiled program gives the answers
   the interpreter gives, each as many times, though not in the same
   order. *)
open Syntax

exception Not_semi of string
exception Unsupported of string
exception Rekey

module SM = Map.Make (String)

type binding = Id of string | Dropped
type status = S | M | I

type st = {
  prog : Resolve.program;
  status : (string, status) Hashtbl.t;
  index : (string, int) Hashtbl.t;
  mutable n : int;
  consts : Buffer.t;
  const_tbl : (string, string) Hashtbl.t;
  mutable inlining : string list;
  specs : (string * int, unit) Hashtbl.t;
  bad_specs : (string * int, unit) Hashtbl.t;
  mutable todo : (string * int) list;
  keyed : (string, unit) Hashtbl.t;   (* one-answer words that choose by the seed *)
  mutable key : string;               (* the OCaml variable holding the key here *)
  mutable used_key : bool;
}

let pf = Printf.sprintf
let fresh st prefix = st.n <- st.n + 1; prefix ^ string_of_int st.n

let const st prefix def =
  match Hashtbl.find_opt st.const_tbl def with
  | Some id -> id
  | None ->
      let id = fresh st prefix in
      Hashtbl.replace st.const_tbl def id;
      Buffer.add_string st.consts (pf "let %s = %s\n" id def);
      id

let marshal v = pf "%S" (Marshal.to_string v [])
let pat_const st (p : pat) = const st "p" (pf "Rt.pat %s" (marshal p))
let ctl_const st (c : ctl) = const st "q" (pf "Rt.ctl %s" (marshal c))
let name_const st (r : name_ref) = const st "r" (pf "Rt.name %s" (marshal r))
let obj_const st (o : Obj.t) = const st "c" (pf "Rt.obj %s" (marshal o))
let ground_const st p = const st "g" (pf "Rt.ground %s" (pat_const st p))

(* ---- patterns ---- *)

let rec pvars ~binding acc p =
  let go = pvars ~binding in
  match p with
  | PVar x -> if List.mem x acc then acc else x :: acc
  | PCustom _ -> raise (Unsupported "a kind")
  | PIn q | PLang q -> if binding then (ignore (go [] q); acc) else go acc q
  | PChar q | PList1 q | PSet1 q | PByte q | PPack (_, q) | PFWidth (q, _) | PWidth (q, _) -> go acc q
  | PEntry (a, b) | PSized (a, b) -> go (go acc a) b
  | PRep (a, b, c) -> if binding then (ignore (go [] a); go (go acc b) c) else go (go (go acc a) b) c
  | PVec qs | POp (_, qs) -> List.fold_left go acc qs
  | _ -> acc

let vars p = List.rev (pvars ~binding:false [] p)
let binders p = List.rev (pvars ~binding:true [] p)
let ground p = vars p = []

let rec has_in = function
  | PIn _ -> true
  | PList1 q | PSet1 q | PChar q | PWidth (q, _) | PFWidth (q, _) | PByte q | PPack (_, q) -> has_in q
  | PSized (a, b) | PEntry (a, b) -> has_in a || has_in b
  | PVec ps | POp (_, ps) -> List.exists has_in ps
  | _ -> false

(* The object a pattern of literals is, when matching it is equality. *)
let rec simple p : Obj.t option =
  let all ps = let os = List.map simple ps in if List.mem None os then None else Some (List.map Option.get os) in
  match p with
  | PNum n -> Some (Obj.Num n)
  | PStr a -> Some (Obj.Str (Obj.str_of_array a))
  | PSym r -> Some (Obj.Sym (sym_key r))
  | PNil -> Some (Obj.List [])
  | PBytes b -> Some (Obj.bytes_of_string b)
  | PList1 q -> Option.map (fun o -> Obj.List [ o ]) (simple q)
  | PEntry (k, v) -> ( match (simple k, simple v) with Some k, Some v -> Some (Obj.Entry (k, v)) | _ -> None)
  | PVec ps -> Option.map (fun os -> Obj.Vec (Array.of_list os)) (all ps)
  | POp (Cat, ps) -> (
      match all ps with
      | Some os when List.for_all (function Obj.List _ -> true | _ -> false) os ->
          Some (Obj.List (List.concat_map (function Obj.List l -> l | _ -> []) os))
      | Some os when os <> [] && List.for_all (function Obj.Str _ -> true | _ -> false) os ->
          Some (Obj.Str (Obj.str_concat (List.filter_map (function Obj.Str v -> Some v | _ -> None) os)))
      | _ -> None)
  | _ -> None

(* ("?x", id) for each of the variables that has a value *)
let pairs env xs =
  String.concat "; "
    (List.filter_map
       (fun x ->
         match SM.find_opt x env with
         | Some (Id i) -> Some (pf "(%S, %s)" (Build.var_key x) i)
         | Some Dropped -> raise (Unsupported "a variable bound in only some arms")
         | None -> None)
       xs)

let op_name = function Cat -> "Cat" | Disj -> "Disj" | Max -> "Max" | Min -> "Min" | Mul -> "Mul" | Add -> "Add"

(* get p: an expression for the object, raising Rt.Fail when there is none *)
let rec build_code st env p =
  if ground p then pf "(Rt.const %s)" (ground_const st p)
  else
    match p with
    | PVar x -> (
        match SM.find_opt x env with
        | Some (Id i) -> i
        | Some Dropped -> raise (Unsupported "a variable bound in only some arms")
        | None -> "(raise Rt.Fail)")
    | PList1 q -> pf "(Obj.List [ %s ])" (build_code st env q)
    | PEntry (k, v) -> pf "(Obj.Entry (%s, %s))" (build_code st env k) (build_code st env v)
    | PVec qs -> pf "(Obj.Vec [| %s |])" (String.concat "; " (List.map (build_code st env) qs))
    | POp (Cat, qs) when List.for_all (function PList1 _ | PNil -> true | _ -> false) qs ->
        pf "(Obj.List [ %s ])"
          (String.concat "; " (List.filter_map (function PList1 q -> Some (build_code st env q) | _ -> None) qs))
    | POp (op, qs) -> pf "(Rt.op Syntax.%s [ %s ])" (op_name op) (String.concat "; " (List.map (build_code st env) qs))
    | _ -> pf "(Rt.build %s [ %s ])" (pat_const st p) (pairs env (vars p))

type part = Item of pat | Seg of string

(* A list pattern as items around at most one variable for the rest. *)
let list_parts p =
  let parts = match p with PList1 _ -> Some [ p ] | POp (Cat, ps) -> Some ps | _ -> None in
  match parts with
  | None -> None
  | Some ps ->
      let conv = function PList1 q -> Some [ Item q ] | PNil -> Some [] | PVar x -> Some [ Seg x ] | _ -> None in
      let cs = List.map conv ps in
      if List.mem None cs then None
      else
        let cs = List.concat_map Option.get cs in
        let items = List.filter_map (function Item q -> Some q | Seg _ -> None) cs in
        let segs = List.filter_map (function Seg x -> Some x | Item _ -> None) cs in
        if items = [] then None
        else
          match segs with
          | [] -> Some (items, None, [])
          | [ x ] when not (List.exists (fun q -> List.mem x (vars q)) items) ->
              let rec split pre = function
                | Seg _ :: rest -> (List.rev pre, List.filter_map (function Item q -> Some q | Seg _ -> None) rest)
                | Item q :: rest -> split (q :: pre) rest
                | [] -> (List.rev pre, [])
              in
              let pre, post = split [] cs in
              Some (pre, Some x, post)
          | _ -> None

(* A string pattern as pieces of known length around at most one variable:
   literal text, char(p), and in(S) for a set of one-character strings
   that is known now. *)
type piece = TLit of int array | TChar of pat | TClass of Obj.t

let char_class sp =
  if vars sp <> [] then None
  else
    match (try Build.build sp Build.SMap.empty with _ -> None) with
    | Some (Obj.Chars _ as c) -> Some c
    | Some (Obj.Set xs as c) when Array.for_all (function Obj.Str v -> v.len = 1 | _ -> false) xs -> Some c
    | _ -> None

let text_parts p =
  let ps = match p with POp (Cat, ps) -> ps | PStr _ | PChar _ -> [ p ] | _ -> [] in
  let conv = function
    | PStr a -> Some (`P (TLit a))
    | PChar q -> Some (`P (TChar q))
    | PIn sp -> Option.map (fun c -> `P (TClass c)) (char_class sp)
    | PVar x -> Some (`S x)
    | _ -> None
  in
  let cs = List.map conv ps in
  if cs = [] || List.mem None cs then None
  else
    let cs = List.map Option.get cs in
    let pieces l = List.filter_map (function `P t -> Some t | `S _ -> None) l in
    let segs = List.filter_map (function `S x -> Some x | `P _ -> None) cs in
    let in_chars x = List.exists (function TChar q -> List.mem x (vars q) | _ -> false) (pieces cs) in
    if pieces cs = [] then None
    else
      match segs with
      | [] -> Some (pieces cs, None, [])
      | [ x ] when not (in_chars x) ->
          let rec split pre = function
            | `S _ :: rest -> (List.rev pre, pieces rest)
            | `P t :: rest -> split (t :: pre) rest
            | [] -> (List.rev pre, [])
          in
          let pre, post = split [] cs in
          Some (pre, Some x, post)
      | _ -> None

let piece_len = function TLit a -> Array.length a | TChar _ | TClass _ -> 1
let pieces_len l = List.fold_left (fun n t -> n + piece_len t) 0 l

let fail = "raise Rt.Fail"

(* A sum with exactly one operand not yet known (a variable, perhaps with a
   width), every other operand known, and a literal number among them. *)
let solvable ?(num = false) env ps =
  let unknown = function
    | (PVar x | PWidth (PVar x, _)) when not (SM.mem x env) -> Some x
    | _ -> None
  in
  match List.filter (fun q -> unknown q <> None) ps with
  | [ u ] ->
      let x = Option.get (unknown u) in
      let others = List.filter (fun q -> q != u) ps in
      if
        (num || List.exists (function PNum _ -> true | _ -> false) others)
        && List.for_all (fun q -> List.for_all (fun y -> y <> x && SM.mem y env) (vars q) && not (has_in q)) others
      then Some (u, x, others)
      else None
  | _ -> None

(* set p against the object in the OCaml variable w, when it can match
   in at most one way: code that goes on with k, or raises Rt.Fail *)
let rec smatch_dyn ?(num = false) st env p w (k : binding SM.t -> string) =
  match p with
  | PSym r -> pf "(match %s with Obj.Sym %S -> %s | _ -> %s)" w (sym_key r) (k env) fail
  | PNum n ->
      let z = const st "z" (pf "Z.of_string %S" (Z.to_string n)) in
      pf "(match %s with Obj.Num z when Z.equal z %s -> %s | _ -> %s)" w z (k env) fail
  | PNil -> pf "(match %s with Obj.List [] -> %s | _ -> %s)" w (k env) fail
  | PEmpty -> pf "(if Rt.is_empty_set %s then %s else %s)" w (k env) fail
  | _ when simple p <> None ->
      pf "(if Obj.equal %s %s then %s else %s)" w (obj_const st (Option.get (simple p))) (k env) fail
  | PVar x -> (
      match SM.find_opt x env with
      | Some (Id i) -> pf "(if Obj.equal %s %s then %s else %s)" w i (k env) fail
      | Some Dropped -> raise (Unsupported "a variable bound in only some arms")
      | None ->
          let i = fresh st "v" in
          pf "(let %s = %s in %s)" i w (k (SM.add x (Id i) env)))
  | PEntry (kp, vp) ->
      let a = fresh st "a" and b = fresh st "a" in
      pf "(match %s with Obj.Entry (%s, %s) -> %s | _ -> %s)" w a b
        (smatch_dyn st env kp a (fun env -> smatch_dyn st env vp b k))
        fail
  | PVec ps ->
      let ids = List.map (fun _ -> fresh st "a") ps in
      pf "(match %s with Obj.Vec [| %s |] -> %s | _ -> %s)" w (String.concat "; " ids) (items st env (List.combine ps ids) k) fail
  | PIn sp when List.for_all (fun x -> SM.mem x env) (vars sp) ->
      pf "(if Rt.member %s %s then %s else %s)" (build_code st env sp) w (k env) fail
  | POp (Add, ps) when solvable ~num env ps <> None ->
      (* a sum with one unknown operand, beside a literal number: the
         object is a number and the unknown is the difference *)
      let unknown, x, others = Option.get (solvable ~num env ps) in
      let lo, hi = Build.discover unknown in
      let zc z = const st "z" (pf "Z.of_string %S" (Z.to_string z)) in
      let z = fresh st "z" and r = fresh st "z" and v = fresh st "v" in
      pf "(match %s with Obj.Num %s -> let %s = Z.sub %s (List.fold_left Z.add Z.zero [ %s ]) in if Z.leq %s %s && Z.leq %s %s then (let %s = Obj.Num %s in %s) else %s | _ -> %s)"
        w z r z
        (String.concat "; " (List.map (fun q -> pf "Rt.num %s" (build_code st env q)) others))
        (zc lo) r r (zc hi) v r
        (k (SM.add x (Id v) env))
        fail fail
  | POp (Disj, ([ PSet1 (PEntry (kp, vp)); PVar rest ] | [ PVar rest; PSet1 (PEntry (kp, vp)) ]))
    when (not (SM.mem rest env))
         && List.for_all (fun x -> SM.mem x env) (vars kp)
         && (not (List.mem rest (vars vp)))
         && not (has_in kp) ->
      (* an entry by its key: a lookup *)
      let a = fresh st "a" and l = fresh st "a" and v = fresh st "v" in
      pf "(let (%s, %s) = Rt.lookup %s %s in %s)" a l w (build_code st env kp)
        (smatch_dyn st env vp a (fun env -> pf "(let %s = Lazy.force %s in %s)" v l (k (SM.add rest (Id v) env))))
  | _ -> (
      match (list_parts p, text_parts p) with
      | Some (pre, None, _), _ ->
          let ids = List.map (fun _ -> fresh st "a") pre in
          pf "(match %s with Obj.List [ %s ] -> %s | _ -> %s)" w (String.concat "; " ids) (items st env (List.combine pre ids) k) fail
      | Some (pre, Some x, post), _ when not (SM.mem x env) ->
          let ids = List.map (fun _ -> fresh st "a") pre and r = fresh st "a" and v = fresh st "v" in
          let bind_rest rest env = pf "(let %s = Obj.List %s in %s)" v rest (k (SM.add x (Id v) env)) in
          let after env =
            if post = [] then bind_rest r env
            else
              let mid = fresh st "a" and pids = List.map (fun _ -> fresh st "a") post in
              pf "(match Rt.split_end %d %s with (%s, [ %s ]) -> %s | _ -> %s)" (List.length post) r mid
                (String.concat "; " pids)
                (items st env (List.combine post pids) (bind_rest mid))
                fail
          in
          pf "(match %s with Obj.List (%s) -> %s | _ -> %s)" w
            (String.concat " :: " (ids @ [ r ]))
            (items st env (List.combine pre ids) after)
            fail
      | _, Some (pre, seg, post) when (match seg with Some x -> not (SM.mem x env) | None -> true) ->
          let sv = fresh st "s" in
          let npre = pieces_len pre and npost = pieces_len post in
          let rec go env pieces off k =
            (* off: an OCaml expression for the piece's position *)
            match pieces with
            | [] -> k env
            | t :: rest -> (
                let next = pf "(%s + %d)" off (piece_len t) in
                match t with
                | TLit a ->
                    let c = const st "t" (pf "(Marshal.from_string %s 0 : int array)" (marshal a)) in
                    pf "(if Rt.lit %s %s %s then %s else %s)" sv off c (go env rest next k) fail
                | TClass set ->
                    pf "(if Rt.cls %s %s %s then %s else %s)" sv off (obj_const st set) (go env rest next k) fail
                | TChar q ->
                    let a = fresh st "a" in
                    pf "(let %s = Obj.Num (Z.of_int (Obj.str_get %s %s)) in %s)" a sv off
                      (smatch_dyn st env q a (fun env -> go env rest next k)))
          in
          let finish env =
            match seg with
            | None -> k env
            | Some x ->
                let v = fresh st "v" in
                pf "(let %s = Obj.Str (Obj.str_sub %s %d (%s.Obj.len - %d)) in %s)" v sv npre sv (npre + npost)
                  (k (SM.add x (Id v) env))
          in
          pf "(match %s with Obj.Str %s when %s.Obj.len %s %d -> %s | _ -> %s)" w sv sv
            (if seg = None then "=" else ">=")
            (npre + npost)
            (go env pre "0" (fun env -> go env post (pf "(%s.Obj.len - %d)" sv npost) finish))
            fail
      | _ -> raise (Not_semi ("set " ^ String.concat " " (List.map String.trim (Format.ctl (Set p))))))

and items st env pairs k =
  match pairs with
  | [] -> k env
  | (q, id) :: rest -> smatch_dyn st env q id (fun env -> items st env rest k)

(* What is known about an object while compiling: nothing but the OCaml
   variable that holds it, that it is a list of these elements, or the
   object itself. A get of a list followed by a set that takes it apart
   then costs nothing: the list is never made. *)
type value = Dyn of string | VList of value list | VConst of Obj.t

let rec materialise st = function
  | Dyn i -> i
  | VList vs -> pf "(Obj.List [ %s ])" (String.concat "; " (List.map (materialise st) vs))
  | VConst o -> obj_const st o

(* set p against a value *)
let rec smatch st env p (v : value) (k : binding SM.t -> string) =
  let dyn ?(num = false) () =
    match v with
    | Dyn i -> smatch_dyn ~num st env p i k
    | _ ->
        let i = fresh st "w" in
        pf "(let %s = %s in %s)" i (materialise st v) (smatch_dyn ~num st env p i k)
  in
  match v with
  | Dyn _ -> dyn ()
  | VConst o -> (
      match simple p with
      | Some o' -> if Obj.equal o o' then k env else pf "(%s)" fail
      | None -> dyn ~num:(match o with Obj.Num _ -> true | _ -> false) ())
  | VList vs -> (
      match (p, list_parts p) with
      | PNil, _ -> if vs = [] then k env else pf "(%s)" fail
      | _, Some (pre, seg, post) ->
          let n = List.length vs and npre = List.length pre and npost = List.length post in
          let ok = match seg with None -> n = npre | Some x -> n >= npre + npost && not (SM.mem x env) in
          if (match seg with Some x -> SM.mem x env | None -> false) then dyn ()
          else if not ok then pf "(%s)" fail
          else
            let take a b = List.filteri (fun i _ -> i >= a && i < b) vs in
            let each pats vals env k = List.fold_right2 (fun q e k env -> smatch st env q e k) pats vals k env in
            each pre (take 0 npre) env (fun env ->
                each post (take (n - npost) n) env (fun env ->
                    match seg with
                    | None -> k env
                    | Some x ->
                        let i = fresh st "v" in
                        pf "(let %s = %s in %s)" i (materialise st (VList (take npre (n - npost)))) (k (SM.add x (Id i) env))))
      | _ -> dyn ())

(* get p as a value: the code that computes its parts, and what is known *)
let rec build_value st env p : (string * string) list * value =
  let fixed = match p with PList1 _ -> Some [ p ] | POp (Cat, qs) when List.for_all (function PList1 _ | PNil -> true | _ -> false) qs -> Some qs | _ -> None in
  let const_of p =
    match simple p with
    | Some _ -> ( match (try Build.build p Build.SMap.empty with _ -> None) with Some o -> Some o | None -> None)
    | None -> None
  in
  match (const_of p, p, fixed) with
  | Some o, _, _ -> ([], VConst o)
  | None, PVar x, _ when (match SM.find_opt x env with Some (Id _) -> true | _ -> false) ->
      ([], Dyn (match SM.find x env with Id i -> i | Dropped -> assert false))
  | None, _, Some qs when not (ground p) ->
      let parts = List.filter_map (function PList1 q -> Some (build_value st env q) | _ -> None) qs in
      (List.concat_map fst parts, VList (List.map snd parts))
  | _ ->
      let i = fresh st "w" in
      ([ (i, build_code st env p) ], Dyn i)

let with_lets lets body = List.fold_right (fun (i, code) body -> pf "(let %s = %s in %s)" i code body) lets body

(* ---- overlapping arms ---- *)

(* The pattern an arm starts by matching its input against. *)
let rec lead = function
  | Set p -> Some p
  | Seq ((Nop _ | Comment _), b) -> lead b
  | Seq (a, _) -> lead a
  | Group a | Block a | One a -> lead a
  | _ -> None

(* No object matches both patterns. Variables match anything. *)
let rec apart p q =
  let has_element = function POp ((Disj | Cat), ps) -> List.exists (function PSet1 _ -> true | _ -> false) ps | PSet1 _ -> true | _ -> false in
  (p = PEmpty && has_element q) || (q = PEmpty && has_element p) ||
  let kind p =
    match p with
    | PNum _ -> `Num | PSym _ -> `Sym | PBytes _ -> `Bytes
    | _ when text_parts p <> None -> `Str
    | PEntry _ -> `Entry | PVec _ -> `Vec
    | PNil -> `List
    | _ -> if list_parts p <> None then `List else `Unknown
  in
  match (kind p, kind q) with
  | `Unknown, _ | _, `Unknown -> false
  | a, b when a <> b -> true
  | `List, _ ->
      let parts p = match list_parts p with Some x -> x | None -> ([], None, []) in
      let pre1, s1, post1 = parts p and pre2, s2, post2 = parts q in
      let min1 = List.length pre1 + List.length post1 and min2 = List.length pre2 + List.length post2 in
      let rec zip a b = match (a, b) with x :: a, y :: b -> apart x y || zip a b | _ -> false in
      (s1 = None && s2 = None && min1 <> min2)
      || (s1 = None && min2 > min1)
      || (s2 = None && min1 > min2)
      || zip pre1 pre2
      || (s1 = None && s2 = None && min1 = min2 && zip (pre1 @ post1) (pre2 @ post2))
  | `Str, _ ->
      let view p =
        match text_parts p with
        | Some (pre, seg, post) ->
            let spec = function
              | TLit a -> List.map (fun c -> `Lit c) (Array.to_list a)
              | TChar (PNum n) when Z.fits_int n -> [ `Lit (Z.to_int n) ]
              | TChar _ -> [ `Any ]
              | TClass s -> [ `Class s ]
            in
            (List.concat_map spec pre, seg <> None, List.concat_map spec post)
        | None -> ([], true, [])
      in
      let pre1, s1, post1 = view p and pre2, s2, post2 = view q in
      let n1 = List.length pre1 + List.length post1 and n2 = List.length pre2 + List.length post2 in
      let differ a b =
        match (a, b) with
        | `Lit x, `Lit y -> x <> y
        | `Lit x, `Class s | `Class s, `Lit x -> not (Obj.mem (Obj.char_obj x) s)
        | _ -> false
      in
      let rec zip a b = match (a, b) with x :: a, y :: b -> differ x y || zip a b | _ -> false in
      ((not s1) && (not s2) && n1 <> n2)
      || ((not s1) && n2 > n1)
      || ((not s2) && n1 > n2)
      || zip pre1 pre2
      || ((not s1) && (not s2) && n1 = n2 && zip (pre1 @ post1) (pre2 @ post2))
  | `Entry, _ -> ( match (p, q) with PEntry (a, b), PEntry (c, d) -> apart a c || apart b d | _ -> false)
  | `Vec, _ -> (
      match (p, q) with
      | PVec a, PVec b -> List.length a <> List.length b || List.exists2 apart a b
      | _ -> false)
  | _ -> ( match (simple p, simple q) with Some a, Some b -> not (Obj.equal a b) | _ -> false)

(* What matching both patterns tells about q's variables: a variable of q
   that sits where p has a literal is that literal. *)
let rec implied p q acc =
  match q with
  | PVar x -> ( match simple p with Some o -> (x, o) :: acc | None -> acc)
  | _ -> (
      match (list_parts p, list_parts q) with
      | Some (pre1, _, _), Some (pre2, _, _) ->
          let rec zip a b acc = match (a, b) with x :: a, y :: b -> zip a b (implied x y acc) | _ -> acc in
          zip pre1 pre2 acc
      | _ -> (
          match (text_parts p, text_parts q) with
          | Some (pre1, _, _), Some (pre2, _, _) ->
              let chars pre = List.concat_map (function TLit a -> List.map (fun c -> `Lit c) (Array.to_list a) | TChar q -> [ `Char q ] | TClass _ -> [ `Other ]) pre in
              let rec zip a b acc =
                match (a, b) with
                | `Lit c :: a, `Char (PVar x) :: b -> zip a b ((x, Obj.Num (Z.of_int c)) :: acc)
                | _ :: a, _ :: b -> zip a b acc
                | _ -> acc
              in
              zip (chars pre1) (chars pre2) acc
          | _ -> (
              match (p, q) with
              | PEntry (a, b), PEntry (c, d) -> implied b d (implied a c acc)
              | _ -> acc)))

let refute_cache : (string, bool) Hashtbl.t = Hashtbl.create 64

(* Does arm b fail whenever its input also matches arm a's leading
   pattern? Decided by running b's first steps now, on what a's pattern
   says its variables must be. *)
let refutes st a b =
  match (lead a, lead b) with
  | Some pa, Some pb -> (
      let known = implied pa pb [] in
      if known = [] then false
      else
        let key = Marshal.to_string (pa, b) [] in
        match Hashtbl.find_opt refute_cache key with
        | Some r -> r
        | None ->
            let rec steps c = match c with Seq (x, y) -> steps x @ steps y | Group x -> steps x | c -> [ c ] in
            let seed = Key.of_seed "compile" in
            let rec run sub cur = function
              | [] -> false
              | (Nop _ | Comment _) :: rest -> run sub cur rest
              | Get p :: rest ->
                  if has_in p then false
                  else if List.for_all (fun x -> Build.SMap.mem (Build.var_key x) sub) (vars p) then
                    match Build.build p sub with None -> true | Some o -> run sub (Some o) rest
                  else run sub None rest
              | Set p :: rest -> (
                  match cur with
                  | None -> false
                  | Some o -> (
                      match List.of_seq (Seq.take 2 (Matcher.match_pat seed p o sub)) with
                      | [] -> true
                      | [ sub' ] -> run sub' cur rest
                      | _ -> false))
              | Exe r :: rest when not (Resolve.is_effect r.name) -> (
                  match cur with
                  | None -> false
                  | Some o -> (
                      match Rt.bounded 20000 (Eval.eval st.prog (Exe r) o Build.SMap.empty seed) with
                      | `None -> true
                      | `One (o', _) -> run sub (Some o') rest
                      | _ -> false))
              | _ -> false
            in
            let after_lead = match steps b with Set p :: rest when p == pb -> Some rest | _ -> None in
            let r =
              match after_lead with
              | None -> false
              | Some rest -> (
                  let sub = List.fold_left (fun s (x, o) -> Build.SMap.add (Build.var_key x) o s) Build.SMap.empty known in
                  try run sub None rest with _ -> false)
            in
            Hashtbl.replace refute_cache key r;
            r)
  | _ -> false

(* Two arms that cannot both have an answer. *)
let apart_arms st a b =
  (match (lead a, lead b) with Some p, Some q -> apart p q | _ -> false) || refutes st a b || refutes st b a

let rec arms = function Alt (a, b) -> arms a @ arms b | Group (Alt _ as c) -> arms c | c -> [ c ]

let exclusive st c =
  let rec pairwise = function [] -> true | a :: rest -> List.for_all (apart_arms st a) rest && pairwise rest in
  pairwise (arms c)

(* ---- controls ---- *)

(* Run a generator whose continuation is called at most once in the code
   it returns; the call is replaced by a token, and its arguments kept. *)
let capture st gen =
  let token = pf "\001%s\001" (fresh st "K") in
  let got = ref None in
  let code = gen (fun (w : value) env -> got := Some (w, env); token) in
  (code, token, !got)

let subst code token by =
  let n = String.length token in
  let rec find i = if i + n > String.length code then None else if String.sub code i n = token then Some i else find (i + 1) in
  match find 0 with
  | None -> code
  | Some i -> String.sub code 0 i ^ by ^ String.sub code (i + n) (String.length code - i - n)

(* What several arms leave behind: the variables all of them bound, with a
   new name each, and the rest marked as not to be used. *)
let join st env (ends : (value * binding SM.t) option list) =
  let ends = List.filter_map Fun.id ends in
  let bound e x = match SM.find_opt x e with Some (Id _) -> true | _ -> false in
  let names = List.sort_uniq compare (List.concat_map (fun (_, e) -> List.map fst (SM.bindings e)) ends) in
  let common = List.filter (fun x -> List.for_all (fun (_, e) -> bound e x) ends) names in
  let fresh_ones = List.filter (fun x -> not (bound env x)) common in
  let dropped = List.filter (fun x -> not (List.mem x common)) names in
  let w' = fresh st "w" in
  let ids = List.map (fun x -> (x, fresh st "v")) fresh_ones in
  let env' = List.fold_left (fun e (x, i) -> SM.add x (Id i) e) env ids in
  let env' = List.fold_left (fun e x -> SM.add x Dropped e) env' dropped in
  let tuple_of (w, e) =
    String.concat ", " (materialise st w :: List.map (fun x -> match SM.find x e with Id i -> i | Dropped -> assert false) fresh_ones)
  in
  let tuple_pat = String.concat ", " (w' :: List.map snd ids) in
  (Dyn w', env', tuple_of, tuple_pat)

let word_body st r =
  match Resolve.SMap.find_opt (word_key r) st.prog.words with
  | Some b -> b
  | None -> raise (Unsupported ("the unknown word " ^ word_key r))

let inline st r f =
  let k = word_key r in
  if List.mem k st.inlining then raise (Unsupported "an inline word that calls itself");
  st.inlining <- k :: st.inlining;
  Fun.protect ~finally:(fun () -> st.inlining <- List.tl st.inlining) f

(* A key of its own for a step of straight code that chooses by the seed. *)
let site_key st =
  st.used_key <- true;
  st.n <- st.n + 1;
  pf "(Key.child %s %d 0)" st.key (1000 + st.n)

(* {p} \. ?/rest (either way round), with rest still unknown: the pattern
   of one element, and the variable for the others. *)
let take_apart env p =
  match p with
  | POp (Disj, ([ PSet1 q; PVar rest ] | [ PVar rest; PSet1 q ]))
    when (not (SM.mem rest env)) && (not (List.mem rest (vars q))) && not (has_in q) ->
      Some (q, rest)
  | _ -> None

(* The code that matches one element (in the OCaml variable a) and gives
   the tuple of the variables it binds, with their names. *)
let element st env q a =
  let news = List.filter (fun x -> not (SM.mem x env)) (vars q) in
  let got = ref None in
  let code =
    smatch st env q (Dyn a) (fun env' ->
        got := Some env';
        pf "(%s)" (String.concat ", " (List.map (fun x -> match SM.find_opt x env' with Some (Id i) -> i | _ -> raise (Not_semi "a variable the element may not bind")) news)))
  in
  (code, news)

(* A call: to the word's version for a list of n elements, each passed on
   its own, when the object is known to be such a list. *)
let call st prefix key (w : value) =
  let i = Hashtbl.find st.index key in
  let extra () = if prefix = "s" && Hashtbl.mem st.keyed key then " " ^ site_key st else "" in
  match w with
  | VList vs when vs <> [] && List.length vs <= 6 && not (Hashtbl.mem st.bad_specs (key, List.length vs)) ->
      let n = List.length vs in
      if not (Hashtbl.mem st.specs (key, n)) then begin
        Hashtbl.replace st.specs (key, n) ();
        st.todo <- (key, n) :: st.todo
      end;
      pf "%s_%d_%d %s%s" prefix i n (String.concat " " (List.map (materialise st) vs)) (extra ())
  | _ -> pf "%s_%d %s%s" prefix i (materialise st w) (extra ())

(* A control with at most one answer: code that goes on with k, or raises
   Rt.Fail. Raises Not_semi if it may have several. *)
let rec semi st env c (w : value) (k : value -> binding SM.t -> string) =
  match c with
  | Nop _ | Comment _ -> k w env
  | Die p -> pf "(Rt.die %s [ %s ])" (pat_const st p) (pairs env (vars p))
  | Get p ->
      if has_in p then raise (Not_semi "get in(…)");
      let lets, v = build_value st env p in
      with_lets lets (k v env)
  | Set p -> smatch st env p w (fun env -> k w env)
  | Seq (a, b) -> semi st env a w (fun w' env' -> semi st env' b w' k)
  | Group a | All a -> semi st env a w k
  | One a -> (
      let rec inner = function Group c -> inner c | c -> c in
      match inner a with
      | Set p when take_apart env p <> None && (try ignore (capture st (fun kk -> semi st env a w kk)); false with Not_semi _ -> true) ->
          (* one element of a set, picked by the seed, and the rest *)
          let q, rest = Option.get (take_apart env p) in
          let el = fresh st "a" and xs = fresh st "a" and s = fresh st "s" in
          let code, news = element st env q el in
          let ids = List.map (fun x -> (x, fresh st "v")) (news @ [ rest ]) in
          let env' = List.fold_left (fun e (x, i) -> SM.add x (Id i) e) env ids in
          let wi = materialise st w in
          let pat = pf "((%s), %s)" (String.concat ", " (List.map (fun x -> List.assoc x ids) news)) (List.assoc rest ids) in
          let generic =
            pf "(let %s = Rt.one_leaf %s %s [ %s ] %s in ((%s), Rt.var %s %S))" s (ctl_const st (Set p)) wi (pairs env (vars p)) (site_key st)
              (String.concat ", " (List.map (fun x -> pf "Rt.var %s %S" s (Build.var_key x)) news))
              s (Build.var_key rest)
          in
          pf "(let %s = (match %s with Obj.Set %s -> Rt.pick %s %s (fun %s -> %s) | _ -> %s) in %s)" pat wi xs (site_key st) xs el code
            generic (k w env')
      | _ -> semi st env a w k)
  | Block a -> semi st SM.empty a w (fun w' _ -> k w' env)
  | Soft (a, b) -> chain st env [ a; b ] w k
  | Alt _ ->
      if exclusive st c then chain st env (arms c) w k
      else raise (Not_semi ("arms that can both match: " ^ String.concat " | " (List.map (fun a -> match lead a with Some p -> Format.pat p | None -> "…") (arms c))))
  | Any _ -> raise (Not_semi "any")
  | New _ -> raise (Unsupported "new")
  | Job _ -> raise (Unsupported "job")
  | Exe r -> (
      if Resolve.is_effect r.name then raise (Unsupported "a call to an effect word");
      match word_body st r with
      | BInline a -> inline st r (fun () -> semi st env a w k)
      | BNative key ->
          let i = fresh st "w" in
          pf "(let %s = Rt.native1 %s %s in %s)" i (const st "n" (pf "Rt.native %S" key)) (materialise st w) (k (Dyn i) env)
      | BBlock _ -> (
          match Hashtbl.find_opt st.status (word_key r) with
          | Some S ->
              let i = fresh st "w" in
              pf "(let %s = %s in %s)" i (call st "s" (word_key r) w) (k (Dyn i) env)
          | _ -> raise (Not_semi ("exe " ^ word_key r))))

(* The first arm that has an answer. *)
and chain st env cs w k =
  let caps = List.map (fun c -> capture st (fun kk -> semi st env c w kk)) cs in
  let w', env', tuple_of, tuple_pat = join st env (List.map (fun (_, _, got) -> got) caps) in
  let codes =
    List.map (fun (code, token, got) -> match got with Some e -> subst code token (pf "(%s)" (tuple_of e)) | None -> code) caps
  in
  let rec nest = function
    | [] -> fail
    | [ c ] -> c
    | c :: rest -> pf "(match %s with exception Rt.Fail -> %s | t -> t)" c (nest rest)
  in
  pf "(let (%s) = %s in %s)" tuple_pat (nest codes) (k w' env')

let mentions body id =
  let n = String.length id and m = String.length body in
  let is_id c = match c with 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false in
  let rec go i = i + n <= m && ((String.sub body i n = id && (i + n = m || not (is_id body.[i + n]))) || go (i + 1)) in
  go 0

(* source >>= (fun j pat -> body), with the key for body derived only if
   body uses it, and no bind at all when body just hands the answer on *)
let bind_code src pat key' key body =
  if body = pf "(Stream.single %s)" pat || body = pf "(Stream.single (%s))" pat then src
  else if mentions body key' then pf "(Stream.bind_i %s (fun j (%s) -> let %s = Key.child %s 2 j in %s))" src pat key' key body
  else pf "(Stream.bind_i %s (fun _ (%s) -> %s))" src pat body

(* Any control, as a stream of answers. key is the OCaml variable that
   holds the seed's key here; k gets the object, the variables and the key
   to go on with. *)
let rec multi st env c (w : value) key (k : value -> binding SM.t -> string -> string) =
  let direct =
    st.key <- key;
    try
      let code, token, got = capture st (fun kk -> semi st env c w kk) in
      Some (code, token, got)
    with Not_semi _ -> None
  in
  match direct with
  | Some (code, _, None) -> pf "(match %s with exception Rt.Fail -> Stream.Nil | _ -> Stream.Nil)" code
  | Some (code, token, Some e) ->
      let w', env', tuple_of, tuple_pat = join st env [ Some e ] in
      pf "(match %s with exception Rt.Fail -> Stream.Nil | (%s) -> %s)"
        (subst code token (pf "(%s)" (tuple_of e)))
        tuple_pat (k w' env' key)
  | None -> (
      (* a source of answers, then the rest once for each *)
      let from_arms cs make =
        let ks = List.map (fun _ -> fresh st "key") cs in
        let caps = List.map2 (fun c kc -> capture st (fun kk -> multi st env c w kc (fun w' env' _ -> kk w' env'))) cs ks in
        let w', env', tuple_of, tuple_pat = join st env (List.map (fun (_, _, got) -> got) caps) in
        let codes =
          List.map
            (fun (code, token, got) ->
              match got with Some e -> subst code token (pf "(Stream.single (%s))" (tuple_of e)) | None -> code)
            caps
        in
        let key' = fresh st "key" in
        bind_code (make ks codes) tuple_pat key' key (k w' env' key')
      in
      match c with
      | Seq (a, b) -> multi st env a w key (fun w' env' key' -> multi st env' b w' key' k)
      | Group a | All a -> multi st env a w key k
      | Block a -> multi st SM.empty a w key (fun w' _ key' -> k w' env key')
      | Alt _ ->
          (* arms that cannot both match share one answer between them, so
             each such group is straight code; the groups are the choice *)
          let all = arms c in
          let groups =
            List.fold_left
              (fun groups arm ->
                let fits g = List.for_all (apart_arms st arm) g in
                let rec place = function
                  | [] -> [ [ arm ] ]
                  | g :: rest -> if fits g then (g @ [ arm ]) :: rest else g :: place rest
                in
                place groups)
              [] all
          in
          let groups = if List.length groups = 1 then List.map (fun a -> [ a ]) all else groups in
          let alt_of = function [] -> assert false | x :: rest -> List.fold_left (fun acc y -> Alt (acc, y)) x rest in
          from_arms (List.map alt_of groups) (fun ks codes ->
              pf "(Rt.alts (Key.child %s 1 0) [ %s ])" key
                (String.concat "; " (List.map2 (fun kc code -> pf "(fun %s -> %s)" kc code) ks codes)))
      | Soft (a, b) ->
          from_arms [ a; b ] (fun ks codes ->
              pf "(Stream.ifte (let %s = Key.child %s 4 0 in %s) (lazy (let %s = Key.child %s 4 1 in %s)))" (List.nth ks 0)
                key (List.nth codes 0) (List.nth ks 1) key (List.nth codes 1))
      | One a ->
          from_arms [ a ] (fun ks codes ->
              pf "(Stream.first (let %s = Key.child %s 12 0 in %s))" (List.nth ks 0) key (List.nth codes 0))
      | Set p when (match take_apart env p with Some (q, _) -> (try ignore (element st env q "a"); true with Not_semi _ -> false) | None -> false) ->
          (* every element of a set in turn, with the rest: a loop *)
          let q, rest = Option.get (take_apart env p) in
          let el = fresh st "a" and xs = fresh st "a" and s = fresh st "s" and key' = fresh st "key" in
          let code, news = element st env q el in
          let ids = List.map (fun x -> (x, fresh st "v")) (news @ [ rest ]) in
          let env' = List.fold_left (fun e (x, i) -> SM.add x (Id i) e) env ids in
          let wi = fresh st "w" in
          let pat = pf "((%s), %s)" (String.concat ", " (List.map (fun x -> List.assoc x ids) news)) (List.assoc rest ids) in
          let generic =
            pf "(Stream.map (fun (_, %s) -> ((%s), Rt.var %s %S)) (Rt.leaf %s %s [ %s ] (Key.child %s 1 0)))" s
              (String.concat ", " (List.map (fun x -> pf "Rt.var %s %S" s (Build.var_key x)) news))
              s (Build.var_key rest) (ctl_const st c) wi (pairs env (vars p)) key
          in
          pf "(let %s = %s in %s)" wi (materialise st w)
            (bind_code
               (pf "(match %s with Obj.Set %s -> Rt.elements (Key.child %s 1 0) %s (fun %s -> %s) | _ -> %s)" wi xs key xs el code generic)
               pat key' key
               (k (Dyn wi) env' key'))
      | Get p | Set p ->
          let bound = pairs env (vars p) in
          let news = match c with Set _ -> List.filter (fun x -> not (SM.mem x env)) (binders p) | _ -> [] in
          let w' = fresh st "w" and s = fresh st "s" and key' = fresh st "key" in
          let ids = List.map (fun x -> (x, fresh st "v")) news in
          let env' = List.fold_left (fun e (x, i) -> SM.add x (Id i) e) env ids in
          (* a variable the match may leave without a value (inside in(…),
             or many(…) with no copies) cannot be used afterwards *)
          let unsure = match c with Set _ -> List.filter (fun x -> not (SM.mem x env')) (vars p) | _ -> [] in
          let env' = List.fold_left (fun e x -> SM.add x Dropped e) env' unsure in
          pf "(Stream.bind_i (Rt.leaf %s %s [ %s ] (Key.child %s 1 0)) (fun j (%s, %s) -> let %s = Key.child %s 2 j in %s%s))"
            (ctl_const st c) (materialise st w) bound key w' s key' key
            (String.concat "" (List.map (fun (x, i) -> pf "let %s = Rt.var %s %S in " i s (Build.var_key x)) ids))
            (k (Dyn w') env' key')
      | Exe r -> (
          if Resolve.is_effect r.name then raise (Unsupported "a call to an effect word");
          let from src =
            let w' = fresh st "w" and key' = fresh st "key" in
            bind_code src w' key' key (k (Dyn w') env key')
          in
          match word_body st r with
          | BInline a -> inline st r (fun () -> multi st env a w key k)
          | BNative _ -> assert false
          | BBlock _ -> (
              match Hashtbl.find_opt st.status (word_key r) with
              | Some M -> from (pf "(%s (Key.child %s 5 0))" (call st "m" (word_key r) w) key)
              | Some S -> assert false
              | _ -> from (pf "(Rt.interp %s %s (Key.child %s 5 0))" (name_const st r) (materialise st w) key)))
      | Any _ -> raise (Unsupported "any")
      | New _ -> raise (Unsupported "new")
      | Job _ -> raise (Unsupported "job")
      | Nop _ | Comment _ | Die _ -> assert false)

(* ---- programs ---- *)

(* A word, or (with n) its version for a list of n elements. *)
let word_code ?n st key =
  let i = Hashtbl.find st.index key in
  let body = match Resolve.SMap.find key st.prog.words with BBlock a -> a | _ -> assert false in
  let name, params, w =
    match n with
    | None -> ("", "w", Dyn "w")
    | Some n ->
        let ps = List.init n (fun j -> pf "x%d" j) in
        (pf "_%d" n, String.concat " " ps, VList (List.map (fun p -> Dyn p) ps))
  in
  st.key <- "key";
  st.used_key <- false;
  match Hashtbl.find st.status key with
  | S ->
      let code = semi st SM.empty body w (fun w' _ -> materialise st w') in
      if st.used_key && not (Hashtbl.mem st.keyed key) then begin Hashtbl.replace st.keyed key (); raise Rekey end;
      pf "s_%d%s %s%s = %s" i name params (if Hashtbl.mem st.keyed key then " key" else "") code
  | M ->
      pf "m_%d%s %s key = Stream.delay (fun () -> %s)" i name params
        (multi st SM.empty body w "key" (fun w' _ _ -> pf "(Stream.single %s)" (materialise st w')))
  | I -> assert false

(* The OCaml source of a program: its pure words compiled, its modules'
   text for the rest, and the interpreter's command line. *)
let program (prog : Resolve.program) (texts : (string list * string) list) (entry : string option) =
  let st =
    { prog; status = Hashtbl.create 64; index = Hashtbl.create 64; n = 0; consts = Buffer.create 4096; const_tbl = Hashtbl.create 64; inlining = []; specs = Hashtbl.create 16; bad_specs = Hashtbl.create 16; todo = []; keyed = Hashtbl.create 16; key = "key"; used_key = false }
  in
  let keys =
    List.filter_map
      (fun (k, b) ->
        let name = match String.rindex_opt k '.' with Some i -> String.sub k (i + 1) (String.length k - i - 1) | None -> k in
        match b with BBlock _ when not (Resolve.is_effect name) && not (String.contains k '!') -> Some k | _ -> None)
      (Resolve.SMap.bindings prog.words)
  in
  List.iteri (fun i k -> Hashtbl.replace st.index k i; Hashtbl.replace st.status k S) keys;
  let why_tbl = Hashtbl.create 64 in
  let reset () = Hashtbl.reset st.specs; st.todo <- []; st.n <- 0; Buffer.clear st.consts; Hashtbl.reset st.const_tbl; st.inlining <- [] in
  (* settle each word's kind: at most one answer, a stream, or interpreted *)
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun k ->
        if Hashtbl.find st.status k <> I then
          try ignore (word_code st k) with
          | Rekey -> changed := true
          | Not_semi why -> Hashtbl.replace st.status k M; Hashtbl.replace why_tbl k why; changed := true
          | Unsupported why -> Hashtbl.replace st.status k I; Hashtbl.replace why_tbl k why; changed := true)
      keys
  done;
  let live = List.filter (fun k -> Hashtbl.find st.status k <> I) keys in
  (* the words, then the versions for lists that their calls asked for; a
     version that cannot be made is struck out and the code made again *)
  let rec generate () =
    reset ();
    let codes = List.map (word_code st) live in
    let rec more acc =
      match st.todo with
      | [] -> Some (List.rev acc)
      | (k, n) :: rest -> (
          st.todo <- rest;
          match word_code ~n st k with
          | code -> more (code :: acc)
          | exception (Not_semi _ | Unsupported _) -> Hashtbl.replace st.bad_specs (k, n) (); None)
    in
    match more [] with Some extra -> codes @ extra | None -> generate ()
  in
  let codes = generate () in
  let b = Buffer.create 65536 in
  Buffer.add_string b "(* Generated by two --compile. *)\nopen Twolib\n[@@@warning \"-a\"]\n\n";
  Buffer.add_buffer b st.consts;
  List.iteri (fun i c -> Buffer.add_string b (pf "\n%s %s\n" (if i = 0 then "let rec" else "and") c)) codes;
  Buffer.add_string b "\nlet () =\n";
  List.iter
    (fun k ->
      let i = Hashtbl.find st.index k in
      match Hashtbl.find st.status k with
      | S ->
          Buffer.add_string b
            (pf "  Eval.register %S (fun w key -> match s_%d w%s with v -> Stream.single v | exception Rt.Fail -> Stream.Nil);\n" k i
               (if Hashtbl.mem st.keyed k then " key" else ""))
      | _ -> Buffer.add_string b (pf "  Eval.register %S m_%d;\n" k i))
    live;
  Buffer.add_string b
    (pf "  Driver.main ~embedded:([ %s ], %s) ()\n"
       (String.concat "; " (List.map (fun (path, text) -> pf "([ %s ], %S)" (String.concat "; " (List.map (pf "%S") path)) text) texts))
       (match entry with Some e -> pf "Some %S" e | None -> "None"));
  (Buffer.contents b, List.map (fun k -> (k, Hashtbl.find st.status k, Hashtbl.find_opt why_tbl k)) keys)
