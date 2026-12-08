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

## Results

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
