(ns two.test
  (:require  [clojure.test :as t]
             [two.core :as two]
             [two.logic]
             [two.state]))


(defn unwrap-object [ilogic]
  (deref (two.logic/fmap ilogic two.state/get-object)))

(t/deftest var-test
  (let [?x (two/p-var)
        logic (two.logic/make-dfs (two.state/make (rand)))]
    (t/testing "get"
      (t/is (= []
               (deref (two/eval (two/o-get ?x) logic)))
            "?x should not be bound"))

    (t/testing "set"
      (t/is (= [1]
               (unwrap-object (two/eval (two/o-all
                                         (two/o-get (two/p-int 1))
                                         (two/o-set ?x)) logic)))
            "?x should be bound")))

  (let [?x (two/p-var)
        logic (two.logic/make-dfs (two.state/make nil))]
    (t/is (= []
             (unwrap-object
              (two/eval (two/o-all
                         (two/o-get (two/to-pattern 1)) (two/o-set ?x)
                         (two/o-get (two/to-pattern 2)) (two/o-set ?x))
                        logic)))))

  )
