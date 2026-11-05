(* Seeded permutations (doc/two.md §8): swap-or-not for large domains,
   Fisher-Yates for lists. Keys are 256 bits (Key). *)

(* A number below n drawn from the key, with 64 bits to spare so the
   remainder is close to uniform. *)
let rand_below key r n =
  let need = Z.numbits n + 64 in
  let rec bits acc got i =
    if got >= need then acc
    else bits (Z.logor (Z.shift_left acc 256) (Key.to_z (Key.child key r i))) (got + 256) (i + 1)
  in
  Z.erem (bits Z.zero 0 0) n

(* The rounds of one permutation: each has a partner offset K below n and
   a 128-bit SipHash key for its coins, all drawn from the 256-bit key with
   BLAKE2s. *)
type rounds = { ks : Z.t array; ka : int64 array; kb : int64 array; keys : Key.t array }

let cache : (Key.t * Z.t, rounds) Hashtbl.t = Hashtbl.create 64

let rounds_of key n =
  match Hashtbl.find_opt cache (key, n) with
  | Some r -> r
  | None ->
      let count = (6 * Z.numbits n) + 6 in
      let keys = Array.init count (fun r -> Key.child key 1000 r) in
      let word k o = String.get_int64_le (Key.digest k) o in
      let r =
        { ks = Array.init count (fun r -> rand_below key r n); ka = Array.map (fun k -> word k 0) keys; kb = Array.map (fun k -> word k 8) keys; keys }
      in
      if Hashtbl.length cache > 4096 then Hashtbl.reset cache;
      Hashtbl.add cache (key, n) r;
      r

(* The coin of round r for the pair whose larger member is hi: one bit of
   SipHash-2-4, keyed with the round's 128 bits, of hi. A pseudorandom
   function, as swap-or-not's proof asks of its round function. *)
let coin rs r hi =
  let msg = if Z.numbits hi <= 62 then (let v = Z.to_int hi in String.init 8 (fun i -> Char.chr ((v lsr (8 * i)) land 0xFF))) else Z.to_bits hi in
  Int64.logand (Key.siphash24 rs.ka.(r) rs.kb.(r) msg) 1L = 1L

(* A keyed bijection on 0 .. n-1 (Hoang, Morris & Rogaway 2012). *)
let permute key n x =
  if Z.leq n Z.one then x
  else
    let rs = rounds_of key n in
    let x = ref x in
    for r = 0 to Array.length rs.ks - 1 do
      let x' = Z.erem (Z.sub rs.ks.(r) !x) n in
      let hi = Z.max !x x' in
      if coin rs r hi then x := x'
    done;
    !x

let shuffle key l =
  match l with
  | [] | [ _ ] -> l
  | _ ->
  let a = Array.of_list l in
  let st = Random.State.make (Key.to_ints key) in
  for i = Array.length a - 1 downto 1 do
    let j = Random.State.int st (i + 1) in
    let t = a.(i) in
    a.(i) <- a.(j);
    a.(j) <- t
  done;
  Array.to_list a
