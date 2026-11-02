# Two: core semantics (draft)

Two is a language for exploring a search space **honestly** and **without
bias**:

- *Honestly*: matching returns exactly the inputs construction could have
  used. No answers are missing, and none are extra.
- *Without bias*: the search is breadth-first, and a seed decides only the
  order in which alternatives are tried. It never adds or removes answers.

This document fixes the core: objects, patterns, `get`/`set`, sequencing,
`|` and `;`. Definitions (`def`/`exe`), weights, random committed choice,
collecting answers, and special variables are deferred (§11).

Notation is plain Unicode so it renders anywhere. Surface syntax is
provisional; where it is undecided, the abstract syntax is used.

---

## 1. Principles

1. **Small core.** Patterns are built from a few constructors. Longer forms
   are abbreviations that expand into the core and add no rules.
2. **One sort.** Variables only ever stand for objects. Objects never
   contain variables.
3. **Matching is the inverse of construction.** `set p` produces exactly
   the substitutions under which `get p` would rebuild the current object
   (§4).
4. **Every operator comes with a law.** Each operator has a build function,
   a split function that is exactly its inverse, a count of the
   alternatives, and a way to unrank them (§4.2, §8).
5. **The seed orders, it never selects.** For every seed, a program
   produces the same multiset of answers (§7.4).

---

## 2. Objects

```
a ∈ Atom  =  Sym ∪ ℕ                         symbols and natural numbers
c ∈ Const                                    named objects, e.g. ^u2
w ∈ Obj  ::=  a
           |  [w₁ … wₙ]                       list,  n ≥ 0
           |  {w₁ … wₙ}                       set,   n ≥ 0, no duplicates, unordered
```

- **Only sequences and sets.** Maps and other structures are built on top of
  these (for example, a map as a set of `[key value]` pairs with distinct
  keys) and are not part of the core semantics.
- **Empty collections exist:** `[]` and `{}`.
- **Equality is extensional:** sets are equal when they have the same
  members, however they are written or stored.
- **Sets can be intensional.** A set object may be given by a description
  instead of a listing, provided it supports the operations the rules use:

  | Operation | Used by |
  |---|---|
  | `size S` | the number of alternatives at a choice point |
  | `member w S` | `Check`, `Const`, equality |
  | `unrank i S` / `rank w S` | `Pick`, splits, seeded order (§8) |
  | `S ∖ {w}` | the remainder in `Pick` |

  Example: `^uₙ = {0, 1, …, 2ⁿ − 1}`. The object `^u64` is never listed;
  `^u64 ∖ {w}` is represented as "the range minus finitely many exceptions".

- **Canonical order.** There is a fixed total order on objects, used only as
  a reference for unranking. One choice is: numbers, then symbols, then
  lists, then sets, with each group compared lexicographically.
  The seeded permutations of §8 make the choice of order irrelevant to the
  answers.

---

## 3. Patterns and substitution (`get`)

### 3.1 Core patterns

```
x ∈ Var                                       ?x
p ∈ Pat  ::=  a | c | x
           |  [] | [p]                        empty list, singleton list
           |  {} | {p}                        empty set,  singleton set
           |  p . p                           union
           |  p \. p                          disjoint union
σ ∈ Sub  =  Var ⇀ Obj                         finite, always ground
```

### 3.2 Abbreviations

| Form | Means |
|---|---|
| `[p₁ … pₙ]` | `[p₁] . … . [pₙ]` |
| `{p₁ … pₙ}` | `{p₁} . … . {pₙ}` |
| `p₁ ⊙ p₂ ⊙ … ⊙ pₖ` | one k-ary node, where ⊙ is `.` or `\.` |

`.` and `\.` are associative (§9), so nested uses of the **same** operator
are flattened into a single k-ary node. Mixing `.` and `\.` in one
expression needs parentheses until precedence is decided.

Note that `{?x ?y}` is `{?x} . {?y}`, so it does **not** require
`?x ≠ ?y`. Because `{1 1} = {1}`, `x = y` is a legitimate solution.

### 3.3 Union and disjoint union, by kind

Disjointness is about **addresses**: positions for lists, elements for
sets.

| Kind | Address | `p . q` builds | `p \. q` builds |
|---|---|---|---|
| list | position | catenation | catenation (positions never overlap) |
| set | element | `A ∪ B` | `A ∪ B` if `A ∩ B = {}`, otherwise undefined |

Both operands and the result must be of the same kind. Otherwise the
result is undefined.

### 3.4 Substitution

`σ(p)` is a **partial** function: it is undefined when a variable of `p` is
unbound, or when a build in §3.3 is undefined.

```
σ(a)        = a
σ(c)        = c
σ(x)        = σ(x)                    if x ∈ dom σ
σ([])       = []          σ([p])     = [σ(p)]
σ({})       = {}          σ({p})     = {σ(p)}
σ(p ⊙ q)    = build⊙(σ(p), σ(q))      (§3.3)
```

`get p` replaces the current object with `σ(p)`. If `σ(p)` is undefined,
`get p` fails.

---

## 4. Matching (`set`)

### 4.1 Definition

```
match(p, w, σ)  =  { σ′  |  σ ⊆ σ′,  dom σ′ = dom σ ∪ vars(p),  σ′(p) = w }
```

This set is the meaning of `set p`. The current object is left unchanged,
and the bindings grow to σ′. The rules in §4.3 are a procedure for computing
this set, and §4.4 states that they compute exactly it.

### 4.2 The operator law

For each operator ⊙ and kind, `split⊙` is the inverse of `build⊙`:

```
split⊙(w)  =  { (u, v)  |  build⊙(u, v) = w }
```

For a k-ary flattened node, `splitₖ⊙(w)` is the set of k-tuples whose build is
`w`. Each element of `splitₖ⊙(w)` is one alternative at a choice point.

| Kind, size n | `.`: each address goes… | Alternatives | `\.`: each address goes… | Alternatives |
|---|---|---|---|---|
| list | into one contiguous piece | C(n+k−1, k−1) | (same as `.`) | C(n+k−1, k−1) |
| set | to a non-empty subset of the k operands | (2ᵏ − 1)ⁿ | to exactly one operand | kⁿ |

For k = 2 this gives n + 1 for lists, 3ⁿ for `.` on sets, and 2ⁿ
for `\.` on sets.

**This is a requirement for any implementation:** an operator's split must
contain every pair its build could have used, and nothing else. (The
earlier Clojure version paired `into` with `set-partitions` for sets, which
breaks this law.)

### 4.3 Rules

A matching problem is a multiset `E` of equations `p ≐ w` together with σ.
It succeeds when `E` is empty. It fails when `E` is non-empty and no rule
applies.

```
(Atom)    a ≐ a,                E ; σ  ⇒  E ; σ
(Const)   c ≐ w,                E ; σ  ⇒  E ; σ                           w = c
(Bind)    x ≐ w,                E ; σ  ⇒  E ; σ[x ↦ w]                    x ∉ dom σ
(Check)   x ≐ w,                E ; σ  ⇒  E ; σ                           σ(x) = w
(Nil)     [] ≐ [],              E ; σ  ⇒  E ; σ
(Unit)    [p] ≐ [w],            E ; σ  ⇒  p ≐ w, E ; σ
(Empty)   {} ≐ {},              E ; σ  ⇒  E ; σ
(Single)  {p} ≐ {w},            E ; σ  ⇒  p ≐ w, E ; σ
(Op)      p₁ ⊙ … ⊙ pₖ ≐ w,      E ; σ  ⇒  p₁ ≐ w₁, …, pₖ ≐ wₖ, E ; σ
                                           for each (w₁, …, wₖ) ∈ splitₖ⊙(w)
```

**Two kinds of nondeterminism.** Choosing which equation to rewrite next
does not change the answers. Choosing which alternative of `(Op)` to take
does change them, and that is the real search. The seed acts only on the
second kind.

**Refinements.** The following rules are derivable from `(Op)` together with
`(Single)`/`(Unit)`. They give the same answers while never generating
alternatives that are sure to fail:

```
(Head)    [p] . q ≐ [w₁ … wₙ]  ⇒  p ≐ w₁, q ≐ [w₂ … wₙ]                 n ≥ 1, deterministic
(Pick\.)  {p} \. q ≐ S         ⇒  p ≐ w, q ≐ S ∖ {w}                    for each w ∈ S
(Pick.)   {p} . q ≐ S          ⇒  p ≐ w, q ≐ S ∖ {w}                    for each w ∈ S
                               ⇒  p ≐ w, q ≐ S                          for each w ∈ S
```

`(Pick\.)` with a seeded order is a lazy Fisher–Yates shuffle: recursing on
`?rest` produces the elements of `S` in a seeded random order.

### 4.4 Properties to prove

- **Soundness and completeness.** `E ; σ ⇒* ∅ ; σ′` for some derivation if
  and only if `σ′ ∈ match(p, w, σ)`.
- **Equation order does not matter.** The set of results is the same for
  every choice of which equation to rewrite next.
- **Uniqueness.** Each `σ′ ∈ match(p, w, σ)` is produced by exactly one
  sequence of choices. *Proof sketch:* σ′ determines `σ′(pᵢ)` for every
  operand, so at every `(Op)` node the chosen split
  `(σ′(p₁), …, σ′(pₖ))` is forced. The same argument covers `(Pick)`, where
  the picked element and the remainder are determined by σ′. One
  consequence is that flattening nested operators never duplicates answers.
- **Finite branching.** Every step has finitely many alternatives, because
  objects (including intensional ones) are finite.

---

## 5. Control

```
o ∈ Op  ::=  get p          replace the object with σ(p)
          |  set p          match the object against p, extending σ
          |  o o            sequence: the second runs on the first's results
          |  o | o          both: every answer of either arm
          |  o ; o          soft cut: the left arm's answers if it has any, otherwise the right arm's
```

`|` and `;` are associative, and so is sequencing. `;` is deterministic: the
left arm always has priority. Random committed choice is deferred (§11).

---

## 6. Reference semantics: answers

This is the specification the machine (§7) is checked against. It describes
**which** answers a program has, not their order. An answer is a pair
(object, substitution). `Ans` returns a multiset, and `+` is multiset sum.

```
Ans(get p)(w, σ)    =  ⟦(σ(p), σ)⟧                      if σ(p) is defined, otherwise ∅
Ans(set p)(w, σ)    =  ⟦(w, σ′) | σ′ ∈ match(p, w, σ)⟧
Ans(o₁ o₂)(w, σ)    =  Σ over (w′, σ′) ∈ Ans(o₁)(w, σ) of Ans(o₂)(w′, σ′)
Ans(o₁ | o₂)(w, σ)  =  Ans(o₁)(w, σ) + Ans(o₂)(w, σ)
Ans(o₁ ; o₂)(w, σ)  =  Ans(o₁)(w, σ)                     if non-empty, otherwise Ans(o₂)(w, σ)
```

Without recursion, every program in the core terminates and every `Ans` is
finite. Recursion (§11) will need fixpoints, and because `;` is not monotone
it will need care there.

---

## 7. Operational semantics: a seeded BFS machine

### 7.1 Configurations

```
κ ∈ Cont   ::=  halt | then(o, κ) | commit(ℓ, κ)
θ ∈ Thread ::=  ⟨o, w, σ, κ⟩α                    run o on object w
             |  ⟨pass, w, σ, κ⟩α                 return (w, σ) to κ
             |  ⟨match E, σ, w, κ⟩α              solve E, then return the object w
ν ∈ Node   ::=  θ
             |  choose(n, f, π, i)α              a lazy choice point
State      ::=  ⟨Q, D⟩                           Q a queue of nodes,
                                                 D : Label ⇀ Thread, the deferred right arms of `;`
```

- **α is an address**, a path of child indices from the root. It keys the
  seed of each choice point (§7.3).
- **A choice point** `choose(n, f, π, i)α` has n alternatives. `f(j)` builds
  alternative j on demand, π is the seeded permutation of `0 … n−1`, and i
  is the number of alternatives already released.

### 7.2 Steps

One step removes the head of `Q`, rewrites it to a list of nodes, and
appends those nodes to the back of `Q`. An empty list means that thread
failed.

```
⟨o₁ o₂, w, σ, κ⟩α           ↦  [⟨o₁, w, σ, then(o₂, κ)⟩α]
⟨pass, w, σ, then(o, κ)⟩α   ↦  [⟨o, w, σ, κ⟩α]

⟨o₁ | o₂, w, σ, κ⟩α         ↦  [choose(2, f, π, 0)α]       f(j) = ⟨oⱼ₊₁, w, σ, κ⟩α·j

⟨o₁ ; o₂, w, σ, κ⟩α         ↦  [⟨o₁, w, σ, commit(ℓ, κ)⟩α·L]       and D[ℓ] := ⟨o₂, w, σ, κ⟩α·R,  ℓ fresh
⟨pass, w, σ, commit(ℓ, κ)⟩α ↦  [⟨pass, w, σ, κ⟩α]                   and D := D ∖ ℓ

⟨get p, w, σ, κ⟩α           ↦  [⟨pass, σ(p), σ, κ⟩α]       if σ(p) is defined, otherwise []
⟨set p, w, σ, κ⟩α           ↦  [⟨match {p ≐ w}, σ, w, κ⟩α]

⟨match ∅, σ, w, κ⟩α         ↦  [⟨pass, w, σ, κ⟩α]
⟨match E, σ, w, κ⟩α         ↦  [⟨match E′, σ′, w, κ⟩α]     for a rule of §4.3 with one result
                            ↦  [choose(n, f, π, 0)α]       for a rule with n alternatives; f(j) is the j-th, at address α·j
                            ↦  []                          if no rule applies

⟨pass, w, σ, halt⟩α         ↦  []                          and emit the answer (w, σ)

choose(n, f, π, i)α         ↦  [f(π(i)), choose(n, f, π, i+1)α]    if i < n
                            ↦  []                                   if i = n
```

The matching thread picks equations with a fixed rule, for example
"deterministic rules first, then the leftmost equation". By §4.4 that choice
does not affect the answers.

**Exhaustion rule for `;`.** If `ℓ ∈ dom D` and no node in `Q` mentions ℓ
(no `commit(ℓ, …)` in any continuation, including inside alternatives not
yet released), then

```
⟨Q, D⟩  ⟹  ⟨Q · [D(ℓ)], D ∖ ℓ⟩
```

So the right arm runs only after the left arm has finished without an
answer. If the left arm runs forever without producing an answer, the right
arm never runs. That is inherent to soft cut, and no search order can
avoid it.

### 7.3 The seed

Each choice point's permutation is

```
π  =  perm(H(s, α), n)
```

where `s` is the program's seed, α is the choice point's address, and `H` is
a hash. Using addresses makes the order reproducible: the same seed gives
the same traversal, independently of the order in which BFS reaches nodes.

### 7.4 Properties to prove

- **Adequacy.** For every seed, the multiset of emitted answers equals
  `Ans(o)(w, σ)`.
- **The seed only orders.** This follows from adequacy.
- **Fairness.** Every node in `Q` is eventually stepped. Choice points
  release one child per turn, so even a choice point with 2⁶⁴ alternatives
  neither blocks the queue nor fills memory.

### 7.5 What the seed does and does not guarantee

At every choice point, the order of the alternatives is a uniformly random
permutation (or a pseudorandom one, for large n), chosen independently of
other choice points. The search is breadth-first, so shallower answers come
first, and the seed orders answers that are at the same depth.

**Uniformity is per choice point, not per answer.** For `A | B`, where `A`
has 1 answer and `B` has 1000, the answer from `A` is released first half
the time. Flattening nested operators (§3.2) makes each operator one choice
point, which removes the bias that nesting would add. Within a single match,
every answer is equally likely to be first when `(Op)` is used directly, but
not when the `(Pick)` refinements are used (see §11, "Fair and efficient
choice points").

---

## 8. Seeded permutations and unranking

### 8.1 `perm(key, n)`

- **Small n: Lehmer code** (the factorial number system). Each index
  `0 ≤ i < n!` corresponds to exactly one permutation:

  ```
  unrank_perm(i, xs):              # xs is a list of n items
      out = []
      for k = n down to 1:
          d, i = divmod(i, (k−1)!)
          out.append(xs.pop(d))
      return out
  ```

  Drawing each digit at random is Fisher–Yates.

- **Large n: a keyed pseudorandom permutation.** A seed of b bits can name
  at most 2ᵇ permutations, and 21! > 2⁶⁴, so for large n we don't try to
  index every permutation. Instead we use a keyed bijection on `0 … n−1`
  that can be evaluated at a single point and looks random. Swap-or-not
  (Hoang, Morris & Rogaway 2012) works for any n:

  ```
  swap_or_not(key, n, x):
      for r = 1 to R:                       # R ≈ 6·⌈log₂ n⌉
          K  = H(key, r) mod n
          x′ = (K − x) mod n                # x and x′ are partners
          if bit(H(key, r, max(x, x′))):    # one coin per pair → each round is a bijection
              x = x′
      return x
  ```

  Running the rounds in reverse inverts the permutation, which gives `rank`.
  A Feistel network with cycle-walking is an alternative.

### 8.2 Unranking the alternatives of each rule

| Rule | Alternatives | Alternative i |
|---|---|---|
| `\|` | 2 | arm i |
| list `(Op)`, k-ary | C(n+k−1, k−1) | weak composition of n into k parts, via the combinatorial number system (stars and bars) |
| set `\.`, k-ary | kⁿ | write i in base k; digit j says which operand gets the j-th element in canonical order |
| set `.`, k-ary | (2ᵏ − 1)ⁿ | write i in base 2ᵏ − 1; digit d means the non-empty subset of operands with bitmask d + 1 |
| `(Pick\.)` | \|S\| | `unrank i S` |
| `(Pick.)` | 2·\|S\| | element `unrank (i div 2) S`; the parity of i says whether it stays in the remainder |

---

## 9. Laws

**Get and set.**

```
get p  set p   ≡  get p        (when σ(p) is defined, match(p, σ(p), σ) = {σ}; when it isn't, both fail)
set p  get p   ≡  set p        (after matching, σ′(p) = w, so get rebuilds the same object)
```

**Control.** Sequencing is associative. `|` is associative and commutative
on multisets of answers. Sequencing distributes over `|` on both sides.
`;` is associative but not commutative, and it does **not** distribute
over sequencing: in general `(a ; b) c ≠ (a c) ; (b c)`.

**Operators.**

- `.` and `\.` are associative, with units `[]` and `{}`.
- On sets both are commutative, and `.` is idempotent.
- On lists, `\.` and `.` are the same operation.

---

## 10. Examples

| Program | Answers |
|---|---|
| `get 1 \| get 2` | object 1; object 2 |
| `(get [1] set [?x]) ; get 2` | `?x = 1` (the right arm never runs) |
| `get [1 2 3]  set ?x . [?y] . ?z` | 3: one per position of `?y` |
| `get ^u2  set {?x} \. ?r` | 4: each element once, `?r` = the rest |
| `get ^u2  set {?x} . ?r` | 8: each element twice, once with `?r = ^u2 ∖ {x}` and once with `?r = ^u2` |
| `get ^u2  set {?x} \. {?y} \. ?r` | 12: ordered pairs with `x ≠ y` |
| `get ^u2  set {?x ?y} . ?r` | 56: in general 4n(n−1) + 2n, including the 2n answers with `x = y` |
| `set ?w  get {?w} . ^u2  set ^u2` | succeeds iff the object is a member of u2; one membership check, no search |

Counting the 56: for x ≠ y there are 12 pairs, and `?r`
must contain the other two elements and may or may not contain x and y, so
12 · 4 = 48 answers. For x = y there are 4 elements with 2 choices each,
giving 8. The total is 56.

---

## 11. Deferred and open

**Deferred**

- **`def` / `exe`.** Recursion with fixpoint semantics. The core terminates
  today; recursion brings non-termination and the non-monotonicity of `;`.
- **Shuffle on lists.** Expressible with recursion. Could become a primitive
  so that all 2ⁿ splits form one choice point.
- **Random committed choice** (e.g. `!`): commit to one arm chosen by the
  seed.
- **Weights.** Generalise `perm` to a distribution over orderings, uniform
  by default. For weighted sampling without replacement, see
  Efraimidis–Spirakis. This affects only the order, never the answers.
- **Collecting answers into a set** (Hehner's packaging). Like `;`, it has
  to wait for exhaustion.
- **Special variables** (`@name/id`) and fresh symbols per scope.

**Open**

- **Fair and efficient choice points.** Take `get ^u2  set {?x ?y} . ?r`,
  which has 56 answers. "Without bias" means each of them should be equally
  likely to be released first. There are three ways to search:
  - **One `(Op)` choice point over every split.** Each of the 4 elements
    goes to a non-empty subset of the 3 operands, so there are 7⁴ = 2401
    alternatives, and 2345 of them fail. The 56 survivors come out in a
    uniform order. *Fair but wasteful*; hopeless for `^u64`.
  - **`(Pick.)` cascade.** Choose `?x` (8 alternatives), then `?y`. Nothing
    is wasted, but the branches are uneven: one kind of branch for `?x` has
    6 answers below it, the other has 8. An answer is released first with
    probability 1/48 or 1/64, depending on its branch. *Efficient but
    biased.*
  - **One choice point over exactly the answers.** Count them
    (4n(n−1) + 2n) and decode index i directly into (x, y, r). *Fair and
    efficient*, but it needs a counting formula and an unranking procedure
    for each pattern shape.

  The question is whether the third option can be done for every pattern,
  and if not, which patterns accept the bias or the waste.
- **Surface syntax.** The precedence of `.` vs `\.`, the syntax for types
  (`^uₙ`), and whether numbers are atoms.
- **Built-in intensional sets** beyond `^uₙ`, and deciding equality between
  two descriptions.

---

## References

- E. C. R. Hehner, *A Practical Theory of Programming* — bunches, sets,
  strings, lists.
- D. H. Lehmer, "Teaching combinatorial tricks to a computer" (1960) — Lehmer
  codes.
- D. E. Knuth, *TAOCP* Vol. 3 §5.1.1 (inversion tables) and Vol. 4A §7.2.1
  (generating permutations and combinations).
- V. T. Hoang, B. Morris, P. Rogaway, "An enciphering scheme based on a
  card shuffle" (CRYPTO 2012) — swap-or-not.
- J. Black, P. Rogaway, "Ciphers with arbitrary finite domains" (2002).
- A. Martelli, U. Montanari, "An efficient unification algorithm" (1982) —
  rule-based matching.
