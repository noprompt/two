(ns two.symmetry
  (:refer-clojure :exclude [concat])
  (:require [two.algorithms]
            [clojure.core :as clj]))

(defprotocol ISymmetricAppend
  (append [x y])
  (coappend [x]))

(defprotocol ISymmetricConcat
  (concat [x y])
  (coconcat [x]))

(defprotocol ISymmetricInsert
  (insert [x y])
  (coinsert [x]))

(defn iappend? [x]
  (satisfies? ISymmetricAppend x))

(defn iconcat? [x]
  (satisfies? ISymmetricConcat x))

(defn iconcat? [x]
  (satisfies? ISymmetricInsert x))

(extend-type clojure.lang.IPersistentVector
  ISymmetricAppend
  (append [x y]
    (conj x y))

  (coappend [x]
    (list [(pop x) (peek x)]))

  ISymmetricConcat
  (concat [x y]
    (into x y))

  (coconcat [x]
    (two.algorithms/vector-partitions 2 x))

  ISymmetricInsert
  (insert [x y]
    (into [y] x))

  (coinsert [x]
    (if (zero? (count x))
      ()
      (list [(subvec x 1) (nth x 0)]))))

(extend-type clojure.lang.IPersistentSet
  ISymmetricAppend
  (append [x y]
    (conj x y))

  (coappend [x]
    (map (fn [e] [(disj x e) e]) x))

  ISymmetricConcat
  (concat [x y]
    (into x y))

  (coconcat [x]
    (two.algorithms/set-partitions 2 x))

  ISymmetricInsert
  (insert [x y]
    (conj x y))

  (coinsert [x]
    (map (fn [e] [(disj x e) e]) x)))

(extend-type clojure.lang.IPersistentMap
  ISymmetricAppend
  (append [x y]
    (conj x y))

  (coappend [x]
    (map (fn [e] [(dissoc x (key e)) e]) x))

  ISymmetricConcat
  (concat [x y]
    (into x y))

  (coconcat [x]
    (two.algorithms/set-partitions 2 x))

  ISymmetricInsert
  (insert [x y]
    (conj x y))

  (coinsert [x]
    (map (fn [e] [(dissoc x (key e)) e]) x)))

(extend-type clojure.lang.ISeq
  ISymmetricAppend
  (append [x y]
    (concat x (list y)))

  (coappend [x]
    (if (seq x)
      (list [(or (butlast x) ()) (last x)])
      ()))

  ISymmetricConcat
  (concat [x y]
    (clojure.core/concat x y))

  (coconcat [x]
    (two.algorithms/seq-partitions 2 x))

  ISymmetricInsert
  (insert [x y]
    (cons y x))

  (coinsert [x]
    (if (seq x)
      (list [(rest x) (nth x 0)])
      x)))

(extend-type String
  ISymmetricAppend
  (append [x y]
    (str x y))

  (coappend [x]
    (let [l (count x)]
      (if (zero? l)
        (list [x x])
        (list [(subs x 0 (dec l)) (subs x (dec l))]))))

  ISymmetricConcat
  (concat [x y]
    (str x y))

  (coconcat [x]
    (two.algorithms/string-partitions x 2))

  ISymmetricInsert
  (insert [x y]
    (str x y))

  (coinsert [x]
    (if (zero? (count x))
      (list [x x])
      (list [(subs x 1) (subs x 0 1)]))))


(defn bounded-cosum
  {:private true}
  [A B i]
  (keep (fn [j]
          [j (- i j)])
        (range (max A (- i B))
               (inc (min B (- i A))))))

(defn nat-cosum
  [i]
  (if (nat-int? i)
    (two.algorithms/integer-partitions 2 i)
    ()))

(defn nat-cosum-x
  [x y]
  (let [z (- y x)]
    (if (nat-int? z)
      (list [z])
      ())))

(defn cosum-x
  [x y]
  (list [(- x y)]))

(extend-protocol ISymmetricConcat
  java.lang.Long
  (concat [x y]
    (+ x y))

  (coconcat [x]
    (bounded-cosum Long/MIN_VALUE Long/MAX_VALUE x))

  java.lang.Integer
  (concat [x y]
    (+ x y))

  (coconcat [x]
    (bounded-cosum Integer/MIN_VALUE Integer/MAX_VALUE x))

  java.lang.Short
  (concat [x y]
    (+ x y))

  (coconcat [x]
    (bounded-cosum Short/MIN_VALUE Short/MAX_VALUE x))

  java.lang.Byte
  (concat [x y]
    (+ x y))

  (coconcat [x]
    (bounded-cosum Byte/MIN_VALUE Byte/MAX_VALUE x)))
