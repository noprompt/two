(ns two.util
  {:no-doc true})

(defn branch
  "Return a function of one argument, x, which applies the predicate p to x. If
  the resulting value is truthy, f is applied to x, otherwise g is applied to
  x."
  [p f g]
  (fn [x] (if (p x) (f x) (g x))))
