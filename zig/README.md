# Two in Zig

The runtime Two is moving to, so that it can be extended in C (graphics
APIs, native libraries) and embedded. The OCaml implementation in
`../interp` is the reference until this one catches up: the same test
suite is meant to run against both.

Needs Zig 0.17.1 (`build.zig.zon`).

```bash
zig build            # zig-out/bin/two
zig build test       # unit tests, C ABI test, and Linux shared-library tests
zig build lib        # zig-out/lib/libtwo.a and zig-out/include/two.h
./test/fmt.sh         # build both runtimes and compare their formatters
./test/load.sh        # compare load diagnostics with OCaml
./test/eval.sh        # compare pure answers with OCaml, including duplicates
./test/compile.sh     # build the corpus and replay the same pure runs
./test/check.sh       # compare analyzer warnings and exit status with OCaml
./test/lsp.py         # compare supported LSP requests with OCaml (build both runtimes first)
./test/edge.sh        # compare cut-off searches, wide arithmetic, and float edges
```

## Layers

Each layer is a file in `src/` (its facade, with a comment saying what it
is for) and, once it has more than one file, a directory of the same name.
A layer uses only the layers above it here; nothing reaches back up.

| Layer | What | Port of | Status |
|---|---|---|---|
| `value` | objects, reference counting, canonical order, printing | `obj.ml`, `fl.ml` | value kinds, exact arithmetic, order and printing implemented |
| `ext` | the C interface (`include/two.h`): its types and value functions | new | value functions, module and set registration, native answers, and scheduler waits implemented |
| `seed` | run keys, SipHash coins, seeded permutations | `key.ml`, `prp.ml` | implemented and checked against OCaml |
| `syntax` | lexer, parser, syntax tree, formatter | `lexer.ml`, `parser.ml`, `syntax.ml`, `format.ml` | implemented and checked against OCaml |
| `load` | modules, `req`, name resolution, declared sets | `load.ml`, `resolve.ml` | source and native modules use the same resolver; source loading is checked against OCaml |
| `eval` | `get`, `set`, answer streams, effect words, jobs | `build.ml`, `matcher.ml`, `stream.ml`, `eval.ml` | pure evaluation, bounded shuffling and lazy nested search, committed effect controls, and cooperative jobs implemented |
| `check` | `--check`, `--effects` | `analyze.ml`, `effects.ml` | analyzer implemented and compared with OCaml. Effect shapes, symbolic terms, summary reduction, entry formatting, and fixpoint iteration have unit tests. The inference transfer rules and CLI are pending |
| `lib` | the standard library, written on `two.h` | `builtins.ml` | all reference words registered through the C interface |
| `lsp` | `--lsp` | `lsp.ml` | diagnostics from unsaved text, definitions, symbols and formatting implemented. Hover and its advertised capability still depend on the inference transfer rules |
| `compile` | pure words to native Zig | `compile.ml`, `rt.ml` | cardinality reports, direct straight-line functions, lazy streams, and standalone executables with evaluator fallback |

`main.zig` is the command line. Its `extensions.zig` loader keeps shared
libraries alive through VM teardown. Run `zig-out/bin/two --fmt FILE` to
format a file. The formatter comparison checks stdout, stderr and exit
status on the shared corpus and on additional inputs. Pass `--no-build`
to the comparison scripts to use existing binaries.

Run `zig-out/bin/two FILE --main .word` to evaluate a pure word, or use
`--root DIR --main mod/a.word` to load from the entry module. Use
`--input PATTERN` or `--input-file FILE` for the starting object and
`--first N` to stop the stream after N answers. The evaluator prints one
answer per line. An effect entry such as `--main hello!main` writes its
own output. Arguments after `--` are available through `std/os!args`.

Run `zig-out/bin/two --check FILE…` to report analyzer warnings, or
`zig-out/bin/two --lsp` to start the editor server. Pass `--ext LIBRARY`
before `--lsp` to make an extension’s words and sets available to the
server. See [editor support](../editors/README.md) for installation.

The shared harness accepts
`TWO=/absolute/path/to/zig-out/bin/two ../interp/test/run.sh` from this
directory. It uses OCaml for effect inference and coverage, LSP
hover and pattern-guide freshness. The compiler checks use the selected
runtime. The networking checks require
localhost TCP access.

## Compiling a program

From this directory:

```bash
zig build
./zig-out/bin/two --compile-report ../examples/json.two
./zig-out/bin/two --compile ../examples/json.two --main .decode
./twoc -o json ../examples/json.two --main .decode
./json --input '"[1, 2, null]"'
```

`twoc -o EXE FILE… [--main MODULE.WORD] [--root DIR]` links the
generated Zig with the runtime and embeds all loaded source modules.
The executable takes the usual run options without source files. With
multiple files, an unqualified `--main .word` refers to the first module.
If no default entry was specified when building, give `--main` at run
time. For a project that requires a shared extension, pass its
`--ext LIBRARY` both to `twoc` for name resolution and to the standalone
executable for execution. Build and run can use different paths to the
same extension. The executable exports the `two.h` symbols used by
shared extensions. Debug builds assert `heap.live == 0` after teardown,
and `--stats` prints the count.

The compiler emits Zig so generated code can call the runtime's
reference-counted values, environments, and stream operations directly.
The C extension ABI serves native words and values. The compiler
classifies pure block words in the OCaml report format. Native
straight-line functions return success or failure and carry one answer.
An activation that reaches a suspension, a call, or an unresolved
search returns to the lazy scheduler. Generated stream functions use
the interpreter's delay, bind, and interleave operations. Direct matches
destructure fixed lists, vectors and entries, and lists with a single
split. Other patterns use the runtime's build and match. Effect words
and unsupported pure words can call compiled words through the evaluator.

The reports use the reference's cardinality rules. The Zig pass is
conservative about compile-time probes over native or recursive calls.
It leaves list-shape specialization to future work and treats extension
calls as potentially giving several answers. Effect and inline words are
omitted from the report, as in OCaml.

Splitting a set every way and arithmetic with several unknowns stay with
the matcher. Unboxed arithmetic, native effect compilation, and
OCaml-style list specialization are still open. Recursive calls stay
on the evaluator's scheduler, which also handles fairness when
straight-line evaluation encounters a suspension.

## Values and memory

`doc/two.md` §12 is the design. In short:

- A value is one word: small integers (63 bits), symbols and job handles
  live in the word; everything else is a pointer to a block with a
  reference count (`src/value/word.zig`).
- Objects are immutable and acyclic, so reference counting frees
  everything and there is no cycle collector. Freeing uses a work list,
  not recursion (`src/value/heap.zig`).
- Constructors take ownership of the values given to them; accessors
  borrow. `heap.live` counts blocks alive, and the tests check it returns
  to zero.
- Strings, bytes and lists can be views into another's buffer.
- A handle's release function runs once, when its last reference goes.

The canonical order (`order.zig`) and printing (`print.zig`) must agree
with the OCaml interpreter exactly, since the shared tests compare output;
their tests hold strings taken from it.

## Extensions

`doc/two.md` §13 is the design and `include/two.h` the interface.
Build a shared library exporting `two_extension_init` with the signature
in `two.h`. Check the ABI version before registering modules with
`two_register_module`. Keep module paths, word descriptors and handle
types valid for their runtime lifetimes, typically in static storage.
Use `.name` for pure words and `!name` for effects. A registered word
borrows its input and hands ownership of each answer to `two_answer`.
Use `two_registry_vm` to construct sets during registration.

On Linux, compile with `cc -shared -fPIC -Izig/include -o myext.so myext.c`
from the repository root. The runtime provides the `two.h` symbols at
load time. Start it with `zig/zig-out/bin/two --ext ./myext.so app.two
--main '!main'`. In `app.two`, use `req` with the module path and call
its words by full name. Repeat `--ext` for additional libraries.

`test/c/abi_test.c` checks the C interface through static linking.
`test/ext.sh` runs shared-library tests, including handle cleanup and
startup failures. With extensions loaded, `--stats` reports the final
`heap.live` count after registry and VM cleanup. See
[the SDL3 example](../ext/window/README.md) for a complete extension.
