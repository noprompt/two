(* Floats (doc/two.md §2). A float object is a value: a double, with one NaN.
   A format (^f8, ^f16, ^f32, ^f64, …) is the set of values that many bits
   can hold; every format's values are doubles, so one representation
   serves them all. Arithmetic in a format is exact arithmetic on rationals
   followed by rounding to nearest, ties to even, so it is what IEEE 754
   specifies for that format. Equality is by bits and the order is
   totalOrder: -inf < … < -0 < +0 < … < +inf < NaN. *)

type fmt = {
  name : string;
  p : int;          (* precision: mantissa bits plus the implicit one *)
  emin : int;       (* exponent of the smallest normal number *)
  emax : int;       (* exponent of the largest finite number *)
  max : float;      (* the largest finite number *)
  has_inf : bool;   (* without infinities, overflow saturates at max *)
  bits : int;
}

let f64 = { name = "f64"; p = 53; emin = -1022; emax = 1023; max = max_float; has_inf = true; bits = 64 }
let f32 = { name = "f32"; p = 24; emin = -126; emax = 127; max = ldexp (2. -. ldexp 1. (-23)) 127; has_inf = true; bits = 32 }
let f16 = { name = "f16"; p = 11; emin = -14; emax = 15; max = 65504.; has_inf = true; bits = 16 }

(* The two 8-bit formats of "FP8 Formats for Deep Learning" (Micikevicius
   et al. 2022). E5M2 follows IEEE conventions. E4M3 has no infinities:
   its top exponent holds ordinary numbers, up to 448. *)
let e5m2 = { name = "f8e5m2"; p = 3; emin = -14; emax = 15; max = 57344.; has_inf = true; bits = 8 }
let e4m3 = { name = "f8"; p = 4; emin = -6; emax = 8; max = 448.; has_inf = false; bits = 8 }

let formats = [ ("f8", e4m3); ("f8e4m3", e4m3); ("f8e5m2", e5m2); ("f16", f16); ("f32", f32); ("f64", f64) ]
let find name = List.assoc_opt name formats

let canon x = if x <> x then nan else x
let is_nan x = x <> x
let finite x = Float.is_finite x
let negative x = Int64.compare (Int64.bits_of_float x) 0L < 0

(* totalOrder *)
let key x =
  let b = Int64.bits_of_float (canon x) in
  if Int64.compare b 0L < 0 then Int64.logxor b Int64.max_int else b

let compare a b = Int64.compare (key a) (key b)
let equal a b = compare a b = 0

let pow2 k = if k >= 0 then Q.of_bigint (Z.shift_left Z.one k) else Q.make Z.one (Z.shift_left Z.one (-k))

(* The value of the format nearest to a rational (ties to even). *)
let round fmt q =
  if Q.sign q = 0 then 0.0
  else
    let neg = Q.sign q < 0 in
    let a = Q.abs q in
    let e0 = Z.numbits (Q.num a) - Z.numbits (Q.den a) in
    let e = if Q.lt a (pow2 e0) then e0 - 1 else e0 in
    let qexp = Stdlib.max e fmt.emin - (fmt.p - 1) in
    let k = Q.div a (pow2 qexp) in
    let fl = Z.fdiv (Q.num k) (Q.den k) in
    let c = Q.compare (Q.sub k (Q.of_bigint fl)) (Q.make Z.one (Z.of_int 2)) in
    let ki = if c > 0 || (c = 0 && Z.is_odd fl) then Z.succ fl else fl in
    let r = ldexp (Z.to_float ki) qexp in
    let r = if r > fmt.max then if fmt.has_inf then infinity else fmt.max else r in
    if neg then -.r else r

let representable fmt x =
  if is_nan x then true
  else if not (finite x) then fmt.has_inf
  else x = 0.0 || round fmt (Q.of_float x) = x

(* x rounded into the format. *)
let fit fmt x =
  if is_nan x then nan
  else if not (finite x) then if fmt.has_inf then x else if x > 0. then fmt.max else -.fmt.max
  else if x = 0.0 || fmt == f64 then x
  else round fmt (Q.of_float x)

let add fmt a b =
  if not (finite a && finite b) then fit fmt (canon (a +. b))
  else if fmt == f64 then a +. b
  else
    let s = Q.add (Q.of_float a) (Q.of_float b) in
    if Q.sign s = 0 then a +. b (* the sign of an exact zero *) else round fmt s

let mul fmt a b =
  if not (finite a && finite b) then fit fmt (canon (a *. b))
  else if fmt == f64 then a *. b
  else
    let s = Q.mul (Q.of_float a) (Q.of_float b) in
    if Q.sign s = 0 then a *. b else round fmt s

(* If the leading digit is at 10^d, the magnitude is in [10^d, 10^(d+1)).
   The upper cutoff is beyond the overflow midpoint (or saturation limit).
   Below the lower cutoff, even 10^(d+1) is below half a subnormal unit. *)
let decimal_cutoffs fmt =
  if fmt == f64 then (-324, 309)
  else if fmt == f32 then (-46, 39)
  else if fmt == f16 then (-8, 5)
  else if fmt == e5m2 then (-6, 5)
  else (-4, 3)

let decimal_exponent text =
  let len = String.length text in
  let start = if len > 0 && (text.[0] = '+' || text.[0] = '-') then 1 else 0 in
  if start = len then raise (Invalid_argument "decimal exponent");
  let magnitude = ref 0L in
  for i = start to len - 1 do
    let digit = Char.code text.[i] - Char.code '0' in
    if digit < 0 || digit > 9 then raise (Invalid_argument "decimal exponent");
    let digit = Int64.of_int digit in
    magnitude :=
      if !magnitude > Int64.div (Int64.sub Int64.max_int digit) 10L then Int64.max_int
      else Int64.add (Int64.mul !magnitude 10L) digit
  done;
  if text.[0] = '-' then Int64.neg !magnitude else !magnitude

(* A literal: decimal digits (rounded exactly), a hexadecimal float, inf, -inf or nan. *)
let of_literal fmt text =
  match text with
  | "inf" -> if fmt.has_inf then Some infinity else None
  | "-inf" -> if fmt.has_inf then Some neg_infinity else None
  | "nan" -> Some nan
  | _ -> (
      let neg = String.length text > 0 && text.[0] = '-' in
      let body = if neg then String.sub text 1 (String.length text - 1) else text in
      if String.length body > 1 && body.[0] = '0' && (body.[1] = 'x' || body.[1] = 'X') then
        match float_of_string_opt text with Some x -> Some (fit fmt x) | None -> None
      else
        let mant, exp =
          match String.index_opt (String.lowercase_ascii body) 'e' with
          | Some i -> (String.sub body 0 i, decimal_exponent (String.sub body (i + 1) (String.length body - i - 1)))
          | None -> (body, 0L)
        in
        let whole, frac =
          match String.index_opt mant '.' with
          | Some i -> (String.sub mant 0 i, String.sub mant (i + 1) (String.length mant - i - 1))
          | None -> (mant, "")
        in
        let digits = Z.of_string (if whole ^ frac = "" then "0" else whole ^ frac) in
        let r =
          if Z.equal digits Z.zero then 0.0
          else
            let significant_length = String.length (Z.to_string (Z.abs digits)) in
            (* The exponent may have saturated at Int64.max_int. The
               mantissa offset fits in an OCaml int, so add in Z. *)
            let d = Z.add (Z.of_int64 exp) (Z.of_int (significant_length - String.length frac - 1)) in
            let lower, upper = decimal_cutoffs fmt in
            if Z.geq d (Z.of_int upper) then
              let overflow = if fmt.has_inf then infinity else fmt.max in
              if Z.sign digits < 0 then -.overflow else overflow
            else if Z.lt d (Z.of_int lower) then
              if Z.sign digits < 0 then -0.0 else 0.0
            else
              let e10 = Z.to_int d - (significant_length - 1) in
              let ten k = Q.of_bigint (Z.pow (Z.of_int 10) k) in
              let q = if e10 >= 0 then Q.mul (Q.of_bigint digits) (ten e10) else Q.div (Q.of_bigint digits) (ten (-e10)) in
              round fmt q
        in
        Some (if neg then -.r else r))

(* The shortest decimal text that reads back as the same double. *)
let to_string x =
  if is_nan x then "nan"
  else if x = infinity then "inf"
  else if x = neg_infinity then "-inf"
  else
    let s =
      let rec go = function
        | [] -> Printf.sprintf "%.17g" x
        | p :: rest -> let s = Printf.sprintf "%.*g" p x in if float_of_string s = x then s else go rest
      in
      go [ 1; 2; 3; 4; 5; 6; 7; 8; 9; 10; 11; 12; 13; 14; 15; 16 ]
    in
    if String.contains s '.' || String.contains s 'e' || String.contains s 'n' then s else s ^ ".0"

(* ---- the values of a format in order, by index ----

   Finite values and infinities have an index in totalOrder: 0, 1, 2, … for
   +0 upwards, and -1, -2, … for -0 downwards. Matching uses it to find, by
   binary search, the run of values a monotone computation maps to a
   target. *)

let half fmt = Z.shift_left Z.one (fmt.p - 1)

let ord fmt a =
  if a = 0.0 then Z.zero
  else
    let _, e = frexp a in
    let e1 = e - 1 in
    if e1 < fmt.emin then Z.of_float (ldexp a (-(fmt.emin - (fmt.p - 1))))
    else Z.add (Z.mul (Z.of_int (e1 - fmt.emin + 1)) (half fmt)) (Z.sub (Z.of_float (ldexp a (-(e1 - (fmt.p - 1))))) (half fmt))

let unord fmt k =
  let h = half fmt in
  let block = Z.to_int (Z.div k h) and mant = Z.rem k h in
  if block = 0 then ldexp (Z.to_float mant) (fmt.emin - (fmt.p - 1))
  else ldexp (Z.to_float (Z.add h mant)) (block - 1 + fmt.emin - (fmt.p - 1))

(* the index of the largest finite value *)
let top fmt = ord fmt fmt.max

let index fmt x = if negative x then Z.pred (Z.neg (ord fmt (-.x))) else ord fmt x
let value fmt i = if Z.sign i < 0 then -.unord fmt (Z.pred (Z.neg i)) else unord fmt i

(* The ordered domain also includes infinities (where supported) and NaN. *)
let domain_lo fmt = Z.sub (Z.neg (top fmt)) (Z.of_int (if fmt.has_inf then 2 else 1))
let domain_hi fmt = Z.add (top fmt) (Z.of_int (if fmt.has_inf then 2 else 1))
let domain_index fmt x =
  if is_nan x then domain_hi fmt
  else if x = neg_infinity then domain_lo fmt
  else if x = infinity then Z.pred (domain_hi fmt)
  else index fmt x

let domain_value fmt i =
  if Z.equal i (domain_hi fmt) then nan
  else if fmt.has_inf && Z.equal i (domain_lo fmt) then neg_infinity
  else if fmt.has_inf && Z.equal i (Z.pred (domain_hi fmt)) then infinity
  else value fmt i

(* The finite values u of the format with f u = v, for f monotone over
   them (in either direction): an inclusive range of indexes, if any. *)
let solve fmt (f : float -> float) v =
  let t = top fmt in
  let lo = Z.pred (Z.neg t) and hi = t in
  let dec = compare (f (value fmt lo)) (f (value fmt hi)) > 0 in
  let g j = f (value fmt (if dec then Z.pred (Z.neg j) else j)) in
  (* the first j in [lo, hi + 1] with pred j *)
  let first pred =
    let a = ref lo and b = ref (Z.succ hi) in
    while Z.lt !a !b do
      let mid = Z.fdiv (Z.add !a !b) (Z.of_int 2) in
      if pred mid then b := mid else a := Z.succ mid
    done;
    !a
  in
  let a = first (fun j -> compare (g j) v >= 0) in
  let b = Z.pred (first (fun j -> compare (g j) v > 0)) in
  if Z.gt a b then None
  else if dec then Some (Z.pred (Z.neg b), Z.pred (Z.neg a))
  else Some (a, b)

(* Every value of a small format, in order. *)
let all_values fmt =
  let t = top fmt in
  let rec up i acc = if Z.gt i t then acc else up (Z.succ i) (value fmt i :: acc) in
  let finite = List.rev (up (Z.pred (Z.neg t)) []) in
  (if fmt.has_inf then [ neg_infinity ] else []) @ finite @ (if fmt.has_inf then [ infinity ] else []) @ [ nan ]
