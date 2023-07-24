(ns two.core
  (:refer-clojure :exclude [eval])
  (:require [clojure.set :as set]
            [two.logic :as logic]
            [two.state :as state]
            [two.symmetry :as symmetry]
            [two.util :as util]))

;; =====================================================================
;; Protocols
;; =====================================================================


(defprotocol ISexp
  (sexp [this]))

(defprotocol IGround
  (ground [this]))

(defprotocol IEval
  (eval [operation ilogic]))

(defprotocol IEvalGet
  (eval-get [pattern ilogic]))

(defprotocol IEvalSet
  (eval-set [pattern ilogic]))

(defprotocol IExpand
  (expand [operation]))

(defprotocol IExpandGet
  (expand-get [pattern]))

(defprotocol IExpandSet
  (expand-set [pattern]))

(defprotocol IToPattern
  (to-pattern [this]))

(defn statement? [x]
  (and (satisfies? IEval x)
       (satisfies? IExpand x)))

(defn pattern? [x]
  (and (satisfies? IEvalGet x)
       (satisfies? IEvalSet x)
       (satisfies? IExpandGet x)
       (satisfies? IExpandSet x)))

(defn eval-gets
  {:private true}
  [ilogic ps]
  (reduce
   (fn [ilogic p]
     (logic/each ilogic
       (fn [istate]
         (let [xs (state/get-object istate)]
           (logic/fmap (eval-get p ilogic)
             (fn [istate]
               (let [x (state/get-object istate)]
                 (state/set-object istate (conj xs x)))))))))
   (logic/fmap ilogic
     (fn [istate]
       (state/set-object istate [])))
   ps))

(defmacro eval-gets*
  {:arglists '([ilogic [:as patterns] [:as bindings]])
   :style/indent 3}
  ([ilogic ps]
   {:pre [(vector? ps)]}
   `(eval-gets* ~ilogic ~ps ~(vec (repeatedly (count ps) gensym))))
  ([ilogic ps bs]
   {:pre [(vector? ps) (vector? bs)]}
   `(eval-gets* ~ilogic ~ps ~bs ~bs))
  ([ilogic ps bs expr]
   {:pre [(vector? ps) (vector? bs)]}
   (if (seq ps)
     (let [[p & ps] ps
           [b & bs] bs]
       `(let [ilogic# ~ilogic]
          (logic/each (eval-get ~p ilogic#)
            (fn [istate#]
              (let [~b (state/get-object istate#)]
                (eval-gets* (logic/pass ilogic# istate#) [~@ps] [~@bs] ~expr))))))
     `(logic/fmap ~ilogic
        (fn [istate#]
          (state/set-object istate# ~expr))))))

(defn eval-sets
  {:private true}
  [ilogic xs ps]
  (reduce
   (fn [ilogic [x p]]
     (eval-set p (logic/fmap ilogic (fn [istate] (state/set-object istate x)))))
   ilogic
   (map vector xs ps)))


;; =====================================================================
;; Statements
;; =====================================================================

(defrecord O_ALL [o1 o2]
  ISexp
  (sexp [this]
    `(new O_ALL ~(sexp o1) ~(sexp o2)))

  IEval
  (eval [this ilogic]
    (eval o2 (eval o1 ilogic)))

  IExpand
  (expand [this]
    (O_ALL. (expand o1) (expand o2))))

;; Union
(defrecord O_ANY [o1 o2]
  ISexp
  (sexp [this]
    `(new O_ANY ~(sexp o1) ~(sexp o2)))

  IEval
  (eval [this ilogic]
    (logic/some (eval o1 ilogic) (eval o2 ilogic)))

  IExpand
  (expand [this]
    (O_ANY. (expand o1) (expand o2))))

;; Commmitted Choice
(defrecord O_ONE [o1 o2]
  ISexp
  (sexp [this]
    `(new O_ONE ~(sexp o1) ~(sexp o2)))

  IEval
  (eval [this ilogic]
    (logic/pick (eval o1 ilogic) (eval o2 ilogic)))

  IExpand
  (expand [this]
    (O_ONE. (expand o1) (expand o2))))

(defrecord O_EXE [w]
  ISexp
  (sexp [this]
    `(new O_EXE ~w))

  IEval
  (eval [this ilogic]
    (logic/each ilogic (fn [state] (state/execute state w))))

  IExpand
  (expand [this]
    this))

(defrecord O_DEF [w o]
  ISexp
  (sexp [this]
    `(new O_DEF ~w ~o))

  IEval
  (eval [this ilogic]
    (let [f (fn [state] (eval o (logic/pass ilogic state)))]
      (logic/fmap ilogic (fn [state] (state/define state w f)))))

  IExpand
  (expand [this]
    this))


;; Do substitution
(defrecord O_GET [p]
  ISexp
  (sexp [this]
    `(new O_GET ~(sexp p)))

  IEval
  (eval [this ilogic]
    (eval-get p ilogic))

  IExpand
  (expand [this]
    (expand-get p)))

;; Do matching
(defrecord O_SET [p]
  ISexp
  (sexp [this]
    `(new O_SET ~(sexp p)))

  IEval
  (eval [this ilogic]
    (eval-set p ilogic))

  IExpand
  (expand [this]
    (expand-set p)))

(defrecord BLOCK [o]
  ISexp
  (sexp [this]
    `(new BLOCK ~(sexp o)))

  IEval
  (eval [this ilogic]
    (logic/each ilogic
      (fn [istate]
        (let [istate (state/push-bindings istate {})]
          (logic/fmap (eval o (logic/pass ilogic istate)) state/pop-bindings)))))

  IExpand
  (expand [this]
    (BLOCK. (expand o))))

(defrecord O_NOP []
  ISexp
  (sexp [this]
    `(new O_NOP))

  IEval
  (eval [this ilogic]
    ilogic))

(defn o-nop []
  (->O_NOP))

(defn o-all
  [a & more]
  (reduce ->O_ALL a more))

(defn o-any [a b]
  (->O_ANY a b))

(defn o-one [a b]
  (->O_ONE a b))

(defn o-get [p]
  (->O_GET p))

(defn o-set [p]
  (->O_SET p))

(defn o-exe [w]
  (->O_EXE w))

(defn o-def [w o]
  (->O_DEF w o))

(defn block [o]
  (->BLOCK o))


;; =====================================================================
;; Patterns
;; =====================================================================


;; Pattern marker protocols
;; ---------------------------------------------------------------------

(defprotocol IAppendMember)
(defprotocol IConcatMember)
(defprotocol IInsertMember)
(defprotocol IMonoidMember)

;; Noop pattern
;; ---------------------------------------------------------------------

(defrecord P_NOP []
  clojure.lang.IDeref
  (deref [this]
    ())

  IGround
  (ground [this]
    false)

  IEvalGet
  (eval-get [this ilogic]
    ilogic)

  IEvalSet
  (eval-set [this ilogic]
    ilogic)

  IExpandGet
  (expand-get [this]
    (o-nop))

  IExpandSet
  (expand-set [this]
    (o-nop))

  ISexp
  (sexp [this]
    `(new P_NOP)))

(defn p-nop []
  (->P_NOP))


;; Variable pattern
;; ---------------------------------------------------------------------

(defrecord P_MUT [i]
  clojure.lang.IDeref
  (deref [this]
    ())

  IGround
  (ground [this]
    false)

  IEvalGet
  (eval-get [this ilogic]
    (let [none (logic/none ilogic)]
      (logic/each ilogic
        (fn [state]
          (let [x (state/get-variable state i none)]
            (if (identical? x none)
              (logic/fail ilogic state)
              (logic/pass ilogic (state/set-object state x))))))))

  IEvalSet
  (eval-set [this ilogic]
    (logic/each ilogic
      (fn [state]
        (let [x (state/get-object state)]
          (logic/pass ilogic (state/set-variable state i x))))))

  IExpandGet
  (expand-get [this]
    (o-get this))

  IExpandSet
  (expand-set [this]
    (o-set this))

  ISexp
  (sexp [this]
    `(new P_MUT '~i)))


(defn p-mut
  ([]
   (->P_MUT (gensym "M__")))
  ([i]
   (->P_MUT i)))

(defrecord P_VAR [i]
  clojure.lang.IDeref
  (deref [this]
    ())

  IGround
  (ground [this]
    false)

  IEvalGet
  (eval-get [this ilogic]
    (let [none (logic/none ilogic)]
      (logic/each ilogic
        (fn [state]
          (let [x (state/get-variable state i none)]
            (if (identical? x none)
              (logic/fail ilogic state)
              (logic/pass ilogic (state/set-object state x))))))))

  IEvalSet
  (eval-set [this ilogic]
    (let [none (logic/none ilogic)]
      (logic/each ilogic
        (fn [state]
          (let [x (state/get-object state)
                y (state/get-variable state i none)]
            (if (identical? y none)
              (logic/pass ilogic (state/set-variable state i x))
              (if (= x y)
                (logic/pass ilogic state)
                (logic/fail ilogic state))))))))

  IExpandGet
  (expand-get [this]
    (o-get this))

  IExpandSet
  (expand-set [this]
    (o-set this))

  ISexp
  (sexp [this]
    `(new P_VAR '~i)))

(defn p-var
  ([]
   (->P_VAR (gensym "L__")))
  ([i]
   (->P_VAR i)))


(defrecord P_AGG [i new-fn set-fn get-fn]
  clojure.lang.IDeref
  (deref [this]
    ())

  IGround
  (ground [this]
    false)

  IEvalGet
  (eval-get [this ilogic]
    (let [none (logic/none ilogic)]
      (logic/each ilogic
        (fn [state]
          (let [x (state/get-variable state i none)]
            (if (identical? x none)
              (logic/fail ilogic state)
              (get-fn x
                      (fn [result]
                        {:pre [(vector? result)]}
                        (let [[x* y] result
                              state (state/set-variable state i x*)
                              state (state/set-object state y)]
                          (logic/pass ilogic state)))
                      (fn []
                        (logic/fail ilogic state)))))))))

  IEvalSet
  (eval-set [this ilogic]
    (let [none (logic/none ilogic)]
      (logic/each ilogic
        (fn [state]
          (let [x (state/get-variable state i none)]
            (if (identical? x none)
              (new-fn (state/get-object state)
                      (fn [x*]
                        (let [state (state/set-variable state i x*)]
                          (logic/pass ilogic state)))
                      (fn []
                        (logic/fail ilogic state)))
              (set-fn x
                      (state/get-object state)
                      (fn [x*]
                        (let [state (state/set-variable state i x*)]
                          (logic/pass ilogic state)))
                      (fn []
                        (logic/fail ilogic state)))))))))

  IExpandGet
  (expand-get [this]
    (o-get this))

  IExpandSet
  (expand-set [this]
    (o-set this))

  ISexp
  (sexp [this]
    `(new P_AGG '~i ~new-fn ~set-fn ~get-fn)))

(defn p-agg
  ([new-fn set-fn get-fn]
   (->P_AGG (gensym) new-fn set-fn get-fn))
  ([i new-fn set-fn get-fn]
   {:pre [(symbol? i) (ifn? new-fn) (ifn? set-fn) (ifn? get-fn)]}
   (->P_AGG i new-fn set-fn get-fn)))

;; Pseudo patterns
;; ---------------------------------------------------------------------

(defrecord P_ANY [p1 p2]
  clojure.lang.IDeref
  (deref [this]
    (concat (deref p1) (deref p2)))

  IGround
  (ground [this]
    (and (ground p1) (ground p2)))

  IEvalGet
  (eval-get [this states]
    (eval (expand-get this) states))

  IEvalSet
  (eval-set [this states]
    (eval (expand-set this) states))

  IExpandGet
  (expand-get [this]
    (o-any (o-get p1) (o-get p2)))

  IExpandSet
  (expand-set [this]
    (o-any (o-set p1) (o-get p2)))

  ISexp
  (sexp [this]
    `(new P_ANY ~(sexp p1) ~(sexp p2))))

(defn p-any
  ([p1] p1)
  ([p1 p2]
   (->P_ANY p1 p2))
  ([p1 p2 & more]
   (->P_ANY p1 (apply p-any p2 more))))

(defrecord P_ONE [p1 p2]
  clojure.lang.IDeref
  (deref [this]
    (concat (deref p1) (deref p2)))

  IEvalGet
  (eval-get [this state]
    (eval (expand-get this) state))

  IEvalSet
  (eval-set [this state]
    (eval (expand-set this) state))

  IExpandGet
  (expand-get [this]
    (o-one (o-get p1) (o-get p2)))

  IExpandSet
  (expand-set [this]
    (o-one (o-set p1) (o-set p2)))

  ISexp
  (sexp [this]
    `(new P_ONE ~(sexp p1) ~(sexp p2))))

(defn p-one
  ([p1] p1)
  ([p1 p2]
   (->P_ONE p1 p2))
  ([p1 p2 & more]
   (->P_ONE p1 (apply p-one p2 more))))


(defrecord P_ALL [p1 p2]
  clojure.lang.IDeref
  (deref [this]
    (for [x1 (deref p1)
          x2 (deref p2)
          :when (= x1 x2)]
      x1))

  IEvalGet
  (eval-get [this states]
    (eval (expand-get this) states))

  IEvalSet
  (eval-set [this states]
    (eval (expand-set this) states))

  IExpandGet
  (expand-get [this]
    (o-any (o-all (o-get p1)
                  (block (o-set p2)))
           (o-all (o-get p2)
                  (block (o-set p1)))))
  IExpandSet
  (expand-set [this]
    (o-all (o-set p1)
           (o-set p2)))

  ISexp
  (sexp [this]
    `(new P_ALL ~(sexp p1) ~(sexp p2))))

(defn p-all
  ([p1] p1)
  ([p1 p2]
   (->P_ALL p1 p2))
  ([p1 p2 & more]
   (->P_ALL p1 (apply p-all p2 more))))


;; Pattern utilities
;; ---------------------------------------------------------------------

(defmacro defground
  {:private true}
  [name [field] & {:keys [extras marker]}]
  {:pre [(symbol? marker)]}
  `(defrecord ~name [~field]
     ~@extras
     ~marker

     clojure.lang.IDeref
     (deref [this#]
       (list ~field))

     IGround
     (ground [this#]
       true)

     IEvalGet
     (eval-get [this# ilogic#]
       (logic/fmap ilogic#
         (fn [istate#]
           (state/set-object istate# ~field))))

     IEvalSet
     (eval-set [this# ilogic#]
       (logic/test ilogic#
         (fn [istate#]
           (let [x# (state/get-object istate#)]
             (= x# ~field)))))

     IExpandGet
     (expand-get [this#]
       (o-get this#))

     IExpandSet
     (expand-set [this#]
       (o-set this#))

     ISexp
     (sexp [this#]
       `(new ~~name ~~field))))


(defmacro defmember
  {:private true}
  [name [field] & {:keys [extras marker verify]}]
  {:pre [(symbol? marker) (symbol? verify)]}
  (let [p field
        t `(fn [istate#]
             (~verify (state/get-object istate#)))]
    `(defrecord ~name [~p]
       ~@extras
       ~marker

       clojure.lang.IDeref
       (deref [this#]
         (filter ~verify (deref ~p)))

       IGround
       (ground [this#]
         (ground ~p))

       IEvalGet
       (eval-get [this# ilogic#]
         (logic/test (eval-get ~p ilogic#) ~t))

       IEvalSet
       (eval-set [this# ilogic#]
         (eval-set ~p (logic/test ilogic# ~t)))

       IExpandGet
       (expand-get [this#]
         (if (satisfies? ~marker ~p)
           (expand-get ~p)
           (let [vx# (p-var)]
             (o-all (expand-get ~p)
                    (o-set vx#)
                    (o-get (new ~name vx#))))))

       IExpandSet
       (expand-set [this#]
         (if (satisfies? ~marker ~p)
           (expand-set ~p)
           (let [vx# (p-var)]
             (o-all (o-set vx#)
                    (o-get (new ~name vx#))
                    (expand-set ~p)))))

       ISexp
       (sexp [this#]
         `(new ~~name ~(sexp ~field))))))


(defmacro defsymmetric
  {:private true}
  [name fields & {:keys [extras get-fn marker member set-fn]}]
  (let [field-specs (map (fn [field]
                           (merge (meta field)
                                  {:name field
                                   :v-id (gensym (str (clojure.core/name field) "__"))}))
                         fields)
        data-fields (filter (comp :data meta) fields)
        pattern-fields (remove (comp :data meta) fields)
        pattern-field-specs (remove :data field-specs)
        v-ids (map :v-id pattern-field-specs)
        qualified-class-name (symbol (str (munge (ns-name *ns*)) "." name))
        get-args (map (util/branch :data :name :v-id) field-specs)
        new-form `(new ~name ~@get-args)]
    `(defrecord ~name ~fields
       ~marker
       ~@extras

       clojure.lang.IDeref
       (deref [this#]
         (for [~@(mapcat
                  (fn [{:keys [data v-id name]}]
                    [v-id `(deref ~name)])
                  pattern-field-specs)]
           (~get-fn ~@get-args)))

       IEvalGet
       (eval-get [this# ilogic#]
         (eval-gets* ilogic# [~@pattern-fields] [~@v-ids]
           (~get-fn ~@get-args)))

       IEvalSet
       (eval-set [this ilogic#]
         (logic/each ilogic#
           (fn [istate#]
             (let [x# (state/get-object istate#)]
               (logic/scan (logic/pass ilogic# istate#)
                 (fn [ilogic# [~@v-ids]]
                   (eval-sets ilogic# [~@v-ids] [~@pattern-fields]))
                 (~set-fn x# ~@data-fields))))))

       IExpandGet
       (expand-get [this#]
         (let [~@(mapcat (juxt identity (constantly `(p-mut))) v-ids)]
           (o-all ~@(map (fn [{:keys [cast name v-id]}]
                           `(o-all (expand-get ~(if cast `(~cast ~name) name))
                                   (o-set ~v-id)))
                         pattern-field-specs)
                  (o-get ~new-form))))

       IExpandSet
       (expand-set [this#]
         (let [vx# (p-mut)
               ~@(mapcat (juxt identity (constantly `(p-mut))) v-ids)]
           (o-all
            (o-set vx#)
            (o-set (new ~member vx#))
            ~@(map (fn [{:keys [cast name]}]
                     (if cast
                       `(if (= (~cast ~name) ~name)
                          (o-nop)
                          (expand-set (~cast (p-nop))))
                       `(o-nop)))
                   pattern-field-specs)
            (o-set ~new-form)
            ~@(map (fn [{:keys [name v-id]}]
                     `(o-all (o-get ~v-id)
                             (expand-set ~name)))
                   pattern-field-specs)
            (o-get vx#))))

       IGround
       (ground [this#]
         (and ~@(map (fn [field] `(ground ~field)) pattern-fields)))

       ISexp
       (sexp [this#]
         `(new ~'~qualified-class-name ~~@(map (util/branch :data :name #(list `sexp (:name %))) field-specs))))))


(defmacro defmonoid
  {:private true}
  [fn-name operator zero & {:keys [cast]}]
  (let [cast (or cast `identity)]
    `(defn ~fn-name
       ([] ~zero)
       ([x#]
        (~cast x#))
       ([x# y#]
        (~operator (~cast x#) (~cast y#)))
       ([x# y# & more#]
        (apply ~fn-name (~fn-name x# y#) more#)))))


(defmacro defattach
  {:private true}
  [fn-name operator & {:keys [cast-x cast-y]}]
  (let [cast (or cast `identity)]
    `(defn ~fn-name
       ([x# y#]
        (~operator (~cast-x x#) (~cast-y y#)))
       ([x# y# & more#]
        (apply ~fn-name (~fn-name x# y#) more#)))))


(defmacro defcoerce
  {:private true}
  [fn-name & {:keys [ground marker member verify]}]
  `(defn ~fn-name [~'x]
     (if (satisfies? ~marker ~'x)
       ~'x
       (if (pattern? ~'x)
         (new ~member ~'x)
         (if (~verify ~'x)
           (~ground ~'x)
           (throw (ex-info "Argument must be a valid ground value or pattern"
                           {:argument (type ~'x)
                            :valid '(~verify ~'x)})))))))


;; Object patterns
;; ---------------------------------------------------------------------

(defprotocol IObjMember)

(defground P_OBJ [x]
  :marker IObjMember)

(extend-protocol IToPattern
  Object
  (to-pattern [this]
    (if (pattern? this)
      this
      (->P_OBJ this))))

(defn p-obj [x]
  (->P_OBJ x))

;; Integer patterns
;; ---------------------------------------------------------------------

(defprotocol IIntegerMember)

(defground P_INT [i]
  :marker IIntegerMember
  :extras [IConcatMember])

(extend-protocol IToPattern
  java.lang.Long
  (to-pattern [this]
    (->P_INT this))

  java.lang.Integer
  (to-pattern [this]
    (->P_INT this))

  java.lang.Short
  (to-pattern [this]
    (->P_INT this))

  java.lang.Byte
  (to-pattern [this]
    (->P_INT this)))

(defmember P_IntMember [p]
  :verify integer?
  :marker IIntegerMember
  :extras [IConcatMember])

(defcoerce p-int
  :ground ->P_INT
  :marker IIntegerMember
  :member P_IntMember
  :verify integer?)

(defsymmetric P_IntConcat [^{:cast p-int} pi
                           ^{:cast p-int} pj]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker IIntegerMember
  :member P_IntMember
  :extras [IConcatMember])

(defmonoid p-int-concat ->P_IntConcat (p-int 0)
  :cast p-int)

;; String patterns
;; ---------------------------------------------------------------------

(defprotocol IStrMember)

(defground P_STR [s]
  :marker IStrMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(extend-protocol IToPattern
  java.lang.String
  (to-pattern [this]
    (->P_STR this)))

(defmember P_StrMember [p]
  :marker IStrMember
  :verify string?
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defcoerce p-str
  :ground ->P_STR
  :marker IStrMember
  :member P_StrMember
  :verify string?)

(defsymmetric P_StrConcat [^{:cast p-str} px
                           ^{:cast p-str} py]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker IStrMember
  :member P_StrMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmonoid p-str-concat ->P_StrConcat (p-str "")
  :cast p-str)

(defsymmetric P_StrAppend [^{:cast p-str} px
                           ^{:cast p-str} py]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker IStrMember
  :member P_StrMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-str-append ->P_StrAppend
  :cast-x p-str
  :cast-y p-str)

(defsymmetric P_StrInsert [^{:cast p-str} px
                           ^{:cast p-str} py]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker IStrMember
  :member P_StrMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-str-insert ->P_StrInsert
  :cast-x p-str
  :cast-y p-str)

;; Set patterns
;; ---------------------------------------------------------------------

(defprotocol ISetMember)

(defground P_SET [x]
  :marker ISetMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmember P_SetMember [p]
 :marker ISetMember
 :verify set?
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defcoerce p-set
  :ground ->P_SET
  :marker ISetMember
  :member P_SetMember
  :verify set?)

(extend-protocol IToPattern
  clojure.lang.IPersistentSet
  (to-pattern [this]
    (->P_SET this)))

(defsymmetric P_SetConcat [^{:cast p-set} px
                           ^{:cast p-set} py]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker ISetMember
  :member P_SetMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmonoid p-set-concat ->P_SetConcat (p-set #{})
  :cast p-set)

(defsymmetric P_SetAppend [^{:cast p-set} px
                           ^{:cast p-set} py]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker ISetMember
  :member P_SetMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-set-append ->P_SetAppend
  :cast-x p-set
  :cast-y to-pattern)

(defsymmetric P_SetInsert [^{:cast p-set} px
                           ^{:cast p-set} py]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker ISetMember
  :member P_SetMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-set-insert ->P_SetInsert
  :cast-x p-set
  :cast-y to-pattern)


;; Entry patterns
;; ---------------------------------------------------------------------

(defprotocol IEntMember)

(defground P_ENT [x]
  :marker IEntMember)

(defmember P_EntMember [p]
  :marker IEntMember
  :verify map-entry?)

(defcoerce p-ent
  :ground ->P_ENT
  :marker IEntMember
  :member P_EntMember
  :verify map-entry?)

(extend-protocol IToPattern
  clojure.lang.MapEntry
  (to-pattern [this]
    (->P_ENT this)))

(defn entry
  {:private true}
  [k v]
  (clojure.lang.MapEntry/create k v))

(defn coentry
  {:private true}
  [e]
  (list [(key e) (val e)]))

(defsymmetric P_Entry [pk pv]
  :get-fn entry
  :set-fn coentry
  :marker IEntMember
  :member P_EntMember)

(defn p-entry [k v]
  (let [pk (to-pattern k)
        pv (to-pattern v)]
    (->P_Entry pk pv)))

;; Map patterns
;; ---------------------------------------------------------------------

(defprotocol IMapMember)

(defground P_MAP [x]
  :marker IMapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defn hash-map? [x]
  (and (map? x) (not (record? x))))

(defmember P_MapMember [p]
  :marker IMapMember
  :verify hash-map?
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defcoerce p-map
  :ground ->P_MAP
  :marker IMapMember
  :member P_MapMember
  :verify hash-map?)

(extend-protocol IToPattern
  clojure.lang.PersistentArrayMap
  (to-pattern [this]
    (->P_MAP this))

  clojure.lang.PersistentHashMap
  (to-pattern [this]
    (->P_MAP this)))

(defsymmetric P_MapConcat [^{:cast p-map} px
                           ^{:cast p-map} py]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmonoid p-map-concat ->P_MapConcat (p-map {})
  :cast p-map)

(defsymmetric P_MapAppend [^{:cast p-map} pm
                           ^{:cast p-ent} pe]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-map-append ->P_MapAppend
  :cast-x p-map
  :cast-y p-ent)

(defsymmetric P_MapInsert [^{:cast p-map} pm
                           ^{:cast p-ent} pe]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-map-insert ->P_MapInsert
  :cast-x p-map
  :cast-y p-ent)

(defn coassoc
  "Given a map m, return a seq of all of the possible ways to construct the map
  via `assoc` as a vector of map, key, and value (excluding the case where the
  map element is equivalent to m).

  Example:

    (coassoc {:foo \"bar\" :baz \"qux\"})
    ;; =>
    ([{:baz \"qux\"} :foo \"bar\"] [{:foo \"bar\"} :baz \"qux\"])"
  {:private true}
  [m]
  (map (fn [[k v]] [(dissoc m k) k v]) m))

(defn coassoc-m
  "Given maps m1 and m2, return a seq of all of the possible ways to
  construct the m2 via `assoc` as a vector of key, and value (using m1 as the
  map and excluding the case where the map is equivalent to m2) where
  we know m1 has the keys and values in m2.

  Example:

    (coassoc-m {:foo \"bar\" :baz \"qux\" :corge \"grault\"} {:foo \"bar\"})
    ;; => ([:baz \"qux\"] [:corge \"grault\"])

    (coassoc-m {:foo \"bar\" :baz \"qux\" :corge \"grault\"} {:garply \"waldo\"})
    ;; => ()

    (coassoc-m {:foo \"bar\"} {:foo \"bar\"})
    ;; => ()"
  {:private true}
  [m1 m2]
  (or (seq (reduce
            (fn [m2 [k :as e]]
              (if (= e (find m2 k))
                (dissoc m2 k)
                (reduced {})))
            m1
            m2))
      ()))

(defn coassoc-k
  "Given a map m and a key k, return a seq of all of the possible ways to
  construct the map via `assoc` as a vector of map, and value (using k as the
  key and excluding the case where the map element is equivalent to m) where we
  know k. If k is not a key of m then `coassoc-k` returns an empty list.

  Example:

    (coassoc-k {:foo \"bar\" :baz \"qux\"} :foo)
    ;; =>
    ([{:baz \"qux\"} \"bar\"])

    (coassoc-k {:foo \"bar\" :baz \"qux\"} :corge)
    ;; =>
    ()"
  {:private true}
  [m k]
  (if-some [[_ v] (find m k)]
    (list [(dissoc m k) v])
    ()))

(defn coassoc-v
  "Given a map m and a value v, return a seq of all of the possible ways to
  construct the map via `assoc` as a vector of map, and key (using v as the
  value and excluding the case where the map element is equivalent to m) where
  we know v. If v is not a value of m then `coassoc-v` returns an empty list.

  Example:

    (coassoc-v {:foo \"bar\" :baz \"qux\"} \"qux\")
    ;; => ([{:foo \"bar\"} \"qux\"])

    (coassoc-v {:foo \"bar\" :baz \"qux\"} \"grault\")
    ;; => ()"
  {:private true}
  [m v]
  (keep (fn [e]
          (if (= (val e) v)
            [(dissoc m (key e)) (key e)]))
        m))


(defsymmetric P_MapAssoc [^{:cast p-map} pm pk pv]
  :get-fn assoc
  :set-fn coassoc
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defsymmetric P_MapAssocM [^:data p pk pv]
  :get-fn assoc
  :set-fn coassoc-m
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defsymmetric P_MapAssocK [^{:cast p-map} pm ^:data k pv]
  :get-fn assoc
  :set-fn coassoc-k
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defsymmetric P_MapAssocV [^{:cast p-map} pm pk ^:data v]
  :get-fn assoc
  :set-fn coassoc-v
  :marker IMapMember
  :member P_MapMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defn p-map-assoc [m k v]
  (let [pm (p-map m)
        pk (to-pattern k)
        pv (to-pattern v)]
    (case [(ground pm) (ground pk) (ground pv)]
      ;; All three values are known.
      [true true true]
      (apply p-any (for [m @pm, k @pk, v @pv] (->P_MAP (assoc m k v))))

      ;; Map is known, key is unknown, val is unknown.
      [true false false]
      (apply p-any (for [m @pm] (->P_MapAssocM m pk pv)))

      ;; Map is unknown, key is known, val is known.
      [false true true]
      (for [k @pk v @pv] (p-map-insert pm (p-entry k v)))

      ;; Map is known/unknown, key is known, val is unknown
      ([true true false] [false true false])
      (apply p-any (for [k @pk] (->P_MapAssocK pm k pv)))

      ;; Map is known/unknown, key is unknown, val is known
      ([true false true] [false false true])
      (apply p-any (for [v @pv] (->P_MapAssocV pm pk v)))

      ;; All three values are unknown
      [false false false]
      ;; else
      (->P_MapAssoc pm pk pv))))

;; Seq patterns
;; ---------------------------------------------------------------------

(defprotocol ISeqMember)

(defground P_SEQ [xs]
  :marker ISeqMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(extend-protocol IToPattern
  clojure.lang.ISeq
  (to-pattern [this]
    (->P_SEQ this)))

(defmember P_SeqMember [p]
  :marker ISeqMember
  :verify seq?
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defcoerce p-seq
  :ground ->P_SEQ
  :marker ISeqMember
  :member P_SeqMember
  :verify seq?)

(defsymmetric P_SeqConcat [^{:cast p-seq} xs
                           ^{:cast p-seq} ys]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker ISeqMember
  :member P_SeqMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmonoid p-seq-concat ->P_SeqConcat (p-seq ())
  :cast p-seq)

(defsymmetric P_SeqInsert [^{:cast p-seq} xs
                           ys]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker ISeqMember
  :member P_SeqMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-seq-insert ->P_SeqInsert
  :cast-x p-seq
  :cast-y to-pattern)

(defsymmetric P_SeqAppend [^{:cast p-seq} xs
                           ys]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker ISeqMember
  :member P_SeqMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-seq-append ->P_SeqAppend
  :cast-x p-seq
  :cast-y to-pattern)

;; Vector patterns
;; ---------------------------------------------------------------------

(defprotocol IVecMember)

(defground P_VEC [xs]
  :marker IVecMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(extend-protocol IToPattern
  clojure.lang.IPersistentVector
  (to-pattern [this]
    (->P_VEC this)))

(defmember P_VecMember [p]
  :marker IVecMember
  :verify vector?
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defcoerce p-vec
  :ground ->P_VEC
  :marker IVecMember
  :member P_VecMember
  :verify vector?)

(defsymmetric P_VecConcat [^{:cast p-vec} xs
                           ^{:cast p-vec} ys]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker IVecMember
  :member P_VecMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defmonoid p-vec-concat ->P_VecConcat (p-vec [])
  :cast p-vec)

(defsymmetric P_VecInsert [^{:cast p-vec} xs
                           ys]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker IVecMember
  :member P_VecMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-vec-insert ->P_VecInsert
  :cast-x p-vec
  :cast-y to-pattern)

(defsymmetric P_VecAppend [^{:cast p-vec} xs
                           ys]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker IVecMember
  :member P_VecMember
  :extras [IAppendMember
           IConcatMember
           IInsertMember])

(defattach p-vec-append ->P_VecAppend
  :cast-x p-vec
  :cast-y to-pattern)


;; Generic append
;; ---------------------------------------------------------------------

(definline appendable? [x]
  `(satisfies? two.symmetry/ISymmetricAppend ~x))

(defground P_Append [p]
  :marker IAppendMember)

(defmember P_AppendMember [p]
  :marker IAppendMember
  :verify appendable?)

(defcoerce p-append-member
  :ground ->P_AppendMember
  :marker IAppendMember
  :member P_AppendMember
  :verify appendable?)

(defsymmetric P_Append [^{:cast p-append-member} xs ys]
  :get-fn two.symmetry/append
  :set-fn two.symmetry/coappend
  :marker IAppendMember
  :member P_AppendMember)

(defattach p-append ->P_Append
  :cast-x p-append-member
  :cast-y to-pattern)

;; Generic insert
;; ---------------------------------------------------------------------

(definline insertable? [x]
  `(satisfies? two.symmetry/ISymmetricInsert ~x))

(defmember P_InsertMember [p]
  :marker IInsertMember
  :verify insertable?)

(defcoerce p-insert-member
  :ground ->P_InsertMember
  :marker IInsertMember
  :member P_InsertMember
  :verify insertable?)

(defmember P_InsertMember [p]
  :marker IInsertMember
  :verify insertable?)

(defcoerce p-insert-member
  :ground ->P_InsertMember
  :marker IInsertMember
  :member P_InsertMember
  :verify insertable?)

(defsymmetric P_Insert [^{:cast p-insert-member} xs ys]
  :get-fn two.symmetry/insert
  :set-fn two.symmetry/coinsert
  :marker IInsertMember
  :member P_InsertMember)

(defattach p-insert ->P_Insert
  :cast-x p-insert-member
  :cast-y to-pattern)

;; Generic concat
;; ---------------------------------------------------------------------

(definline concatable? [x]
  `(satisfies? two.symmetry/ISymmetricConcat ~x))

(defmember P_ConcatMember [p]
  :marker IConcatMember
  :verify concatable?)

(defcoerce p-concat-member
  :ground ->P_ConcatMember
  :marker IConcatMember
  :member P_ConcatMember
  :verify concatable?)

(defmember P_ConcatMember [p]
  :marker IConcatMember
  :verify concatable?)

(defcoerce p-concat-member
  :ground ->P_ConcatMember
  :marker IConcatMember
  :member P_ConcatMember
  :verify concatable?)

(defsymmetric P_Concat [^{:cast p-concat-member} xs ys]
  :get-fn two.symmetry/concat
  :set-fn two.symmetry/coconcat
  :marker IConcatMember
  :member P_ConcatMember)

(defn p-concat
  ([xs ys]
   (->P_Concat (p-concat-member xs) (p-concat-member ys)))
  ([xs ys & more]
   (->P_Concat (p-concat-member xs) (apply p-concat ys more))))
