# Two

Two is an experimental concatenative pattern-matching language: `get`
builds an object, `set` matches one as its exact inverse, and search is
honest (every answer, duplicates included) and unbiased (a seed orders
answers, never changes them).

Read first:

- `doc/roadmap.md`: the state of each part, the settled design decisions,
  the plan for the Zig runtime, and what is open.
- `doc/two.md`: the spec. Sections are cited as §n throughout the code.

## Layout

- `interp/`: the OCaml reference implementation (interpreter, compiler
  `twoc`, language server `two --lsp`). `interp/README.md` lists every
  source file.
- `zig/`: the Zig runtime in progress (`zig/README.md`).
- `examples/`, `editors/`, `doc/patterns.md` (generated).

## Commands

```bash
cd interp && dune build && ./test/run.sh   # all checks must pass
cd zig && zig build test                   # Zig 0.17.1
python3 doc/make_patterns.py               # regenerate doc/patterns.md after changing the pattern examples
```

`two --fmt FILE` is the standard layout; the test suite fails on an
example or test file that is not formatted.

## Working rules

- The design decisions in `doc/roadmap.md` are settled; don't reopen one
  without saying so. In particular: no booleans, no aliases or private
  words, names from other modules written in full, control keywords of
  exactly three letters, answers never deduplicated, answer order not
  promised.
- Change the spec (`doc/two.md`) together with the implementation, and
  add a check to `interp/test/run.sh` for new behaviour.
- The OCaml implementation is the oracle: Zig code that prints or orders
  objects must match its output exactly, and tests hold strings taken
  from it.
- In the Zig code, a layer uses only the layers above it in
  `zig/src/two.zig`; constructors take ownership, accessors borrow, and
  tests check `heap.live` returns to zero.
