(ns two.logic
  (:require [clojure.core :as clj])
  (:refer-clojure :exclude [comp for some test]))

(defprotocol ILogic
  :extend-via-metadata true
  ;; True/In
  (pass [ilogic state])
  ;; False/Not In
  (fail [ilogic state])
  ;; And/All/Intersection
  (^{:style/indent 1}
   each [ilogic f])
  ;; Or/Some/Union
  (some [ilogic that])
  ;; Pick/Cut
  (pick [ilogic that])
  ;; Not/Complement
  (^{:style/indent 1}
   comp [ilogic f])
  ;; Exists
  (^{:style/indent 1}
   scan [ilogic f xs])
  ;; Sentinel
  (none [ilogic])
  
  (^{:style/indent 1}
   fmap [this f]))

(defmacro for [bindings expr]
  {:pre (<= 2 (count bindings))}
  (let [[x y & bindings] bindings
        expr (if (seq bindings)
               `(for ~bindings ~expr)
               expr)]
    (case x
      :let `(let ~y ~expr)
      ;; else
      `(each (fn [~x] ~expr) ~y))))

(defn test
  {:style/indent 1}
  [ilogic pred]
  (each ilogic
    (fn [x]
      (if (pred x)
        (pass ilogic x)
        (fail ilogic x)))))

(defrecord DFSLogic [states]
  clojure.lang.IDeref
  (deref [this]
    states)

  ILogic
  (pass [this state]
    (DFSLogic. (list state)))

  (fail [this state]
    (DFSLogic. ()))

  (each [this f]
    (DFSLogic. (mapcat (clj/comp deref f) states)))

  (some [this that]
    (DFSLogic. (concat states (deref that))))
  
  (pick [this that]
    (if (seq states) this that))
  
  (comp [this f])
  
  (scan [this f xs]
    (reduce some (DFSLogic. ()) (map (fn [x] (f this x)) xs)))

  (none [this]
    (reify))
  
  (fmap [this f]
    (DFSLogic. (map f states))))

(defn make-dfs [state]
  (DFSLogic. (list state)))


(prefer-method clojure.pprint/simple-dispatch clojure.lang.IPersistentMap clojure.lang.IDeref)
