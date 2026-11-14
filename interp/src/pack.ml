(* Binary encodings as two-way patterns (doc/two.md §2): u32le(p), utf8(p),
   f64le(p) and the rest. Each maps a value to bytes and back; get encodes
   and set decodes. *)

type kind = Int of bool * int * bool (* signed, bytes, little-endian *) | Flt of int * bool (* bytes, little-endian *) | Text of string

let table =
  let ints =
    List.concat_map
      (fun (signed, c) ->
        (c ^ "8", Int (signed, 1, true))
        :: List.concat_map
             (fun n -> [ (Printf.sprintf "%s%dle" c (8 * n), Int (signed, n, true)); (Printf.sprintf "%s%dbe" c (8 * n), Int (signed, n, false)) ])
             [ 2; 4; 8 ])
      [ (false, "u"); (true, "i") ]
  in
  ints
  @ [ ("f32le", Flt (4, true)); ("f32be", Flt (4, false)); ("f64le", Flt (8, true)); ("f64be", Flt (8, false)) ]
  @ List.map (fun n -> (n, Text n)) [ "utf8"; "latin1"; "utf16le"; "utf16be" ]

let find name = List.assoc_opt name table

(* The number of bytes, for the fixed-size encodings. *)
let size name = match find name with Some (Int (_, n, _)) | Some (Flt (n, _)) -> Some n | _ -> None

let put_uint n little z =
  String.init n (fun i ->
      let k = if little then i else n - 1 - i in
      Char.chr (Z.to_int (Z.logand (Z.shift_right z (8 * k)) (Z.of_int 255))))

let get_uint little s =
  let n = String.length s in
  let z = ref Z.zero in
  for i = 0 to n - 1 do
    let k = if little then n - 1 - i else i in
    z := Z.add (Z.shift_left !z 8) (Z.of_int (Char.code s.[k]))
  done;
  !z

let utf16 little cs =
  let b = Buffer.create (2 * Array.length cs) in
  let unit u = Buffer.add_string b (put_uint 2 little (Z.of_int u)) in
  Array.iter
    (fun c ->
      if c < 0x10000 then unit c
      else (
        let c' = c - 0x10000 in
        unit (0xD800 lor (c' lsr 10));
        unit (0xDC00 lor (c' land 0x3FF))))
    cs;
  Buffer.contents b

let un_utf16 little s =
  let n = String.length s in
  if n mod 2 <> 0 then None
  else
    let unit i = Z.to_int (get_uint little (String.sub s i 2)) in
    let rec go i acc =
      if i >= n then Some (Array.of_list (List.rev acc))
      else
        let u = unit i in
        if u >= 0xD800 && u <= 0xDBFF then
          if i + 4 > n then None
          else
            let l = unit (i + 2) in
            if l >= 0xDC00 && l <= 0xDFFF then go (i + 4) ((0x10000 + ((u - 0xD800) lsl 10) + (l - 0xDC00)) :: acc) else None
        else if u >= 0xDC00 && u <= 0xDFFF then None
        else go (i + 2) (u :: acc)
    in
    go 0 []

let encode name (o : Obj.t) : string option =
  match (find name, o) with
  | Some (Int (signed, n, little)), Obj.Num z ->
      let bits = 8 * n in
      let lo = if signed then Z.neg (Z.shift_left Z.one (bits - 1)) else Z.zero in
      let hi = if signed then Z.pred (Z.shift_left Z.one (bits - 1)) else Z.pred (Z.shift_left Z.one bits) in
      if Z.lt z lo || Z.gt z hi then None else Some (put_uint n little (if Z.sign z < 0 then Z.add z (Z.shift_left Z.one bits) else z))
  | Some (Flt (4, little)), Obj.Float x ->
      if not (Fl.representable Fl.f32 x) then None
      else Some (put_uint 4 little (Z.logand (Z.of_int32 (Int32.bits_of_float x)) (Z.of_string "0xFFFFFFFF")))
  | Some (Flt (_, little)), Obj.Float x ->
      Some (put_uint 8 little (Z.logand (Z.of_int64 (Int64.bits_of_float (Fl.canon x))) (Z.pred (Z.shift_left Z.one 64))))
  | Some (Text "utf8"), Obj.Str v -> Some (Obj.utf8_encode v)
  | Some (Text "latin1"), Obj.Str v ->
      let cs = Obj.str_to_array v in
      if Array.exists (fun c -> c > 255) cs then None else Some (String.init (Array.length cs) (fun i -> Char.chr cs.(i)))
  | Some (Text "utf16le"), Obj.Str v -> Some (utf16 true (Obj.str_to_array v))
  | Some (Text "utf16be"), Obj.Str v -> Some (utf16 false (Obj.str_to_array v))
  | _ -> None

let decode name (s : string) : Obj.t option =
  let str a = Some (Obj.Str (Obj.str_of_array a)) in
  match find name with
  | Some (Int (signed, n, little)) when String.length s = n ->
      let z = get_uint little s in
      let bits = 8 * n in
      Some (Obj.Num (if signed && Z.testbit z (bits - 1) then Z.sub z (Z.shift_left Z.one bits) else z))
  | Some (Flt (4, little)) when String.length s = 4 ->
      Some (Obj.Float (Fl.canon (Int32.float_of_bits (Z.to_int32_unsigned (get_uint little s)))))
  | Some (Flt (8, little)) when String.length s = 8 ->
      Some (Obj.Float (Fl.canon (Int64.float_of_bits (Z.to_int64_unsigned (get_uint little s)))))
  | Some (Text "utf8") -> ( match Obj.utf8_decode s with a -> str a | exception Obj.Bad_utf8 -> None)
  | Some (Text "latin1") -> str (Array.init (String.length s) (fun i -> Char.code s.[i]))
  | Some (Text "utf16le") -> Option.bind (un_utf16 true s) str
  | Some (Text "utf16be") -> Option.bind (un_utf16 false s) str
  | _ -> None
