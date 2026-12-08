(* What compiled words (Compile) call at run time. A word with at most
   one answer is an OCaml function that returns it or raises [Fail]; a
   word with several returns a stream. Anything the compiler does not
   translate itself goes through the interpreter's own build and match,
   so the meaning cannot drift. *)
open Syntax

module SMap = Build.SMap

exception Fail

let prog : Resolve.program ref = ref { Resolve.words = Resolve.SMap.empty; kinds = Resolve.SMap.empty }

let pat (m : string) : pat = Marshal.from_string m 0
let ctl (m : string) : ctl = Marshal.from_string m 0
let name (m : string) : name_ref = Marshal.from_string m 0
let obj (m : string) : Obj.t = Marshal.from_string m 0

(* A pattern without variables, built once. *)
let ground p = lazy (Build.build p SMap.empty)
let const c = match Lazy.force c with Some v -> v | None -> raise Fail

let sub l = List.fold_left (fun s (k, v) -> SMap.add k v s) SMap.empty l
let build p l = match Build.build p (sub l) with Some v -> v | None -> raise Fail

let var s k =
  match SMap.find_opt k s with
  | Some v -> v
  | None -> raise (Eval.Runtime ("compiled code: a match left " ^ k ^ " without a value"))

(* A get or set the compiler left to the interpreter. *)
let leaf c w l key = Eval.eval !prog c w (sub l) key

(* A word the compiler left to the interpreter. *)
let interp r w key = Stream.map fst (Eval.eval !prog (Exe r) w SMap.empty key)

let native k = (Builtins.find k).run

let native1 run w =
  match run w with [ x ] -> x | [] -> raise Fail | _ -> failwith "compiled code: a native word gave several answers"

let die p l = raise (Eval.Died (Eval.die_message p (sub l)))

let member set w = Obj.is_set set && Matcher.member set w

let alt key fa fb =
  let ka = Key.child key 3 0 and kb = Key.child key 3 1 in
  if not (Key.bit key) then Stream.mplus (fa ka) (lazy (fb kb)) else Stream.mplus (fb kb) (lazy (fa ka))

let fits v = if Build.fits_default v then Obj.Num v else raise Fail

let op_pats : (op * int, pat) Hashtbl.t = Hashtbl.create 16

(* An operator applied to objects: the common cases directly, the rest
   through Build. *)
let op o vs =
  match (o, vs) with
  | (Add | Cat), [ Obj.Num a; Obj.Num b ] -> fits (Z.add a b)
  | Mul, [ Obj.Num a; Obj.Num b ] -> fits (Z.mul a b)
  | Cat, [ Obj.List a; Obj.List b ] -> Obj.List (a @ b)
  | _ ->
      let n = List.length vs in
      let p =
        match Hashtbl.find_opt op_pats (o, n) with
        | Some p -> p
        | None ->
            let p = POp (o, List.init n (fun i -> PVar ("#" ^ string_of_int i))) in
            Hashtbl.replace op_pats (o, n) p;
            p
      in
      build p (List.mapi (fun i v -> ("?#" ^ string_of_int i, v)) vs)

(* The last n elements of a list, and what comes before them. *)
let split_end n l =
  let len = List.length l in
  if len < n then raise Fail
  else
    let rec go i l acc = if i = 0 then (List.rev acc, l) else match l with x :: r -> go (i - 1) r (x :: acc) | [] -> raise Fail in
    go (len - n) l []

(* Does the text start with these characters at this position? The caller
   has checked the length. *)
let lit (s : Obj.str) off (a : int array) =
  let n = Array.length a in
  let rec go i = i = n || (Obj.str_get s (off + i) = a.(i) && go (i + 1)) in
  go 0

(* Is the character at this position in the set? *)
let cls (s : Obj.str) off set = Obj.mem (Obj.char_obj (Obj.str_get s off)) set

(* Every arm's answers, starting from an arm the seed picks. *)
let alts key fs =
  let n = List.length fs in
  let start = Int64.to_int (Int64.shift_right_logical (Key.child key 6 n).Key.v0 8) mod n in
  let order = List.init n (fun i -> (start + i) mod n) in
  let rec go = function
    | [] -> Stream.Nil
    | [ i ] -> (List.nth fs i) (Key.child key 3 i)
    | i :: rest -> Stream.mplus ((List.nth fs i) (Key.child key 3 i)) (lazy (go rest))
  in
  go order

(* The number an operand of a sum is, or failure. *)
let num = function Obj.Num z -> z | _ -> raise Fail

(* The entry with this key in a set, and the set without it. No set has
   two entries with one key, so there is at most one. *)
let lookup w k =
  match w with
  | Obj.Set xs ->
      let n = Array.length xs in
      let rec go i =
        if i = n then raise Fail
        else match xs.(i) with Obj.Entry (k', v) when Obj.equal k' k -> (v, xs.(i)) | _ -> go (i + 1)
      in
      let v, e = go 0 in
      (v, lazy (Obj.remove e w))
  | _ -> raise Fail

(* Answers of a stream, forcing at most [fuel] suspensions: `Many when
   there are two or more, `Unknown when the fuel runs out. *)
let bounded fuel st =
  let rec go fuel acc st =
    if fuel = 0 then `Unknown
    else
      match st with
      | Stream.Nil -> ( match acc with None -> `None | Some x -> `One x)
      | Stream.Cons (x, r) -> if acc <> None then `Many else go (fuel - 1) (Some x) (Lazy.force r)
      | Stream.Delay r -> go (fuel - 1) acc (Lazy.force r)
  in
  go fuel None st

(* ---- taking a set apart, one element at a time ---- *)

(* The positions 0 .. n-1 in an order the key picks. *)
let order key n =
  let a = Array.init n Fun.id in
  if n > 1 then begin
    (* a small generator seeded from the key: the key is already mixed *)
    let k = Key.child key 7 n in
    let st = ref (Int64.to_int k.Key.v0 lxor (Int64.to_int k.Key.v2 lsl 1)) in
    for i = n - 1 downto 1 do
      st := (!st * 2862933555777941757) + 3037000493;
      let j = ((!st lsr 24) land 0x3FFFFFFF) mod (i + 1) in
      let t = a.(i) in
      a.(i) <- a.(j);
      a.(j) <- t
    done
  end;
  a

(* A listed set without its i-th element. *)
let without (xs : Obj.t array) i =
  let n = Array.length xs in
  let r = Array.make (n - 1) (Obj.Num Z.zero) in
  Array.blit xs 0 r 0 i;
  Array.blit xs (i + 1) r i (n - 1 - i);
  Obj.Set r

(* one ( set {p} \. ?'rest ): the first element, in the key's order, that
   f accepts, with what f made of it and the rest of the set. *)
let pick key (xs : Obj.t array) f =
  let n = Array.length xs in
  if n = 0 then raise Fail
  else
    let ord = order key n in
    let rec go i =
      if i = n then raise Fail
      else match f xs.(ord.(i)) with t -> (t, without xs ord.(i)) | exception Fail -> go (i + 1)
    in
    go 0

(* set {p} \. ?'rest: every element f accepts, in the key's order. *)
let elements key (xs : Obj.t array) f =
  let n = Array.length xs in
  let ord = order key n in
  let rec go i =
    if i = n then Stream.Nil
    else
      match f xs.(ord.(i)) with
      | t -> Stream.Cons ((t, without xs ord.(i)), lazy (go (i + 1)))
      | exception Fail -> go (i + 1)
  in
  go 0

(* the same through the interpreter, for a set that is not listed *)
let one_leaf c w l key =
  match bounded max_int (Stream.first (Eval.eval !prog (One c) w (sub l) key)) with
  | `One (_, s) -> s
  | _ -> raise Fail

let is_empty_set w = match w with Obj.Set [||] -> true | _ -> Obj.is_set w && Obj.is_empty w
