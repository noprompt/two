# Example programs

Programs written against `doc/two.md` as it stands, to get a feel for the
language. They run on the interpreter in `interp/`, and `interp/test/run.sh`
checks every expected answer below. For example:

```bash
interp/_build/default/bin/main.exe examples/*.two --main sets.permutations --input '{1 2 3}'
```

Symbols in `--input` are written in full (`stats:a`), since the input is
not inside any module.

## Assumptions beyond the doc

- **Precedence:** sequencing binds tighter than `|` and `;`. Mixing `|` and
  `;` needs parentheses.
- **Entry point:** the runner is given a word (e.g. `app.main`) and an input
  object, and prints every answer.
- **Standard kinds:** `@mut` is available everywhere (naming kinds across
  modules is still open).
- **Strings** are lists of character codes (proposed in the doc).
- **Number widths** follow option A (the width belongs to the pattern), but
  only `lists.two` writes them out (`0^u32`, `(?/n . 1)^u32`), to show what
  that looks like.

## What each file shows

| File | Program | Expected answers |
|---|---|---|
| `lists.two` | `[1 2 3]` → `list.reverse` | `[3 2 1]` |
| | `[1 2 3]` → `list.length` | `3` |
| | `[1 [1 2 1]]` → `list.member` | `1`, twice (one per occurrence) |
| | `[3 1 2 0 5]` → `list.at-least-2` | `[3 2 5]` |
| `sets.two` | `[{1} {1 2}]` → `sets.subset` | `[{1} {1 2}]` |
| | `[{1 2} {2 3}]` → `sets.intersection` | `{2}`, once |
| | `{1 2}` → `sets.powerset` | `{}`, `{1}`, `{2}`, `{1 2}` |
| | `{1 2 3}` → `sets.permutations` | all 6 orderings |
| | `{1 2 3}` → `sets.sum` | `6`, **six times** |
| | `{1 2 3}` → `sets.sum-once` | `6`, once (uses `one`) |
| `db.two` | `db.staff` | `["ada" db:math]`, `["grace" db:navy]` |
| `json.two` | `[:null [:true]]` → `json.encode` | `"[null, [true]]"` |
| | `"[null, [true]]"` → `json.decode` | `[json:null [json:true]]` |
| `stats.two` | `[stats:a stats:b stats:a]` → `stats.histogram` | `{[stats:a 2] [stats:b 1]}` |
| `rand.two` | `rand.any-u32` | every u32 once; the first is uniformly random |
| | `[{1 2 3 4} 5]` → `rand.subset-sum` | `{1 4}` and `{2 3}`, once each |
| `top.two` | `[3 9 4 1]` → `top.largest` | `9` |
| | `[3 9 4 1]` → `top.top-two` | `[9 4]` |
| `patterns.two` | (one word per row of `doc/patterns.md`) | see `doc/patterns.md` |
| `app.two` | `app.main` | the 6 orderings of `{1 2 3}`; the first is uniformly random |
| `hello.two` | `hello.main --quiet` | writes `hello, world` |
| `cat.two` | `"some-file"` → `cat.main --quiet` | writes the file, or prints `[io:error …]`'s reason |
| | `hello.trace --quiet` | prints the 6 permutations as the search reaches them |

## How it feels

**What works well**

- **`set` as `let`.** `exe .f  set ?/r` reads as "call f, name the
  result", and destructuring, binding and testing are the same thing.
- **Case analysis with `|`.** Every arm runs, the ones whose patterns don't
  match fail, and nothing is hidden (`json.encode`).
- **Relational definitions.** `sets.intersection` and `db.staff` say what
  the answer *is*, and the search finds it. The join in `db.staff` is just a
  variable used twice.
- **Parsing by matching.** `json.decode` splits the string at every `", "`
  and lets the wrong splits fail. It mirrors `json.encode` almost line for
  line.
- **`\.` as an enumerator.** `set ?/sub \. ?/rest` is the power set and
  `set {?/x} \. ?/rest` is a lazy Fisher–Yates shuffle, so seeded random
  sampling needs no special code (`rand.two`).
- **Loops through custom variables.** `stats.walk` is a `( )` word that
  keeps all its loop state in `@tally/h` and `@mut/rest`, which answers the
  open question about loop state in practice.

**What rubs**

1. **Folding over a set multiplies answers.** Taking a set apart with Pick
   visits every order, so `sets.sum` returns 6 six times, and
   `rand.subset-sum` returned each subset |subset|! times. It's honest,
   but it makes every fold over a set factorial. **Now fixed with `one`:**
   `sets.sum-once` takes the set apart once, in an order chosen by the seed,
   and `rand.subset-sum` uses it.
2. **`( )` loops can't use `?` variables.** A `?` variable binds once, so in
   a loop the second iteration compares instead of rebinding.
   `stats.walk` works only because it uses custom variables throughout. An
   analyzer should flag `?` variables in recursive `( )` words.
3. **Empty input leaves a custom variable unreadable.** `new` runs only on
   the first `set`, so `stats.histogram` on `[]` never writes `@tally/h`, and
   the final `get` fails instead of returning `{}`.
4. **Choosing `.` or `\.` is easy to get wrong.** `{?/x} . ?/rest` yields
   every element twice. An analyzer could warn when a singleton is united
   with a rest variable using `.`.
5. **Every rest must be named.** With no anonymous variables, patterns
   accumulate names that are never used (`?/other-people`, `?/before`).
6. **Words aren't bidirectional, only patterns are.** `json.decode` has to be
   written by hand; it can't be derived by running `json.encode` backwards.
7. **No comments at declaration level.** `nop` is a control, so it only fits
   inside bodies.
8. **Widths are noisy.** `(?/n . 1)^u32` on every arithmetic step adds up
   quickly (`list.length`).
9. **No "first answer only" inside the language.** *Now there is:* `one ( o )`
   gives the first answer of `o`, in seeded order.
10. **`;` captures the whole sequence on its left.** Sequencing binds
    tighter than `;`, so `set [?/k ?/t] (A) ; (B)` means
    `(set [?/k ?/t] (A)) ; (B)`, and `B` runs without `?/k` and `?/t`.
    The first version of `stats.two` had exactly this bug; the fix is
    `set [?/k ?/t] ( (A) ; (B) )`. Found by running it.
