# Two: core semantics (draft)

Two is a language for exploring a search space **honestly** and **without
bias**:

- *Honestly*: matching returns exactly the inputs construction could have
  used. No answers are missing, and none are extra.
- *Without bias*: the search is breadth-first, and a seed decides only the
  order in which alternatives are tried. It never adds or removes answers.

This document fixes the core: objects, patterns, `get`/`set`, control
(`|`, `;`, blocks, `exe`), custom variables, declarations (modules, words,
symbols) and builtins. Weights, random committed choice and collecting
answers are deferred, and the open questions are collected in §11. §12
and §13 are about implementations: memory, and native extensions.

For every pattern used with `get` and `set`, with answers produced by the
interpreter, see `doc/patterns.md`.

Notation is plain Unicode so it renders anywhere. Surface syntax is
provisional; where it is undecided, the abstract syntax is used. Items marked
*(proposed)* have been suggested but not yet confirmed.

---

## 1. Principles

1. **Small core.** Patterns are built from a few constructors. Longer forms
   are abbreviations that expand into the core and add no rules.
2. **One sort.** `?` variables only ever stand for objects, and objects
   never contain variables. Custom variables (§5.3) hold state, but only
   through a protocol of ordinary controls.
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
6. **Three layers, one job each.** Patterns build and match, controls run,
   declarations name. There are no conjunction or disjunction patterns: logic
   lives in controls, at the cost of more lines and the gain of simpler
   semantics. Definitions live only in the declaration layer.
7. **No booleans.** Success and failure are the truth values. Comparison
   comes from matching: equality from `set`, order from `.` (and from `max`,
   if adopted; §3.3).
8. **Relevance is downstream.** The language does not decide which answers
   are useful. Every way a match succeeds is an answer, even when two of
   them look alike: `"aaa"` against `many(in({"a" "aa"}) ?'n ?'n)` gives
   `?'n = 2` twice, once for each way of reading it, because both are part
   of the space. Choosing among answers, or limiting how much of the space
   is explored, is the job of the tools built for it (`one`, `any`, the
   seed, `--first`), not of the matching rules.

---

## 2. Objects

```
a ∈ Atom  =  Sym ∪ Num ∪ Float               symbols, integers and floats
c ∈ Const                                    named objects, e.g. ^u2
w ∈ Obj  ::=  a
           |  [w₁ … wₙ]                       list,  n ≥ 0
           |  "c₁ … cₙ"                        string of n ≥ 0 code points
           |  x"b₁ … bₙ"                       bytes, n ≥ 0
           |  {w₁ … wₙ}                       set,   n ≥ 0, no duplicates, unordered
           |  (u v)                           entry: the key u bound to the value v
           |  <w₁ … wₙ>                       vector, n ≥ 0: a fixed size, never equal to a list
```

- **Symbols belong to a module.** `Sym = Path × Name`. `:true` written
  inside module `json` is the symbol `json:true`, which is different from
  `yaml:true` (§5.4).
- **Numbers have a fixed number of bits.** Every number belongs to some
  `^uₙ = {0, …, 2ⁿ − 1}` or `^iₙ = {−2ⁿ⁻¹, …, 2ⁿ⁻¹ − 1}`, so every type is
  finite. A literal may be negative (`-32700`); a number the matcher has to
  *discover* is unsigned unless a signed width is written (below, §3.3). Equality ignores width:
  `get 2^u2  set 2^u3` succeeds. A number is checked against its innermost
  enclosing width, and against **64 bits** (the host's word size) when none
  is written (`−2⁶³` up to `2⁶⁴ − 1`, so both `^u64` and `^i64` fit), so
  `get 18446744073709551615 . 1` fails but
  `get (18446744073709551615 . 1)^u65` succeeds. Floats default to `f64`
  the same way (below). Where the width lives is open (§11); the
  interpreter puts it in the pattern. A width n is at most 2²⁴
  (`^u16777216`), since its bounds are exact integers of n bits; a larger
  one is a syntax error ("width too large"). A number written with letters after it (`12x`) is a syntax
  error that quotes the whole token ("malformed number 12x").
- **Strings are their own kind.** A string is a sequence of Unicode code
  points, written `"…"`, and is never equal to a list: `"ab"` is not
  `[97 98]`. `.` on strings is concatenation, with the same splits as
  lists. `char(p)` is a one-character string whose code point is the
  number `p`, which connects strings to numbers:
  `set char(?'c) . ?'rest` takes the first character's code point, and
  `get char(65)` builds `"A"`. Reading and writing (`std/io!read`, `std/io!write`)
  use UTF-8.
- **Bytes are their own kind.** A bytes object is a sequence of bytes,
  written in hex, `x"89504e47"` (two digits a byte, spaces allowed), or in
  ASCII with escapes, `b"PNG\r\n\x00"`; it prints in hex. It is never equal
  to a string or a list, and a slice shares storage. `.` joins bytes and
  `set` splits them, as for strings; `byte(p)` is one byte whose value is
  the number `p`, as `char(p)` is one character; and `std/bytes^byte` is
  the set of the 256 one-byte values.
  - **Binary encodings are two-way patterns.** `u32le(p)` is the number
    `p` as four bytes, least significant first: `get` encodes and `set`
    decodes. The integers are `u8`, `i8`, and `u16`, `u32`, `u64`, `i16`,
    `i32`, `i64` followed by `le` or `be`; the floats are `f32le`, `f32be`,
    `f64le`, `f64be`; text is `utf8`, `latin1`, `utf16le`, `utf16be`. Each
    is a bijection between its values and their bytes, so the law of §4
    holds exactly, with one exception: Two has one NaN, so every NaN bit
    pattern reads as `nan`, and `nan` writes back as one of them. A number
    that does not fit, or bytes that do not decode, fail.
  - **One pattern parses a format and writes it.**
    `b"DATA" . u16le(?'count) . u32le(?'offset) . ?'rest` reads a header
    with `set` and builds one with `get`. Bit fields need nothing more than
    arithmetic: `set u8(16 * ?'hi^u4 + ?'lo^u4)` takes a byte's two halves
    apart.
  - **`sized(n p)`** is `p` with exactly `n` elements (bytes, characters
    or list items). With `n` known it takes exactly that many, so
    length-prefixed data is `u16be(?'n) . sized(?'n ?'body) . ?'rest`; with
    `n` unknown it binds the length. Bytes are split left to right, and a
    count bound by an earlier part fixes the length of a later one, so this
    takes one slice, not a search.

  ```
  get u32be(1)                                   x"00000001"
  get x"feff"  set i16le(?'n)                    ?'n = -2
  get x"68c3a96c6c6f"  set utf8(?'t)             ?'t = "héllo"
  get x"0003616263ffff"  set u16be(?'n) . sized(?'n utf8(?'text)) . ?'rest
                                                 ?'text = "abc", ?'rest = x"ffff"
  get x"a7"  set u8(16 * ?'hi^u4 + ?'lo^u4)      ?'hi = 10, ?'lo = 7
  ```

  The pure words of `std/bytes` are `length`, `at` (`[bytes i]`, a number),
  `slice` (`[bytes i j]`), `list` and `from-list` (to and from a list of
  numbers), and `hex` and `from-hex` (to and from text). `std/bits` has the
  bit operations on integers: `and`, `or`, `xor` (`[a b]`), `shl`, `shr`
  (`[a n]`), `not` (`[a width]`) and `count` (the number of one bits).
- **Floats are values with a width, like integers.** `1.5`, `1e-3`, `inf`,
  `-inf` and `nan` are floats: their own kind, never equal to an integer
  (`1` is not `1.0`, and `1 + 1.5` is a mix of kinds). A format is the
  finite set of values that many bits can hold: `^f16`, `^f32`, `^f64` (the
  default) and the two 8-bit formats of machine-learning hardware, `^f8`
  (E4M3, also written `^f8e4m3`) and `^f8e5m2`. As with integers the
  object is the value and the width is a check: `1.5^f32` and `1.5` are
  the same object, `0.1^f32` is the float32 nearest to 0.1, and
  `set ?'x^f32` fails on 0.1, which float32 cannot hold.
  Decimal literals round to nearest, ties to even, in their format for
  any exponent. Overflow gives signed infinity, or the signed largest
  finite magnitude in E4M3. Underflow below half the smallest subnormal
  gives signed zero. A zero mantissa keeps its sign for any exponent.
  - **Equality is by bits, and the order is totalOrder:**
    `-inf < … < -0.0 < 0.0 < … < inf < nan`. So `nan` equals `nan` (there
    is one NaN) and `-0.0` is not `0.0`. Matching needs equality to be
    reflexive, which IEEE's comparison is not; that comparison, where
    `-0.0` equals `0.0` and `nan` compares with nothing, is the word
    `std/float.lt` and its relatives.
  - **`get` computes as IEEE 754 says:** `+` and `*` round to nearest (ties
    to even) in the format in force, the innermost enclosing `^f…`, and
    they go left to right, since float addition is not associative: the
    order written is the order computed. `^f8` has no infinities, so it
    saturates. `max` and `min` follow totalOrder.
  - **`set` shows the rounding.** With one unknown operand the computation
    is monotone in it, so the values that give the target form one run of
    the format, found by binary search; each is an answer. With two
    unknowns the first is tried at every value of its format, which must
    be small (`^f8`).

  ```
  get 0.1 + 0.2                        0.30000000000000004
  get (0.1 + 0.2)^f32                  0.30000001192092896
  get 1e16 + 1.0                       1e+16
  get (448.0 + 448.0)^f8               448.0     (saturates)
  get 3.0  set ?'a + 1.0               ?'a = 2.0 and 1.9999999999999998: both round to 3.0
  get 1.0  set 3.0 * ?'a               ?'a = 0.3333333333333333 and 0.33333333333333337
  get 7.0  set 2.0 * ?'a + 1.0         ?'a = 3.0
  get 2.0  set (?'a + ?'b)^f8          331 pairs
  get in(^f8)                          all 255 values (E4M3's 256 bit patterns, with one NaN)
  get 2.0 * <1.5 2.5> + <0.5 0.25>     <3.5 5.25>
  ```

  Vectors of floats work as vectors of integers do, and `std/vec` takes
  both. What is not an operator is a pure word of `std/float`, on `f64`:
  `sub`, `div`, `rem`, `pow`, `neg`, `abs`, `sqrt`, `exp`, `log`, `sin`,
  `cos`, `tan`, `asin`, `acos`, `atan`, `atan2` (binary words take
  `[a b]`); the comparisons `lt`, `le`, `eq`, `ne`, which pass `[a b]`
  through when it holds; `floor`, `ceil`, `trunc`, `round` to an integer;
  `from-int`; `is-nan`, `is-finite`; `parse` and `show` for text; `bits`
  and `from-bits`; and the constants `pi` and `e`. `std/float.parse`
  rounds decimal text to the nearest `f64`, ties to even, for any
  exponent. Overflow gives `inf` or `-inf`, and underflow below half the
  smallest subnormal gives `0.0` or `-0.0`. A zero mantissa keeps its sign
  for any exponent.

  Not yet: matching `max(…)`/`min(…)` of floats with an unknown operand,
  matching against known operands that are `inf` or `nan` (outside `^f8`),
  and rounding modes other than nearest-even.
- **Maps are sets of entries.** There is no separate map kind. An entry
  `(u v)` binds a key to a value, and the one rule is that **no set contains
  two entries with the same key**. A "map" is a set whose elements are
  entries, such as the details of an error:
  `[mod:error {("key" "value")}]`. Sets may mix entries with anything else
  (`{("foo" "bar") 1 :x}`), and an entry is also a value on its own.
  Because of the rule, looking up a known key, `set {(?'k ?'v)} \. ?'rest`
  with `?'k` bound, has at most one answer, and with indexing (below) it is
  a binary search. In a pattern, `( )` with one item groups and with two is
  an entry, so `(?'c + 1)` is a number and `("a" 1)` an entry; `( )` with
  three items is an error.
- **Vectors have a fixed size.** `<1 2 3>` is a vector: never equal to the
  list `[1 2 3]`, and never longer or shorter. Vectors behave like numbers,
  one component at a time: `+` and `.` add vectors of one size elementwise,
  `*` scales one vector by numbers, and each component keeps its width.
  Matching does the same in reverse, component by component, so a vector's
  answers are the product of its components' answers:

  ```
  get <1 2 3> + <4 5 6>        <5 7 9>
  get 2 * <1 2 3>              <2 4 6>
  get <1 2> + <1 2 3>          none: different sizes
  get <3 4>  set ?'a + ?'b      the 4 × 5 = 20 ways, component by component
  get <6 9>  set 3 * ?'v        ?'v = <2 3>
  get <6 9>  set ?'k * <2 3>    ?'k = 3
  get <<1 2> <3 4>> + <<10 20> <30 40>>   <<11 22> <33 44>>
  ```

  A matrix is a vector of vectors, and its shape can be declared as a set
  (§5.4): `^m2 <in(^v2) in(^v2)>`. Sets of points and maps don't clash:
  `{<1 2> <1 3>}` is two points, since only entries have keys. Dot
  products and matrix multiplication are words, not operators: matching
  against a product of matrices would mean enumerating factorizations.
  They are in the built-in module `std/vec` (`req std/vec`), whose words
  are pure, and give no answer for a wrong shape or size, an index out of
  range, or a result outside the default range:

  | Word | Object in | Answer |
  |---|---|---|
  | `std/vec.size` | a vector | its number of components |
  | `std/vec.at` | `[v i]` | component `i`, counting from 0 |
  | `std/vec.with` | `[v i x]` | `v` with component `i` replaced by `x` |
  | `std/vec.dot` | `[a b]` | the dot product |
  | `std/vec.cross` | `[a b]` | the cross product of two 3-vectors |
  | `std/vec.matmul` | `[A B]` | the matrix product; `B` may be a vector |
  | `std/vec.transpose` | a matrix | its transpose |
  | `std/vec.zeros` | `n` | the zero vector of size `n` |
  | `std/vec.identity` | `n` | the `n` × `n` identity matrix |
  | `std/vec.from` | a list | the vector of its elements |
  | `std/vec.list` | a vector | the list of its components |

  ```
  get [<<0 -1> <1 0>> <3 4>]  exe std/vec.matmul      <-4 3>   (a quarter turn)
  get [<3 4> <3 4>]  exe std/vec.dot                  25
  ```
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
  Float widths support the same operation. For example, removing 1.0 from
  `^f64` prints as `^f64 minus {1.0}`. Exceptions print in canonical order
  and use the equality of `set`: `nan` removes the single NaN, and `0.0`
  and `-0.0` can be removed independently. A singleton that picks a
  constant outside the width has no match.

  **Character sets** are sets declared by the built-in modules `std/ascii`,
  `std/latin1` and `std/unicode` (§5.4), so a file says `req std/ascii` and
  writes `std/ascii^digit`. There is no bare `^digit`: the module says which
  repertoire is meant, so ASCII and Unicode never get confused, and the
  names compose without multiplying.

  | Module | Sets |
  |---|---|
  | `std/ascii` | `^char` (0–127), `^digit`, `^lower`, `^upper`, `^alpha`, `^alnum`, `^xdigit`, `^space` (space, tab, newline, vertical tab, form feed, carriage return), `^blank` (space, tab), `^punct`, `^graph`, `^print`, `^control` (0–31 and 127, as C's `iscntrl`) |
  | `std/latin1` | `^char` (0–255) |
  | `std/unicode` | `^char` (all 1,112,064 characters), `^assigned`, `^letter`, `^upper`, `^lower`, `^digit` (decimal digits of every script), `^number`, `^punct`, `^symbol`, `^mark`, `^space` (White_Space), `^control`, `^id-start`, `^id-continue` (UAX #31) |

  The Unicode sets come from the Unicode Character Database, version 15.1
  (`interp/tools/gen_unicode.py`). Their elements are one-character
  strings, so `set in(std/ascii^alpha)` tests a character and
  `^(many(in(std/unicode^lower)))` is every lowercase word. Small ones are
  listed sets and print by name; large ones are code point intervals, which
  is enough for membership (by binary search), `S ∖ {w}`, union and lazy
  enumeration.

  `^(p)` (§3.3) is the other kind: the set of every string or list `p`
  describes, which can be infinite, such as `^("ab" . many("c"))`. For these
  `size` and `unrank` do not exist, so the principle is **every test is
  finite** rather than every set: membership, `S ∖ {w}` and union with
  members it is missing are decided directly, and a step that would have to
  list the members is an error, not a search that never ends.

- **Canonical order.** There is a fixed total order on objects, used only as
  a reference for unranking. One choice is: numbers, then symbols (by path,
  then name), then strings, then lists, then entries (by key, then value),
  then sets, with each group compared lexicographically.
  The seeded permutations of §8 make the choice of order irrelevant to the
  answers.
- **Indexing (an implementation guarantee).** Listed sets are kept in
  canonical order. Kinds come in blocks, and lists compare element by
  element, so the elements that can match a singleton pattern `{q}` form
  one contiguous run whenever `q`:
  - is ground (exact lookup);
  - starts with known list elements, written as constants or as variables
    already bound when matching starts (all pairs `["key" …]`, or all
    `[k …]` for a bound `?'k`);
  - is a string starting with known text (`"app" . ?'s`);
  - is an entry with a known key (entries sort by key);
  - has a known kind (all lists, all numbers, …).

  An implementation finds that run by binary search, so matching never
  considers elements that cannot match: looking for a pair skips every
  number, and looking up a known key in a map examines one element.
  Indexing never changes the answers or their fairness, because it only
  removes candidates that would fail. In terms of plans (§4.5), it is a
  tighter relaxation for free. A lookup by a later position (`[?'k "value"]`)
  gets no help from this order and would need a second index.

---

## 3. Patterns and substitution (`get`)

### 3.1 Core patterns

```
x ∈ Var                                       ?'x   (the built-in kind ?)
p ∈ Pat  ::=  a | c | x
           |  "…" | char(p)                   string literal, one-character string with code point p
           |  in(p)                           any element of the set p (p is an input)
           |  [] | [p]                        empty list, singleton list
           |  {} | {p}                        empty set,  singleton set
           |  (p q)                           entry
           |  <p₁ … pₙ>                       vector
           |  p . p                           union
           |  p \. p                          disjoint union
σ ∈ Sub  =  Var ⇀ Obj                         finite, always ground
```

Patterns may also contain custom variables `@K'i` (§5.3). Before matching
or building, each occurrence is replaced by a fresh `?` variable, so this
section and §4 only ever deal with `?` variables.

### 3.2 Abbreviations

| Form | Means |
|---|---|
| `[p₁ … pₙ]` | `[p₁] . … . [pₙ]` |
| `{p₁ … pₙ}` | `{p₁} . … . {pₙ}` |
| `p₁ ⊙ p₂ ⊙ … ⊙ pₖ` | one k-ary node, where ⊙ is `.` or `\.` |

`.` and `\.` are associative (§9), so nested uses of the **same** operator
are flattened into a single k-ary node. Mixing `.` and `\.` in one
expression needs parentheses until precedence is decided.

Note that `{?'x ?'y}` is `{?'x} . {?'y}`, so it does **not** require
`?'x ≠ ?'y`. Because `{1 1} = {1}`, `x = y` is a legitimate solution.

### 3.3 Union and disjoint union, by kind

Disjointness is about **addresses**: positions for lists, elements for
sets.

| Kind | Address | `p . q` builds | `p \. q` builds |
|---|---|---|---|
| list | position | catenation | catenation (positions never overlap) |
| string | position | concatenation | concatenation |
| set | element | `A ∪ B`, undefined if it would hold two entries with one key | `A ∪ B` if `A ∩ B = {}`, otherwise undefined |
| number | (a number n is a list of n identical items) | `+`, undefined on overflow | the same as `.` |

Both operands and the result must be of the same kind. Otherwise the
result is undefined.

**`+`.** On numbers `.` is addition, and `+` is the same operation
restricted to numbers: `get 2 + 3` and `get 2 . 3` are both 5, but
`get [1] + [2]` fails where `get [1] . [2]` gives `[1 2]`. Programs use `+`
for arithmetic, to say which they mean; `.` stays the general monoid
operation.

**Numbers behave like lists.** Under `+`, ℕ is the free monoid on one
generator, so every count and plan for lists applies to numbers: `set ?'x . 1`
against n gives n − 1 (and fails on 0), and `set ?'x . ?'y` has n + 1 answers.
Overflow makes `get` fail, just as an overlap makes `\.` fail.

**Comparison.** With `?'x` bound, `get ?'y  set ?'x . ?'d` succeeds exactly
when x ≤ y, binding d = y − x.

**Multiplication `*`.** An infix pattern operator on numbers, binding
tighter than `.` and `+`: `get 2 * 3 + 4` is 10. It is associative and commutative,
with unit 1. `get` multiplies; `set ?'a * ?'b` against n finds every
ordered factorization (six for 12, two for a prime). A product of 0 lets
the other operands be anything up to their widths, so it is finite only
because every number has a width. A constant times a variable is a
coefficient, so a matching problem such as `set 10 * ?'q + ?'d^u4` is a
linear equation, solved directly by division rather than by trying every
split:

```
get 47  set 10 * ?'q + ?'d^u4  get max(?'d 9)  set 9      ?'q = 4, ?'d = 7
```

**`max(…)`.** A pattern function on numbers, written `max(p₁ … pₖ)` with
no space between the name and the parenthesis. In general `name(` with no
space is a pattern function; `max` is currently the only one. It is
associative, commutative and idempotent, with unit 0, so it is to numbers
what `∪` is to sets. `get max(?'x ?'y)` builds the larger number.
`set max(?'x₁ … ?'xₖ)` against n finds every tuple whose largest member is
n: (n+1)ᵏ − nᵏ answers, numbered exactly by the first position holding n.
Because max(x, n) = n exactly when x ≤ n, matching against `max(…)` ranges
over every number up to a limit:

```
get max(3 5)                      5
get 4  set max(?'x 4)             ?'x = 0, 1, 2, 3, 4
get 4  set max(?'x . 1  4)        ?'x = 0, 1, 2, 3          (strictly below)
get max(?'x ?'y)  set ?'y         succeeds iff x ≤ y
```

With one operand free, the numbers come out in seeded order, so
`get n  set max(?'x n)` is also "a random number up to n".

**`min(…)`.** The mirror image of `max(…)`: `get min(3 5)` is 3, and
`set min(?'x₁ … ?'xₖ)` against n finds every tuple whose smallest member is
n. A free operand ranges from n up to the top of its own width, so `min`
is finite only because every number has a width; that is why it needs the
default.

```
get min(3 5)                       3
get 253  set min(?'x^u8 253)       ?'x = 253, 254, 255
get 5  set min(?'a^u3 ?'b^u3)      [5 5] [5 6] [5 7] [6 5] [7 5]
```

**Signed widths.** `^iₙ` is the signed type of n bits, and `p^iₙ` checks a
number against it. `get` already builds negative numbers (`get 2 + -5` is
−3); the width matters only when matching has to find one. Every
discovered number ranges over its width, and without a width that is
`^u64`, so `get 3  set ?'a + ?'b` keeps its four natural answers. Writing
a signed width asks for the larger search: on `^i8`, `a + b = 3` has 252
answers, still finite because the width bounds both operands. Over all of
ℤ the equation would have infinitely many, and widths are what keep every
match finite.

```
get -3  set ?'x^i8 + 1              ?'x = −4
get -3  set ?'x + 1                 no answer: ?'x is unsigned
get -3  set ?'a^i2 + ?'b^i2         [−1 −2] [−2 −1]
get -6  set 2 * ?'x^i8              ?'x = −3
get 0   set ?'neg^i64 + 5           ?'neg = −5     (negation)
get ^i2                             {−2 −1 0 1}
```

The linear solver (`10 * ?'q + ?'d^u4`) and the factorizations of `*`
still assume non-negative operands; a signed operand there is matched by
enumerating its width.

**Sets of strings and lists: `^(…)` and `many(…)`.** `^(p)` is the set of
every object `p` can build, where `p` describes strings or lists and may use
repetition: `many(q n m)` is from n to m copies of `q` joined with `.`, like
`q{n,m}` in regular expressions. The counts default to 0 and the top of
`u64`, so `many(q)` is any number of copies, `many(q 2)` at least two,
`many(q 0 3)` at most three and `many(q 3 3)` exactly three. The counts are
patterns, so they may be variables: `many(q ?'n ?'n)` is exactly `?'n`
copies. `^(…)` generalizes `^u8`, the set of all bytes, from widths to
patterns. Inside it, the choices come from repetitions, `in(S)` (one of the
strings or lists in S, or one member of another `^(…)`), `char(in(S))` (one
character whose code point is in S) and `[in(S)]` (one element in S).
Everything else is built as usual, so bound variables may appear, and an
unbound one makes the pattern undefined.

```
get ^("ab" . many("c"))                          the set {"ab" "abc" "abcc" …}
get ^("ab" . many("c" 2 3))                        {"abcc" "abccc"}: finite, so listed
get "abccc"  set in(^("ab" . many("c")))         succeeds: a member
get [7 200 3]  set in(^(many([in(^u8)])))        succeeds: a list of bytes
get [1 2]  set in(^(many([in(^u8)] 3 3)))            fails: not three bytes
get "héllo"  set in(^("" . many(char(in(^u21)))))   succeeds: a string
get ^("a" . in({"b" "c"}))                    {"ab" "ac"}: finite, so listed
get ^("ab" . many("c"))  set {"abc"} \. ?'r      ?'r = ^("ab" . many("c")) minus {"abc"}
get in(^("ab" . many("c")))                      error: its members cannot be listed
```

**`many(…)` with `get` and `set`.** A repetition stands for many objects,
so `get many(…)` is `get in(^(many(…)))`: each object it describes is an
answer, in seeded order, and each copy makes its own choices. Without a
finite maximum that would never finish, so it is an error, which `--check`
reports.

`set many(q n m)` against a string or a list cuts it into pieces, each
matching `q`, and is defined by four rules:

- **Variables bind once**, as everywhere: every piece matches the same
  value of a variable in `q`. `set many([?'x])` means "all elements are
  equal", and `set many(?'x 2)` finds the periods of a string. To test each
  element without binding, use `set in(^(many(…)))`.
- **Pieces are never empty**, as in regular expressions, so there are at
  most as many pieces as atoms and the answers are finite.
- **Counts:** a count that is known (a constant, or a bound variable) is a
  bound; one that is not yet known is matched against the number of pieces.
  So `set many(q ?'n ?'n)` tells you how many times `q` occurred, and so
  does `set many(q ?'n)`, since the count itself is the tightest "at least".
- **Strings and lists, and sets one element at a time.** On a set the
  pieces are disjoint as well as never empty, so `set many({p})` means
  every element matches `p`, and the count is the number of elements;
  `json^value` uses it for objects (§5.4). Other pieces of a set
  (`many({a b})`) are not supported: with `.` as union, `S = S . S`, and
  without one element at a time the number of ways to cut grows with the
  set's partitions. On numbers, `many(?'x k k)` is `k * ?'x`, which
  already exists.

Each way of cutting is an answer, like any split; with nothing unbound,
`set many(…)` is one membership test, `set in(^(many(…)))`.

```
get many("ab" 1 3)                            "ab" "abab" "ababab"
get many(in({"a" "b"}) 2 2)                   "aa" "ab" "ba" "bb"
get "ababab"  set many("ab" ?'n ?'n)          ?'n = 3
get "ababab"  set many(?'x ?'n ?'n)           [?'x ?'n] = ["ab" 3] and ["ababab" 1]
get [7 7 7]  set many([?'x] ?'n ?'n)          ?'x = 7, ?'n = 3
get [7 8 7]  set many([?'x])                  fails: not all equal
get ""  set many(?'x ?'n ?'n)                 ?'n = 0
get "aaa"  set many(in({"a" "aa"}) ?'n ?'n)   ?'n = 2 (twice: a|aa, aa|a) and 3
get many("ab")                                error: no maximum
```

The `"" .` (or `[] .`) says which kind is meant when nothing else does: zero
repetitions is the unit of `.`, and that differs between strings, lists,
sets and numbers. Such a set is a regular language over code points or
elements, so membership is decided by derivatives, in time linear in the
length of the string or list. A finite one with at most 4096 members is
listed, like a small range. Two descriptions are equal when they are the
same regular expression; `^(many("x") . "x")` and `^("x" . many("x"))` are
the same set but compare unequal, since deciding equality in general is
open (§11).

**Testing elements.** As a test on a single element, `set [max(?'x 2)]`
keeps elements of 2 or more, but honestly gives several answers at the
boundary, because 2 = max(x, 2) for x = 0, 1 and 2. To keep an element as
it is, bind it and test it with `get`:

```
.at-least-2 {
    set []  get []
  | set [?'x] . ?'xs
    get ?'xs  exe .at-least-2  set ?'kept
    ( get max(?'x 2)      set ?'x  get [?'x] . ?'kept       x ≥ 2: keep it
    | get max(?'x . 1  2)  set 2   get ?'kept )             x < 2: drop it
}
```

`[3 1 2 0 5]` gives `[3 2 5]`. The two arms exclude each other, so no `;`
is needed. Alternatively `set [?'d . 2]` matches exactly the elements of 2
or more, once each, binding d to the amount above 2.

**Membership `in(…)`.** `in(S)` is any element of the set `S`. Its argument
is an **input**: an element says almost nothing about which set it came
from (1 belongs to `{1}`, `{1 2}`, `{1 :a}`, …), so matching can never
discover `S`, only test against it.

- With `set`, `in(S)` succeeds when the object is a member of `S`, using the
  index. `get [1 2 3]  set [in(^u8) in(^u8) in(^u8)]` checks three bytes.
- With `get`, it gives each element of `S` as a separate answer, in seeded
  order: `get [in({1 2}) in({:a :b})]` has four answers.
- `S` must be known by the time the match reaches it, but it can be bound
  later in the same pattern: in `set [in(?'s) ?'s]` the check waits until
  `?'s` is bound. If `S` is still unknown when everything else has been
  matched, that is an error, not a failure (logic programming calls this
  *floundering*). With `get`, an unknown `S` makes the pattern undefined,
  like an unbound variable.

**Inequality and non-membership.** `\.` fails on overlap, so used with
`get` it expresses "not" for the two most common cases, on any objects:

```
get {?'x} \. {?'y}       succeeds iff x ≠ y
get {?'x} \. ?'s         succeeds iff x ∉ s
```

Entries help in the same way: inserting `(k v)` into a set that already has
the key `k` fails, so "update the entry, or insert it" is two mutually
exclusive arms joined by `|`. Many uses of `;` become positive tests.

**Admissible operators.** An operator is admissible only if every object has
finitely many ways of being built by it. Because every number has a width
and every string and list is finite, this always holds; what matters in
practice is how many ways there are.

### 3.4 Substitution

`σ(p)` is a **partial** function: it is undefined when a variable of `p` is
unbound, or when a build in §3.3 is undefined.

```
σ(a)        = a
σ("…")      = "…"         σ(char(p)) = the string of the one character with code point σ(p)
σ(c)        = c
σ(x)        = σ(x)                    if x ∈ dom σ
σ([])       = []          σ([p])     = [σ(p)]
σ({})       = {}          σ({p})     = {σ(p)}
σ((p q))    = (σ(p) σ(q))
σ(<p₁ … pₙ>) = <σ(p₁) … σ(pₙ)>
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
| list or string | into one contiguous piece | C(n+k−1, k−1) | (same as `.`) | C(n+k−1, k−1) |
| set | to a non-empty subset of the k operands | (2ᵏ − 1)ⁿ | to exactly one operand | kⁿ |

For `*` on a number n > 0, the alternatives are the ordered factorizations
of n into k factors. For `max` on a number n, each operand gets a number ≤ n and at least one
gets n: (n+1)ᵏ − nᵏ alternatives. For `min` with operands of width b, each
gets a number from n to 2ᵇ − 1 and at least one gets n: (2ᵇ − n)ᵏ − (2ᵇ − n − 1)ᵏ.

For k = 2 this gives n + 1 for lists, 3ⁿ for `.` on sets, and 2ⁿ
for `\.` on sets.

**This is a requirement for any implementation:** an operator's split must
contain every pair its build could have used, and nothing else.

### 4.3 Rules

A matching problem is a multiset `E` of equations `p ≐ w` together with σ.
It succeeds when `E` is empty. It fails when `E` is non-empty and no rule
applies.

```
(Atom)    a ≐ a,                E ; σ  ⇒  E ; σ
(Const)   c ≐ w,                E ; σ  ⇒  E ; σ                           w = c
(Bind)    x ≐ w,                E ; σ  ⇒  E ; σ[x ↦ w]                    x ∉ dom σ
(Check)   x ≐ w,                E ; σ  ⇒  E ; σ                           σ(x) = w
(Str)     "…" ≐ "…",            E ; σ  ⇒  E ; σ                           the same text
(Char)    char(p) ≐ "c",        E ; σ  ⇒  p ≐ c, E ; σ                    c the character's code point
(In)      in(S) ≐ w,            E ; σ  ⇒  E ; σ                           σ(S) is a set holding w;
                                                                          chosen only once σ(S) is defined
(Nil)     [] ≐ [],              E ; σ  ⇒  E ; σ
(Unit)    [p] ≐ [w],            E ; σ  ⇒  p ≐ w, E ; σ
(Empty)   {} ≐ {},              E ; σ  ⇒  E ; σ
(Single)  {p} ≐ {w},            E ; σ  ⇒  p ≐ w, E ; σ
(Entry)   (p q) ≐ (u v),        E ; σ  ⇒  p ≐ u, q ≐ v, E ; σ
(Vec)     <p₁ … pₙ> ≐ <w₁ … wₙ>, E ; σ ⇒  p₁ ≐ w₁, …, pₙ ≐ wₙ, E ; σ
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
`?'rest` produces the elements of `S` in a seeded random order.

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
  numbers have widths and strings and lists are finite. The one infinite
  object, `^(p)`, is never listed: a step that would pick an unknown member
  of it is an error instead.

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
| `{?'x₁} . … . {?'xₘ} . ?'r₁ . … . ?'rᵥ` | Σₖ S(m,k) · n⁽ᵏ⁾ · (2ᵛ − 1)ⁿ⁻ᵏ · 2ᵛᵏ |
| `{?'x₁} \. … \. {?'xₘ} \. ?'r₁ \. … \. ?'rᵥ` | n⁽ᵐ⁾ · vⁿ⁻ᵐ |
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
distinct elements, then one digit per element. For `get ^u2 set {?'x ?'y} . ?'r`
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

*Example.* `set { {?'a} . ?'b } \. ?'r` against `S = {{1 2} {3} {}}`: m = 1,
v = 1, disjoint. The inner counts of `{?'a} . ?'b` are 0 for `{}`, 4 for
`{1 2}` and 2 for `{3}`.

| i | Element | D[i][∅] | D[i][{1}] |
|---|---|---|---|
| 3 | (end) | 0 | 1 |
| 2 | `{3}` | 1·0 + 2·1 = 2 | 1 |
| 1 | `{1 2}` | 1·2 + 4·1 = 6 | 1 |
| 0 | `{}` | 1·6 + 0 = **6** | 1 |

Decoding gives each of the 6 answers once:

| i | `?'a` | `?'b` | `?'r` |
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
inner counts c(e), as in `{?'x ?'y}`, only the number of filled singletons
matters, and the table shrinks to n · m entries. In generating-function
form, where `[tᵐ]` is the coefficient of tᵐ:

```
.  :   N = m! · [tᵐ] ∏ₑ ( (2ᵛ − 1) + 2ᵛ (exp(c(e)·t) − 1) )
\. :   N = m! · [tᵐ] ∏ₑ ( v + c(e)·t )
```

With c = 1 everywhere this gives the formulas in the table above (56 for
`{?'x ?'y} . ?'r` on 4 elements). For `\.` it is m! times an elementary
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
over every `(Op)` split is the crudest relax-and-reject plan. Indexing (§2)
tightens any of them for free, by skipping elements that cannot match a
singleton.

| Tier | When | Acceptance rate |
|---|---|---|
| exact | linear list patterns; linear nested set patterns (cost exponential in the number of singletons) | 1 |
| relax and reject | everything | `\|match\| / (Nᵣ · M)` |
| approximate (optional) | permanent-like cases | approximately uniform (Jerrum, Sinclair & Vigoda 2004) |

#### Example: a relax-and-reject plan

```
object:   S = {[1 2]  [3]  []}
pattern:  set {?'x . ?'y} \. ?'r
```

Pick one element of S, split it into `?'x . ?'y`, and let `?'r` be the other
elements. The true answers: `[]` splits 1 way, `[1 2]` splits 3 ways and `[3]`
splits 2 ways, so there are **6**.

1. **Relax.** Replace `?'x . ?'y` with a fresh `?'z`. The relaxed pattern
   `{?'z} \. ?'r` has an exact plan (m = 1, v = 1) with Nᵣ = 3·1² = 3.
   `decodeᵣ(r)` sets `?'z` to the r-th element in canonical order (`[]`,
   `[1 2]`, `[3]`) and `?'r` to the other two. The leftover equation is
   `?'x . ?'y ≐ z`.
2. **Bound.** `?'x . ?'y ≐ z` has |z| + 1 answers. The longest list in S has
   length 2, so **M = 3**. This is computed from S without solving anything.
3. **Number the slots.** N = Nᵣ · M = 9. Slot j means `(r, t) = divmod(j, 3)`:
   the t-th answer of the leftover equation, ordered by where the cut falls.

   | j | r | t | `?'z` | `?'x` | `?'y` | `?'r` | |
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
   6/9. `?'z` is scaffolding and is dropped from the answers. The plan law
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
  exist, so `?'x = [1 2], ?'y = []` is never produced.
- **M too large costs turns but not fairness.** With M = 10, N = 30 and the
  acceptance rate is 6/30. The order is still uniform.
- **Elements that cannot match at all** are rejected in all of their M
  slots. If the element pattern were `[?'a ?'b]`, every slot for `[]` and
  `[3]` would be ⊥.

**When relax-and-reject is needed.** This example also has a cheap exact
plan. The leftover counts (1, 3, 2) are easy to compute, so the answers can
be laid out back to back (0 for `[]`, 1–3 for `[1 2]`, 4–5 for `[3]`) and
decoded by subtracting counts, giving N = 6 with nothing rejected.
Relax-and-reject is the fallback for when the leftover counts are expensive
to compute but easy to bound, such as an element pattern that is itself a
permanent-shaped set pattern.

---

## 5. Control, scope and declarations

### 5.1 Controls

```
o ∈ Op  ::=  get p          replace the object with σ(p)
          |  set p          match the object against p, extending σ
          |  /// p          pass the object through unchanged, parsing p only
          |  die p          the program cannot run: stop it, with σ(p) as the message
          |  o o            sequence: the second runs on the first's results
          |  o | o          both: every answer of either arm
          |  o ; o          soft cut: the left arm's answers if it has any, otherwise the right arm's
          |  ( o )          grouping; means exactly o
          |  { o }          block: o runs in a fresh scope (§5.2)
          |  exe f          call the word f, which must be a literal name (§5.4)
          |  all o | any o | one o     quantifiers (below)
          |  job o          run o as a new job; the object becomes its handle (§5.6)
```

`|` and `;` are associative, and so is sequencing. `;` is deterministic: the
left arm always has priority. Random committed choice is deferred (§11).

`;` gives "if this matches, do it, otherwise do that", but there is no
standalone negation: nothing turns success into failure.

**Errors and exceptions.** An *exception* is an expected condition, such as
a missing file or an HTTP 500 response, and is data: `[std/io:error why]`, a
symbol, an error message in the object. A program handles it with `set`
and `;` like any other object, or calls the module’s `.ok` word to
unwrap a success and stop with the reason on an exception. An *error* means
the program cannot run at all. Nothing in the program can handle it.
`die p` stops the whole program with the message `σ(p)` (a string is shown as its text), as
Haskell's `error` does. The interpreter raises the same kind of error
itself when a program asks for something the language refuses: an `in(…)`
whose set is never bound, listing the members of an infinite `^(…)` set, a
step with several answers inside an effect word. There is no `catch`; §6
gives the meaning, and the analyzer (§5.7) reports most of them before the
program runs.

In a control position `{ … }` is a block; in a pattern position (for example, after
`get`, `set` or `///`) it is a set. The grammar always knows which, so this is not
an ambiguity, though the surface syntax may add modifiers later.

**Quantifiers.** Three keywords say how many answers a control gives,
echoing the `all`/`any`/`one` operators of the earliest draft. Each applies
to the control directly after it:

| Form | Answers |
|---|---|
| `all ( a \| b \| c )` | every answer of every arm. In a pure word that is what a control gives anyway, so `all` is optional there; in an effect word it is what lets a step have several answers (§5.6) |
| `any ( a \| b \| c )` | the answers of one arm, chosen by the seed; if it has none, another arm is tried |
| `one ( o )` | the first answer of `o` in seeded order, and no other |

```
any ( get 1
    | get 2
    | get 3 )
```

`one` is what a fold over a set needs. `one ( set {?'e} \. ?'rest )` takes the
set apart once, in an order chosen by the seed, so a fold such as a sum gives
one answer in n steps instead of the same answer n! times, and nothing about
the canonical order becomes visible. `one` does not replace `;`: `a ; b`
keeps *all* of `a`'s answers. Whether `;` is still needed once positive tests
(§3.3) and `any` exist is open (§11).

```
Ans(one o)(w, σ)              =  the first answer of o in seeded order, if any
Ans(any (o₁ | … | oₖ))(w, σ)  =  Ans(oᵢ)(w, σ) for the first arm, in a seeded order of
                                 the arms, whose answers are non-empty
```

`one` and `any` are not monotone, like `;`, and for the same reason a
recursive left arm that never answers blocks them.

### 5.2 Blocks and calls

`{ o }` runs `o` on the same object with an **empty** substitution. On each
answer, it keeps that answer's object and restores the outer substitution.
Only the object crosses the boundary, so a block behaves like a function
call: the object is both argument and return value. Several values travel as
a list: `get [?'x ?'y] { set [?'a ?'b] … }`.

```
get 1  set ?'x  { get ?'x }          fails: ?'x is not in scope inside the block
get 1  set ?'x  { get 2 }  get ?'x   succeeds with 1: the outer ?'x is restored
```

**Duplicate answers are kept.** Bindings are discarded at the boundary but
derivations are not, so `get [1 2]  { set ?'a . ?'b  get 1 }` yields the
object 1 three times. Throwing duplicates away would hide answers.

`exe f` runs the body of the word `f` (§5.4):

| Word | `exe` behaves like |
|---|---|
| `.f { o }` | a function call: `o` runs as a block |
| `.f ( o )` *(proposed)* | a jump or loop: `o` runs in the caller's scope |

A `( )` word shares the caller's `?` variables, and those bind only once, so
a loop cannot keep its state in them. How loop state should work is open
(§11); custom variables (§5.3) are the natural candidate.

### 5.3 Custom variables

Every variable is written `kind'name`. `?` is the only built-in kind: it
binds once, and every later use compares. **Equality is primitive.** It
cannot be defined in Two, because any definition would itself need a
repeated `?` variable.

A custom kind `@K` is declared with three rules (§5.4), and `@K'name` names
an instance of it. Write `@!K'name` for an effectful kind. A variable's
kind and name are adjacent to the apostrophe. Slashes separate module path
components in names.

```
variable ::= ?'name | @name'name | @!name'name | path@name'name | path@!name'name
```

The rules of a custom kind are:

| Rule | Object in | Object out | Runs |
|---|---|---|---|
| `new` | the incoming value | the initial state | on the first `set` of an instance (instead of `set`) |
| `set` | `[incoming current]` | the new state | on every later `set` |
| `get` | the current state | `[out new]` | on every `get`; a `get` before any `set` fails |

Each rule runs as a block, may fail, and may have several answers (each one
a separate branch). A rule whose output has the wrong shape fails, because
the runtime matches the output (for example `set [?'out ?'new]` after
`get`). An analyzer can warn about wrong shapes ahead of time, but since
rules can recurse it cannot decide them in general.

```
@mut   { new { /// "the state is the value" }  set { set [?'in ?'cur]  get ?'in }         get { set ?'v  get [?'v ?'v] } }
@fifo  { new { set ?'v  get [?'v] } set { set [?'in ?'q]   get ?'q . [?'in] } get { set [?'v] . ?'q  get [?'v ?'q] } }
@count { new { get 1 }             set { set [?'in ?'n]    get ?'n . 1 }      get { set ?'n  get [?'n ?'n] } }
```

```
get [1 2 3]  set [@fifo'a @fifo'a @fifo'a]     the queue a holds [1 2 3]
get [@fifo'a @fifo'a]                          → [1 2]; a lifo would give [3 2]
```

**How custom variables enter a pattern.** State lives in σ, keyed by the
instance, so blocks reset instances just as they reset `?` variables.
Occurrences are processed **from left to right**:

- **`set p`.** Replace every occurrence with its own fresh `?` variable.
  Repeated occurrences get separate variables, because a second occurrence
  means "write again", not "must be equal". Run the plan for the resulting
  pure pattern. For each released answer, run the `new` or `set` rule of
  each occurrence in order, passing the state along. If a rule fails, that
  answer is rejected, just like a rejected slot in a relax-and-reject plan.
- **`get p`.** Run the `get` rule of each occurrence in order, bind the
  values to fresh `?` variables, then build the pattern.

```
set, at an occurrence @K'i with incoming value u:
    i ∉ dom σ   →  s′ ∈ Ans({ new_K })(u, ∅)
    i ∈ dom σ   →  s′ ∈ Ans({ set_K })([u σ(i)], ∅)
    then σ[i ↦ s′]

get, at an occurrence @K'i:
    i ∉ dom σ   →  fail
    i ∈ dom σ   →  [out s′] ∈ Ans({ get_K })(σ(i), ∅);  the value is out, then σ[i ↦ s′]
```

The rules run as ordinary machine threads, not inside the single `set` step,
because a rule may call `exe` and recurse (§7.2).

Custom kinds need not satisfy the get/set laws of §9. A kind is
*well-behaved* when setting then getting returns the value set, and getting
then setting leaves the state unchanged (the lens laws). `@mut` is
well-behaved; `@fifo` deliberately is not.

### 5.4 Declarations, modules and names

A program contains only declarations. Nothing executes at the top level.
**A file is a module**, named by its path from the project root without
`.two`: `<root>/mod/a.two` is the module `mod/a`. There are no module
blocks inside a file.

```
file  ::= ((/// p)* req path)* decl*
decl  ::= .f { o }                                          word with a function body
        | .f ( o )                                          word that runs in the caller's scope
        | !f { o }  |  !f ( o )                             effect word (§5.6)
        | @K { ((/// p)* rule)* (/// p)* }                          custom variable kind
        | ^s S                                              set: a name for the set S
        | /// p                                             documentation
rule  ::= (new | set | get | end) { o }
```

**Names.** Words and symbols are separate namespaces with separate
separators. A name without a module belongs to the file's own module; a
name with one is written in full, from the root:

| Written | Meaning |
|---|---|
| `.parse { … }` in `json.two` | declares the word `json.parse` |
| `exe .parse` in `json.two`; `exe json.parse` elsewhere | calls it |
| `:true` in `json.two`; `json:true` elsewhere | the symbol (json, true), an atom |
| `exe std/io!read`, `std/io:ok` | the built-in `std/io` module (§5.6) |
| `@k'v` in `mod/a.two`; `mod/a@k'v` elsewhere | an instance of a declared custom kind |
| `@!k'v` in `mod/a.two`; `mod/a@!k'v` elsewhere | an instance of an effectful kind |
| `^user S` in `people.two`; `^user` there, `people^user` elsewhere | a declared set |

**`req`.** A file names another module only if it says so: `req json` at
the top of the file loads `json.two` from the project root and lets this
file write `json.decode` and `json:ok`. Nothing is imported: a word, a
symbol or a kind from another module is always written with its module, so
every use can be found by searching for its full name, and a file's
dependencies are the `req` lines at its top. Naming a module without
requiring it is an error that says which `req` to add. The built-in modules
live under `std/` (`std/io`) and are required like any other. Requiring
is not ordered: modules may require each other in a cycle, since loading a
module runs nothing. There are no aliases and no private words.

```
/// "mod/a.two"
.word
{  … }

/// "root.two"
req mod/a

!main
{  exe mod/a.word
   … }
```

**Sets.** `^name S` gives the set `S` a name. `S` is a set, written as it
would be anywhere: its elements, a width, another set, a union, or `^(p)`
for the set of everything the pattern `p` builds.

```
^flavor {:pumpkin-spice :turtle}
^number ^i64 . ^u64
^name   ^("" . many(in(std/unicode^char) 1 16))
^user   ^({("id" in(^u64)) ("name" in(^name))})
^tree   ^([] . many([in(^u8 . ^tree)]))          a list of numbers and lists like it
```

So `^flavor` means the same in its declaration as in a pattern, and
`get in(^flavor)` gives each flavor. In a declaration `^(p)` takes any
pattern without variables, not only strings and lists. A body that is
not a set is an error when the program is loaded: `^pair [1 2]` must be
written `^pair ^([1 2])`, or `^pair {[1 2]}`.

`json.two` declares the JSON values this way, recursion and all
(`examples/README.md`), and `set in(json^value)` checks one.

`set in(^user)` is then a check of a record's shape: membership is a match
against the set's pattern, with every `in(…)` a test, so declared sets are
types without annotations. A set may refer to itself, or to sets that
refer back to it, but only inside an element (`[…]`, `{…}`, `(…)`, `<…>`,
`char(…)`), so each step of a membership test looks at a smaller piece of
the object; a set that reaches itself without consuming anything is a
static error. A `^(…)` declaration that describes strings or lists is a language
(§3.3), and a small finite one is listed; any other declared set is
unlisted, prints by its name, and is equal only to itself, so two
descriptions never need to be compared. Listing an unlisted set is an
error, as for `^(…)`.

**Running.** `two FILE --main .word` runs a word of the file named;
`--main mod/a.word` names any module, which is loaded from the root on
demand. Every `req` is followed, so a program is loaded from its entry
point alone.

**The project file.** The root is `--root DIR` if given. Otherwise it is
the nearest directory that holds a file named `two.ton`, searching upward
from the first file named (or from the current directory when no file is
named). Otherwise it is the directory of the first file named. The
language server finds each file's root the same way, so every tool and
editor gives a file the same module name.

`two.ton` holds one constant map of settings, written as a Two object
("Two object notation"). It is not a module. `{}` only marks the root:

```
{  (:ext ["ext/window/window.so"])
   (:main "!main")  }
```

| Setting | Value | Meaning |
|---|---|---|
| `:main` | a string, the text `--main` takes | the entry word when `--main` is not given; a word without a module is in the first file's module |
| `:ext` | a list of strings | extension libraries (§13) loaded before any `--ext`, relative to the root |

An unknown setting, a setting given twice, a value of another shape, or
anything other than a map of these entries is an error that names the
file. The OCaml runtime has no extensions: it checks `:ext` and ignores it.

Words are never data: `exe` takes only a literal word, so every call can be
resolved before the program runs. A word and a symbol may share a name
(`json.string` and `json:string`) without being related.

**Rules.** The definitions Δ are fixed before anything runs, so they never
differ between threads. Defining the same name twice in one module is a
static error. The words in a module can see each other in any order, so
mutual recursion needs nothing special.

Formally, a word and a symbol are each a pair (path, name), kept in separate
tables, and the sigils above are provisional surface syntax for them.

### 5.5 Layout

Whitespace has no meaning, but programs share one layout, which
`two --fmt` produces: one control per line, the opening bracket on the
left, `|` and `;` lined up under it, and the closing bracket at the end of
the last line, on the right (as in Hehner's style).

```
.word
{  get 10
   set ?'x
|  get 11
   set ?'y }
```

**Comments** use the control `/// p`, with one pattern operand. The
operand is parsed and formatted. Names in it are left unresolved, and
it has no evaluation, analysis, or effects. Word references such as
`!each-line` and `[?'x .f]` are also valid in this operand. As a step,
`/// p` passes the object and bindings through unchanged, even as an
entire arm or kind rule. It can also precede declarations and kind
rules as documentation. Hover on a documented declaration shows the
decoded string text or the formatted pattern.

Write each line of prose as its own `/// "…"`. The formatter keeps
documentation with the following declaration and places closing
brackets after `/// p` as after any control, as in
`;  /// "end of input" ) }`. A `///` control cannot occur inside a pattern.

Groups nest the same way. A body with a single control stays on one line:
`.f { get 1 }`. Compound items inside a literal are parenthesised, as in
`[?'l (?'c . 1) ?'r]`, so the items are easy to tell apart.

### 5.6 Effect words and `std/io`

Effects happen in one place. There are two kinds of word:

| | `.word`: pure | `!word`: effect |
|---|---|---|
| may call effect words (`std/io!write`, …) | no | yes, and must call at least one |
| how it runs | search: every answer, fair, seeded | once, committed, one step after another |

Both rules are static: `!` is honest both ways, so a pure word never hides
an effect and an effect word never claims one it doesn't have. The
interpreter rejects a program that breaks either rule. The separator in a
name says what it is: `std/io.read` would be a pure word, `std/io:read` is a
symbol, and `std/io!read` is an effect word, so an effect is visible wherever
it is called. A module may have both `.name` and `!name`.

**Running an effect word.**

- **A step without effects** (a `get`, a `set`, a call to a pure word) is
  ordinary search, and must have **exactly one answer**. A step with several
  answers is an error that names the step, unless it is wrapped in
  **`one ( … )`** (the first answer, in seeded order) or **`all ( … )`**
  (the rest of the effect word runs once for each answer, in order, as in
  Icon). So effects never depend on search order and never happen on a
  branch that later fails.
- **`|`** runs every arm. An arm that fails contributes nothing, and the
  `|` fails only if every arm fails, so `|` does ordinary case analysis.
  The interpreter runs the arms one after another in seeded order;
  concurrency, with the seed as scheduler, is planned (§11). Effects
  already performed by a failing arm are not undone.
- **`;`** is the fallback, as everywhere.
- **Failure** that nothing handles ends the program with an error naming
  the last step that failed, so a failure is never silent.
- **The entry point** may be an effect word (`two hello.two --main !main`);
  then its effects are the output. A pure entry point prints its answers.

**The `std/io` module** is native, and a file uses it with `req std/io`. Names and handles are different things: the
process streams (`std/io:stdin`, `std/io:stdout`, `std/io:stderr`) and paths are
names, and only opening makes a handle, an object of its own kind that no
pattern can construct, so code can only use streams it was given. The effect words
report errors as data:

| Word | Object in | Answers |
|---|---|---|
| `std/io!open` | `[std/io:read name]`, `[std/io:write name]`, `[std/io:append name]`, each with an optional encoding: `[std/io:read name std/io:latin1]` | `[std/io:ok handle]` or `[std/io:error why]` |
| `std/io!stdin`, `std/io!stdout`, `std/io!stderr` | anything | `[std/io:ok handle]` for the process stream |
| `std/io!read` | a handle | `[std/io:ok c]` (the next character), `[std/io:end]`, or `[std/io:error why]` |
| `std/io!unread` | `[handle c]` | `[std/io:ok]` (the next read returns `c` again), or `[std/io:error why]` for an invalid handle or character |
| `std/io!read-bytes` | `[handle n]` | `[std/io:ok bytes]` with up to `n` bytes, `[std/io:end]`, or `[std/io:error why]` |
| `std/io!write` | `[handle string]` | `[std/io:ok]` or `[std/io:error why]` |
| `std/io!flush` | a handle | `[std/io:ok]` or `[std/io:error why]` |
| `std/io!close` | a handle | flushes, then `[std/io:ok]` or `[std/io:error why]`; closing twice is harmless |
| `std/io!print` | anything | prints the object and passes it through (for debugging) |
| `std/io.ok` | a `std/io` answer | `[std/io:ok]` gives `[]`, `[std/io:ok v]` gives `v`, and `[std/io:ok v w …]` gives `[v w …]`. `[std/io:error why]` runs `die why`. Other inputs give no answer. |

The unit is the character; lines and the like are ordinary library words
over handles (`examples/lines.two`).

**Bytes.** A handle opened with `std/io:bytes` in place of an encoding,
`[std/io:read name std/io:bytes]`, reads and writes bytes: `!read` gives
one byte, `std/io!read-bytes` takes `[handle n]` and gives up to `n` bytes
(`[std/io:end]` when none are left), and `!write` takes bytes. Text and
bytes do not mix on one handle; writing the wrong kind is an error.

**Encodings.** A handle turns bytes into characters with its encoding,
named by one of `std/io`'s symbols: `std/io:utf8` (the default),
`std/io:latin1`, `std/io:ascii`, `std/io:utf16le` and `std/io:utf16be`. The
process streams take one too: `[std/io:read std/io:stdin std/io:latin1]`.
An encoding is not a set of characters: `std/io:latin1` says how bytes are
read, and `std/latin1^char` is the set it can represent. Problems are data,
as always: bytes that are not valid in the encoding make `!read` answer
`[std/io:error "the input is not valid UTF-8"]` (or ASCII, UTF-16), and
`!write` of a string with a character the encoding cannot hold answers
`[std/io:error "\"λ\" cannot be written in std/io:latin1"]` and writes
nothing. Push back belongs to the
underlying stream. Whoever opens a handle closes it explicitly. Use
`exe std/io.ok` after a call to require success and retain any exception’s
reason. Handle outcomes such as `[std/io:end]` in their own arm.

**The program's surroundings: `std/os` and `std/proc`.** These are effect
words too, used with `req std/os` and `req std/proc`:

| Word | Object in | Answers |
|---|---|---|
| `std/os!args` | anything | the program's arguments, a list of strings: everything after `--` on the command line |
| `std/os!env` | a name | `[std/os:ok value]`, or `[std/os:none]` when the variable is not set |
| `std/os!cwd` | anything | the current directory |
| `std/os!exit` | a status, 0 to 255 | none: output is flushed and the program ends with that status |
| `std/proc!run` | `[program [arguments] input]`, all strings | `[std/proc:ok status output errors]`, or `[std/proc:error why]` when the program could not be run |
| `std/proc.ok` | a `std/proc` answer | unwraps success or stops with the exception’s reason (see `std/io.ok`) |

`std/proc!run` runs the program to completion, with `input` as its standard
input, and gives back its exit status and everything it wrote to standard
output and standard error, as text. A status other than 0 is still
`std/proc:ok`: the program ran, and what its status means is the caller's
business. `std/os!exit` is how a program reports failure to its caller;
without it a program ends with status 0, or 1 if it stops with an error.

```
two cli.two --main !main -- greet ada

!main
{  exe std/os!args
   (  (  set ["greet" ?'name]
         … )
   ;  (  get "usage: cli (greet NAME | home | upper TEXT)\n"
         exe !err
         get 2
         exe std/os!exit ) ) }
```

`examples/cli.two` is the whole program.

**Files: `std/fs` and `std/path`.** `std/fs` has effect words, with problems
as data. Each effect word can answer `[std/fs:error why]` in addition to
the results below:

| Word | Object in | Answers |
|---|---|---|
| `std/fs!list` | a directory | `[std/fs:ok [name …]]`, sorted |
| `std/fs!info` | a name | `[std/fs:ok [kind size modified]]`, or `[std/fs:none]` when nothing has that name; kind is `std/fs:file`, `std/fs:dir`, `std/fs:link` or `std/fs:other`, size is in bytes, and modified is a time (below) |
| `std/fs!read-file` | a name | `[std/fs:ok text]`: the whole file, as UTF-8 |
| `std/fs!write-file`, `!append-file` | `[name text]` | `[std/fs:ok]` |
| `std/fs!mkdir` | a directory | `[std/fs:ok]`; missing parents are made, and an existing directory is fine |
| `std/fs!remove` | a name | `[std/fs:ok]`; a directory must be empty |
| `std/fs!rename` | `[from to]` | `[std/fs:ok]` |
| `std/fs!read-bytes` | a name | `[std/fs:ok bytes]`: the whole file |
| `std/fs!write-bytes` | `[name bytes]` | `[std/fs:ok]` |
| `std/fs!temp-dir` | anything | `[std/fs:ok name]`: a new, empty, private directory |
| `std/fs.ok` | a `std/fs` answer | unwraps success or stops with the exception’s reason (see `std/io.ok`) |

`std/path` has pure words on names: `join` (a list of parts), `dir`, `base`,
`ext` (`".txt"`) and `stem` (the base without its extension).

**Time: `std/time`.** A time is an integer: milliseconds since the start of
1970, UTC. `std/time!now` gives the current time and `std/time!sleep` waits
that many milliseconds; both are effects. The conversions are pure:
`date` (a time to `[year month day hour minute second millisecond]`, UTC),
`from-date` (the reverse; no answer for a date that does not exist, such as
30 February), `iso` (`"2026-11-14T09:30:00.000Z"`) and `parse-iso`.

**Network: `std/net`.** TCP connections are handles, read and written with
`std/io` like files, with an optional encoding or `std/io:bytes`; problems
are `[std/net:error why]`:

| Word | Object in | Answers |
|---|---|---|
| `std/net!connect` | `[host port]` or `[host port encoding]` | `[std/net:ok handle]` |
| `std/net!listen` | `[host port]` | `[std/net:ok listener port]`; with port 0 a free port is chosen, and the answer says which |
| `std/net!accept` | a listener, or `[listener encoding]` | `[std/net:ok handle peer]`: waits for the next connection; `peer` is its address as text |
| `std/net.ok` | a `std/net` answer | unwraps success or stops with the exception’s reason (see `std/io.ok`) |

`std/io!close` closes connections and listeners. Output to a connection is
buffered, so `std/io!flush` it before waiting for a reply.
`examples/echo.two` is a server, with a job for each connection, and its
client.

**Jobs.** `job o` runs the control `o` as a new job and goes on at once; the
object becomes the new job's handle. `job ( exe !worker )` is the usual
form. A job starts with a copy of the current object and variables, and
shares nothing afterwards: objects are immutable and variables belong to
their job, so jobs affect each other only through messages and the world.
`job` is an effect, so only effect words use it.

Every job has a mailbox. The words of `std/job`:

| Word | Object in | Answers |
|---|---|---|
| `std/job!self` | anything | this job's handle |
| `std/job!send` | `[job message]` | the same, at once; the message joins the job's mailbox (and is dropped if the job has finished) |
| `std/job!take` | a set | the oldest message in this job's mailbox that belongs to the set, waiting for one if need be; other messages stay |
| `std/job!wait` | a job | waits for it to finish: `[std/job:ok object]` with its final object, `[std/job:died message]` if it stopped with an error, or `[std/job:failed step]` if it failed |

`std/job^job` is the set of all job handles. Because `!take` takes a set, a
protocol is a declared set, and receiving is selective by membership:

```
^request ^([in({:square :stop}) in(^u64) in(std/job^job)])
^reply   ^([:result in(^u64)])

!worker
{  get ^request
   exe std/job!take
   (  set [:square ?'x ?'from]
      get [?'from [:result ?'x * ?'x]]
      exe std/job!send
      exe !worker
   |  set [:stop ?'x ?'from] ) }
```

- **Errors stay in their job.** `die`, and the interpreter's own errors,
  end the job they happen in; whoever waits for it gets
  `[std/job:died message]` as data, so a supervisor is a word that waits
  and starts the job again. In the first job they end the program, as
  before.
- **Jobs take turns.** One job runs until a word would wait
  (`std/job!take`, `!wait`, `std/io!read`, `!read-bytes`, `std/net!accept`,
  `std/time!sleep`) or it finishes; pure matching is never interrupted.
  Writing, connecting and `std/proc!run` still hold everything up while
  they wait.
- **The seed picks whose turn it is**, among the jobs that can go on. The
  same seed and the same input from the world give the same interleaving,
  so a run can be repeated, and different seeds try different
  interleavings. What the seed cannot fix is the world's timing: which
  connection has data first.
- **The program ends when its first job does**; jobs still running stop
  there. If every job is waiting for a message or for another job, none
  can ever go on, and that is an error (a deadlock).

**Text and integers: `std/text` and `std/int`.** These are pure words, not
effects. Everything in them can be written with patterns
(`set ?'a . "," . ?'b` is every way to cut at a comma); the words give the
usual single answer, quickly. They count in characters, and give no answer
for input of the wrong shape.

| Word | Object in | Answer |
|---|---|---|
| `std/text.length` | text | its number of characters |
| `std/text.chars` | text | the list of its characters |
| `std/text.split` | `[text separator]` | the list of fields; the separator is not empty |
| `std/text.join` | `[[text …] separator]` | the texts joined |
| `std/text.lines` | text | its lines, without their `\n` or `\r\n` |
| `std/text.words` | text | its words: the runs between white space |
| `std/text.trim`, `.trim-start`, `.trim-end` | text | without white space (Unicode White_Space) at the ends |
| `std/text.find` | `[text needle]` | the index of the first occurrence, from 0 |
| `std/text.contains`, `.starts`, `.ends` | `[text part]` | the input itself, when it holds |
| `std/text.replace` | `[text from to]` | every occurrence replaced |
| `std/text.upper`, `.lower` | text | case mapped, by Unicode's one-to-one mappings (so `ß` stays `ß`) |
| `std/text.repeat` | `[text n]` | n copies |
| `std/text.reverse` | text | its characters reversed |
| `std/text.at` | `[text i]` | character i |
| `std/text.slice` | `[text i j]` | characters i up to, not including, j |
| `std/text.pad-start`, `.pad-end` | `[text width fill]` | padded to the width with the fill character |
| `std/int.parse` | text | the integer written in decimal, with an optional `-` |
| `std/int.show` | an integer | its decimal text |
| `std/int.parse-base`, `.show-base` | `[text base]`, `[n base]` | the same in a base from 2 to 36 |

```
cat
{  !main
   {  exe std/io!stdin
      exe std/io.ok
      set ?'in
      exe std/io!stdout
      exe std/io.ok
      set ?'out
      get [?'in ?'out]
      exe !copy
      … }

   !copy
   {  set [?'in ?'out]
      get ?'in
      exe std/io!read
      (  set [std/io:ok ?'c]
         get [?'out ?'c]
         exe std/io!write
         exe std/io.ok
         get [?'in ?'out]
         exe !copy
      |  set [std/io:error ?'why]
         die ?'why
      |  set [std/io:end] ) } }
```

Handles travel in the object, so a read loop is an ordinary `{ }` word
with fresh `?` variables on every iteration. `examples/` has `hello`,
`cat`, `grep` (where `one ( … )` collapses a search with several answers
before writing), `nl`, `trace` (`all`) and a JSON-RPC (MCP-style) server.

### 5.7 The analyzer

`two --check FILE…` reports places where a program probably means
something other than what it says. It never changes what a program means.
It is one pass that tracks which `?` variables are definitely bound at each
control, the same facts an optimiser needs to choose strategies (most
constrained first, dispatch on arms):

| Warning | Why it matters |
|---|---|
| `get` uses a variable that isn't bound | the get never succeeds (typos land here) |
| the right arm of `;` uses variables only the left arm binds | `;` applies to the whole sequence on its left |
| a compound `set` uses two or more variables that are already bound | it compares them instead of binding new values |
| a recursive `( )` word binds a `?` variable | later calls compare against the first value (often intended; `@mut` rebinds) |
| `in(…)` whose set is never bound | the match flounders |
| `set {?'x} . ?'rest` | each element comes out twice; `\.` takes it out once |
| a standard effect word with a `[M:error why]` answer followed by a step that can never take it | the exception is dropped. Handle it explicitly or call `M.ok`. |
| operands of different kinds, such as `[1] + [2]` | the pattern can never match or build |
| `get in(^(…))` of a set with an unbounded repetition | listing its members never finishes; the run stops with an error |
| a `set` that can match in several ways inside an effect word, outside `one`/`all` | when it does, the run stops with an error |
| `die p` where `p` uses an unbound variable | the message cannot be built |

The exception check looks at the next step of the same sequence. It warns
for a match that cannot take the error answer, or when every arm of an
alternative rejects it. It follows calls to pure words to a bounded depth.
A bare variable, an undecidable step, or returning the answer to the caller
does not trigger a warning.

Words written with `( )` run in their caller's scope, so the checks that
depend on what is bound are skipped inside them; a call to such a word is
followed into its body instead.

**Effects.** `two --effects FILE…` prints the inferred effect of every
word, in the spirit of Factor's stack effects but over the one object. The
effect is a set of entries `(In Out)`: In describes inputs the word accepts
and Out what it gives back for them. Nothing is declared or annotated;
effects are traced from the code, which is possible because `get` cannot
invent values: an object is built from constants, from parts of the input
bound by `set`, and from native words.

Both sides are patterns, and they share variables, so the relation between
input and output survives. A variable's shape is written at its first
occurrence, as the set pattern that matches exactly that shape: `?'a . ""`
is a string, `?'a . []` a list, `?'a . {}` a set, `?'a + 0` a number in the
default range, `max(?'a 9)` at most 9, `min(?'a 10)` at least 10, `?'a^u8` a
byte, and `in({:x :y})` one of a few symbols. A plain `?'a` is anything.
When the analysis knows what a string or list is made of, and the variable
occurs only once (so it needs no name), it is written as the set it belongs
to, with `^(…)` (§3.3): `in(^("" . many(in({"0" "1" … "9"}))))` is a string
of digits, `in(^([] . many([in(^u8)])))` a list of bytes.

```
list.member   {([?'a (?'b . [])] ?'a)}
json.decode   {((?'a . "") [json:error ?'b ?'c])
               ((?'a . "") [json:ok ?'b])}
json.digits   {(?'a^i7 char(?'a + 48))
               (min(?'a 10) in(^("" . many(in({"0" "1" "2" "3" "4" "5" "6" "7" "8" "9"})))))}
list.reverse  {(([?'a] . ?'b) (?'c . [?'a]))
               ([] [])}
json.number   {([?'a ?'b ?'c ?'d] [json:ok ?'d [?'a ?'b ?'c]])
               ([?'a ?'b (char(?'c^u8) . ?'d) ?'e] [json:error [?'a ?'b] (?'f . "")])
               …}
mcp.reply     {((?'a . "") (?'b . "\n"))}
```

The analysis is an abstract interpretation. A state holds a symbolic term
for the word's input and one for the current object; `set` unifies its
pattern into the current term (refining the input as it goes), `get` builds
a new term, `|` and `;` take both sides, a call applies the callee's
entries, and a `( )` word is expanded where it is called. Recursion is a
fixpoint over all words. It terminates because terms are cut off where a
constructor repeats inside itself (a list whose first element is a list of
the same form becomes "a list"), number ranges widen along a ladder of
standard widths, and similar entries are generalized (anti-unification) when
a word has too many.

The result **over-approximates**: every real answer is covered by an entry,
but an entry may cover objects the word never gives. The test suite checks
the first half: every answer of every run it makes is matched against the
word's effect (`two --effects --cover FILE`). Known places where it is
coarse: custom variables are not modelled (a read is any object), the
relation between the parts of a `.` split with several open parts is
dropped, and a variable whose shape mixes kinds prints as a plain `?'a`.
Vectors are tracked as terms, component by component, so
`set <?'x ?'y ?'z>  get [?'x ?'y ?'z]` has the effect
`{(<?'a ?'b ?'c> [?'a ?'b ?'c])}`, and constant arithmetic folds
(`get <1 2 3> + <4 5 6>` gives `<5 7 9>`). Membership in a declared set is
remembered: after `set in(json^value)` the analysis knows the object is a
JSON value, and a variable used once with that fact prints as
`in(json^value)`, so `json.decoded-value` has the effect
`{((?'a . "") in(json^value))}`. A variable used twice has no way to say
it: Two has no conjunction pattern, so `json.is-value` is `{(?'a ?'a)}`.

Element shapes are tracked one range per string (its code points) and
one shape per list (its elements), so `"-" . digits` and digits blur into
one alphabet, and a recursive shape (a JSON value) would need named sets
(§11). A number that may be anything in the default range prints as
`^i65`, the smallest width holding both `^i64` and `^u64`.

The effects already find real things: `.digits` accepts numbers down to −48
(`?'a^i7`), because `max(-5 9)` is 9, so `get -5 exe .digits` gives `"+"`;
only `.encode`'s `set ?'n + 0` keeps negatives away from it.

### 5.8 Compilation

`twoc -o EXE FILE…` compiles a program to an executable (by way of OCaml).
The promise is about answers, not their order:

> A compiled program gives the answers the interpreter gives, each as many
> times. For a given seed its own runs repeat exactly, but the order of
> its answers is not the interpreter's.

Committing to the order would tie every implementation to one evaluation
strategy for nothing: a program that depends on the order is already wrong
(§7.5). Duplicates are part of the meaning and are never merged; what the
compiler shares is the work of finding them.

The compiler sorts words by how many answers a step can have:

- **At most one answer.** A word whose every step has at most one answer
  becomes a plain function: variables are local variables, `set` is a
  destructuring match, `get` is a constructor, failure is a jump. `a ; b`
  and `one` keep this. So does `a | b` when no two arms can both have an
  answer, since then the arms share one answer between them. This is
  where the speed is: a decision tree, as in any pattern-match compiler,
  but only where the meaning allows it. Two arms are known not to overlap
  when
  - their leading `set` patterns cannot both match (different symbols,
    lists of different lengths, text that starts differently), or
  - one arm fails whenever the other's pattern matches. The compiler
    finds this by running the arm's first steps at compile time on what
    the other pattern says: beside an arm for `"null" . ?'r`, the arm
    `set char(?'ch) . ?'r  get ?'ch  exe .digit` is run with `?'ch` as the
    letter n, and fails. A catch-all arm with a test after it is therefore
    as cheap as an `else`, with no ordering among the arms.
- **Steps with one answer by arithmetic or by key.** `set ?'n + 1`, with
  `?'n` not yet known, is a subtraction and a range check. A `set`
  `{(k ?'v)} \. ?'rest` with `k` known is a lookup: no set has two entries
  with one key (§2).
- **Sets taken apart in a loop.** `set {p} \. ?'rest` is a loop over the
  set's elements in an order the seed picks, each with the set without
  it; `one ( set {p} \. ?'rest )` picks a single element, which makes a
  fold over a set a plain function that takes a key.
- **Lists that are never made.** After `get [?'l ?'c ?'r]` the compiler
  knows the object is a list of those three, so a `set [?'a ?'b ?'c]` that
  follows binds them directly, and a call passes them as three arguments
  to a version of the word made for three. State threaded through a
  parser this way costs no allocation.
- **Several answers.** Any other word becomes a function to a lazy stream
  with the interpreter's fair interleaving. Its one-answer stretches are
  still plain code, and arms that cannot both match are grouped, so `|`
  costs a choice only between groups that really overlap.
- **Left to the interpreter.** A `get` or `set` the compiler does not
  translate (arithmetic to be solved, sets taken apart, `many`, bytes) is
  handed to the interpreter's own build and match, with the variables it
  needs; so nothing is compiled approximately. Effect words, jobs and
  words that use kinds are interpreted as before and call compiled words.

`two --compile-report FILE…` lists each word as a function, a stream or
interpreted, with the step that decided it.

On the examples, recursive list words run about 50 to 150 times faster.
Every word on `json.decode`'s path is a function: 60 records take 1.2 s
interpreted and 0.01 s compiled, and a 620 KB document about a second. A
word that is all search (`sets.permutations`, 40,320 answers for eight
elements) takes 4.8 s interpreted and 0.6 s compiled; what is left there
is the cost of fair streams.

Open: splitting a set every way (`?'a \. ?'b`), arithmetic with several
unknowns,
numbers and floats without boxes where
a width is known (§5.7 has the shapes), compiling effect words, and deep
recursion (a compiled word uses the machine stack, and a step that runs
forever inside straight code cannot be interleaved with its siblings as
§7.2 asks).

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
Ans(/// p)(w, σ)    =  ⟦(w, σ)⟧
Ans(( o ))(w, σ)    =  Ans(o)(w, σ)
Ans({ o })(w, σ)    =  ⟦(w′, σ) | (w′, σ′) ∈ Ans(o)(w, ∅)⟧
Ans(exe f)(w, σ)    =  Ans(Δ(f))(w, σ)                   for a { } body this is the block rule
```

Patterns with custom variables follow §5.3.

**Errors.** A run can also mean *error*. `Ans` returns either a multiset of
answers or `Err(E)`, where E is the non-empty set of messages the program
could stop with, following the "imprecise exceptions" of Peyton Jones et al.
(1999): the meaning says which errors are possible, and the machine reports
one of them.

```
Ans(die p)(w, σ)    =  Err({σ(p)})
```

An error anywhere is an error of the whole: in `o₁ o₂`, `o₁ | o₂`, `( o )`,
`{ o }` and `exe f`, if any part that runs is `Err`, the result is `Err`
with the union of their messages; in `o₁ ; o₂`, an error in `o₁` is the
result, since an error is not "no answers". The other errors (§5.1) are
`Err` of their message at the step that raises them.

The machine stops at the first error it reaches. Its search is fair (§7.4),
so for a complete run (no `one`, `any` or `--first`) it stops with an error
exactly when `Ans` is `Err`, and the message is in E. *Whether* a run errs
therefore does not depend on the seed; *which* message it reports, and how
many answers it emitted before stopping, may. Those answers are not the
program's answers: an error has none. `one`, `any` and `--first` stop the
search early, so the seed decides whether an error is reached at all, as it
decides their answers.

**Recursion.** With `exe`, programs can recurse, and then these equations no
longer pin down `Ans`. Because `;` is not monotone, they can have no least
solution:

```
.p { exe .p ; get 1 }
```

The equation says `Ans(p)` equals itself if that is non-empty, and `{1}`
otherwise. `{1}` satisfies it, but so does `{2}`, or any other non-empty
set. The machine does something definite: `exe .p` recurses forever without
an answer, so the right arm never runs and `p` has no answers.

So **the meaning of a program is defined by the machine**: the answers it
emits in finite time. The equations above become lemmas that hold for
programs without recursion, where every program terminates and every `Ans`
is finite.

---

## 7. Operational semantics: a seeded BFS machine

### 7.1 Configurations

```
κ ∈ Cont   ::=  halt | then(o, κ) | commit(ℓ, κ)
             |  restore(σ, κ)                     leave a block
             |  store(i, w, κ) | load(i, x, w, κ)   finish a custom variable's set or get rule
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

⟨/// p, w, σ, κ⟩α           ↦  [⟨pass, w, σ, κ⟩α]
⟨( o ), w, σ, κ⟩α           ↦  [⟨o, w, σ, κ⟩α]
⟨{ o }, w, σ, κ⟩α           ↦  [⟨o, w, ∅, restore(σ, κ)⟩α]
⟨pass, w, σ′, restore(σ, κ)⟩α ↦ [⟨pass, w, σ, κ⟩α]
⟨exe f, w, σ, κ⟩α           ↦  [⟨Δ(f), w, σ, κ⟩α]          a { } body then resets σ by the block rule

⟨pass, w, σ, halt⟩α         ↦  []                          and emit the answer (w, σ)

choose(n, f, π, i)α         ↦  f(π(i)) · [choose(n, f, π, i+1)α]   if i < n
                            ↦  []                                   if i = n
```

**Custom variables.** `set p` with custom occurrences i₁ … iₖ (left to
right) runs as `set p′  write(i₁, x₁) … write(iₖ, xₖ)`, where `p′` replaces
each occurrence with a fresh `?` variable xⱼ. `get p` runs as
`read(i₁, x₁) … read(iₖ, xₖ)  get p′`. Here `write` and `read` are internal
controls, and `K` is the kind of instance i:

```
⟨write(i, x), w, σ, κ⟩α        ↦  [⟨{ new_K }, σ(x), σ, store(i, w, κ)⟩α]              if i ∉ dom σ
                               ↦  [⟨{ set_K }, [σ(x) σ(i)], σ, store(i, w, κ)⟩α]      if i ∈ dom σ
⟨pass, s′, σ, store(i, w, κ)⟩α ↦  [⟨pass, w, σ[i ↦ s′], κ⟩α]

⟨read(i, x), w, σ, κ⟩α         ↦  []                                                   if i ∉ dom σ
                               ↦  [⟨{ get_K }, σ(i), σ, load(i, x, w, κ)⟩α]           if i ∈ dom σ
⟨pass, r, σ, load(i, x, w, κ)⟩α ↦ [⟨pass, w, σ[x ↦ out][i ↦ s′], κ⟩α]   if r = [out s′], otherwise []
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

**How large the seed is.** The seed bounds what a run can explore, not what
exists. Every element of a set appears exactly once whatever the seed,
because each choice point's order is a bijection. But a b-bit seed reaches
at most 2ᵇ of the orders, and since no run reads all of `^u64` (at 10⁹
answers a second that takes 585 years), it bounds which prefixes can ever
be seen. So the seed is any string, and all of it counts:

- The run's key is BLAKE2s-256 (RFC 7693) of the whole seed: 256 bits, so up
  to 2²⁵⁶ distinct runs.
- A choice point's key comes from its parent's key and its address. This
  happens at every step, so it must be cheap and must lose no bits: two
  different parents give two different children. The address is absorbed
  with SipHash's round function, which is a bijection on 256 bits.
- Randomness is drawn from a key with BLAKE2s: the partner offsets and coin
  keys of swap-or-not (§8.1), and the seed of a Fisher–Yates shuffle. Each
  swap-or-not coin is SipHash-2-4 under its round's key.

Covering every order of a large set would take far more: one of the
(2⁶⁴)! orders of `^u64` needs about 1.2 × 10²¹ bits. What a 256-bit key
guarantees is that the reachable orders cannot be told apart from random
ones, as far as BLAKE2s cannot.

### 7.4 Properties to prove

- **Adequacy.** For every seed, the multiset of emitted answers equals
  `Ans(o)(w, σ)`; when that is `Err(E)`, the machine stops with a message
  in E.
- **The seed only orders.** This follows from adequacy. It is not proven,
  but it is tested: the test suite replays every run it checks, every word
  of the pattern guide and the inputs in `interp/test/cover.txt` under
  several seeds and with the index off, and requires the same multiset of
  answers each time, or an error each time. Words that choose with `one` or `any` are left out,
  since choosing by the seed is what they are for; a fold that uses `one`
  but whose result does not depend on the order (`patterns.fold`) stays in.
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

**Combined choices within a step** are ordered by mixed radix (`get`) or
dovetailing (`set`), so neither waits for the other to run out (§8.3).

**Across choice points, uniformity is per choice point, not per answer.**
For `A | B`, where `A` has 1 answer and `B` has 1000, the answer from `A` is
released first half the time. Fixing this would mean counting the answers
of whole programs, which is at least as hard as counting answers of a
match.

---

## 8. Seeded permutations and unranking

### 8.1 `perm(key, n)`

Which permutation is used depends on what is being ordered, not on how
large it is:

- **A list already in hand: Fisher–Yates.** A finite list of answers, or
  the arms of a choice, is shuffled in place by Fisher–Yates, with the
  generator seeded from the choice point's key.

- **A domain walked by index: a keyed pseudorandom permutation.** A range,
  a set that is unranked, or the floats of a width are never listed;
  their indices `0 … n−1` are visited through a keyed bijection that can
  be evaluated at a single point and looks random, at every n larger
  than one. A seed of b bits can name at most 2ᵇ permutations, and
  21! > 2⁶⁴, so for large n no scheme indexes every permutation anyway.
  Swap-or-not (Hoang, Morris & Rogaway 2012) works for any n:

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
  A Feistel network with cycle-walking is an alternative. In the
  interpreter, each round's offset K and its 128-bit coin key are drawn
  from the choice point's key with BLAKE2s once, and each coin is one bit
  of SipHash-2-4 (Aumasson & Bernstein 2012) under that key, applied to the
  pair's larger member. SipHash is a pseudorandom function on short
  messages, which is what the proof of swap-or-not assumes of its round
  function.

**Note: Lehmer codes for small domains.** An earlier draft used a Lehmer
code (the factorial number system) for small n: each index `0 ≤ i < n!`
names exactly one permutation,

```
unrank_perm(i, xs):              # xs is a list of n items
    out = []
    for k = n down to 1:
        d, i = divmod(i, (k−1)!)
        out.append(xs.pop(d))
    return out
```

and drawing each digit at random is Fisher–Yates. With a key of 256 bits
this indexes every permutation exactly uniformly up to about n = 57,
where swap-or-not is only close to uniform. Neither implementation does
this, since answer order is not promised and no program can observe the
difference; it may return later as an option, chosen by a flag, beside
swap-or-not.

### 8.3 Orders of combined choices

A step that combines several choices could enumerate them like an odometer:
the first choice stays put while the second runs through all of its values.
That is a valid order, since every combination still comes out exactly once,
but for large sets nobody ever sees the first choice move: in
`get [in(^u16) in(^u16)]` the first 65,536 answers would share their first
element. The order is the seed's business and never changes the answers
(§7.4), so two better orders are used instead, one where the sizes are known
and one where they are not.

**`get`: mixed radix.** `get` with `in(S₁) … in(Sₖ)` knows every size.
Number the combinations like a clock (one digit per set, digit i in base
|Sᵢ|, the last varying fastest), so N = |S₁| × … × |Sₖ| combinations get
the numbers 0 … N−1. Answer i is the combination numbered
`permute(key, N, i)` (§8.1), decoded digit by digit with `unrank`. Every
combination comes out once, the first answers are spread over the whole
product, and nothing is stored but a counter.

**`set`: dovetailing.** A match does not know how many answers each choice
leads to until it tries, and some lead to none. Its choices are combined
along diagonals, as in Cantor's enumeration of pairs: each round starts
the answers of one more outer choice and takes one answer from every
choice started so far, so the grid of (outer, inner) is walked
(0,0), (0,1), (1,0), (0,2), (1,1), (2,0), …. Every answer still comes out
once, no choice waits for another to run out, and after k answers about
√(2k) choices are in progress. Each inner choice is keyed by the element
the outer one chose, so every row has its own order.

```
get [in(^u16) in(^u16)]                             [18842 14303] [39484 48530] [29546 5036] …
get ^u16  set {?'x} \. {?'y} \. ?'r  get [?'x ?'y]   [50090 36476] [50090 64484] [11851 36170] …
```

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

These hold when every variable in `p` is a `?` variable. With custom
variables they hold only for well-behaved kinds (§5.3).

**Blocks.**

| Law | Holds? |
|---|---|
| `{ { o } } ≡ { o }` | yes |
| `{ o₁ \| o₂ } ≡ { o₁ } \| { o₂ }` | yes |
| `{ o₁ ; o₂ } ≡ { o₁ } ; { o₂ }` | yes: `{ o₁ }` has answers exactly when `o₁` does |
| `{ o₁ o₂ } ≡ { o₁ } { o₂ }` | **no**: `o₂` sees `o₁`'s bindings only inside one block |
| `{ get p } ≡ get p` | only if `p` has no variables |
| `( o ) ≡ o` | yes, by definition |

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
| `(get [1] set [?'x]) ; get 2` | `?'x = 1` (the right arm never runs) |
| `get [1 2 3]  set ?'x . [?'y] . ?'z` | 3: one per position of `?'y` |
| `get ^u2  set {?'x} \. ?'r` | 4: each element once, `?'r` = the rest |
| `get ^u2  set {?'x} . ?'r` | 8: each element twice, once with `?'r = ^u2 ∖ {x}` and once with `?'r = ^u2` |
| `get ^u2  set {?'x} \. {?'y} \. ?'r` | 12: ordered pairs with `x ≠ y` |
| `get ^u2  set {?'x ?'y} . ?'r` | 56: in general 4n(n−1) + 2n, including the 2n answers with `x = y` |
| `set ?'w  get {?'w} . ^u2  set ^u2` | succeeds iff the object is a member of u2; one membership check, no search |
| `get ?'y  set ?'x . ?'d` (with `?'x` bound) | one answer, d = y − x, if x ≤ y; otherwise none |
| `get 1  set ?'x  { get ?'x }` | none: the block cannot see `?'x` |
| `get [1 2]  { set ?'a . ?'b  get 1 }` | the object 1, three times |
| `math { .inc { set ?'x  get ?'x . 1 } }`, then `get 9  exe math.inc` | 10 |
| `get [1 2 3]  set [@fifo'a @fifo'a @fifo'a]  get [@fifo'a @fifo'a]` | `[1 2]` |
| `get {("foo" "bar") 1}  set {("foo" ?'v)} \. ?'rest` | `?'v = "bar"`, `?'rest = {1}` |
| `get {("a" 1)} . {("a" 2)}` | none: two entries with the key `"a"` |

Counting the 56: for x ≠ y there are 12 pairs, and `?'r`
must contain the other two elements and may or may not contain x and y, so
12 · 4 = 48 answers. For x = y there are 4 elements with 2 choices each,
giving 8. The total is 56.

---

## 11. Deferred and open

**Deferred**

- **Shuffle on lists.** Expressible with recursion. Could become a primitive
  so that all 2ⁿ splits form one choice point.
- **Random committed choice.** Commit to one arm chosen by the seed. The
  symbol `!` is free for it, since `!x` is now the custom kind `@mut`.
- **Weights.** Generalise `perm` to a distribution over orderings, uniform
  by default. For weighted sampling without replacement, see
  Efraimidis–Spirakis. This affects only the order, never the answers.
- **Collecting answers into a set** (Hehner's packaging). Like `;`, it has
  to wait for exhaustion.
- **Dynamic calls** (`exe ?'f`): ruled out for now, possibly for good.
- **Privacy and loading.** Fresh or private symbols (the old `&name` idea),
  and `req` for loading a file as a module.

**Open**

- **Where a number's width lives.** If the width is part of the object and
  equality ignores it, equal objects can behave differently:

  ```
  get 3^u2  set ?'x       x = 3^u2
  get 3^u3  set ?'x       succeeds, since 3^u3 = 3^u2; x stays 3^u2
  get ?'x . 1             fails: 3 + 1 overflows u2
  ```

  Swapping the first two lines makes the last one succeed. The options are:
  - **A** *(recommended)*: the object is just the number, and `2^u2` is a
    pattern meaning "2, which must be in `^u2`". Overflow is the same check
    on a result, e.g. `get (?'x . 1)^u8`. An analyzer can require every
    number pattern to carry a width.
  - **B**: the object carries its width, and the runtime decides the width
    of each result. This keeps "numbers carry their width" literally true,
    but breaks substitutivity.
- **Entry point:** a word given to the runner (e.g. `app.main`), or a
  convention.
- **`( )` words:** what they mean exactly, and how loop state works.
- **Better plans.** Exact plans for constant set operands (e.g.
  `{1} . ?'r`, where the constant's elements are forced into that operand)
  and for mixed operators within one level (e.g. `({?'a} \. ?'b) . ?'c`, where
  an operand matches a subset rather than one element). Which other pattern
  shapes have exact plans? What is the best relaxation for a given pattern,
  and how good a bound M can be found cheaply? When are approximate plans
  acceptable?
- **Is `;` still needed?** With `\.` tests (§3.3), entries and `any`, most
  uses of `;` disappear. What only `;` can do is a general "otherwise": run
  the second arm because the first found nothing, however complex the first
  arm is.
- **Ordered split** (an idea). `A ◁ B` would be `A ∪ B` where every element
  of A precedes every element of B in canonical order, so `{?'x} ◁ ?'rest`
  takes the least element. It satisfies the operator law (its splits are
  list cuts), but it makes the canonical order observable, which `one`
  avoids.
- **Repetition.** `^(p)` and `many(p n m)` are in the language (§3.3).
  Still open:
  - Collecting the pieces of a repetition, like a regular expression's
    capture groups: variables bind once, so this is a job for custom
    variables, or for a new kind of variable.
  - Deciding equality between two descriptions. Regular languages allow it
    (by comparing derivatives), but the atoms are sets, possibly other
    `^(…)`, so it needs care; today two descriptions are equal only when
    written alike.
  - Recursive sets are declared sets (§5.4), such as
    `^tree [] . many([in(^u8 . ^tree)])` or `json^value`. Listing a declared set that is
    not a language, even a finite one such as
    `^point {("x" in(^u1)) ("y" in(^u1))}`, is not supported yet: it would
    need the mixed-radix enumeration of §8.3 over the set's choices.
- **`*` beyond numbers: rejected.** Every monoid has repetition
  (`3 * x = x . x . x`), and on numbers that is multiplication. But it does
  not make sense with `set`: against the empty list or string, `0 * x`
  matches for every x, and lists have no width to bound x; on sets,
  `S = n * S` for every n ≥ 1, so the answers carry no information. So `*`
  stays on numbers. A narrower `repeat(?'n ?'x)` with n ≥ 1 and x non-empty
  would be finite (period detection on strings and lists) if it is ever
  needed.
- **Merge and assoc.** Right-biased merge of entries is associative, but its
  inverse is infinite (an overridden value could have been anything), so it
  cannot be an operator. `assoc` is definable as a word with `;` (or, with
  entries, with `|`); `merge` is a fold, so it wants `one` or builtins.
- **Surface syntax.** The precedence of `.` vs `\.`, the syntax for types
  (`^uₙ`) and for `max`, and module paths.
- **Built-in intensional sets** beyond `^uₙ`, `^iₙ` and `^(…)`.
- **Extensions and threads.** An extension's own thread cannot yet hand a
  result to a job (a window's events, a finished GPU upload); a word that
  waits on a file descriptor works around it (§13.3). A mailbox that a C
  thread can send to is the likely answer.
- **More concurrency.** Jobs (§5.6) take turns on one core. Open: waiting
  with a time limit (a `!take` or a read that gives up), which also gives
  timeouts on connections; waiting on several things at once other than
  through messages; a block that waits for the jobs it started; and using
  several cores, which pure search could do without changing what a
  program means, since answers have no order to keep. TLS and HTTP are not
  there yet either.
- **Effects, still open** (effect words and `std/io` are in §5.6):
  - **Concurrency.** `|` in an effect word should run its arms
    concurrently, with the seed as the scheduler, so a given seed always
    gives the same interleaving and concurrent programs are replayable
    (deterministic simulation testing). Today the arms run one after another
    in seeded order.
  - **Testing by swapping `io`.** Every effect goes through a named `std/io`
    word, so a run could replace `std/io` with a Two module that reads from
    fixed values and records writes (effect handlers, at the module level).
  - **Later, maybe: devices.** Conveniences explored and deliberately set
    aside until the base has proved itself: effectful custom kinds
    (`@!kind'name`) such as `@!stdin` and `@!stdout`; `new` as a third verb
    (initialize, beside write and read); an `end` rule run when a variable's
    scope ends, for closing automatically; and devices staying visible in
    nested blocks. Devices would pass the get/set criterion (they never see
    the search: the match is decided first, and in an effect word it must
    have one answer), but they need more machinery than the base should
    have. The interpreter parses `new`, `@!kind'name` and `end` rules but
    does not run them.
  - The purer alternative, returning effect requests as data for the runner
    (as Elm does), makes interaction awkward, so it is not the lead.

---

## 12. Memory

This section says what any implementation may rely on about the lifetime
of objects, and how the reference runtime (the Zig implementation,
`zig/`) manages memory. Nothing here changes what a program means: a
program cannot observe when an object is reclaimed, except through a
handle's release (below).

### 12.1 What makes it simple

- **Objects are immutable.** Nothing changes an object once it is made;
  "updating" makes a new one.
- **Objects are acyclic.** An object can only contain objects that existed
  before it, so no object contains itself, directly or through others.
  The recursion that declared sets allow (`^tree ^([] . many([in(^u8 .
  ^tree)]))`) goes through the set's *name*, which is looked up, not
  through a pointer.
- **Variables are values.** A substitution σ is itself an immutable map
  from variables to objects; custom variables keep their state in σ
  (§5.3). Nothing outside σ and the current object holds a program's
  data.

So reference counting reclaims every object as soon as the last reference
to it goes, and needs no cycle collector. Tracing collectors exist for the
cycles that mutation creates; Two has no mutation. An implementation must
keep this true of its own structures: a memoised suspension that holds a
reference to something that later holds it would be a cycle, so answer
streams are explicit iterators, not self-updating thunks.

### 12.2 The reference runtime

**Values.** A value is one machine word. Small integers (63 bits, signed),
symbols (an index into a table of interned names) and job handles are
held in the word itself and cost nothing to copy or drop. Everything else
is a pointer to a block with a header (a reference count and a kind)
followed by the contents. Integers beyond 63 bits are boxed limbs; floats
are boxed doubles.

**Sharing.** Strings, bytes and lists are a view (a start and a length)
into a buffer that views share, so `set ?'a . ?'b` on a list takes it
apart without copying. A small view of a large buffer keeps the whole
buffer alive; the runtime may copy a view out when it is much smaller than
its buffer.

**Ownership.** Every reference is either owned (it will be released) or
borrowed (it is valid only while its owner keeps it). A word borrows its
input and owns the answers it gives; σ owns its values; a list owns its
elements. Most of the counting a naive scheme does disappears this way:
reading a value never touches its count.

**Reuse.** When a value's count is one, nothing else can see it, so an
operation that would copy it and drop the original may change it in place
instead: `set [?'x] . ?'xs  get [?'y] . ?'xs` can reuse the cell. This is
invisible to the program, because nothing else holds the old value.

**Freeing.** Releasing the last reference frees the block and releases
what it contains, with a work list rather than recursion, so dropping a
list of a million elements does not grow the stack.

**Search.** The state of a search (choice points, answer streams, the
work list of an effect word) belongs to the evaluator, not to the
program, and is freed when its branch fails, finishes or is cut (`one`,
`;`). It is tree-shaped: a branch is never shared with a sibling. The
temporary work of one matching step (candidates, splits) lives in an
arena that is reset when the step ends; the bindings it produces are
values and outlive it. Depth-first backtracking (Prolog's) can free a
failed branch by popping a stack; fair interleaving (§7) keeps many
branches alive at once, so branches are freed one by one instead.

**Jobs.** Jobs share nothing but immutable values. Sending a message
passes a reference: there is no copy, since no one can change it. While
jobs take turns on one thread (§5.6), counts are ordinary integers. When
jobs run on several cores, a value that is sent to another job is first
marked shared, and only shared values are counted atomically.

**Handles.** A handle (a file, a socket, a window, a GPU buffer) has a
release function, which the runtime calls exactly once, when the last
reference to the handle goes. A program never needs to close a handle
for its resources to be freed; closing (`std/io!close`) only does it
sooner. Another implementation may delay a release, but never past the
end of the program, and a program must not depend on when it happens.

---

## 13. Extensions

An extension is a native module: a module path, and words written in C
or in any language that can export C functions (Zig, Rust, C++). The
standard library is written the same way, against the same interface, so
the interface is enough for anything `std/io` or `std/net` does. It is
declared in `zig/include/two.h`; this section is its meaning.

### 13.1 Modules and words

An extension registers modules. A module has a path (`gl/window`), and a
program uses it with `req gl/window` like any other module; its names are
written in full (`gl/window!open`). A path under `std/` is reserved. A
module from an extension and one from a file may not have the same path.

Each word has a name, `.name` or `!name`, with the same meaning as in a
file (§5.6):

- **A pure word** (`.name`) is a function of its input: the same input
  always gives the same answers, as many times each, and it has no
  effects. Search may call it any number of times, in any order, or not
  at all, and the compiler may move or share calls. An extension that
  breaks this makes the program's meaning undefined.
- **An effect word** (`!name`) may do anything, and is called once for
  each time the program reaches it (§5.6).

A word receives its input borrowed and gives answers: none (failure), one,
or several, each an owned value. It may instead stop the program with a
message, as `die` does (§5.1). An exception, something the program should
handle, is an answer such as `[gl/window:error why]`, never a way out.

An extension may also register sets (`gl/key^code`), given as objects, and
symbols are written by full name (`gl/window:closed`); nothing needs to be
declared to use a symbol.

### 13.2 Objects across the boundary

The interface never exposes the runtime's representation. An extension
builds objects with constructors (an integer, a symbol by full name, a
string from UTF-8, bytes, a float, a list, an entry, a set, a handle) and
reads them with accessors that check the kind. A constructor that cannot
make its object (a set with two entries for one key, a string that is not
UTF-8) says so instead of giving one. Reference counts are the
extension's business only for values it keeps beyond the call: it
retains what it keeps and releases it later.

A **handle type** names a kind of handle and gives its release function
(§12.2). `two_handle_data` returns the extension's pointer only for a
handle of its own type, so one extension cannot be handed another's
handle by mistake.

### 13.3 Waiting

An effect word that would block (reading a socket with nothing to read,
waiting for the next frame) does not block. It says what it is waiting for
(a file descriptor becoming readable or writable, or a time) and gives no
answers; the scheduler runs other jobs and calls the word again, with the
same input, when the condition may hold. So a word that can wait must not
do anything it cannot do again before it decides to wait. A word that
never waits needs none of this.

### 13.4 Threads and loading

Words are called on the runtime's thread, one at a time per job. An
extension may run threads of its own, but may touch values only from a
word that is running. (Handing results from another thread back to a job
is open, §11.)

An extension is a shared library that exports `two_extension_init`, named
on the command line (`--ext gl.so`), or a static library linked into the
runtime or into a compiled program, which registers itself the same way.

The Zig command loads shared libraries at startup after registering the
standard library and before reading the program. Repeat `--ext` to load
several libraries in command-line order. Relative library paths are
relative to the current working directory. The executable supplies the
`two.h` functions to the library.

The runtime calls `int two_extension_init(two_registry *, int abi_version)`.
The extension compares the argument with the `TWO_ABI_VERSION` it was
built against before registering anything. It returns
`TWO_EXTENSION_ABI_MISMATCH` for another version, zero for success, and
any other nonzero value for initialization failure. Module paths and
bare names use letters, digits, underscores and hyphens, with slashes
between module path components. Register each module once. An extension
may register sets for its own modules after registering the module.

A missing library or entry point, initialization failure, or failed
registration stops startup, even when the extension ignores a
registration error. The command rejects a native module path that is
already registered or reserved for the standard library. When a native
module is requested or supplied as an explicit source file, the command
checks for a conflict with the corresponding source. The runtime keeps
libraries loaded until program values, the registry and VM native state
have been released.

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
- S. Peyton Jones, A. Reid, T. Hoare, S. Marlow, F. Henderson, "A semantics
  for imprecise exceptions" (PLDI 1999).
- J.-P. Aumasson, D. J. Bernstein, "SipHash: a fast short-input PRF"
  (INDOCRYPT 2012).
- M.-J. Saarinen, J.-P. Aumasson, "The BLAKE2 cryptographic hash and
  message authentication code (MAC)", RFC 7693 (2015).
