(* Objects (doc/two.md §2): numbers, symbols, lists and sets.

   Sets are either listed ([Set], sorted, no duplicates) or described
   ([Range lo hi excluded]: the numbers lo..hi minus finitely many). Small
   ranges are always turned into listed sets, so a [Range] is always large. *)

type t =
  | Num of Z.t
  | Sym of string
  | List of t list
  | Set of t list
  | Range of Z.t * Z.t * Z.t list

exception Unsupported of string

let small_limit = Z.of_int 4096

let rank = function Num _ -> 0 | Sym _ -> 1 | List _ -> 2 | Set _ | Range _ -> 3

let rec compare a b =
  match (a, b) with
  | Num x, Num y -> Z.compare x y
  | Sym x, Sym y -> String.compare x y
  | List xs, List ys | Set xs, Set ys -> compare_list xs ys
  | Range (l1, h1, e1), Range (l2, h2, e2) ->
      let c = Z.compare l1 l2 in
      if c <> 0 then c
      else
        let c = Z.compare h1 h2 in
        if c <> 0 then c else List.compare Z.compare e1 e2
  | Set _, Range _ -> -1
  | Range _, Set _ -> 1
  | _ -> Stdlib.compare (rank a) (rank b)

and compare_list xs ys =
  match (xs, ys) with
  | [], [] -> 0
  | [], _ -> -1
  | _, [] -> 1
  | x :: xs', y :: ys' ->
      let c = compare x y in
      if c <> 0 then c else compare_list xs' ys'

let equal a b = compare a b = 0

let set_of_list l = Set (List.sort_uniq compare l)

let rec zrange lo hi = if Z.gt lo hi then [] else lo :: zrange (Z.succ lo) hi

(* Normal form for a described range. *)
let rec range lo hi ex =
  if Z.gt lo hi then Set []
  else if List.exists (Z.equal lo) ex then
    range (Z.succ lo) hi (List.filter (fun e -> not (Z.equal e lo)) ex)
  else if List.exists (Z.equal hi) ex then
    range lo (Z.pred hi) (List.filter (fun e -> not (Z.equal e hi)) ex)
  else
    let size = Z.sub (Z.succ (Z.sub hi lo)) (Z.of_int (List.length ex)) in
    if Z.leq size small_limit then
      Set
        (List.filter_map
           (fun v -> if List.exists (Z.equal v) ex then None else Some (Num v))
           (zrange lo hi))
    else Range (lo, hi, List.sort_uniq Z.compare ex)

let utype n = range Z.zero (Z.pred (Z.shift_left Z.one n)) []

let is_set = function Set _ | Range _ -> true | _ -> false

let size = function
  | Set xs -> Z.of_int (List.length xs)
  | Range (lo, hi, ex) -> Z.sub (Z.succ (Z.sub hi lo)) (Z.of_int (List.length ex))
  | _ -> invalid_arg "Obj.size"

let is_empty s = Z.equal (size s) Z.zero

let mem x s =
  match (s, x) with
  | Set xs, _ -> List.exists (equal x) xs
  | Range (lo, hi, ex), Num v ->
      Z.leq lo v && Z.leq v hi && not (List.exists (Z.equal v) ex)
  | _ -> false

let remove x s =
  match (s, x) with
  | Set xs, _ -> Set (List.filter (fun y -> not (equal x y)) xs)
  | Range (lo, hi, ex), Num v when mem x s -> range lo hi (v :: ex)
  | _ -> s

let elements = function
  | Set xs -> xs
  | Range _ -> raise (Unsupported "listing every element of a large range")
  | _ -> invalid_arg "Obj.elements"

let union a b =
  match (a, b) with
  | Set xs, Set ys -> set_of_list (xs @ ys)
  | Range (lo, hi, ex), Set ys | Set ys, Range (lo, hi, ex) ->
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
  | Set xs, s | s, Set xs -> not (List.exists (fun x -> mem x s) xs)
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
  | Set xs -> "{" ^ String.concat " " (List.map to_string xs) ^ "}"
  | Range (lo, hi, ex) ->
      let n = Z.numbits hi in
      let base =
        if Z.equal lo Z.zero && Z.equal (Z.succ hi) (Z.shift_left Z.one n) then
          "^u" ^ string_of_int n
        else "{" ^ Z.to_string lo ^ ".." ^ Z.to_string hi ^ "}"
      in
      if ex = [] then base
      else base ^ " minus {" ^ String.concat " " (List.map Z.to_string ex) ^ "}"
