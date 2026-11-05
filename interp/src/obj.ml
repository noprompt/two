(* Objects (doc/two.md §2): numbers, symbols, lists and sets.

   Sets are either listed ([Set], a sorted array without duplicates) or described
   ([Range lo hi excluded]: the numbers lo..hi minus finitely many). Small
   ranges are always turned into listed sets, so a [Range] is always large. *)

type t =
  | Num of Z.t
  | Sym of string
  | Str of str           (* a string: Unicode code points *)
  | List of t list
  | Entry of t * t      (* <key value> *)
  | Set of t array
  | Range of Z.t * Z.t * Z.t list
  | Handle of int        (* a stream handle: only /io!open makes these *)

(* A string is a view into an array of code points, so slicing shares
   storage and costs nothing. *)
and str = { cps : int array; off : int; len : int }

exception Unsupported of string

(* A set may not contain two entries with the same key (doc/two.md §2). *)
exception Conflict

let small_limit = Z.of_int 4096

let rank = function
  | Num _ -> 0 | Sym _ -> 1 | Str _ -> 2 | List _ -> 3 | Entry _ -> 4 | Set _ | Range _ -> 5 | Handle _ -> 6

let str_of_array a = { cps = a; off = 0; len = Array.length a }
let str_sub v i n = { v with off = v.off + i; len = n }
let str_get v i = v.cps.(v.off + i)
let str_to_array v = Array.sub v.cps v.off v.len

let str_concat vs =
  let n = List.fold_left (fun a v -> a + v.len) 0 vs in
  let a = Array.make n 0 in
  let _ =
    List.fold_left (fun pos v -> Array.blit v.cps v.off a pos v.len; pos + v.len) 0 vs
  in
  str_of_array a

let compare_str x y =
  let n = min x.len y.len in
  let rec go i =
    if i = n then Stdlib.compare x.len y.len
    else
      let c = Stdlib.compare (str_get x i) (str_get y i) in
      if c <> 0 then c else go (i + 1)
  in
  go 0

(* UTF-8 *)
exception Bad_utf8

let utf8_decode s =
  let n = String.length s in
  let out = ref [] and i = ref 0 in
  let byte k = if !i + k < n then Char.code s.[!i + k] else raise Bad_utf8 in
  let cont k = let b = byte k in if b land 0xC0 <> 0x80 then raise Bad_utf8 else b land 0x3F in
  while !i < n do
    let b = byte 0 in
    if b < 0x80 then (out := b :: !out; incr i)
    else if b land 0xE0 = 0xC0 then (out := ((b land 0x1F) lsl 6) lor cont 1 :: !out; i := !i + 2)
    else if b land 0xF0 = 0xE0 then
      (out := ((b land 0x0F) lsl 12) lor (cont 1 lsl 6) lor cont 2 :: !out; i := !i + 3)
    else if b land 0xF8 = 0xF0 then
      (out := ((b land 0x07) lsl 18) lor (cont 1 lsl 12) lor (cont 2 lsl 6) lor cont 3 :: !out;
       i := !i + 4)
    else raise Bad_utf8
  done;
  Array.of_list (List.rev !out)

let utf8_encode v =
  let b = Buffer.create v.len in
  for i = 0 to v.len - 1 do
    Buffer.add_utf_8_uchar b (Uchar.of_int (str_get v i))
  done;
  Buffer.contents b

let is_char c = (c >= 0 && c < 0xD800) || (c > 0xDFFF && c <= 0x10FFFF)

let rec compare a b =
  match (a, b) with
  | Num x, Num y -> Z.compare x y
  | Sym x, Sym y -> String.compare x y
  | Str x, Str y -> compare_str x y
  | Handle x, Handle y -> Stdlib.compare x y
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

(* Display. *)
let quote v =
  let b = Buffer.create (v.len + 2) in
  Buffer.add_char b '"';
  for i = 0 to v.len - 1 do
    match str_get v i with
    | 0x22 -> Buffer.add_string b "\\\""
    | 0x5C -> Buffer.add_string b "\\\\"
    | 0x0A -> Buffer.add_string b "\\n"
    | 0x09 -> Buffer.add_string b "\\t"
    | 0x0D -> Buffer.add_string b "\\r"
    | c when c < 0x20 -> Buffer.add_string b (Printf.sprintf "\\u{%x}" c)
    | c -> Buffer.add_utf_8_uchar b (Uchar.of_int c)
  done;
  Buffer.add_char b '"';
  Buffer.contents b

let rec to_string = function
  | Num n -> Z.to_string n
  | Sym s -> s
  | Str v -> quote v
  | Handle n -> "<handle " ^ string_of_int n ^ ">"
  | List xs -> "[" ^ String.concat " " (List.map to_string xs) ^ "]"
  | Entry (k, v) -> "<" ^ to_string k ^ " " ^ to_string v ^ ">"
  | Set xs -> "{" ^ String.concat " " (List.map to_string (Array.to_list xs)) ^ "}"
  | Range (lo, hi, ex) ->
      let n = Z.numbits hi in
      let base =
        if Z.equal lo Z.zero && Z.equal (Z.succ hi) (Z.shift_left Z.one n) then
          "^u" ^ string_of_int n
        else if Z.equal lo (Z.neg (Z.succ hi)) && Z.equal (Z.succ hi) (Z.shift_left Z.one n) then
          "^i" ^ string_of_int (n + 1)
        else "{" ^ Z.to_string lo ^ ".." ^ Z.to_string hi ^ "}"
      in
      if ex = [] then base
      else base ^ " minus {" ^ String.concat " " (List.map Z.to_string ex) ^ "}"
