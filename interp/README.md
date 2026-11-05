# two: a reference interpreter

A big-step interpreter for the language described in `doc/two.md`, written
in OCaml.

## Building and running

Needs OCaml (4.14 or later), dune and Zarith. On Debian or Ubuntu:

```bash
sudo apt-get install ocaml-nox ocaml-dune ocaml-findlib libzarith-ocaml-dev
```

```bash
cd interp && dune build
```

```bash
./_build/default/bin/main.exe ../examples/sets.two --main .permutations --input '{1 2 3}'
```

| Option | Meaning |
|---|---|
| `--main m.word` | the word to run: `.word` or `!word` in the first file named, or `mod/path.word` in any module of the project, loaded on demand |
| `--root DIR` | the project root (default: the directory of the first file named); a file's module is its path from here |
| `--input PATTERN` | the input object, written as a pattern without variables (default `[]`) |
| `--input-file FILE` | the same, read from a file (for large inputs) |
| `--seed TEXT` | the seed, any string (default `0`); all of it counts, and it changes the order of answers, never the answers |
| `--first N` | stop after N answers |
| `--quiet` | don't print answers (for programs that print through `io`) |
| `--no-index` | turn off set indexing (for comparison; the answers are the same) |
| `--stats` | print how many set elements matching examined |

`two --fmt FILE…` prints the files in the standard layout (`doc/two.md` §5.5).
`two --check FILE…` reports likely mistakes (`doc/two.md` §5.7) and exits
with status 1 if there are any. `two --effects FILE…` prints every word's
inferred effect, a set of `<In Out>` entries (§5.7); with `--cover FILE`,
whose lines are `module.word input`, it instead runs each line and reports
any answer the word's effect does not cover.

Every answer's object is printed on its own line.

```bash
./test/run.sh
```

runs every example in `examples/` and the examples from `doc/two.md` §10
(in `test/doc.two`), comparing answers as multisets.

## How it works

| File | Role |
|---|---|
| `src/syntax.ml` | abstract syntax |
| `src/lexer.ml`, `src/parser.ml` | hand-written lexer and recursive-descent parser |
| `src/resolve.ml` | modules, words, symbols and kinds (§5.4) |
| `src/obj.ml` | objects; strings (code points, sliced without copying); sets are listed or described as ranges (`^u32`); entries `<k v>`, at most one per key in a set |
| `src/build.ml` | substitution (§3.4): build the object a pattern describes |
| `src/matcher.ml` | matching (§4), with set indexing (§2) |
| `src/eval.ml` | the interpreter (§5, §6), including custom variables (§5.3) |
| `src/stream.ml` | lazy answer streams with fair interleaving |
| `src/prp.ml` | seeded permutations: swap-or-not and Fisher–Yates (§8) |
| `src/prelude.ml` | kinds available everywhere (`@mut`) |
| `src/format.ml` | the formatter (`--fmt`) |
| `src/analyze.ml` | the analyzer (`--check`) |
| `src/effects.ml` | effect inference (`--effects`): abstract interpretation over symbolic terms, fixpoint over words |
| `src/builtins.ml` | the native `io` module: handles and effect words (`/io!open`, `!read`, `!write`, …, §5.6) |

**Big-step with fair interleaving.** `eval` returns the lazy stream of a
control's answers. `|` interleaves its arms, sequencing interleaves across
answers, and `exe` inserts a suspension, so a branch that recurses forever
cannot starve the others (as in miniKanren). This gives the "no jamming"
property of the BFS machine in §7 without an explicit queue, though the
exact order differs.

**Fairness within a `set`.** The matcher produces answers lazily. If a
`set` has at most 2000 answers, they are collected and shuffled with the
seed: an exact, fair plan. Larger matches are passed on in the order the
matcher produces them. For large ranges such as `^u64`, the matcher walks
elements in seeded swap-or-not order, so `get ^u64 set {?/x} \. ?/r` still
starts with a uniformly random element.

**Indexing.** Listed sets are sorted arrays. When a singleton `{q}` picks
an element, the matcher works out which elements could match `q` (an exact
value, a known prefix of list elements, or a kind) and binary-searches for
that run. Looking up a known key among 40,000 elements examines one of
them. Separately, an operator pattern whose operands can only be lists (or
sets, or numbers) fails at once against an object of another kind.

**Custom variables** are replaced by fresh `?` variables before matching or
building, and their rules then run left to right as blocks (§5.3).

## Effect words

A pure word runs as a lazy stream of answers. An effect word (`!word`) runs
once, committed: `run` in `src/eval.ml` executes it on an explicit work list
of threads (the steps each still has to do), so a loop that recurses once
per character runs in constant stack; `cat` copies a million characters in
about 20 seconds. A step without effects is ordinary search and must
have exactly one answer (otherwise an error names the step), unless it is
wrapped in `one` or `every`. `|` runs every arm, one after another in
seeded order, and a failing arm contributes nothing. An unhandled failure
ends the program with an error naming the last step that failed. The
resolver rejects pure words that call effect words and effect words that
call none.

## Quantifiers, `*`, `max` and `min`

`*` multiplies; matching enumerates ordered factorizations (divisors found
by trial division), and a constant times a variable counts as a coefficient
for the linear solver, so `10 * ?/q . ?/d^u4` is solved by division.


`one o` keeps the first answer of `o`'s stream. `any ( a | b | c )` orders
the arms with the seed and gives the answers of the first arm that has any
(a seeded chain of soft cuts). `max(…)` is a pattern function: building takes
the larger number; matching enumerates tuples whose largest member is the
object, and with one operand free it walks 0 .. n in swap-or-not order. It
is written `max(…)`: a name followed directly by `(` lexes as a pattern
function, so `max (` with a space is not the same thing.

## Decisions taken where the doc is open

- **Number widths** follow option A: the width belongs to the pattern
  (`0^u32`, `(?/n . 1)^u32`). A number is checked against its innermost
  enclosing width, or 64 bits when none is written; `min(…)` uses each
  free operand's width as its upper bound.
- **Strings** are their own kind: Unicode code points, stored as a view
  into an array so that slicing shares storage. Source files and the `io`
  module use UTF-8.
- **Entry point:** a word given with `--main`.
- **Precedence:** sequencing binds tighter than `|` and `;`; mixing `|` and
  `;` needs parentheses.
- **Kinds:** a kind is found in the current module or an enclosing one, and
  the prelude's kinds are at the root.

## Not yet done

- The exact plans of §4.5 (counting and decoding without enumerating). The
  matcher enumerates, which is correct but slower.
- Large ranges are supported only where an element is picked (`{p} \. q`,
  `{p} . q`) and in simple unions; anything that would list every element
  of `^u64` is reported as unsupported.
- No analyzer warnings yet: `?` variables in recursive `( )` words, `.`
  where `\.` was probably meant, wrong shapes from custom variable rules.
- Floats, `\u` escapes in string literals, modules spread across `req`.
