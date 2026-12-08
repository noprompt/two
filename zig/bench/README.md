# Two runtime benchmarks

From the repository root, run `zig/bench/run.sh`. It needs Linux, Python 3,
a C compiler, Zig and the OCaml toolchain described in the
[reference README](../../interp/README.md). It builds the Zig interpreter and
Zig standalone programs with `-Doptimize=ReleaseFast`, and uses the normal OCaml
native build and `interp/twoc`. Compiler execution is outside the timed region.

The harness builds two standalone projects per compiler, one for the selected
examples and one for the synthetic workloads. It checks the output before
timing each command. Pure answers are compared as multisets, and effect output
is compared in order. The wide search checks that each backend returns 1,000
distinct valid splits of a trillion. The seed and the implementation can
affect which valid splits appear in that prefix.

Each row includes process startup, reading or parsing the input, evaluation,
and printing. The warm-up runs the same command and captures its output.
Measured runs print to `/dev/null`. Wall time is the median of three samples
and peak resident memory is the maximum across those samples, from Linux
`wait4`. The small C timing parent avoids inheriting Python's high-water RSS.
Sub-millisecond differences can be sensitive to system load.

```sh
zig/bench/run.sh --runs 7 --case json-decode grep-lines
zig/bench/run.sh --backend oi zi --directory zig/.zig-cache/bench/interpreters
zig/bench/run.sh --build none --backend oi zi --directory zig/.zig-cache/bench/interpreters
zig/bench/deep.sh
```

Use `OCAML_TWO`, `OCAML_TWOC`, `ZIG_TWO` and `ZIG_TWOC` to point at
alternate builds. `--build none` reuses the binaries already built in
`--directory`. For a before/after comparison, use separate output directories
and the same case selection. The baseline Zig standalone compiler must also
build with `-Doptimize=ReleaseFast` (the harness passes
`TWO_OPTIMIZE=ReleaseFast` to `twoc`).

## Workloads

| Row | Program and input |
|---|---|
| Startup | One constant answer from a local module |
| Literal | The startup word with a flat 100,000-item input list |
| JSON decode and encode | 250 integers in a JSON array, just over 1 KiB on decode |
| Lists | Reverse a 500-item list |
| Sets | Enumerate all 720 permutations of a six-element set |
| Partition | Enumerate all 8,192 subsets of a 13-element set |
| Grep / lines | Read 4,000 lines (26,000 bytes) via `lines!read`, emitting the 2,000 matching lines |
| Pattern guide | `many-period`, `flt-linear`, and `fold` |
| Tail and deep | Consume a 2,001-item list in tail position and count a 1,001-item list with work after the recursive call |
| Wide first | Stop a trillion-plus-one-answer integer split after 1,000 answers |
| Arithmetic | 2,000 iterations of a multiply-add accumulator |
| Jobs | 10,000 request/acknowledgment pairs between two jobs |

## Results on the host

### Before

A full `zig/bench/run.sh --runs 5` at `2f284cd` on the same machine, outside
any sandbox, with the OCaml interpreter and `interp/twoc` built by dune as
usual and nothing else running. Each cell is **milliseconds / peak MiB**
(median wall time of five runs, maximum peak RSS).

| Case | OCaml interp. | Zig interp. | OCaml compiled | Zig compiled |
|---|---:|---:|---:|---:|
| startup | 2.50 / 6.5 | 0.82 / 3.8 | 3.58 / 6.5 | 0.98 / 3.8 |
| literal | 139.07 / 54.7 | 40.92 / 44.1 | 130.12 / 54.5 | 35.04 / 44.1 |
| json-decode | 756.85 / 39.8 | 8.38 / 7.5 | 7.04 / 10.3 | 8.79 / 7.6 |
| json-encode | 89.69 / 42.7 | 7.70 / 6.8 | 28.12 / 39.3 | 8.30 / 8.4 |
| lists | 40.70 / 41.9 | 2.94 / 4.8 | 7.12 / 11.2 | 4.88 / 7.1 |
| sets | 43.73 / 38.5 | 6.19 / 4.6 | 18.01 / 25.4 | 7.73 / 7.0 |
| partition | 141.34 / 48.6 | 36.61 / 4.0 | 178.67 / 49.6 | 38.96 / 6.3 |
| grep-lines | 784.71 / 54.5 | 97.52 / 20.4 | 913.45 / 56.0 | 107.39 / 22.8 |
| guide-many | 4.44 / 7.9 | 1.91 / 5.1 | 5.83 / 8.7 | 4.20 / 6.2 |
| guide-float | 4.86 / 7.8 | 1.64 / 5.4 | 6.44 / 9.0 | 3.14 / 6.5 |
| guide-fold | 4.22 / 7.8 | 1.89 / 5.2 | 6.06 / 8.8 | 3.18 / 6.3 |
| tail | 734.11 / 104.3 | 3.96 / 5.2 | 5.89 / 8.3 | 2.12 / 4.6 |
| deep | 444.67 / 65.2 | 4.54 / 5.5 | 3.41 / 7.4 | 3.58 / 5.7 |
| wide-first | 12.14 / 17.2 | 10.30 / 3.8 | 8.94 / 15.8 | 8.71 / 4.0 |
| arithmetic | 530.13 / 48.3 | 3.90 / 4.4 | 810.88 / 52.0 | 3.09 / 4.8 |
| jobs | 502.24 / 39.8 | 75.70 / 6.0 | 488.36 / 39.9 | 75.06 / 6.0 |

### After

Five runs per backend with the updated ReleaseFast Zig builds. The timed
run was pinned to CPU 4, a performance core. Dune RPC and localhost TCP
were blocked in this sandbox. The OCaml columns use the existing
Dune-built interpreter and standalone executables. The harness
regenerated the standalone OCaml sources and checked them byte for
byte against the sources used to build those executables.

| Case | OCaml interp. | Zig interp. | OCaml compiled | Zig compiled |
|---|---:|---:|---:|---:|
| startup | 1.55 / 6.41 | 0.63 / 3.82 | 1.64 / 6.54 | 0.52 / 3.62 |
| literal | 76.35 / 54.79 | 25.46 / 44.12 | 76.44 / 54.78 | 25.05 / 44.10 |
| json-decode | 350.53 / 39.95 | 6.52 / 7.56 | 5.00 / 10.17 | 4.62 / 5.71 |
| json-encode | 64.82 / 42.91 | 5.17 / 6.80 | 18.54 / 39.38 | 3.47 / 5.48 |
| lists | 24.66 / 41.82 | 1.56 / 4.82 | 4.94 / 11.12 | 1.25 / 4.79 |
| sets | 29.08 / 38.38 | 5.00 / 4.60 | 12.29 / 25.57 | 3.13 / 4.62 |
| partition | 75.52 / 48.61 | 30.37 / 3.98 | 78.61 / 49.72 | 29.71 / 4.38 |
| grep-lines | 341.96 / 54.62 | 76.23 / 20.59 | 330.67 / 56.10 | 73.69 / 20.54 |
| guide-many | 2.93 / 7.77 | 1.37 / 5.09 | 3.95 / 8.71 | 0.66 / 4.21 |
| guide-float | 3.21 / 7.95 | 1.17 / 5.44 | 3.92 / 8.91 | 0.73 / 4.59 |
| guide-fold | 3.23 / 7.92 | 1.24 / 5.24 | 3.84 / 8.93 | 0.69 / 4.35 |
| tail | 347.17 / 104.49 | 2.38 / 5.25 | 2.88 / 8.31 | 1.52 / 4.41 |
| deep | 196.33 / 65.33 | 2.47 / 5.71 | 2.39 / 7.48 | 1.66 / 4.84 |
| wide-first | 7.71 / 17.13 | 7.85 / 3.84 | 6.74 / 15.78 | 7.70 / 3.79 |
| arithmetic | 291.33 / 48.47 | 2.61 / 4.46 | 412.79 / 51.88 | 2.09 / 4.58 |
| jobs | 186.49 / 39.98 | 49.78 / 6.03 | 204.86 / 40.18 | 44.04 / 5.83 |

Compiled Zig had the lower median on all 16 rows in the CPU 4 run.
The margins vary across repeats. On CPU 2 the five-run medians favored
the Zig interpreter on literal (24.92 vs. 25.32 ms) and wide-first
(8.09 vs. 8.51 ms), and OCaml compiled on JSON decode
(4.30 vs. 4.43 ms). In a separate CPU 2 run with 24 measured invocations
per backend and rotating backend order, compiled Zig was ahead on
literal (25.95 vs. 26.36 ms) and wide-first (7.67 vs. 7.80 ms), while
JSON decode was 4.68 ms for Zig and 4.61 ms for OCaml. The unpinned
five-run result favored compiled Zig for JSON decode (5.62 vs. 5.82 ms)
and had the Zig interpreter ahead on startup and arithmetic.

### What the profiles showed

Both Zig executables used ReleaseFast on the same performance core.
The runtime is linked as a Zig module with the same optimization mode
as the CLI and generated code. User-cycle samples were collected over
70 invocations per short case and 15 for grep. The startup-only case
had similar cycle counts with both backends.

- In compiled guide-many, parser initialization and primary parsing
  took 10.6% of samples, resolver pattern and control processing took
  4.2%, and binding generated controls took 2.3%. The same costs were
  visible in guide-float, guide-fold and lists. The standalone was
  parsing and resolving every embedded module on startup. With the
  resolved image and cheaper binding, sampled cycles per invocation
  fell from about 5.2 million to 1.3 million on guide-many, and from
  10.2 million to 4.9 million on lists.
- In compiled JSON decode, the stream pull loop and expansion took
  18.3% combined. The plain control, sequence and choice functions
  took 10.5%. Those two paths could run on the same input when a probe
  exhausted its budget. JSON encode, sets and partition spent most of
  their evaluation time in the scheduler and matcher. Compiled JSON
  decode went from about 27.5 million sampled cycles per invocation to
  21.2 million, versus 30.4 million for the final interpreter.
- In compiled grep, effect dispatch and MD5 took 22.3% combined.
  Stream advance and destruction accounted for 9.9%, versus 4.7% in
  the interpreter. The effect entry already used the same scheduler
  as the interpreter, so lowering pure words alone could do little
  for this workload.

Standalone runs without extensions now load a resolved project image,
with qualified names already formed. The scheduler calls direct
operations without constructing streams for each step of a deterministic
suffix. The plain evaluator derives choice keys on demand, solves small
one-unknown sums without materializing a stream, and stops probing a
non-tail self call after the budget runs out. The regular loader remains
available for tools and extension runs.

## Results

The native compiler work targets JSON decode and recursive words. The
before column is a fresh build of `bf3ee57`. `zig/bench/run.sh` compared
the outputs of all four backends. The compiled timings below are medians
from nine additional interleaved runs pinned to one performance core.
Each cell is **milliseconds / peak MiB**. Dune RPC was blocked in the
sandbox, so the unchanged OCaml modules and generated programs were
linked with `ocamlopt`, Zarith, and Unix.

| Case | OCaml compiled | Zig compiled before | Zig compiled after |
|---|---:|---:|---:|
| Startup | 2.74 / 6.42 | 1.12 / 3.77 | 1.08 / 3.85 |
| Literal | 451.74 / 54.73 | 70.95 / 44.07 | 70.70 / 44.22 |
| JSON decode | 7.25 / 10.17 | 154.36 / 8.04 | 11.73 / 7.58 |
| JSON encode | 31.16 / 39.12 | 15.82 / 8.33 | 14.74 / 8.36 |
| Lists | 15.16 / 11.26 | 7.95 / 7.09 | 5.23 / 7.27 |
| Sets | 32.43 / 25.04 | 12.15 / 6.93 | 12.81 / 6.96 |
| Partition | 626.92 / 49.86 | 36.89 / 6.32 | 37.54 / 6.34 |
| Grep / lines | 1559.89 / 56.11 | 111.24 / 22.73 | 113.00 / 22.79 |
| Guide many | 8.72 / 8.76 | 4.42 / 6.13 | 5.06 / 6.18 |
| Guide float | 8.59 / 8.89 | 4.61 / 6.50 | 3.64 / 6.56 |
| Guide fold | 7.80 / 8.79 | 4.88 / 6.14 | 4.76 / 6.50 |
| Tail | 8.09 / 8.32 | 5.20 / 5.30 | 4.15 / 4.58 |
| Deep | 8.67 / 7.38 | 6.22 / 5.69 | 4.70 / 5.68 |
| Wide first | 19.99 / 15.68 | 10.24 / 3.81 | 9.30 / 3.96 |
| Arithmetic | 2126.35 / 51.88 | 4.87 / 4.73 | 5.75 / 4.77 |
| Jobs | 1100.68 / 40.04 | 57.95 / 5.96 | 57.59 / 6.05 |

JSON decode improved from 154.36 ms to 11.73 ms and remains slower than
OCaml at 7.25 ms. A separate interleaved run of the example workloads
with lighter background load measured 151.05 ms before, 8.14 ms after,
and 6.28 ms for OCaml. Small timing differences on other rows vary with
system load. The previously published numbers are preserved under
Previous runtime comparison.

## Native compiler profiles

User-cycle samples from compiled ReleaseFast binaries on a performance
core showed the following costs before the native compiler changes.

- **JSON decode.** General matching split strings at candidate positions,
  built character sets and retained or freed temporary objects.
  `build.construct` took 14.2% of samples, set sorting and comparison
  took 21.7%, and heap destruction and slicing took 15.6%.
  `Solver.solve` and `sequencePieces` took 10.9% combined.
- **Lists and sets.** Stream pull, expansion and advance accounted for
  about 23% and 34% of samples respectively. Set permutations also
  spent time choosing candidates, removing members, and making each
  result list. List reversal copies elements when it appends.
- **Tail.** Stream expansion and pull took about 30% of samples. Key
  hashing took another 17.4%. A direct activation stopped at every
  recursive call and handed it back to the stream scheduler.

The native path compares fixed text and character classes without
enumerating candidate splits, and tests standard character sets without
constructing a set. Direct calls share a bounded budget. Tail calls can
resume with saved soft-cut alternatives when the next call fails. Fixed
list arguments can go directly to a callee's destructuring match, and
small-integer arithmetic stays in machine registers within a step.

## Previous runtime comparison

Linux x86-64, Intel Core Ultra 7 265K, 20 physical cores and 20 logical CPUs.
Zig 0.17.1 and OCaml 5.5.0. Dune 3.25.0 could not bind its RPC socket in the
sandbox. The local measurements used `ocamlopt` linked against Zarith and
Unix for the unchanged oracle modules and for the OCaml generated sources.
Every cell is **milliseconds / peak MiB**.

The Zig baseline is `a23ea14`. The OCaml columns are the reference timings
from the final run. The short Zig cases were also rerun pinned to the same
performance core with nine samples per version. Background load varied
between the longer runs, so small differences are approximate.

| Case | OCaml interp. | OCaml compiled | Zig interp. before | Zig interp. after | Zig compiled before | Zig compiled after |
|---|---:|---:|---:|---:|---:|---:|
| Startup | 1.60 / 6.29 | 1.84 / 6.31 | 0.79 / 3.77 | 0.68 / 3.81 | 0.72 / 3.77 | 0.68 / 3.77 |
| Literal | 75.62 / 54.62 | 72.85 / 54.71 | 60.06 / 53.79 | 26.62 / 44.07 | 51.98 / 53.27 | 25.37 / 44.06 |
| JSON decode | 447.73 / 39.98 | 4.75 / 10.16 | 162.90 / 11.12 | 120.10 / 7.76 | 195.47 / 10.69 | 159.62 / 8.04 |
| JSON encode | 71.19 / 43.00 | 20.20 / 39.02 | 12.21 / 9.71 | 5.22 / 6.76 | 12.20 / 9.74 | 6.13 / 8.33 |
| Lists | 28.79 / 41.86 | 5.15 / 11.23 | 2.57 / 6.47 | 1.65 / 4.81 | 3.45 / 7.56 | 3.13 / 7.08 |
| Sets | 24.86 / 37.30 | 13.00 / 24.93 | 6.15 / 4.89 | 4.93 / 4.66 | 7.27 / 7.25 | 6.45 / 6.95 |
| Partition | 72.45 / 48.60 | 72.45 / 49.77 | 30.44 / 3.95 | 30.52 / 4.03 | 32.38 / 6.31 | 32.53 / 6.32 |
| Grep / lines | 304.43 / 54.70 | 328.84 / 55.90 | 10,795.24 / 7,391.43 | 76.02 / 20.40 | 8,678.13 / 7,392.88 | 82.82 / 22.73 |
| Guide many | 2.87 / 7.69 | 8.00 / 8.68 | 1.33 / 5.04 | 1.36 / 5.19 | 2.03 / 6.31 | 2.24 / 6.14 |
| Guide float | 5.55 / 7.69 | 3.57 / 8.87 | 1.27 / 5.44 | 1.38 / 5.45 | 2.10 / 6.50 | 2.19 / 6.51 |
| Guide fold | 3.25 / 7.72 | 13.02 / 8.71 | 1.35 / 5.18 | 1.41 / 5.26 | 2.10 / 6.16 | 2.39 / 6.15 |
| Tail | 381.20 / 104.43 | 4.08 / 8.27 | 5.55 / 7.57 | 2.62 / 5.23 | 4.22 / 7.22 | 3.01 / 5.31 |
| Deep | 219.45 / 65.32 | 2.14 / 7.37 | 3.28 / 6.75 | 2.44 / 5.70 | 3.17 / 6.46 | 2.59 / 5.69 |
| Wide first | 15.87 / 16.99 | 7.20 / 15.62 | 8.37 / 3.82 | 8.89 / 3.97 | 9.70 / 3.96 | 8.21 / 3.89 |
| Arithmetic | 310.62 / 48.26 | 463.01 / 51.89 | 4.80 / 6.75 | 2.88 / 4.74 | 4.71 / 7.07 | 3.00 / 4.74 |
| Jobs | 180.96 / 40.01 | 185.72 / 40.04 | 66.50 / 7.09 | 50.04 / 6.02 | 135.34 / 6.90 | 52.24 / 5.85 |

## Profiles and changes

- On the original grep input of 8,000 short lines, `perf record` attributed
  35% of user-cycle samples to `Thread.clone` and 31% to `Thread.deinit`.
  Branching copied every pending effect frame and repeatedly retained the
  values and control markers in those frames. Alternative threads now share
  a reference-counted continuation. A push creates one frame, a pop transfers
  ownership when unique, and cleanup releases the chain iteratively. The
  optimized 4,000-line profile's largest sample groups were effect dispatch,
  stream traversal, and allocator activity.
- On the baseline non-tail recursion over 100,000 elements, `Stream.step`
  accounted for 46% of sampled user cycles. The pull loop now retains the path
  through continuations that ignore a delay and rotates each enclosing
  interleave in the same order. It also discards consumed singleton sources
  and folds adjacent scope restores. Deterministic fixed-list destructuring
  can use the compiler's existing direct matcher.
- List literals fill their final buffer directly. Small construction
  operations use stack scratch space. Concatenation transfers its allocated
  buffer into the result. String construction validates code points without
  encoding and decoding them through UTF-8. The literal row isolates list
  construction from recursive evaluation.

To sample user cycles on a hybrid Intel Linux host, first generate the input
with the harness. Use `cycles:u` in place of `cpu_core/cycles/u` on systems
without the hybrid PMU. Select a core on the corresponding PMU when pinning.

```sh
bench=zig/.zig-cache/bench/current
perf record -o "$bench/grep.perf" -e cpu_core/cycles/u -F 499 -- \
  "$bench/bin/two" examples/grep.two --main '!main' --input '"hit"' \
  < "$bench/grep.input" > /dev/null
perf report -i "$bench/grep.perf" --stdio --no-children
```

## Million-element recursion

`deep.sh` checks both a tail call and an addition after each recursive
return, with the native stack capped at 1 MiB. It expects `0` and
`1000000` from both Zig backends and checks `heap.live 0` from the
standalone program. Set `DEEP_COUNT` to change the list length,
`ZIG_TWO` to reuse an interpreter, and `ZIG_DEEP_EXE` to reuse a compiled
`work.two`.

Both Zig versions and the OCaml standalone programs completed both cases
with the small native stack. The OCaml interpreter timed out at 12 seconds
on each million-element case. The OCaml standalone took 1.88 and 2.22 seconds
and peaked at 233 and 264 MiB. The table below includes list parsing and
gives single pinned runs in **seconds / peak MiB**.

| Million-element case | Before | After |
|---|---:|---:|
| Zig interpreter, tail | 4.75 / 1,885 | 1.19 / 752 |
| Zig interpreter, non-tail | 5.23 / 2,889 | 2.54 / 1,774 |
| Zig standalone, tail | 3.40 / 1,747 | 1.30 / 752 |
| Zig standalone, non-tail | 4.74 / 2,615 | 3.20 / 1,782 |

## Compatibility checks

- `(cd zig && zig build -j2 && zig build test -j2)` passed, including
  Zig unit, C ABI, and shared-library tests driven by `zig/test/ext.sh`.
- `zig/test/{eval,edge,load,fmt,check,compile}.sh --no-build` passed when
  run individually. There were 437/437 interpreted and 437/437 compiled pure
  replays, 1,722 edge checks, 96 loader cases, matching formats, and 57/57
  matches each for `--check` and `--effects`. The compiled comparison also
  passed the SDL window cleanup check. The compile replay used a worktree-local
  `TMPDIR` to avoid the sandbox's temporary-filesystem quota.
- `python3 zig/test/lsp.py` matched 1,245/1,245 responses and notifications.
- `interp/test/run.sh --no-build` passed 462/467 with either runtime. The five
  TCP cases require localhost sockets and failed in the sandbox. For the
  OCaml run, `TWOC` pointed at a local native-link wrapper for the unchanged
  generated OCaml code because the Dune build socket was also blocked.
- `zig/bench/run.sh --build none` compared all 16 cases across all four
  final backends. `zig/bench/deep.sh` passed all four million-element
  checks with prebuilt ReleaseFast Zig binaries.
