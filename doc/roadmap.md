# Roadmap

Where Two is, what has been decided, and what comes next. The language
is defined by `doc/two.md`; this page is about the work.

## Where things are

| Part | State |
|---|---|
| Spec (`doc/two.md`) | §1–10 the language, §11 open questions, §12 memory, §13 extensions |
| Pattern guide (`doc/patterns.md`) | generated from runs by `doc/make_patterns.py` |
| OCaml interpreter (`interp/`) | the whole language as specified: modules, sets, floats, bytes, effect words, the standard library, jobs, `--check`, `--effects`, `--fmt` |
| OCaml compiler (`interp/twoc`) | pure words to OCaml; effect words stay interpreted |
| Zig compiler (`zig/twoc`) | pure words to Zig with native straight-line functions and lazy streams, standalone executables and compile reports. Recursive calls, effects and unsupported patterns use the runtime |
| Language server (`two --lsp`) | diagnostics, hover (effects), definitions, symbols and formatting in OCaml. Zig implements diagnostics, definitions, symbols and formatting |
| Editor files (`editors/`) | Vim/Neovim (checked), Emacs (not yet tried) |
| Zig runtime (`zig/`) | value kinds including described sets and languages, reference counting, canonical order, printing, exact arithmetic, C value functions, run keys, SipHash coins, seeded permutations, lexer, parser, syntax tree, `--fmt`, project loading with name resolution and declared sets, pure evaluation checked against the shared runs and pattern guide, committed effect controls and cooperative jobs, and standard-library words registered through the C interface, shared extensions loaded with `--ext`, an SDL3 window extension, and `--check` compared against the OCaml analyzer. Zig has unit-tested effect shapes, term unification, summary reduction, individual entry formatting, and the fixpoint iteration. The inference transfer rules, effects and coverage commands, and LSP hover are pending |
| Tests | `interp/test/run.sh`: 467 checks; `cd zig && zig build test` |

The OCaml implementation is the reference. It stays until the Zig one
passes the same suite, and then keeps serving as an oracle.

## Next: the Zig runtime

Why Zig: extensions in C (graphics, native libraries) and embedding, with
C interop that needs no glue. Memory is reference counting with no cycle
collector, because objects are immutable and acyclic (§12). The standard
library is written on the same C interface as extensions (§13).

Each step ends with something the shared tests can check.

1. **Values, the rest.** Ranges, character sets, languages (`^(…)`),
   declared sets, unions, the large float formats; integer arithmetic;
   exact float rounding (`fl.ml`). *Check:* the existing order and print
   tests, plus new ones taken from the OCaml interpreter's output.
2. **Seeds** (`key.ml`, `prp.ml`). *Check:* for a seed, the same
   permutations as OCaml, bit for bit.
3. **Syntax**: lexer, parser, formatter. *Check:* `two --fmt` gives the
   same text as OCaml on every file in `examples/` and `interp/test/`.
4. **Loading**: modules, `req`, names, declared sets. *Check:* the load
   errors in `run.sh`.
5. **Pure evaluation**: `get`, `set`, fair streams, words. *Check:* the
   pattern guide and the 428 recorded runs give the same answers, each as
   many times (order is not compared; it need not agree).
6. **Effect words, the standard library and jobs**, the library on
   `two.h`. *Check:* the rest of `run.sh`, with `TWO` pointing at the Zig
   binary.
7. **Loading extensions** (`--ext`), and a first real one: a window that
   clears to a colour.
8. **`--check`, `--effects`, `--lsp`.**
9. **The compiler**, emitting Zig or C.

## Decisions that hold

These came up in design discussions and are settled unless revisited
on purpose.

**Meaning**

- `get` builds and `set` matches, and a match gives exactly what
  construction could have used: no answer missing, none extra.
- Every way a match succeeds is an answer, duplicates included.
  Relevance is a downstream problem.
- The seed orders answers and never changes them. A seed is any string;
  all of it counts (BLAKE2s to a 256-bit key).
- Every test is finite: numbers have widths, `many` has a bound (2⁶⁴−1
  copies by default).
- Patterns are relational; controls are directional. Two is not a full
  relational language: the control layer is where an escape hatch would
  otherwise be needed.
- No booleans. Success and failure are the truth values; a boolean would
  be symbols with a `^bool` set.
- Errors: `die p` stops the program. Exceptions (a missing file) are data.
- Answer order is not part of the meaning. A compiled program gives the
  interpreter's answers, each as many times, in its own order.

**Syntax and names**

- Control keywords are exactly three letters: `get set nop die exe new
  all any one job` (and `req`, `end` in declarations), so code aligns.
- A file is a module named by its path from the project root; `std/…` is
  built in. Names from other modules are always written in full
  (`mod/a.word`, `mod/a!word`, `mod/a:sym`, `mod/a^set`, `mod/a@kind`).
- No aliases, no private words, no imports of words, no modules inside a
  file.
- Repetition is `many(p n m)` (counts are patterns); no postfix `p{n,m}`,
  no `times`.
- `^name S` names the set `S`: `^flavor {:pumpkin-spice :turtle}`.
  `^(p)` is the set of everything `p` builds.
- Entries are `(k v)`, vectors `<…>`.
- Sets play the role of types; there are no annotations or metadata (not
  yet, at least).

**Runtime**

- Floats are values: one NaN, equality by bits, totalOrder; `^f8` is
  E4M3, with `^f8e4m3` and `^f8e5m2` too.
- Efficient native text words are fine; not everything must be written
  in patterns.
- Concurrency is Erlang-style: `job ( exe !worker )` starts a job,
  mailboxes with selective `!take` by set, no shared state.
- The language is experimental: things can change, as long as they stay
  consistent.

## Open

From `doc/two.md` §11 and work so far, roughly in order of how soon they
matter:

- Listing a finite declared set that is not a language (undecided).
- Timeouts (a `!take` or read that gives up), TLS, HTTP.
- `std/proc!run` and writes still block every job.
- Extension threads handing results to a job (§11).
- The compiler: splitting a set every way (`?/a \. ?/b`), arithmetic with
  several unknowns, unboxed numbers, effect words, very deep recursion,
  fairness inside straight code.
- The language server: positions for load errors; hover and definitions
  for sets, symbols and kinds; completion.
- Custom kinds' `new` and devices are parsed but not run.
