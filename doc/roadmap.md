# Roadmap

Where Two is, what has been decided, and what comes next. The language
is defined by `doc/two.md`; this page is about the work.

## Where things are

| Part | State |
|---|---|
| [Language spec](two.md) | Defines objects, patterns, controls, search, memory, and extensions. |
| [Pattern guide](patterns.md) | Generates the same guide with either runtime. Select Zig with `--two zig/zig-out/bin/two` or `TWO`. |
| [OCaml runtime](../interp/README.md) | The reference for observable behavior. It runs programs and provides formatting, analysis, effect inference, and LSP. |
| [Zig runtime](../zig/README.md) | Runs whole programs, pure and effect words, the standard library, and cooperative jobs. |
| Analysis and formatting | Both runtimes provide the standard formatter, analyzer warnings, effect inference, and answer coverage. |
| Language server | Both runtimes provide diagnostics, effect hover, definitions, document symbols, and formatting. |
| OCaml compiler | `interp/twoc` emits standalone executables with pure words compiled to OCaml and effects interpreted. |
| Zig compiler | `zig/twoc` emits standalone executables with native Zig functions, lazy streams, and evaluator fallback. |
| Native extensions | Zig loads shared libraries through the same C ABI used by its standard library. |
| [SDL3 window extension](../ext/window/README.md) | Opens, clears, presents, polls, and closes a window in the dummy-driver smoke test. |
| [Editor support](../editors/README.md) | Neovim plugin and Tree-sitter grammar with headless tests, plus Vim and Emacs syntax and formatting support. |
| Shared tests | `interp/test/run.sh` passes all 467 checks, including guide freshness, with either runtime. The Zig run needs no OCaml build. |

## Zig port completed

Zig provides a C ABI for native libraries and embedding. Its immutable,
acyclic values use reference counting (§12). The port completed all nine
steps. The checks below use paths relative to the checkout root.

1. **Values and arithmetic.** Described sets, wide integers, floats, ordering, and printing — Zig value fixtures in `(cd zig && zig build test)`, plus `zig/test/edge.sh`.
2. **Seeds.** Run keys, coins, permutations, and shuffles — Zig seed fixtures from OCaml in the Zig unit tests.
3. **Syntax.** Lexer, parser, and formatter — `zig/test/fmt.sh` compares text, diagnostics, and exit status.
4. **Project loading.** Modules, requirements, name resolution, and declared sets — `zig/test/load.sh` compares loading and diagnostics.
5. **Pure evaluation.** Construction, matching, word calls, and fair search — `zig/test/eval.sh` compares answer multisets and `zig/test/edge.sh` checks edge cases and cut-off searches.
6. **Effects, standard library, and jobs.** Library registration through `two.h` — the shared suite with `TWO` set to the Zig binary.
7. **Extensions.** Shared-library loading and the SDL3 window — `zig/test/ext.sh` and `make -C ext/window check`.
8. **Analysis and LSP.** Warnings, inferred effects, coverage, and editor requests including effect hover — `zig/test/check.sh`, the shared suite, and `zig/test/lsp.py`.
9. **Compilation.** Native Zig functions and lazy streams in standalone programs — `zig/test/compile.sh` replays the pure corpus against OCaml.

### Partial work

- The compiler runs single-answer calls directly within a budget and
  specializes calls whose fixed list input is immediately destructured.
  Wider arithmetic, recursive calls that exhaust the direct budget,
  effect words, set partitioning, and arithmetic with several unknowns
  use the evaluator or matcher. Propagating known list shapes through
  arbitrary controls and emitting unboxed arithmetic across steps are open.
- The SDL3 smoke test uses a dummy video driver. A test on a real display
  is still outstanding.
- Native effect words can wait for scheduler events. Handing results
  back to a Two job from an extension thread remains open (§11, §13.4).

### Next

1. **Make Zig the default `two`.** Update installation, editor examples,
   and day-to-day tooling to select Zig. Before removing the OCaml build
   from that workflow, verify the shared suite and editor setup with the
   installed Zig executable, and make Zig the default for guide
   generation. Keep OCaml buildable and run it in CI as the oracle for
   differential tests.
2. **Pattern-guide runtime selection (done).** The generator accepts
   `--two PATH` or `TWO` and defaults to OCaml. Both runtimes produce
   identical guides by sorting the printed answers for each example.
3. **Performance.** `zig/bench/` measures both runtimes and both
   compilers; see its README for the current table.
4. **Lehmer codes as an option (later).** §8.1 now describes what both
   runtimes do: Fisher–Yates for lists in hand, swap-or-not for every
   domain walked by index. Its note keeps the Lehmer code, which orders
   small domains exactly uniformly; it could come back beside swap-or-not,
   chosen by a flag. Only the order for a seed would change.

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

From `doc/two.md` §11 and work so far.

- Listing a finite declared set that is not a language (undecided).
- Timeouts (a `!take` or read that gives up), TLS, HTTP.
- `std/proc!run` and writes still block every job.
- Language server support for load error positions, hover and definitions
  for sets, symbols and kinds, and completion.
- The explicit `new` control, effectful custom kinds, and scope-exit
  `end` rules are parsed. Execution is deferred.

### Spec and reference questions

These discrepancies surfaced during the port. Each item needs a
decision about whether to revise the documentation or the implementation.

- The naming decision above lists `mod/a@kind` as a fully qualified
  name. The reference lexer and parser reject `get mod/a@k/v` with
  `expected a pattern`.
- The spec (§5.7) lists a warning for matching only `std/io:ok` after
  `std/io.read` (the read word is `std/io!read`). The reference analyzer
  in `interp/src/analyze.ml` never emits this warning.
- The singleton-pick rule (§4.3) leaves the set difference. Matching
  `{1.0} \. ?/rest` against `^f64` returns the whole of `^f64` as the
  remainder.
- The OCaml reference reproduces the reported `SIGFPE` when
  `std/float.parse` receives `"1e4611686018427387903"`. The process
  terminates with signal 8. Zig exits successfully with no answers for
  the same input.
- The reference omits the leading minus sign from malformed-number
  diagnostics. A width such as `^u4611686018427387904` that overflows the lexer’s
  integer conversion produces a fatal error with exit status 2.
- The Neovim plugin uses a `.two-root` marker to select the language
  server's workspace root. The marker is a plugin convention outside
  the language spec.
