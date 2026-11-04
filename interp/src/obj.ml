(* Objects (doc/two.md §2): numbers, symbols, lists and sets.

   Sets are either listed ([Set], a sorted array without duplicates) or described
   ([Range lo hi excluded]: the numbers lo..hi minus finitely many). Small
   ranges are always turned into listed sets, so a [Range] is always large. *)

type t =
  | Num of Z.t
  | Sym of string
  | List of t list
  | Entry of t * t      (* <key value> *)
  | Set of t array
  | Range of Z.t * Z.t * Z.t list

exception Unsupported of string

(* A set may not contain two entries with the same key (doc/two.md §2). *)
exception Conflict

let small_limit = Z.of_int 4096

let rank = function Num _ -> 0 | Sym _ -> 1 | List _ -> 2 | Entry _ -> 3 | Set _ | Range _ -> 4

let rec compare a b =
  match (a, b) with
  | Num x, Num y -> Z.compare x y
  | Sym x, Sym y -> String.compare x y
  | List xs, List ys -> compare_list xs ys
  | Entry (k1, v1), Entry (k2, v2) ->
      let c = compare k1 k2 in
      if c <> 0 then c else compare v1 v2
  | Set xs, Set ys -> compare_array xs ys
  | Range (l1, h1, e1), Range (l2, h2, e2) ->
      let c = Z.compare l1 l2 in
      if c <> 0 then c
      else
        let c = Z.compare h1 h2 in
        if c <> 0 then c else List.compare Z.compare e1 e2
  | Set _, Range _ -> -1
  | Range _, Set _ -> 1
  | _ -> Stdlib.compare (rank a) (rank b)

and compare_array xs ys =
  let n = Array.length xs and m = Array.length ys in
  let rec go i =
    if i = n && i = m then 0
    else if i = n then -1
    else if i = m then 1
    else
      let c = compare xs.(i) ys.(i) in
      if c <> 0 then c else go (i + 1)
  in
  go 0

and compare_list xs ys =
  match (xs, ys) with
  | [], [] -> 0
  | [], _ -> -1
  | _, [] -> 1
  | x :: xs', y :: ys' ->
      let c = compare x y in
      if c <> 0 then c else compare_list xs' ys'

let equal a b = compare a b = 0

(* Entries sort by key, so entries sharing a key end up next to each other. *)
let set_of_list l =
  let a = Array.of_list (List.sort_uniq compare l) in
  for i = 1 to Array.length a - 1 do
    match (a.(i - 1), a.(i)) with
    | Entry (k1, _), Entry (k2, _) when compare k1 k2 = 0 -> raise Conflict
    | _ -> ()
  done;
  Set a

(* Binary search over a sorted array with a monotone classifier [c]:
   negative before the wanted run, zero inside it, positive after it. *)
let lower a c =
  let lo = ref 0 and hi = ref (Array.length a) in
  while !lo < !hi do
    let mid = (!lo + !hi) / 2 in
    if c a.(mid) < 0 then lo := mid + 1 else hi := mid
  done;
  !lo

let upper a c =
  let lo = ref 0 and hi = ref (Array.length a) in
  while !lo < !hi do
    let mid = (!lo + !hi) / 2 in
    if c a.(mid) <= 0 then lo := mid + 1 else hi := mid
  done;
  !lo

let rec zrange lo hi = if Z.gt lo hi then [] else lo :: zrange (Z.succ lo) hi

(* Normal form for a described range. *)
let rec range lo hi ex =
  if Z.gt lo hi then Set [||]
  else if List.exists (Z.equal lo) ex then
    range (Z.succ lo) hi (List.filter (fun e -> not (Z.equal e lo)) ex)
  else if List.exists (Z.equal hi) ex then
    range lo (Z.pred hi) (List.filter (fun e -> not (Z.equal e hi)) ex)
  else
    let size = Z.sub (Z.succ (Z.sub hi lo)) (Z.of_int (List.length ex)) in
    if Z.leq size small_limit then
      Set
        (Array.of_list
           (List.filter_map
              (fun v -> if List.exists (Z.equal v) ex then None else Some (Num v))
              (zrange lo hi)))
    else Range (lo, hi, List.sort_uniq Z.compare ex)

let utype n = range Z.zero (Z.pred (Z.shift_left Z.one n)) []

let is_set = function Set _ | Range _ -> true | _ -> false

let size = function
  | Set xs -> Z.of_int (Array.length xs)
  | Range (lo, hi, ex) -> Z.sub (Z.succ (Z.sub hi lo)) (Z.of_int (List.length ex))
  | _ -> invalid_arg "Obj.size"

let is_empty s = Z.equal (size s) Z.zero

let mem x s =
  match (s, x) with
  | Set xs, _ ->
      let i = lower xs (fun e -> compare e x) in
      i < Array.length xs && equal xs.(i) x
  | Range (lo, hi, ex), Num v ->
      Z.leq lo v && Z.leq v hi && not (List.exists (Z.equal v) ex)
  | _ -> false

let remove x s =
  match (s, x) with
  | Set xs, _ ->
      let i = lower xs (fun e -> compare e x) in
      let n = Array.length xs in
      if i < n && equal xs.(i) x then
        Set (Array.append (Array.sub xs 0 i) (Array.sub xs (i + 1) (n - i - 1)))
      else s
  | Range (lo, hi, ex), Num v when mem x s -> range lo hi (v :: ex)
  | _ -> s

let elements = function
  | Set xs -> Array.to_list xs
  | Range _ -> raise (Unsupported "listing every element of a large range")
  | _ -> invalid_arg "Obj.elements"

let union a b =
  match (a, b) with
  | Set xs, Set ys -> set_of_list (Array.to_list xs @ Array.to_list ys)
  | Range (lo, hi, ex), Set ys | Set ys, Range (lo, hi, ex) ->
      let ys = Array.to_list ys in
      let inside = function Num v -> Z.leq lo v && Z.leq v hi | _ -> false in
      if List.for_all inside ys then
        range lo hi
          (List.filter (fun e -> not (List.exists (equal (Num e)) ys)) ex)
      else raise (Unsupported "union of a large range with elements outside it")
  | Range (l1, h1, e1), Range (l2, h2, e2) when Z.equal l1 l2 && Z.equal h1 h2 ->
      range l1 h1 (List.filter (fun e -> List.exists (Z.equal e) e2) e1)
  | _ -> raise (Unsupported "union of two different large ranges")

let disjoint a b =
  match (a, b) with
  | Set xs, s | s, Set xs -> not (Array.exists (fun x -> mem x s) xs)
  | _ -> raise (Unsupported "disjointness of two large ranges")

(* Display. A non-empty list of printable character codes is shown as a
   string; this is only a display convention. *)
let raw = ref false

let is_text xs =
  (not !raw) && xs <> []
  && List.for_all
       (function
         | Num v -> Z.leq (Z.of_int 32) v && Z.leq v (Z.of_int 126)
         | _ -> false)
       xs

let rec to_string = function
  | Num n -> Z.to_string n
  | Sym s -> s
  | List xs when is_text xs ->
      let b = Buffer.create 16 in
      Buffer.add_char b '"';
      List.iter
        (function
          | Num v ->
              let c = Char.chr (Z.to_int v) in
              if c = '"' || c = '\\' then Buffer.add_char b '\\';
              Buffer.add_char b c
          | _ -> ())
        xs;
      Buffer.add_char b '"';
      Buffer.contents b
  | List xs -> "[" ^ String.concat " " (List.map to_string xs) ^ "]"
  | Entry (k, v) -> "<" ^ to_string k ^ " " ^ to_string v ^ ">"
  | Set xs -> "{" ^ String.concat " " (List.map to_string (Array.to_list xs)) ^ "}"
  | Range (lo, hi, ex) ->
      let n = Z.numbits hi in
      let base =
        if Z.equal lo Z.zero && Z.equal (Z.succ hi) (Z.shift_left Z.one n) then
          "^u" ^ string_of_int n
        else "{" ^ Z.to_string lo ^ ".." ^ Z.to_string hi ^ "}"
      in
      if ex = [] then base
      else base ^ " minus {" ^ String.concat " " (List.map Z.to_string ex) ^ "}"
