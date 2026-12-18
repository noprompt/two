# two

two is an experimental concatenative pattern-matching language: `get`
builds an object, `set` matches one as its exact inverse, and search is
honest (every answer, duplicates included) and unbiased (a seed orders
answers, never changes them).

Read first:

- `doc/roadmap.md`: the state of each part, the settled design decisions,
  the completed Zig port, and the next steps.
- `doc/two.md`: the spec. Sections are cited as §n throughout the code.

## Layout

- `interp/` contains the OCaml oracle, its compiler and language server,
  and the shared suite. See `interp/README.md` for the source map.
- `zig/` contains the Zig runtime, compiler, language server, C ABI
  (`include/two.h`), and differential tests. See `zig/README.md`.
- `ext/window/` contains the SDL3 extension and its smoke test.
- `editors/` contains the Neovim plugin, Tree-sitter grammar, and
  Vim and Emacs support.
- `examples/` contains programs and the source examples for the generated
  `doc/patterns.md`.

## Commands

From the checkout root, build both runtimes before running the checks.

```sh
(cd interp && dune build)
(cd zig && zig build && zig build test)  # Zig 0.17.1
interp/test/run.sh --no-build
TWO="$PWD/zig/zig-out/bin/two" interp/test/run.sh --no-build

for test in fmt load eval edge check compile; do
  "zig/test/$test.sh" --no-build || break
done
zig/test/ext.sh
zig/test/lsp.py

make -C ext/window check
(cd editors/tree-sitter-two && tree-sitter test)
editors/tree-sitter-two/test/parse-corpus.sh
editors/nvim/test/run.sh

python3 doc/make_patterns.py --two zig/zig-out/bin/two --check
```

The shared suite needs localhost TCP access. The window check needs SDL3
and uses its dummy video driver. The Neovim tests use `two` on PATH when
available. See `editors/README.md` for setup.

Run `python3 doc/make_patterns.py --two zig/zig-out/bin/two` to regenerate
the guide after changing pattern examples. The generator also accepts
`TWO` and defaults to the OCaml binary. `two --fmt FILE` prints the
standard layout. The shared suite checks the layout of examples and fixtures.

## Working rules

- The design decisions in `doc/roadmap.md` are settled; don't reopen one
  without saying so. In particular: no booleans, no aliases or private
  words, names from other modules written in full, control spellings of
  exactly three characters, answers never deduplicated, answer order not
  promised.
- Change the spec (`doc/two.md`) together with the implementation, and
  add a check to `interp/test/run.sh` for new behaviour.
- The OCaml implementation is the oracle: Zig code that prints or orders
  objects must match its output exactly, and tests hold strings taken
  from it.
- In the Zig code, a layer uses only the layers above it in
  `zig/src/two.zig`; constructors take ownership, accessors borrow, and
  tests check `heap.live` returns to zero.
