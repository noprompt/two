(* Seeded permutations (doc/two.md §8): swap-or-not for large domains,
   Fisher-Yates for lists. *)

let rand_below key r n =
  let bits = Z.numbits n + 32 in
  let rec build acc got i =
    if got >= bits then acc
    else
      let h = Hashtbl.hash (key, r, i) land 0x3FFFFFFF in
      build (Z.logor (Z.shift_left acc 30) (Z.of_int h)) (got + 30) (i + 1)
  in
  Z.erem (build Z.zero 0 0) n

(* A keyed bijection on 0 .. n-1 (Hoang, Morris & Rogaway 2012). *)
let permute key n x =
  if Z.leq n Z.one then x
  else
    let rounds = (6 * Z.numbits n) + 6 in
    let x = ref x in
    for r = 1 to rounds do
      let k = rand_below key r n in
      let x' = Z.erem (Z.sub k !x) n in
      let hi = Z.max !x x' in
      if Hashtbl.hash (key, r, Z.to_string hi) land 1 = 1 then x := x'
    done;
    !x

let shuffle key l =
  match l with
  | [] | [ _ ] -> l
  | _ ->
  let a = Array.of_list l in
  let st = Random.State.make [| key; 0x7477 |] in
  for i = Array.length a - 1 downto 1 do
    let j = Random.State.int st (i + 1) in
    let t = a.(i) in
    a.(i) <- a.(j);
    a.(j) <- t
  done;
  Array.to_list a
