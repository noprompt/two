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
   Each `set` is carried out through a *plan* that numbers its answers
   (§4.5).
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

### 4.5 Counting answers: plans

The rules in §4.3 say **which** answers a match has. To release those
answers in a fair order (§7), the machine needs to **number** them.

**Definition.** A *plan* for a matching problem `(p, w, σ)` is a number N
and a function

```
decode : {0, …, N−1} → Sub ∪ {⊥}
```

such that `decode` is a bijection from the accepted indices
`{ j | decode(j) ≠ ⊥ }` onto `match(p, w, σ)`. This is the *plan law*.

- **Acceptance rate:** `|match(p, w, σ)| / N`. A plan is *exact* when the
  rate is 1, i.e. it never returns ⊥.
- **Every problem has an exact plan.** Listing all the answers is one, but
  it costs as much as full enumeration. What we want are plans where N and
  `decode(j)` are cheap to compute.

**Exact plans for common shapes.** Write `n⁽ᵏ⁾ = n(n−1)⋯(n−k+1)`, and let
`S(m, k)` be the Stirling numbers of the second kind.

| Pattern, against an n-element set or length-n list | N |
|---|---|
| `{?x₁} . … . {?xₘ} . ?r₁ . … . ?rᵥ` | Σₖ S(m,k) · n⁽ᵏ⁾ · (2ᵛ − 1)ⁿ⁻ᵏ · 2ᵛᵏ |
| `{?x₁} \. … \. {?xₘ} \. ?r₁ \. … \. ?rᵥ` | n⁽ᵐ⁾ · vⁿ⁻ᵐ |
| any *linear* list pattern (no repeated variable) | a table computed over (operand, position), in polynomial time |

Derivation of the first row: group the answers by k, the number of distinct
values among the x's. Then:
1. there are `S(m, k)` ways to decide which x's are equal;
2. there are `n⁽ᵏ⁾` ways to give those k groups distinct elements;
3. each element covered by some x can be in any subset of the rest
   variables (`2ᵛ` ways), and each uncovered element must be in at least one
   (`2ᵛ − 1` ways).

`decode` follows the same steps: find k by subtracting group sizes, then
decode a set partition (a restricted growth string), then a sequence of
distinct elements, then one digit per element. For `get ^u2 set {?x ?y} . ?r`
this gives 8 + 48 = 56. `doc/count.py` checks both formulas and the decoder
against brute-force enumeration for all n ≤ 4, m ≤ 3, v ≤ 2.

**Exact plans for nested set patterns.** The pattern
`p₁ ⊙ … ⊙ pₖ` (⊙ is `.` or `\.`) must be **linear**: no variable occurs
twice. Each operand must be either a singleton `{qⱼ}`, where `qⱼ` is any
pattern with its own plan (a variable, an atom, or another nested set
pattern), or a rest variable. Say there are m singletons and v rest
variables, and the object has n elements e₀ … eₙ₋₁ in canonical order.

1. **Inner counts.** Compute `cⱼ(e) = count(qⱼ, e)` for every element and
   singleton by calling the plan recursively. Because the pattern is
   linear, once each singleton has its element, the number of answers is a
   product of inner counts.
2. **Walk the elements.** Each element decides which singletons it fills
   (a set B) and which rest variables it goes into. Between elements, only
   U, the set of singletons already filled, needs to be remembered.

   | Operator | Element fills no singleton | Element fills the singletons in B ≠ ∅ |
   |---|---|---|
   | `.` | 2ᵛ − 1 ways (some non-empty set of rest variables) | 2ᵛ · ∏_{j∈B} cⱼ(e) |
   | `\.` | v ways (exactly one rest variable) | cⱼ(e), and only if B = {j} |

   ```
   D[n][U] = 1 if U = all singletons, otherwise 0
   D[i][U] = Σ_B  weight(eᵢ, B) · D[i+1][U ∪ B]        over B disjoint from U
   N       = D[0][∅]
   ```

3. **Decode** with the same table. At each element, try the choices of B
   in a fixed order and subtract each count `weight · D[i+1][U ∪ B]` until
   the index falls inside one. Split the leftover index into digits: one for
   the element's rest variables, and one per filled singleton j in base
   cⱼ(e), which is the index of that singleton's inner answer. Decode the
   inner answers recursively.

*Example.* `set { {?a} . ?b } \. ?r` against `S = {{1 2} {3} {}}`: m = 1,
v = 1, disjoint. The inner counts of `{?a} . ?b` are 0 for `{}`, 4 for
`{1 2}` and 2 for `{3}`.

| i | Element | D[i][∅] | D[i][{1}] |
|---|---|---|---|
| 3 | (end) | 0 | 1 |
| 2 | `{3}` | 1·0 + 2·1 = 2 | 1 |
| 1 | `{1 2}` | 1·2 + 4·1 = 6 | 1 |
| 0 | `{}` | 1·6 + 0 = **6** | 1 |

Decoding gives each of the 6 answers once:

| i | `?a` | `?b` | `?r` |
|---|---|---|---|
| 0 | 3 | `{}` | `{{} {1 2}}` |
| 1 | 3 | `{3}` | `{{} {1 2}}` |
| 2 | 2 | `{1}` | `{{} {3}}` |
| 3 | 2 | `{1 2}` | `{{} {3}}` |
| 4 | 1 | `{2}` | `{{} {3}}` |
| 5 | 1 | `{1 2}` | `{{} {3}}` |

*Cost.* The table has n · 2ᵐ entries. Filling it takes about n · 3ᵐ steps
for `.` and n · m · 2ᵐ for `\.`, plus the inner counts. That is polynomial
in the size of the object and exponential only in the number of singletons
in the pattern.

*Shortcut for copies of one pattern.* When every singleton has the same
inner counts c(e), as in `{?x ?y}`, only the number of filled singletons
matters, and the table shrinks to n · m entries. In generating-function
form, where `[tᵐ]` is the coefficient of tᵐ:

```
.  :   N = m! · [tᵐ] ∏ₑ ( (2ᵛ − 1) + 2ᵛ (exp(c(e)·t) − 1) )
\. :   N = m! · [tᵐ] ∏ₑ ( v + c(e)·t )
```

With c = 1 everywhere this gives the formulas in the table above (56 for
`{?x ?y} . ?r` on 4 elements). For `\.` it is m! times an elementary
symmetric polynomial of the inner counts.

`doc/nested.py` checks the table and decoder against brute-force
enumeration on 3000 random nested patterns and objects. `doc/egf.py`
checks the shortcut against the table.

**No efficient exact plans in general.**

- *Non-linear patterns* (a variable occurring twice): deciding whether
  **any** answer exists is NP-complete, for lists (Angluin 1980, pattern
  languages) and for sets (Benanav, Kapur & Narendran 1987, matching modulo
  associativity and commutativity). Counting is at least as hard.
- *Linear set patterns*: counting is #P-hard. Encode each row of a 0/1
  matrix as a list-shaped element of S, and let `pⱼ` match the lists with a
  1 in column j, using fresh variables everywhere else. Then
  `{p₁} \. … \. {pₙ}` has one answer per perfect matching, so N is the
  matrix's permanent (Valiant 1979). This needs a pattern with as many
  singletons as the object has elements. For a fixed pattern, the nested
  plan above is polynomial in the size of the object.

**Relax-and-reject plans.** These work for any pattern:
1. Replace each element pattern `qⱼ` inside a singleton by a fresh variable
   `zⱼ`, giving a relaxed shape with an exact plan `(Nᵣ, decodeᵣ)`.
2. Let M be an upper bound on the number of answers of the remaining
   equations `qⱼ ≐ zⱼ`.
3. Set `N = Nᵣ · M`. To compute `decode(j)`, write `(r, t) = divmod(j, M)`,
   take `decodeᵣ(r)`, solve the remaining equations, and return their t-th
   answer in canonical order, or ⊥ if there are fewer than t + 1.

This satisfies the plan law: an answer σ′ determines the value of every
`zⱼ`, so it fixes r, and the canonical order fixes t. One choice point
over every `(Op)` split is the crudest relax-and-reject plan.

| Tier | When | Acceptance rate |
|---|---|---|
| exact | linear list patterns; linear nested set patterns (cost exponential in the number of singletons) | 1 |
| relax and reject | everything | `\|match\| / (Nᵣ · M)` |
| approximate (optional) | permanent-like cases | approximately uniform (Jerrum, Sinclair & Vigoda 2004) |

#### Example: a relax-and-reject plan

```
object:   S = {[1 2]  [3]  []}
pattern:  set {?x . ?y} \. ?r
```

Pick one element of S, split it into `?x . ?y`, and let `?r` be the other
elements. The true answers: `[]` splits 1 way, `[1 2]` splits 3 ways and `[3]`
splits 2 ways, so there are **6**.

1. **Relax.** Replace `?x . ?y` with a fresh `?z`. The relaxed pattern
   `{?z} \. ?r` has an exact plan (m = 1, v = 1) with Nᵣ = 3·1² = 3.
   `decodeᵣ(r)` sets `?z` to the r-th element in canonical order (`[]`,
   `[1 2]`, `[3]`) and `?r` to the other two. The leftover equation is
   `?x . ?y ≐ z`.
2. **Bound.** `?x . ?y ≐ z` has |z| + 1 answers. The longest list in S has
   length 2, so **M = 3**. This is computed from S without solving anything.
3. **Number the slots.** N = Nᵣ · M = 9. Slot j means `(r, t) = divmod(j, 3)`:
   the t-th answer of the leftover equation, ordered by where the cut falls.

   | j | r | t | `?z` | `?x` | `?y` | `?r` | |
   |---|---|---|---|---|---|---|---|
   | 0 | 0 | 0 | `[]` | `[]` | `[]` | `{[1 2] [3]}` | ✓ |
   | 1 | 0 | 1 | `[]` | | | | ⊥ (only 1 split) |
   | 2 | 0 | 2 | `[]` | | | | ⊥ |
   | 3 | 1 | 0 | `[1 2]` | `[]` | `[1 2]` | `{[3] []}` | ✓ |
   | 4 | 1 | 1 | `[1 2]` | `[1]` | `[2]` | `{[3] []}` | ✓ |
   | 5 | 1 | 2 | `[1 2]` | `[1 2]` | `[]` | `{[3] []}` | ✓ |
   | 6 | 2 | 0 | `[3]` | `[]` | `[3]` | `{[1 2] []}` | ✓ |
   | 7 | 2 | 1 | `[3]` | `[3]` | `[]` | `{[1 2] []}` | ✓ |
   | 8 | 2 | 2 | `[3]` | | | | ⊥ |

   Six slots are accepted and three rejected, so the acceptance rate is
   6/9. `?z` is scaffolding and is dropped from the answers. The plan law
   holds: an answer fixes z = x ++ y, which fixes r, and the position of the
   cut fixes t.
4. **Run.** `set` opens `choose(9, f, π, 0)` (§7.2). For example, with
   π = `4 3 8 5 1 6 2 7 0` the machine releases slots 4, 3, (8 rejected), 5,
   (1 rejected), 6, (2 rejected), 7, 0: all 6 answers in 9 turns. π is a
   uniformly random order of the 9 slots, so the 6 accepted slots are in a
   uniformly random order too, and each answer is equally likely to come
   first. The first answer arrives after (N+1)/(A+1) = 10/7 ≈ 1.4 turns on
   average.

**The role of M.**

- **M too small breaks the plan law.** With M = 2, slot (1, 2) does not
  exist, so `?x = [1 2], ?y = []` is never produced.
- **M too large costs turns but not fairness.** With M = 10, N = 30 and the
  acceptance rate is 6/30. The order is still uniform.
- **Elements that cannot match at all** are rejected in all of their M
  slots. If the element pattern were `[?a ?b]`, every slot for `[]` and
  `[3]` would be ⊥.

**When relax-and-reject is needed.** This example also has a cheap exact
plan. The leftover counts (1, 3, 2) are easy to compute, so the answers can
be laid out back to back (0 for `[]`, 1–3 for `[1 2]`, 4–5 for `[3]`) and
decoded by subtracting counts, giving N = 6 with nothing rejected.
Relax-and-reject is the fallback for when the leftover counts are expensive
to compute but easy to bound, such as an element pattern that is itself a
permanent-shaped set pattern.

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
ν ∈ Node   ::=  θ
             |  choose(n, f, π, i)α              a lazy choice point
State      ::=  ⟨Q, D⟩                           Q a queue of nodes,
                                                 D : Label ⇀ Thread, the deferred right arms of `;`
```

- **α is an address**, a path of child indices from the root. It keys the
  seed of each choice point (§7.3).
- **A choice point** `choose(n, f, π, i)α` has n slots. `f(j)` builds the
  node list for slot j on demand: one node, or none when the slot is
  rejected. π is the seeded permutation of `0 … n−1`, and i is the number of
  slots already released.

### 7.2 Steps

One step removes the head of `Q`, rewrites it to a list of nodes, and
appends those nodes to the back of `Q`. An empty list means that thread
failed.

```
⟨o₁ o₂, w, σ, κ⟩α           ↦  [⟨o₁, w, σ, then(o₂, κ)⟩α]
⟨pass, w, σ, then(o, κ)⟩α   ↦  [⟨o, w, σ, κ⟩α]

⟨o₁ | o₂, w, σ, κ⟩α         ↦  [choose(2, f, π, 0)α]       f(j) = [⟨oⱼ₊₁, w, σ, κ⟩α·j]

⟨o₁ ; o₂, w, σ, κ⟩α         ↦  [⟨o₁, w, σ, commit(ℓ, κ)⟩α·L]       and D[ℓ] := ⟨o₂, w, σ, κ⟩α·R,  ℓ fresh
⟨pass, w, σ, commit(ℓ, κ)⟩α ↦  [⟨pass, w, σ, κ⟩α]                   and D := D ∖ ℓ

⟨get p, w, σ, κ⟩α           ↦  [⟨pass, σ(p), σ, κ⟩α]       if σ(p) is defined, otherwise []
⟨set p, w, σ, κ⟩α           ↦  [choose(N, f, π, 0)α]       (N, decode) a plan for (p, w, σ);
                                                           f(j) = [⟨pass, w, decode(j), κ⟩α·j]  if decode(j) ≠ ⊥
                                                           f(j) = []                            otherwise

⟨pass, w, σ, halt⟩α         ↦  []                          and emit the answer (w, σ)

choose(n, f, π, i)α         ↦  f(π(i)) · [choose(n, f, π, i+1)α]   if i < n
                            ↦  []                                   if i = n
```

**`set` is a single step.** Matching is no longer carried out by the
machine one rule at a time. The rules of §4.3 remain the specification of
`match`, and they are what plans are proved correct against. The machine
takes one step that opens a choice point over the plan's slots. Why this is
necessary is explained in §7.5.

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
  release one slot per turn, so even a choice point with 2⁶⁴ slots neither
  blocks the queue nor fills memory. A rejected slot uses up a turn of its
  choice point but no one else's.
- **Fair order within a match.** For any plan, if π is a uniformly random
  permutation, the answers of a single `set` are released in a uniformly
  random order. *Proof:* a uniformly random permutation of `0 … N−1`, kept
  only at the accepted indices, is a uniformly random order of those
  indices, and `decode` maps them one-to-one onto the answers.
- **Cost of a plan.** Releasing every answer takes N turns. The first
  answer arrives after `(N + 1)/(A + 1)` turns on average, where A is the
  number of answers.

### 7.5 What the seed does and does not guarantee

At every choice point, the order of the alternatives is a uniformly random
permutation (or a pseudorandom one, for large n), chosen independently of
other choice points. The search is breadth-first, so shallower answers come
first, and the seed orders answers that are at the same depth.

**Within a single `set`, the order is uniform over answers** (§7.4), for
any plan. Exact plans cost nothing extra; relax-and-reject plans cost
rejected slots, but are never less fair.

**Why matching can't stay a sequence of small steps.** If each matching rule
were a machine step, the answers of one match would sit at the ends of
derivations of different lengths. BFS releases shallower answers first, so
the order would depend on the shape of the derivation, which is exactly the
1/48-vs-1/64 bias of the `(Pick)` cascade. No local rule at the choice
points can undo that, because the answers come out of different subtrees at
different times. Making `set` one step puts all of its answers at the same
depth, so a single seeded permutation orders them.

**Across choice points, uniformity is per choice point, not per answer.**
For `A | B`, where `A` has 1 answer and `B` has 1000, the answer from `A` is
released first half the time. Fixing this would mean counting the answers
of whole programs, which is at least as hard as counting answers of a
match.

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

### 8.2 Building blocks for plans

Plans (§4.5) combine these. Each row numbers the alternatives of one rule
of §4.3.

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

- **Better plans.** Exact plans for constant set operands (e.g.
  `{1} . ?r`, where the constant's elements are forced into that operand)
  and for mixed operators within one level (e.g. `({?a} \. ?b) . ?c`, where
  an operand matches a subset rather than one element). Which other pattern
  shapes have exact plans? What is the best relaxation for a given pattern, and how good a
  bound M can be found cheaply? When are approximate plans acceptable?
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
- A. Nijenhuis, H. S. Wilf, *Combinatorial Algorithms* (1978) — ranking and
  unranking by the recursive method.
- D. Angluin, "Finding patterns common to a set of strings" (1980) — matching
  non-linear list patterns is NP-complete.
- D. Benanav, D. Kapur, P. Narendran, "Complexity of matching problems"
  (1987) — matching modulo associativity and commutativity is NP-complete.
- L. G. Valiant, "The complexity of computing the permanent" (1979).
- M. Jerrum, A. Sinclair, E. Vigoda, "A polynomial-time approximation
  algorithm for the permanent of a matrix with non-negative entries" (2004).
