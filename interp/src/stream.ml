(* Lazy answer streams with fair interleaving (miniKanren style). [Delay]
   marks a suspension, so a branch that recurses forever cannot starve the
   others: |, sequencing and exe all interleave through it. *)

type 'a t = Nil | Cons of 'a * 'a t Lazy.t | Delay of 'a t Lazy.t

let single x = Cons (x, lazy Nil)
let delay f = Delay (lazy (f ()))

let rec mplus a b =
  match a with
  | Nil -> Lazy.force b
  | Cons (x, r) -> Cons (x, lazy (mplus (Lazy.force b) r))
  | Delay r -> Delay (lazy (mplus (Lazy.force b) r))

(* Sequencing: f receives the index of each answer, used for seeding. *)
let bind_i s f =
  let rec go j s =
    match s with
    | Nil -> Nil
    | Cons (x, r) -> mplus (f j x) (lazy (go (j + 1) (Lazy.force r)))
    | Delay r -> Delay (lazy (go j (Lazy.force r)))
  in
  go 0 s

(* Soft cut: the first stream if it has any answer, otherwise the second. *)
let rec ifte a b =
  match a with
  | Nil -> Lazy.force b
  | Cons _ -> a
  | Delay r -> Delay (lazy (ifte (Lazy.force r) b))

(* The first answer only. *)
let rec first = function
  | Nil -> Nil
  | Cons (x, _) -> Cons (x, lazy Nil)
  | Delay r -> Delay (lazy (first (Lazy.force r)))

let rec map f = function
  | Nil -> Nil
  | Cons (x, r) -> Cons (f x, lazy (map f (Lazy.force r)))
  | Delay r -> Delay (lazy (map f (Lazy.force r)))

let rec of_list = function [] -> Nil | x :: xs -> Cons (x, lazy (of_list xs))

let rec of_seq sq =
  match sq () with
  | Seq.Nil -> Nil
  | Seq.Cons (x, r) -> Cons (x, lazy (of_seq r))

(* Call [f] on each answer, up to [limit] answers (None: all). *)
let iter ?limit f s =
  let rec go n s =
    if limit = Some n then ()
    else
      match s with
      | Nil -> ()
      | Cons (x, r) -> f x; go (n + 1) (Lazy.force r)
      | Delay r -> go n (Lazy.force r)
  in
  go 0 s
