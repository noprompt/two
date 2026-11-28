(* Keys for seeded choices (doc/two.md §7.3).

   A key is 32 bytes. The run's key is a hash of the whole seed, and every
   choice point's key is a hash of its parent's key and its address, so no
   part of the seed is lost on the way down: a run can have up to 2^256
   different orders, however long the seed. The hash is BLAKE2s-256
   (RFC 7693). *)



(* ---- BLAKE2s-256 ---- *)

let iv =
  [| 0x6A09E667; 0xBB67AE85; 0x3C6EF372; 0xA54FF53A; 0x510E527F; 0x9B05688C; 0x1F83D9AB; 0x5BE0CD19 |]

let sigma =
  [|
    [| 0; 1; 2; 3; 4; 5; 6; 7; 8; 9; 10; 11; 12; 13; 14; 15 |];
    [| 14; 10; 4; 8; 9; 15; 13; 6; 1; 12; 0; 2; 11; 7; 5; 3 |];
    [| 11; 8; 12; 0; 5; 2; 15; 13; 10; 14; 3; 6; 7; 1; 9; 4 |];
    [| 7; 9; 3; 1; 13; 12; 11; 14; 2; 6; 5; 10; 4; 0; 15; 8 |];
    [| 9; 0; 5; 7; 2; 4; 10; 15; 14; 1; 11; 12; 6; 8; 3; 13 |];
    [| 2; 12; 6; 10; 0; 11; 8; 3; 4; 13; 7; 5; 15; 14; 1; 9 |];
    [| 12; 5; 1; 15; 14; 13; 4; 10; 0; 7; 6; 3; 9; 2; 8; 11 |];
    [| 13; 11; 7; 14; 12; 1; 3; 9; 5; 0; 15; 4; 8; 6; 2; 10 |];
    [| 6; 15; 14; 9; 11; 3; 0; 8; 12; 2; 13; 7; 1; 4; 10; 5 |];
    [| 10; 2; 8; 4; 7; 6; 1; 5; 15; 11; 9; 14; 3; 12; 13; 0 |];
  |]

let mask = 0xFFFFFFFF
let rotr x n = ((x lsr n) lor (x lsl (32 - n))) land mask

let blake2s (msg : string) : string =
  let h = Array.copy iv in
  h.(0) <- h.(0) lxor 0x01010020;
  let len = String.length msg in
  let blocks = if len = 0 then 1 else (len + 63) / 64 in
  let m = Array.make 16 0 and v = Array.make 16 0 in
  for b = 0 to blocks - 1 do
    let last = b = blocks - 1 in
    for i = 0 to 15 do
      let w = ref 0 in
      for j = 3 downto 0 do
        let p = (b * 64) + (i * 4) + j in
        w := (!w lsl 8) lor (if p < len then Char.code msg.[p] else 0)
      done;
      m.(i) <- !w
    done;
    let t = if last then len else (b + 1) * 64 in
    Array.blit h 0 v 0 8;
    Array.blit iv 0 v 8 8;
    v.(12) <- v.(12) lxor (t land mask);
    v.(13) <- v.(13) lxor ((t lsr 32) land mask);
    if last then v.(14) <- v.(14) lxor mask;
    let g a b c d x y =
      v.(a) <- (v.(a) + v.(b) + x) land mask;
      v.(d) <- rotr (v.(d) lxor v.(a)) 16;
      v.(c) <- (v.(c) + v.(d)) land mask;
      v.(b) <- rotr (v.(b) lxor v.(c)) 12;
      v.(a) <- (v.(a) + v.(b) + y) land mask;
      v.(d) <- rotr (v.(d) lxor v.(a)) 8;
      v.(c) <- (v.(c) + v.(d)) land mask;
      v.(b) <- rotr (v.(b) lxor v.(c)) 7
    in
    for r = 0 to 9 do
      let s = sigma.(r) in
      g 0 4 8 12 m.(s.(0)) m.(s.(1));
      g 1 5 9 13 m.(s.(2)) m.(s.(3));
      g 2 6 10 14 m.(s.(4)) m.(s.(5));
      g 3 7 11 15 m.(s.(6)) m.(s.(7));
      g 0 5 10 15 m.(s.(8)) m.(s.(9));
      g 1 6 11 12 m.(s.(10)) m.(s.(11));
      g 2 7 8 13 m.(s.(12)) m.(s.(13));
      g 3 4 9 14 m.(s.(14)) m.(s.(15))
    done;
    for i = 0 to 7 do
      h.(i) <- h.(i) lxor v.(i) lxor v.(i + 8)
    done
  done;
  String.init 32 (fun i -> Char.chr ((h.(i / 4) lsr (8 * (i mod 4))) land 0xFF))

let hex s = String.concat "" (List.init (String.length s) (fun i -> Printf.sprintf "%02x" (Char.code s.[i])))

(* ---- keys ----

   A key is 256 bits of state. Deriving a child key happens at every step,
   so it must be cheap, and it must not lose bits: two different parents
   must give two different children for the same address. Absorbing the
   address with SipHash's round function, which is a bijection on 256 bits,
   does both. BLAKE2s is used only where randomness is drawn from a key. *)

type t = { v0 : int64; v1 : int64; v2 : int64; v3 : int64 }

let rotl x n = Int64.logor (Int64.shift_left x n) (Int64.shift_right_logical x (64 - n))

let sipround k =
  let open Int64 in
  let v0 = add k.v0 k.v1 and v2 = add k.v2 k.v3 in
  let v1 = logxor (rotl k.v1 13) v0 and v3 = logxor (rotl k.v3 16) v2 in
  let v0 = rotl v0 32 in
  let v2 = add v2 v1 and v0 = add v0 v3 in
  let v1 = logxor (rotl v1 17) v2 and v3 = logxor (rotl v3 21) v0 in
  { v0; v1; v2 = rotl v2 32; v3 }

let absorb k m =
  let k = { k with v3 = Int64.logxor k.v3 m } in
  let k = sipround (sipround k) in
  { k with v0 = Int64.logxor k.v0 m }

let bytes k =
  let b = Bytes.create 32 in
  Bytes.set_int64_le b 0 k.v0;
  Bytes.set_int64_le b 8 k.v1;
  Bytes.set_int64_le b 16 k.v2;
  Bytes.set_int64_le b 24 k.v3;
  Bytes.to_string b

let of_digest d =
  { v0 = String.get_int64_le d 0; v1 = String.get_int64_le d 8; v2 = String.get_int64_le d 16; v3 = String.get_int64_le d 24 }

(* The key of a run: the whole seed, of any length, counts. *)
let of_seed (seed : string) : t = of_digest (blake2s ("two seed\x00" ^ seed))

(* A child choice point's key, from its parent's key and its address. *)
let child (k : t) (tag : int) (j : int) : t = absorb (absorb k (Int64.of_int tag)) (Int64.of_int j)

(* Randomness drawn from a key goes through BLAKE2s. *)
let digest (k : t) = blake2s (bytes k)

let child_s (k : t) (s : string) : t = of_digest (blake2s (bytes k ^ "\x01" ^ s))

(* One bit of the key, for a two-way choice. *)
let bit (k : t) = Char.code (digest k).[0] land 1 = 1

(* The key as a number, for drawing below n. *)
let to_z (k : t) = Z.of_bits (digest k)

(* The key as integers, to seed a generator. *)
let to_ints (k : t) =
  let d = digest k in
  Array.init 8 (fun i -> Char.code d.[4 * i] lor (Char.code d.[(4 * i) + 1] lsl 8) lor (Char.code d.[(4 * i) + 2] lsl 16) lor (Char.code d.[(4 * i) + 3] lsl 24))

(* ---- SipHash-2-4 (Aumasson & Bernstein 2012) ----

   A pseudorandom function on short messages with a 128-bit key: the coin
   of each swap-or-not round (Prp). *)

let siphash24 (k0 : int64) (k1 : int64) (msg : string) : int64 =
  let open Int64 in
  let v0 = ref (logxor k0 0x736f6d6570736575L) and v1 = ref (logxor k1 0x646f72616e646f6dL) in
  let v2 = ref (logxor k0 0x6c7967656e657261L) and v3 = ref (logxor k1 0x7465646279746573L) in
  let round () =
    v0 := add !v0 !v1; v1 := rotl !v1 13; v1 := logxor !v1 !v0; v0 := rotl !v0 32;
    v2 := add !v2 !v3; v3 := rotl !v3 16; v3 := logxor !v3 !v2;
    v0 := add !v0 !v3; v3 := rotl !v3 21; v3 := logxor !v3 !v0;
    v2 := add !v2 !v1; v1 := rotl !v1 17; v1 := logxor !v1 !v2; v2 := rotl !v2 32
  in
  let compress m = v3 := logxor !v3 m; round (); round (); v0 := logxor !v0 m in
  let len = String.length msg in
  let full = len / 8 in
  for i = 0 to full - 1 do
    compress (String.get_int64_le msg (8 * i))
  done;
  (* the last block: the remaining bytes, and the length in the top byte *)
  let b = ref (shift_left (of_int (len land 0xff)) 56) in
  for j = 0 to (len mod 8) - 1 do
    b := logor !b (shift_left (of_int (Char.code msg.[(8 * full) + j])) (8 * j))
  done;
  compress !b;
  v2 := logxor !v2 0xffL;
  round (); round (); round (); round ();
  logxor (logxor !v0 !v1) (logxor !v2 !v3)
