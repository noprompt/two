(ns two.state)

(defprotocol IState
  :extend-via-metadata true
  ;; Objects
  (get-object [istate])
  (set-object [istate new-object])
  ;; Bindings
  (get-variable [istate variable none])
  (set-variable [istate variable value])
  (push-bindings [istate bindings])
  (pop-bindings [istate])
  ;; Definitions
  (define [istate word function])
  (execute [istate word]))


(defrecord State [object bindings vocabulary]
  IState
  (get-object [this]
    object)

  (set-object [this new-object]
    (State. new-object bindings vocabulary))

  (get-variable [this v none]
    (get (peek bindings) v none))

  (set-variable [this v x]
    (let [new-bindings (conj (pop bindings) (assoc (peek bindings) v x))]
      (State. object new-bindings vocabulary)))

  (push-bindings [this new-bindings]
    (State. object (conj bindings new-bindings) (conj vocabulary (peek vocabulary))))

  (pop-bindings [this]
    (State. object (pop bindings) (pop vocabulary)))

  (define [this w f]
    (let [new-vocabulary (conj (pop vocabulary) (assoc (peek vocabulary) w f))]
      (State. object bindings new-vocabulary)))

  (execute [this word]
    (if-some [f (get (peek vocabulary) word)]
      (f this)
      (throw (ex-info "Undefined word" {:word word})))))

(defmacro update-object
  {:style/indent 1}
  [state f & args]
  `(set-object ~state (~f (get-object ~state) ~@args)))

(defn make [object]
  (State. object [{}] [{}]))
