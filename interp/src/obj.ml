(* Objects (doc/two.md §2): numbers, symbols, lists and sets.

   Sets are either listed ([Set], a sorted array without duplicates) or described
   ([Range lo hi excluded]: the numbers lo..hi minus finitely many). Small
   ranges are always turned into listed sets, so a [Range] is always large. *)

type t =
  | Num of Z.t
  | Sym of string
  | Str of str           (* a string: Unicode code points *)
  | List of t list
  | Entry of t * t      (* (key value) *)
  | Vec of t array       (* <x₁ … xₙ>: a vector of fixed size *)
  | Float of float       (* a float: a value, with one NaN; equal by bits, ordered by totalOrder (Fl) *)
  | Bytes of bstr        (* a sequence of bytes: x"89504e47" *)
  | Job of int           (* a job's handle: made only by job ( … ) and std/job!self *)
  | Floats of string * float list  (* a format minus sorted, distinct exceptions *)
  | Set of t array
  | Range of Z.t * Z.t * Z.t list
  | Chars of (int * int) array  (* one-character strings whose code points lie in these
                                   sorted, disjoint intervals; always large *)
  | Union of t list      (* a union of sets that cannot be merged (a listed set, a range,
                            a language, a declared set); membership is any part's *)
  | Named of string      (* a set declared with ^name, identified by its full name
                            (people^user); membership is a match against its pattern *)
  | Lang of lang         (* ^(p): every string or list p describes, minus finitely many *)
  | Handle of int        (* a stream handle: only /io!open makes these *)

(* A regular language over atoms: code points for strings, elements for
   lists. Each atom is drawn from a set object. *)
and lang = { lkind : [ `Str | `List ]; rx : rx; ex : t list; lname : string option (* the declared set it came from, for printing *) }

and rx =
  | RNone                (* nothing *)
  | REps                 (* the empty string or list *)
  | RAtom of t           (* one atom, any element of this set *)
  | RCat of rx * rx
  | RAlt of rx * rx
  | RRep of rx * Z.t * Z.t  (* many(r n m): n to m copies *)
  | RIn of t * rx        (* in(S), with S's words as a language, kept for printing *)

(* A string is a view into an array of code points, so slicing shares
   storage and costs nothing. *)
and str = { cps : int array; off : int; len : int }

(* Bytes are a view into a string, so slicing shares storage. *)
and bstr = { buf : string; boff : int; blen : int }

exception Unsupported of string

(* A set may not contain two entries with the same key (doc/two.md §2). *)
exception Conflict

let small_limit = Z.of_int 4096

let rank = function
  | Num _ -> 0 | Sym _ -> 1 | Str _ -> 2 | List _ -> 3 | Entry _ -> 4 | Set _ | Range _ | Chars _ | Named _ | Union _ | Lang _ | Floats _ -> 5 | Handle _ -> 6 | Vec _ -> 7 | Float _ -> 8 | Bytes _ -> 9 | Job _ -> 10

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
  | Vec xs, Vec ys -> compare_array xs ys
  | Float x, Float y -> Fl.compare x y
  | Job x, Job y -> Stdlib.compare x y
  | Bytes x, Bytes y -> String.compare (String.sub x.buf x.boff x.blen) (String.sub y.buf y.boff y.blen)
  | Floats (x, ex), Floats (y, ey) ->
      let c = String.compare x y in
      if c <> 0 then c else List.compare Fl.compare ex ey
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
  | Lang x, Lang y ->
      let c = Stdlib.compare x.lkind y.lkind in
      if c <> 0 then c
      else
        let c = compare_rx x.rx y.rx in
        if c <> 0 then c else compare_list x.ex y.ex
  | Chars x, Chars y -> Stdlib.compare x y
  | Named x, Named y -> String.compare x y
  | Union x, Union y -> compare_list x y
  | (Set _ | Range _ | Chars _ | Named _ | Union _ | Lang _ | Floats _), (Set _ | Range _ | Chars _ | Named _ | Union _ | Lang _ | Floats _) ->
      let tag = function Set _ -> 0 | Range _ -> 1 | Chars _ -> 2 | Named _ -> 3 | Union _ -> 4 | Floats _ -> 6 | _ -> 5 in
      Stdlib.compare (tag a) (tag b)
  | _ -> Stdlib.compare (rank a) (rank b)

and compare_rx a b =
  let tag = function RNone -> 0 | REps -> 1 | RAtom _ -> 2 | RCat _ -> 3 | RAlt _ -> 4 | RRep _ -> 5 | RIn _ -> 6 in
  match (a, b) with
  | RIn (_, x), RIn (_, y) -> compare_rx x y
  | RAtom x, RAtom y -> compare x y
  | RCat (a1, a2), RCat (b1, b2) | RAlt (a1, a2), RAlt (b1, b2) ->
      let c = compare_rx a1 b1 in
      if c <> 0 then c else compare_rx a2 b2
  | RRep (x, l1, h1), RRep (y, l2, h2) ->
      let c = compare_rx x y in
      if c <> 0 then c else let c = Z.compare l1 l2 in if c <> 0 then c else Z.compare h1 h2
  | _ -> Stdlib.compare (tag a) (tag b)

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

let is_set = function Set _ | Range _ | Chars _ | Named _ | Union _ | Lang _ | Floats _ -> true | _ -> false

(* The set of every value of a float format: listed when the format is
   small (8 bits), described otherwise. *)
let float_sets : (string, t) Hashtbl.t = Hashtbl.create 8

let float_set name =
  let f = Option.get (Fl.find name) in
  match Hashtbl.find_opt float_sets f.Fl.name with
  | Some v -> v
  | None ->
      let v = if f.Fl.bits <= 8 then Set (Array.of_list (List.map (fun x -> Float x) (Fl.all_values f))) else Floats (f.Fl.name, []) in
      Hashtbl.add float_sets f.Fl.name v;
      v

let small_float_width xs =
  if Array.length xs <= 200 || (match xs.(0) with Float _ -> false | _ -> true) then None
  else List.find_opt (fun n -> equal (float_set n) (Set xs)) [ "f8"; "f8e5m2" ]

let float_size n ex =
  let f = Option.get (Fl.find n) in
  Z.sub (Z.succ (Z.sub (Fl.domain_hi f) (Fl.domain_lo f))) (Z.of_int (List.length ex))

let float_remainder n ex =
  if ex = [] then float_set n
  else if Z.equal (float_size n ex) Z.zero then Set [||]
  else Floats (n, ex)

(* The compact index is the domain index less the exceptions before it. *)
let float_rank n ex v =
  let f = Option.get (Fl.find n) in
  if not (Fl.representable f v) || List.exists (Fl.equal v) ex then None
  else
    let skipped = List.length (List.filter (fun e -> Fl.compare e v < 0) ex) in
    Some (Z.sub (Z.sub (Fl.domain_index f v) (Fl.domain_lo f)) (Z.of_int skipped))

(* Membership of a declared set is a match against its pattern, which the
   matcher installs here (Obj cannot call it directly). *)
let named_mem : (string -> t -> bool) ref = ref (fun _ _ -> false)

(* ---- sets of characters ---- *)

let char_obj c = Str (str_of_array [| c |])

(* The code point of a one-character string. *)
let code_of = function Str v when v.len = 1 -> Some (str_get v 0) | _ -> None

let chars_size ivs = Array.fold_left (fun n (a, b) -> n + b - a + 1) 0 ivs

(* Normal form: sorted, merged intervals of real characters; a small set
   is listed, like a small range. *)
let chars ivs =
  let ivs = List.filter (fun (a, b) -> a <= b) ivs |> List.sort Stdlib.compare in
  let rec merge = function
    | (a1, b1) :: (a2, b2) :: rest when a2 <= b1 + 1 -> merge ((a1, max b1 b2) :: rest)
    | iv :: rest -> iv :: merge rest
    | [] -> []
  in
  (* surrogates are not characters *)
  let ivs = List.concat_map (fun (a, b) -> if b < 0xD800 || a > 0xDFFF then [ (a, b) ] else [ (a, 0xD7FF); (0xE000, b) ]) (merge ivs) in
  let ivs = merge (List.filter (fun (a, b) -> a <= b) ivs) in
  let ivs = Array.of_list ivs in
  if Z.leq (Z.of_int (chars_size ivs)) small_limit then
    Set (Array.of_list (List.concat_map (fun (a, b) -> List.init (b - a + 1) (fun i -> char_obj (a + i))) (Array.to_list ivs)))
  else Chars ivs

(* Binary search over the intervals. *)
let chars_mem c ivs =
  let lo = ref 0 and hi = ref (Array.length ivs - 1) and found = ref false in
  while (not !found) && !lo <= !hi do
    let mid = (!lo + !hi) / 2 in
    let a, b = ivs.(mid) in
    if c < a then hi := mid - 1 else if c > b then lo := mid + 1 else found := true
  done;
  !found

(* The built-in character sets (doc/two.md §2): the modules std/ascii,
   std/latin1 and std/unicode, as code point intervals. *)
let builtin_intervals =
  [
    ("std/ascii^char", [ (0, 127) ]);
    ("std/ascii^digit", [ (48, 57) ]);
    ("std/ascii^lower", [ (97, 122) ]);
    ("std/ascii^upper", [ (65, 90) ]);
    ("std/ascii^alpha", [ (65, 90); (97, 122) ]);
    ("std/ascii^alnum", [ (48, 57); (65, 90); (97, 122) ]);
    ("std/ascii^xdigit", [ (48, 57); (65, 70); (97, 102) ]);
    ("std/ascii^space", [ (9, 13); (32, 32) ]);
    ("std/ascii^blank", [ (9, 9); (32, 32) ]);
    ("std/ascii^punct", [ (33, 47); (58, 64); (91, 96); (123, 126) ]);
    ("std/ascii^graph", [ (33, 126) ]);
    ("std/ascii^print", [ (32, 126) ]);
    ("std/ascii^control", [ (0, 31); (127, 127) ]);
    ("std/latin1^char", [ (0, 255) ]);
  ]
  @ List.map (fun (n, ivs) -> ("std/unicode^" ^ n, Array.to_list ivs)) Unicode_tables.sets

let builtin_cache : (string, t) Hashtbl.t = Hashtbl.create 32

let bytes_of_string s = Bytes { buf = s; boff = 0; blen = String.length s }
let bytes_to_string b = String.sub b.buf b.boff b.blen
let bytes_sub b i n = Bytes { b with boff = b.boff + i; blen = n }

let builtin_set key =
  match Hashtbl.find_opt builtin_cache key with
  | Some v -> Some v
  | None -> (
      match List.assoc_opt key builtin_intervals with
      | Some ivs -> let v = chars ivs in Hashtbl.add builtin_cache key v; Some v
      | None when key = "std/job^job" -> Some (Named key) (* every job handle *)
      | None when key = "std/bytes^byte" ->
          (* every one-byte bytes object *)
          let v = Set (Array.init 256 (fun i -> bytes_of_string (String.make 1 (Char.chr i)))) in
          Hashtbl.add builtin_cache key v;
          Some v
      | None -> None)

let builtin_set_modules = [ [ "std"; "ascii" ]; [ "std"; "latin1" ]; [ "std"; "unicode" ]; [ "std"; "bytes" ]; [ "std"; "job" ] ]

(* Regular languages (doc/two.md §3.4): smart constructors keep terms
   small, and membership is decided by Brzozowski derivatives. *)
let rcat a b = match (a, b) with RNone, _ | _, RNone -> RNone | REps, r | r, REps -> r | _ -> RCat (a, b)

let ralt a b =
  match (a, b) with
  | RNone, r | r, RNone -> r
  | _ when compare_rx a b = 0 -> a
  | _ -> RAlt (a, b)

let rep_max = Z.pred (Z.shift_left Z.one 64)

let rrep r lo hi =
  match r with
  | _ when Z.equal hi Z.zero -> REps
  | REps -> REps
  | RNone -> if Z.equal lo Z.zero then REps else RNone
  | _ -> RRep (r, lo, hi)

let rec nullable = function
  | RNone | RAtom _ -> false
  | REps -> true
  | RRep (r, lo, _) -> Z.equal lo Z.zero || nullable r
  | RCat (a, b) -> nullable a && nullable b
  | RAlt (a, b) -> nullable a || nullable b
  | RIn (_, r) -> nullable r

let rec rx_empty = function
  | RNone -> true
  | REps -> false
  | RRep (r, lo, _) -> Z.gt lo Z.zero && rx_empty r
  | RAtom s -> set_empty s
  | RCat (a, b) -> rx_empty a || rx_empty b
  | RAlt (a, b) -> rx_empty a && rx_empty b
  | RIn (_, r) -> rx_empty r

and set_empty = function
  | Set xs -> Array.length xs = 0
  | Range _ -> false
  | Floats (n, ex) -> Z.equal (float_size n ex) Z.zero
  | Lang l -> rx_empty l.rx && l.ex = []
  | Chars ivs -> Array.length ivs = 0
  | Named _ -> false
  | Union ps -> List.for_all set_empty ps
  | _ -> false

let rec rx_finite = function
  | RNone | REps | RAtom _ -> true
  | RRep (r, _, hi) -> rx_empty r || (Z.leq hi (Z.of_int 4096) && rx_finite r)
  | RCat (a, b) -> rx_empty a || rx_empty b || (rx_finite a && rx_finite b)
  | RAlt (a, b) -> rx_finite a && rx_finite b
  | RIn (_, r) -> rx_finite r

let size = function
  | Chars ivs -> Z.of_int (chars_size ivs)
  | Set xs -> Z.of_int (Array.length xs)
  | Range (lo, hi, ex) -> Z.sub (Z.succ (Z.sub hi lo)) (Z.of_int (List.length ex))
  | Lang _ -> raise (Unsupported "listing the members of an infinite set, which never finishes")
  | Named k -> raise (Unsupported ("listing the members of " ^ k ^ ", which is described, not listed"))
  | Union _ -> raise (Unsupported "listing the members of a union of described sets")
  | Floats (n, ex) -> float_size n ex
  | _ -> invalid_arg "Obj.size"

let is_empty = function Lang l -> rx_empty l.rx | s -> Z.equal (size s) Z.zero

let rec mem x s =
  match (s, x) with
  | Set xs, _ ->
      let i = lower xs (fun e -> compare e x) in
      i < Array.length xs && equal xs.(i) x
  | Range (lo, hi, ex), Num v ->
      Z.leq lo v && Z.leq v hi && not (List.exists (Z.equal v) ex)
  | Chars ivs, _ -> ( match code_of x with Some c -> chars_mem c ivs | None -> false)
  | Named "std/job^job", _ -> ( match x with Job _ -> true | _ -> false)
  | Named k, _ -> !named_mem k x
  | Union ps, _ -> List.exists (mem x) ps
  | Floats (n, ex), Float v -> Option.is_some (float_rank n ex v)
  | Lang l, (Str _ | List _) ->
      let atoms =
        match x with
        | Str v when l.lkind = `Str -> Some (List.init v.len (fun i -> Num (Z.of_int (str_get v i))))
        | List xs when l.lkind = `List -> Some xs
        | _ -> None
      in
      (match atoms with
       | Some atoms -> nullable (List.fold_left (fun r a -> deriv a r) l.rx atoms)
       | None -> false)
      && not (List.exists (equal x) l.ex)
  | _ -> false

(* An atom of a language: for strings a code point, so a set of characters
   matches it by code point. *)
and atom_mem a s =
  match (a, s) with
  | Num c, Chars ivs when Z.fits_int c -> chars_mem (Z.to_int c) ivs
  | _ -> mem a s

and deriv a = function
  | RNone | REps -> RNone
  | RAtom s -> if atom_mem a s then REps else RNone
  | RCat (r, t) ->
      let d = rcat (deriv a r) t in
      if nullable r then ralt d (deriv a t) else d
  | RAlt (r, t) -> ralt (deriv a r) (deriv a t)
  | RRep (r, lo, hi) -> rcat (deriv a r) (rrep r (Z.max Z.zero (Z.pred lo)) (Z.pred hi))
  | RIn (_, r) -> deriv a r

let rec remove x s =
  match (s, x) with
  | Set xs, _ ->
      let i = lower xs (fun e -> compare e x) in
      let n = Array.length xs in
      if i < n && equal xs.(i) x then
        (match x, small_float_width xs with
        | Float v, Some name -> float_remainder name [v]
        | _ -> Set (Array.append (Array.sub xs 0 i) (Array.sub xs (i + 1) (n - i - 1))))
      else s
  | Range (lo, hi, ex), Num v when mem x s -> range lo hi (v :: ex)
  | Floats (n, ex), Float v when mem x s -> float_remainder n (List.sort Fl.compare (v :: ex))
  | Lang l, _ when mem x s -> Lang { l with ex = List.sort_uniq compare (x :: l.ex) }
  | Chars ivs, _ when mem x s ->
      let c = Option.get (code_of x) in
      chars (List.concat_map (fun (a, b) -> if a <= c && c <= b then [ (a, c - 1); (c + 1, b) ] else [ (a, b) ]) (Array.to_list ivs))
  | Named k, _ -> raise (Unsupported ("taking a member out of " ^ k ^ ", which is described, not listed"))
  | Union ps, _ when mem x s -> Union (List.map (remove x) ps)
  | _ -> s

(* The d-th element of a set in canonical order, 0 ≤ d < size. *)
let unrank s d =
  match s with
  | Set xs -> xs.(Z.to_int d)
  | Range (lo, _, ex) ->
      (* ex is sorted: each removed number at or below the answer moves it up *)
      Num (List.fold_left (fun v e -> if Z.leq e v then Z.succ v else v) (Z.add lo d) ex)
  | Chars ivs ->
      let rec go d = function
        | (a, b) :: rest -> if d <= b - a then char_obj (a + d) else go (d - (b - a + 1)) rest
        | [] -> invalid_arg "Obj.unrank"
      in
      go (Z.to_int d) (Array.to_list ivs)
  | Named k -> raise (Unsupported ("listing the members of " ^ k ^ ", which is described, not listed"))
  | Union _ -> raise (Unsupported "listing the members of a union of described sets")
  | Lang _ -> raise (Unsupported "listing the members of an infinite set, which never finishes")
  | Floats (n, ex) ->
      let f = Option.get (Fl.find n) in
      let i = List.fold_left
        (fun i e -> if Z.leq (Fl.domain_index f e) i then Z.succ i else i)
        (Z.add (Fl.domain_lo f) d) ex in
      Float (Fl.domain_value f i)
  | _ -> invalid_arg "Obj.unrank"

let elements = function
  | (Floats (("f8" | "f8e5m2"), _) as s) -> List.init (Z.to_int (size s)) (fun i -> unrank s (Z.of_int i))
  | Set xs -> Array.to_list xs
  | Range _ -> raise (Unsupported "listing every element of a large range")
  | Lang _ -> raise (Unsupported "listing the members of an infinite set, which never finishes")
  | Chars _ -> raise (Unsupported "listing every element of a large set of characters")
  | Named k -> raise (Unsupported ("listing the members of " ^ k ^ ", which is described, not listed"))
  | Union _ -> raise (Unsupported "listing the members of a union of described sets")
  | Floats (n, _) -> raise (Unsupported ("listing every value of ^" ^ n ^ " is not supported yet"))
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
      else Union [ a; b ]
  | Range (l1, h1, e1), Range (l2, h2, e2) when Z.equal l1 l2 && Z.equal h1 h2 ->
      range l1 h1 (List.filter (fun e -> List.exists (Z.equal e) e2) e1)
  | Floats (n, ex), Set ys | Set ys, Floats (n, ex) ->
      let f = Option.get (Fl.find n) in
      if Array.for_all (function Float v -> Fl.representable f v | _ -> false) ys then
        float_remainder n (List.filter (fun e -> not (mem (Float e) (Set ys))) ex)
      else Union [ a; b ]
  | Floats (n, ex), Floats (m, ey) when n = m ->
      float_remainder n (List.filter (fun e -> List.exists (Fl.equal e) ey) ex)
  | Chars ivs, Set ys | Set ys, Chars ivs ->
      let cs = Array.to_list ys |> List.map code_of in
      if List.mem None cs then Union [ a; b ]
      else chars (Array.to_list ivs @ List.map (fun c -> let c = Option.get c in (c, c)) cs)
  | Chars a, Chars b -> chars (Array.to_list a @ Array.to_list b)
  | Lang l, Set ys | Set ys, Lang l ->
      (* only members it is missing can be added back *)
      let ys = Array.to_list ys in
      if List.for_all (fun y -> mem y (Lang { l with ex = [] })) ys
      then Lang { l with ex = List.filter (fun e -> not (List.exists (equal e) ys)) l.ex }
      else Union [ a; b ]
  | Lang l1, Lang l2 when compare (Lang { l1 with ex = [] }) (Lang { l2 with ex = [] }) = 0 ->
      Lang { l1 with ex = List.filter (fun e -> List.exists (equal e) l2.ex) l1.ex }
  | _ ->
      (* sets that cannot be merged stay apart: membership is any part's *)
      let parts = function Union ps -> ps | s -> [ s ] in
      Union (parts a @ parts b)

let disjoint a b =
  match (a, b) with
  | Chars x, Chars y -> not (Array.exists (fun (a, b) -> Array.exists (fun (c, d) -> a <= d && c <= b) y) x)
  | Set xs, s | s, Set xs -> not (Array.exists (fun x -> mem x s) xs)
  | _ -> raise (Unsupported "disjointness of two large sets")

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
    | c when c < 0x20 || c = 0x7f -> Buffer.add_string b (Printf.sprintf "\\u{%x}" c)
    | c -> Buffer.add_utf_8_uchar b (Uchar.of_int c)
  done;
  Buffer.add_char b '"';
  Buffer.contents b

(* The name of a built-in character set equal to this set, if any. *)
let builtin_name s =
  List.find_map (fun (k, _) -> match builtin_set k with Some o when compare o s = 0 -> Some k | _ -> None) builtin_intervals

let rec to_string = function
  | Num n -> Z.to_string n
  | Sym s -> s
  | Str v -> quote v
  | Handle n -> "<handle " ^ string_of_int n ^ ">"
  | List xs -> "[" ^ String.concat " " (List.map to_string xs) ^ "]"
  | Entry (k, v) -> "(" ^ to_string k ^ " " ^ to_string v ^ ")"
  | Vec xs -> "<" ^ String.concat " " (List.map to_string (Array.to_list xs)) ^ ">"
  | Float x -> Fl.to_string x
  | Job n -> "<job " ^ string_of_int n ^ ">"
  | Bytes b -> "x\"" ^ String.concat "" (List.init b.blen (fun i -> Printf.sprintf "%02x" (Char.code b.buf.[b.boff + i]))) ^ "\""
  | Floats (n, ex) ->
      let base = "^" ^ n in
      if ex = [] then base else base ^ " minus {" ^ String.concat " " (List.map Fl.to_string ex) ^ "}"
  | Set xs when small_float_width xs <> None -> "^" ^ Option.get (small_float_width xs)
  | Set xs when Array.length xs >= 6 && Array.for_all (fun x -> code_of x <> None) xs && builtin_name (Set xs) <> None ->
      Option.get (builtin_name (Set xs))
  | Named k -> k
  | Union ps -> "(" ^ String.concat " . " (List.map to_string ps) ^ ")"
  | Set xs -> "{" ^ String.concat " " (List.map to_string (Array.to_list xs)) ^ "}"
  | Chars ivs -> (
      match builtin_name (Chars ivs) with
      | Some k -> k
      | None -> (
          (* a built-in set with a few characters taken out *)
          (* the code points of big that are not in small, by interval arithmetic *)
          let diff big small =
            List.concat_map
              (fun (a, b) ->
                let cuts = List.filter (fun (c, d) -> d >= a && c <= b) (Array.to_list small) in
                let rec go from = function
                  | [] -> if from <= b then [ (from, b) ] else []
                  | (c, d) :: rest -> (if c > from then [ (from, min b (c - 1)) ] else []) @ go (max from (d + 1)) rest
                in
                go a cuts)
              (Array.to_list big)
            |> List.concat_map (fun (a, b) -> if b - a > 16 then [ (a, a); (b, b); (a, b) ] else List.init (b - a + 1) (fun i -> a + i) |> List.map (fun c -> (c, c)))
            |> List.filter_map (fun (a, b) -> if a = b then Some a else None)
          in
          let near =
            List.find_map
              (fun (k, _) ->
                match builtin_set k with
                | Some (Chars big) when chars_size big - chars_size ivs <= 16 && chars_size big >= chars_size ivs
                                        && Array.for_all (fun (a, b) -> chars_mem a big && chars_mem b big) ivs ->
                    let gone = diff big ivs in
                    if List.length gone = chars_size big - chars_size ivs then Some (k, gone) else None
                | _ -> None)
              builtin_intervals
          in
          match near with
          | Some (k, gone) -> k ^ " minus {" ^ String.concat " " (List.map (fun c -> quote (str_of_array [| c |])) gone) ^ "}"
          | None ->
              "{" ^ String.concat " "
                (List.map (fun (a, b) -> quote (str_of_array [| a |]) ^ ".." ^ quote (str_of_array [| b |])) (Array.to_list ivs)) ^ "}"))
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
  | Lang l ->
      let base = match l.lname with Some k -> k | None -> "^(" ^ rx_string l.lkind l.rx ^ ")" in
      if l.ex = [] then base else base ^ " minus {" ^ String.concat " " (List.map to_string l.ex) ^ "}"

(* A listed set that is exactly a width prints as its type, ^u8. *)
and set_name s =
  match s with
  | Set xs when Array.length xs > 1 && Array.for_all (function Num _ -> true | _ -> false) xs -> (
      let lo = (match xs.(0) with Num v -> v | _ -> Z.zero) and n = Array.length xs in
      let hi = match xs.(n - 1) with Num v -> v | _ -> Z.zero in
      let contiguous = Z.equal (Z.sub hi lo) (Z.of_int (n - 1)) in
      let bits = Z.numbits (Z.of_int n) - 1 in
      match () with
      | _ when contiguous && Z.equal lo Z.zero && n = 1 lsl bits -> "^u" ^ string_of_int bits
      | _ when contiguous && Z.equal lo (Z.neg (Z.of_int (n / 2))) && n = 1 lsl bits -> "^i" ^ string_of_int bits
      | _ -> to_string s)
  | _ -> to_string s

(* A language as the pattern that describes it: runs of single atoms become
   "text" or [a b], other atoms char(in(S)) or [in(S)]. *)
and rx_string k r =
  let rec parts = function RCat (a, b) -> parts a @ parts b | r -> [ r ] in
  let single = function RAtom (Set [| x |]) -> Some x | _ -> None in
  let rec go acc = function
    | [] -> List.rev acc
    | (RAtom (Set [| _ |]) :: _) as l ->
        let rec span run = function
          | r :: rest when single r <> None -> span (Option.get (single r) :: run) rest
          | rest -> (List.rev run, rest)
        in
        let run, rest = span [] l in
        let lit =
          match k with
          | `Str when List.for_all (function Num c -> Z.fits_int c && is_char (Z.to_int c) | _ -> false) run ->
              quote (str_of_array (Array.of_list (List.map (function Num c -> Z.to_int c | _ -> 0) run)))
          | `Str -> String.concat " . " (List.map (fun x -> "char(" ^ to_string x ^ ")") run)
          | `List -> "[" ^ String.concat " " (List.map to_string run) ^ "]"
        in
        go (lit :: acc) rest
    | r :: rest -> go (one r :: acc) rest
  and one = function
    | RAtom s -> ( match k with `Str -> "char(in(" ^ set_name s ^ "))" | `List -> "[in(" ^ set_name s ^ ")]")
    | RRep (r, lo, hi) ->
        let inner = rx_string k r in
        let simple = match parts r with [ (RAtom _ | RIn _) ] -> true | ps -> List.for_all (fun r -> single r <> None) ps in
        "many("
        ^ (if simple then inner else "(" ^ inner ^ ")")
        ^ (if Z.equal hi rep_max then (if Z.equal lo Z.zero then "" else " " ^ Z.to_string lo)
           else " " ^ Z.to_string lo ^ " " ^ Z.to_string hi)
        ^ ")"
    | RIn (s, _) -> "in(" ^ to_string s ^ ")"
    | REps -> ( match k with `Str -> "\"\"" | `List -> "[]")
    | RNone -> "in({})"
    | RAlt (a, b) -> "in(^(" ^ rx_string k a ^ ") . ^(" ^ rx_string k b ^ "))"
    | RCat _ as r -> rx_string k r
  in
  match parts r with
  | [ REps ] -> one REps
  | ps -> String.concat " . " (go [] ps)
