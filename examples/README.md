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
- **Strings** are their own kind of object (Unicode code points).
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
| `json.two` | `"{\"a\": [1, {\"b\": null}]}"` → `json.decode` | `[json:ok {<"a" [1 {<"b" json:null>}]>}]` |
| | `"[true,\n  false,\n  oops]"` → `json.decode` | `[json:error [3 3] "expected a value"]` |
| | `"{\"a\": 1, \"a\": 2}"` → `json.decode` | `[json:error [1 10] "duplicate key"]` |
| | `{<"k" [1 2]>}` → `json.encode` | `"{\"k\": [1, 2]}"` |
| `stats.two` | `[stats:a stats:b stats:a]` → `stats.histogram` | `{[stats:a 2] [stats:b 1]}` |
| `rand.two` | `rand.any-u32` | every u32 once; the first is uniformly random |
| | `[{1 2 3 4} 5]` → `rand.subset-sum` | `{1 4}` and `{2 3}`, once each |
| `top.two` | `[3 9 4 1]` → `top.largest` | `9` |
| | `[3 9 4 1]` → `top.top-two` | `[9 4]` |
| `patterns.two` | (one word per row of `doc/patterns.md`) | see `doc/patterns.md` |
| `app.two` | `app.main` | the 6 orderings of `{1 2 3}`; the first is uniformly random |
| `hello.two` | `--main hello!main` | writes `hello, world` |
| `cat.two` | stdin → `--main cat!main` | copies stdin to stdout, character by character |
| `grep.two` | stdin, `"apple"` → `--main grep!main` | writes the lines containing `apple`; a line containing it twice is written once (`one`) |
| `nl.two` | `"some-file"` → `--main nl!main` | writes the file's lines numbered, or `nl: …` on stderr |
| `trace.two` | `--main trace!main` | prints the 6 permutations of `{1 2 3}` (`every`) |
| `mcp.two` | JSON-RPC lines on stdin → `--main mcp!main` | answers `initialize`, `tools/list` and `tools/call` (`add`); notifications get no reply |
| `lines.two` | (a library) | `/lines!read` reads a line from a handle; `/lines!write` writes text |

## Effect words

`hello`, `cat`, `grep`, `nl`, `trace` and `mcp` are effect programs
(`doc/two.md` §5.6): their entry point is an effect word, and they do I/O
through the native `io` module with handles passed around in the object.
`mcp.two` doesn't yet answer unknown methods or malformed JSON, because
those error responses need negative codes (`-32601`, `-32700`) and numbers
are only naturals for now.

## The JSON codec

`json.two` is a moderately serious codec. JSON values are represented as:

| JSON | Two |
|---|---|
| `null`, `true`, `false` | `json:null`, `json:true`, `json:false` |
| number | a number (non-negative integers only: no fractions, exponents or negatives yet) |
| string | a string |
| array | a list |
| object | a set of entries `{<key value> …}`, where each key is text |

`json.decode` answers `[json:ok value]` or `[json:error [line column]
message]`. The parser threads a state `[line column rest]` through every
word, and each step answers `[:ok value state]` or `[:error position
message]`, so errors are propagated by explicit case analysis. It reports
unterminated arrays, objects and strings (at their opening position),
missing `,` `]` `}` and `:`, non-string keys, duplicate keys (at the key),
control characters, unknown escapes, and trailing text.

`json.encode` turns a value back into text. Numbers are written in decimal
by solving n = 10·q + d with a pattern. Object keys come out in an order
chosen by the seed (`one` takes one entry at a time).

Writing it showed:

- **`;` earns its keep as "otherwise".** Every "expected …" error is the
  second arm of a soft cut: try every valid form, and if none applies,
  report what was expected. Positive tests can't easily say "none of the
  above".
- **Error propagation is explicit and repetitive.** Every call is followed
  by `( set [:error …] get [:error …] | set [:ok …] … )`, much like Go's
  `if err != nil`.
- **Both traps from below bit again.** `;` captured a whole sequence twice
  (in `.array` and `.object`), and a `?` variable reused within one word
  compared instead of rebinding (in `.members`). Both were found only by
  running it, which makes a strong case for the analyzer.
- **Speed.** A 2.5 KB document decodes in about 0.35 s. With strings as
  lists of character codes it took 0.6 s; real strings slice without
  copying. Building a string one character at a time still copies.

## Checking

`two --check examples/*.two` reports no warnings except the four programs in
`patterns.two` that fail on purpose. The traps listed below (the `;`
precedence, reused variables, `?` variables in `( )` loops, floundering,
`.` where `\.` was meant) are all reported by it;
`interp/test/traps.two` holds the original buggy versions.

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
11. **Reusing a `?` variable within a word compares instead of rebinding.**
    `.members` in `json.two` first matched the key's position into
    `?/l ?/c ?/r` and later the `:`'s position into the same names, so the
    second match silently failed. Found by running it.
