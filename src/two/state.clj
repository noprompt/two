(ns two.state)

(defprotocol IState
  :extend-via-metadata true
  (get-object [istate])
  (set-object [istate new-object])
  (get-variable [istate variable none])
  (set-variable [istate variable value])
  (push-bindings [istate bindings])
  (pop-bindings [istate]))


(defrecord State [object bindings]
  IState
  (get-object [this]
    object)

  (set-object [this new-object]
    (State. new-object bindings))

  (get-variable [this v none]
    (get (peek bindings) v none))

  (set-variable [this v x]
    (State. object (conj (pop bindings) (assoc (peek bindings) v x))))

  (push-bindings [this new-bindings]
    (State. object (conj bindings new-bindings)))

  (pop-bindings [this]
    (State. object (pop bindings))))

(defn update-object
  {:style/indent 1}
  [state f & args]
  (set-object state (apply f (get-object state) args)))


(defn make [object]
  (State. object [{}]))
