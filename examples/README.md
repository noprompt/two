# Example programs

Programs written against `doc/two.md` as it stands, to get a feel for the
language. They run on the interpreter in `interp/`, and `interp/test/run.sh`
checks every expected answer below. For example:

```bash
interp/_build/default/bin/main.exe examples/sets.two --main .permutations --input '{1 2 3}'
```

Each file is a module named after it (`sets.two` is `sets`), and a file
that uses another says so at its top (`req json`, `req std/io`). The
examples directory is the project root, so `--main mcp!main` works from any
file there, and `--root examples --main json.decode` needs no file at all.
Symbols in `--input` are written in full (`stats:a`), since the input is
not inside any module.

## Assumptions beyond the doc

- **Precedence:** sequencing binds tighter than `|` and `;`. Mixing `|` and
  `;` needs parentheses.
- **Entry point:** the runner is given a word (e.g. `app.main`, or `.main`
  in the file named) and an input object, and prints every answer.
- **Standard kinds:** `@mut` is available everywhere (naming kinds across
  modules is still open).
- **Strings** are their own kind of object (Unicode code points).
- **Number widths** follow option A (the width belongs to the pattern), but
  only `lists.two` writes them out (`0^u32`, `(?'n . 1)^u32`), to show what
  that looks like.

## What each file shows

| File | Program | Expected answers |
|---|---|---|
| `lists.two` | `[1 2 3]` → `lists.reverse` | `[3 2 1]` |
| | `[1 2 3]` → `lists.length` | `3` |
| | `[1 [1 2 1]]` → `lists.member` | `1`, twice (one per occurrence) |
| | `[3 1 2 0 5]` → `lists.at-least-2` | `[3 2 5]` |
| `sets.two` | `[{1} {1 2}]` → `sets.subset` | `[{1} {1 2}]` |
| | `[{1 2} {2 3}]` → `sets.intersection` | `{2}`, once |
| | `{1 2}` → `sets.powerset` | `{}`, `{1}`, `{2}`, `{1 2}` |
| | `{1 2 3}` → `sets.permutations` | all 6 orderings |
| | `{1 2 3}` → `sets.sum` | `6`, **six times** |
| | `{1 2 3}` → `sets.sum-once` | `6`, once (uses `one`) |
| `db.two` | `db.staff` | `["ada" db:math]`, `["grace" db:navy]` |
| `json.two` | `"{\"a\": [1, {\"b\": null}]}"` → `json.decode` | `[json:ok {("a" [1 {("b" json:null)}])}]` |
| | `"[true,\n  false,\n  oops]"` → `json.decode` | `[json:error [3 3] "expected a value"]` |
| | `"{\"a\": 1, \"a\": 2}"` → `json.decode` | `[json:error [1 10] "duplicate key"]` |
| | `{("k" [1 2])}` → `json.encode` | `"{\"k\": [1, 2]}"` |
| `stats.two` | `[stats:a stats:b stats:a]` → `stats.histogram` | `{[stats:a 2] [stats:b 1]}` |
| `rand.two` | `rand.any-u32` | every u32 once; the first is uniformly random |
| | `[{1 2 3 4} 5]` → `rand.subset-sum` | `{1 4}` and `{2 3}`, once each |
| `top.two` | `[3 9 4 1]` → `top.largest` | `9` |
| | `[3 9 4 1]` → `top.top-two` | `[9 4]` |
| `patterns.two` | (one word per example in `doc/patterns.md`) | see `doc/patterns.md` |
| `app.two` | `app.main` | the 6 orderings of `{1 2 3}`; the first is uniformly random |
| `hello.two` | `hello.two --main !main` | writes `hello, world` |
| `cat.two` | stdin → `cat.two --main !main` | copies stdin to stdout, character by character |
| `grep.two` | stdin, `"apple"` → `grep.two --main !main` | writes the lines containing `apple`; a line containing it twice is written once (`one`) |
| `nl.two` | `"some-file"` → `nl.two --main !main` | writes the file's lines numbered, or `nl: …` on stderr |
| `trace.two` | `trace.two --main !main` | prints the 6 permutations of `{1 2 3}` (`all`) |
| `mcp.two` | JSON-RPC lines on stdin → `mcp.two --main !main` | answers `initialize`, `tools/list` and `tools/call` (`add`); notifications get no reply |
| `cli.two` | `cli.two --main !main -- greet ada` | a command-line program: reads its arguments (`std/os!args`), an environment variable (`home`), runs `tr` (`upper TEXT`, with `std/proc!run`), and exits with status 2 and a usage line for anything else |
| `change.two` | `change.two --main !main -- 31` | a small tour: a declared set of coins, a search (`+` run backwards finds every three coins that make the amount), and an effect word that prints each answer |
| `echo.two` | `echo.two --main !serve -- 7000`, then `echo.two --main !send -- 7000 hello` | a TCP echo server (answers each line in upper case, with a job for each connection; `quit` stops it) and its client |
| `lines.two` | (a library) | `/lines!read` reads a line from a handle; `/lines!write` writes text |

## Effect words

`hello`, `cat`, `grep`, `nl`, `trace` and `mcp` are effect programs
(`doc/two.md` §5.6): their entry point is an effect word, and they do I/O
through the native `std/io` module with handles passed around in the object.
`mcp.two` answers unknown methods with `-32601` and malformed JSON with
`-32700`.

## The JSON codec

`json.two` is a moderately serious codec. JSON values are represented as:

| JSON | two |
|---|---|
| `null`, `true`, `false` | `json:null`, `json:true`, `json:false` |
| number | a number (integers that fit in 64 bits; no fractions or exponents yet) |
| string | a string |
| array | a list |
| object | a set of entries `{(key value) …}`, where each key is text |

The table is also declared in the language, as the set `json^value`:

```
^value   {:null :true :false} . ^number . ^text . ^array . ^object
^number  ^i64 . ^u64
^text    ^("" . many(in(std/unicode^char)))
^array   ^([] . many([in(^value)]))
^object  ^(many({(in(^text) in(^value))}))
```

`set in(json^value)` checks that an object is a JSON value, at any depth:
membership is a match against the declaration, and the recursion through
`^array` and `^object` always looks inside an element (`doc/two.md` §5.4).
`json.is-value` is that check, and `json.decoded-value` decodes text and
checks the result.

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

`two --check examples/*.two` reports no warnings except the five programs in
`patterns.two` that fail on purpose. The traps listed below (the `;`
precedence, reused variables, `?` variables in `( )` loops, floundering,
`.` where `\.` was meant) are all reported by it;
`interp/test/traps.two` holds the original buggy versions.

## How it feels

**What works well**

- **`set` as `let`.** `exe .f  set ?'r` reads as "call f, name the
  result", and destructuring, binding and testing are the same thing.
- **Case analysis with `|`.** Every arm runs, the ones whose patterns don't
  match fail, and nothing is hidden (`json.encode`).
- **Relational definitions.** `sets.intersection` and `db.staff` say what
  the answer *is*, and the search finds it. The join in `db.staff` is just a
  variable used twice.
- **Parsing by matching.** `json.decode` splits the string at every `", "`
  and lets the wrong splits fail. It mirrors `json.encode` almost line for
  line.
- **`\.` as an enumerator.** `set ?'sub \. ?'rest` is the power set and
  `set {?'x} \. ?'rest` is a lazy Fisher–Yates shuffle, so seeded random
  sampling needs no special code (`rand.two`).
- **Loops through custom variables.** `stats.walk` is a `( )` word that
  keeps all its loop state in `@tally'h` and `@mut'rest`, which answers the
  open question about loop state in practice.

**Deliberate choices**

These looked like friction at first, and turned out to be the design:

- **Words aren't bidirectional; patterns are.** `json.decode` is written by
  hand, not derived by running `json.encode` backwards. Running whole words
  backwards would need a single kind of variable that unification can
  solve for anywhere, as in Prolog, which rules out custom variables and
  effects. two keeps bidirectionality where it is honest and finite: in
  `get` and `set`.
- **`?` variables bind once, everywhere.** In a recursive `( )` word, a
  later call compares against the first value. That is often what you
  want; when each call should rebind, a custom variable (`@mut`) does it.
- **A word decides its own defaults.** A custom variable that was never
  written can't be read, so `stats.histogram` says what an empty input
  gives: `( get @tally'h ; get {} )`.
- **Every rest is named.** There are no anonymous variables, so a pattern
  names the parts it doesn't use (`?'before`, `?'other-people`).

Everything else first listed here has since been fixed: `one` folds over a
set once, numbers default to 64 bits, `/// p` takes a parsed-only operand in steps and before declarations,
and the analyzer (`two --check`) catches the `;` precedence trap, reused
variables and `.` where `\.` was meant.
