# Two in Zig

The Zig implementation runs Two programs, provides the language tools
and compiler, and exposes a C ABI for extensions and embedding. It
passes the shared suite against the OCaml reference.

Needs Zig 0.17.1 (`build.zig.zon`). From `zig/`:

```sh
zig build        # zig-out/bin/two
zig build test   # unit and C ABI tests, plus shared-library tests on Linux
zig build lib    # zig-out/lib/libtwo.a and zig-out/include/two.h
```

| Script in `zig/test/` | Check |
|---|---|
| `fmt.sh` | Compare formatter output, diagnostics, and exit status. |
| `load.sh` | Compare project loading and diagnostics. |
| `eval.sh` | Compare pure answer multisets with OCaml, including duplicates. |
| `edge.sh` | Compare cut-off searches, wide arithmetic, and float behavior. |
| `check.sh` | Compare analyzer warnings, inferred effects, and exit status. |
| `compile.sh` | Build standalone programs and replay pure runs against OCaml. |
| `ext.sh` | Exercise Linux shared-library loading, cleanup, and startup failures. |
| `lsp.py` | Compare editor requests against OCaml, including effect hover. Build both executables first. |

Run the scripts from `zig/` or by path from the checkout root. The shell
comparisons accept `--no-build` to use existing binaries, except
`ext.sh`, which builds its own test libraries by default. The
shared harness also checks answer coverage. Build the OCaml reference
first for guide freshness, then run the harness from `zig/`:

```sh
TWO="$PWD/zig-out/bin/two" ../interp/test/run.sh --no-build
```

The networking checks require localhost TCP access.

## Layers

Each layer is a file in `src/` (its facade, with a comment saying what it
is for) and, once it has more than one file, a directory of the same name.
The order follows `src/two.zig`. Each layer depends on earlier layers.

| Layer | What | Port of | Status |
|---|---|---|---|
| `value` | objects, reference counting, canonical order, printing | `obj.ml`, `fl.ml` | value kinds, exact arithmetic, order and printing implemented |
| `ext` | the C interface (`include/two.h`): its types and value functions | new | value functions, module and set registration, native answers, and scheduler waits implemented |
| `seed` | run keys, SipHash coins, seeded permutations | `key.ml`, `prp.ml` | implemented and checked against OCaml |
| `syntax` | lexer, parser, syntax tree, formatter | `lexer.ml`, `parser.ml`, `syntax.ml`, `format.ml` | implemented and checked against OCaml |
| `load` | modules, `req`, name resolution, declared sets, the project file `two.ton` | `load.ml`, `resolve.ml`, `config.ml` | source and native modules use the same resolver; source loading is checked against OCaml |
| `eval` | `get`, `set`, answer streams, effect words, jobs | `build.ml`, `matcher.ml`, `stream.ml`, `eval.ml` | pure evaluation, bounded shuffling and lazy nested search, committed effect controls, and cooperative jobs implemented |
| `check` | `--check`, `--effects` | `analyze.ml`, `effects.ml` | analyzer, project-wide effect inference, and answer coverage implemented and checked against OCaml |
| `lib` | standard-library native modules | `builtins.ml` | C and Zig implementations registered through `two.h` |
| `lsp` | `--lsp` | `lsp.ml` | diagnostics from unsaved text, effect hover, definitions, symbols, and formatting checked against OCaml |
| `compile` | pure words to native Zig | `compile.ml`, `rt.ml` | cardinality reports, bounded direct calls, lazy streams, and standalone executables with evaluator fallback |

`main.zig` is the command line. Its `extensions.zig` loader keeps shared
libraries alive through VM teardown. Run `zig-out/bin/two --fmt FILE` to
format a file. The formatter comparison checks stdout, stderr and exit
status on the shared corpus and on additional inputs.

Run `zig-out/bin/two FILE --main .word` to evaluate a pure word, or use
`--root DIR --main mod/a.word` to load from the entry module. Use
`--input PATTERN` or `--input-file FILE` for the starting object and
`--first N` to stop the stream after N answers. The evaluator prints one
answer per line. An effect entry such as `--main hello!main` writes its
own output. Arguments after `--` are available through `std/os!args`.

Variables use `kind'var`, for example `?'x` and `@mut'x`. A custom kind
from a required module keeps its full path, as in `mod/a@k'v`.

The `/// p` control passes its object through. Its operand is parsed for
formatting and documentation, and can contain unresolved names.

Run `zig-out/bin/two --check FILE…` to report analyzer warnings.
`zig-out/bin/two --effects FILE…` prints inferred input/output patterns.
Add `--cover RUNS` to check that each answer falls within its inferred
effect. Each line is a qualified word name followed by an input pattern.
Run `zig-out/bin/two --lsp` to start the editor server. Pass `--ext LIBRARY`
before `--lsp` to make an extension’s words and sets available to the
server. See [editor support](../editors/README.md) for installation.

## Compiling a program

From this directory:

```bash
zig build
./zig-out/bin/two --compile-report ../examples/json.two
./zig-out/bin/two --compile ../examples/json.two --main .decode
./twoc -o /tmp/two-json ../examples/json.two --main .decode
/tmp/two-json --input '"[1, 2, null]"'
```

`twoc -o EXE FILE… [--main MODULE.WORD] [--root DIR] [--ext LIBRARY]` links the
generated Zig with the runtime and embeds all loaded source modules.
For ordinary runs without extensions, it also embeds the resolved project
tables and syntax. Startup recreates owned heap literals and resolves
the command-line entry and input. Tooling and extension runs use the
embedded source and the regular loader.
`twoc` uses the local Zig binary by default. If `TWO` is set, it must
point to a Zig Two executable. The generated executable takes the usual
run options with the source files embedded. With multiple files, an
unqualified `--main .word` refers to the first module.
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
functions return success or failure and carry one answer. They can call
other compiled single-answer functions directly, including recursively.
A bounded tail-call loop reuses the native stack and saves the remaining
arms of a soft cut in case the preferred call fails. Calls that exhaust
the direct evaluator's budget, or reach unsupported controls or unresolved
search, return to the lazy scheduler. An exhausted nested call is remembered briefly so the scheduler can
avoid probing it a second time. A non-tail self call that exhausts the
budget continues through the scheduler for the rest of the run. Stream
words use the scheduler directly and can still use compiled construction
and destructuring steps. Direct operations need no choice key, so plain
execution derives branch keys only when a search or a handoff needs one.

Direct matches destructure fixed lists, vectors and entries, split lists
and text with one variable segment, and test literal character classes.
Standard character-set membership uses the built-in intervals directly.
At a non-tail call with a fixed list of up to six elements, the compiler runtime
can pass those elements straight to a callee that destructures them and
then constructs a new object. Integer folds and single-unknown sums use
machine integers for small values, with the exact builder and matcher for
wider arithmetic. Effect words and unsupported pure words can call
compiled words through the evaluator.

The reports use the reference's cardinality rules. The Zig pass is
conservative about compile-time probes over native or recursive calls.
It treats extension calls as potentially giving several answers. Effect and
inline words are omitted from the report, as in OCaml.

Splitting a set every way and arithmetic with several unknowns stay with
the matcher. Native effect compilation and propagation of known list
shapes through arbitrary controls are still open.

## Values and memory

[The spec](../doc/two.md) §12 describes the memory model. In short:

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

[The spec](../doc/two.md) §13 describes extensions and
[`include/two.h`](include/two.h) defines the ABI.
Build a shared library exporting `two_extension_init` with the signature
in `two.h`. Compare the ABI argument with `TWO_ABI_VERSION` before
registering modules with `two_register_module`. Keep module paths, word descriptors and handle
types valid for their runtime lifetimes, typically in static storage.
Use `.name` for pure words and `!name` for effects. A registered word
borrows its input and hands ownership of each answer to `two_answer`.
Use `two_registry_vm` to get the VM for constructing sets, then call
`two_register_set` after registering the module. An effect
word can wait on a file descriptor or timer by returning without an
answer after requesting a wait. The scheduler then calls it again with
the same input. Keep Two value access on the runtime thread.

On Linux, try the C test extension from the checkout root. The
executable provides the `two.h` symbols at load time. The Two
program requires the registered module and calls its word by full name.

```sh
scratch=$(mktemp -d)
cc -shared -fPIC -Izig/include -o "$scratch/native.so" zig/test/ext/native.c
cat > "$scratch/app.two" <<'TWO'
req test/native

.main
{ exe test/native.echo }
TWO
zig/zig-out/bin/two --ext "$scratch/native.so" "$scratch/app.two" \
    --main .main --input '[1 "ok"]'
```

Repeat `--ext` to load multiple libraries in command-line order.
Relative library paths are resolved from the working directory.
Libraries named by `:ext` in the project file `two.ton` load first,
resolved from the project root.

`test/c/abi_test.c` checks the C interface through static linking.
`test/ext.sh` runs shared-library tests, including handle cleanup and
startup failures. With extensions loaded, `--stats` reports the final
`heap.live` count after registry and VM cleanup. See
[the SDL3 example](../ext/window/README.md) for a complete extension.
