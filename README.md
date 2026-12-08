# Two

Two is an experimental concatenative pattern-matching language. Given a
pattern, `get` builds an object and `set` finds every way the pattern
could have built it. Search includes duplicate answers. A seed determines the order of answers. Effect words act on the world, and jobs communicate through
mailboxes. The `/// p` control passes its object through and takes one
parsed-only operand. Write prose as `/// "text"`.

## Build and test

Run these commands from the checkout root. The **OCaml implementation**
is the reference and requires OCaml 4.14 or later, Dune 3, and Zarith.

```sh
(cd interp && dune build)
interp/test/run.sh --no-build
```

The **Zig implementation** requires Zig 0.17.1. It runs whole programs
and provides the formatter, analyzer, effect inference, language server,
compiler, and native extension loader. Both implementations pass the
shared suite. The pattern-guide freshness check still uses OCaml.

```sh
(cd zig && zig build && zig build test)
TWO="$PWD/zig/zig-out/bin/two" interp/test/run.sh --no-build
```

The shared suite uses Python 3, localhost TCP, and the OCaml build above.

## Put Two on PATH

From the checkout root, choose one executable and use a directory on your
`PATH`. These commands use `~/.local/bin`. If a `two` link already
exists there, update it to point to your chosen binary.

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/zig/zig-out/bin/two" "$HOME/.local/bin/two"  # Zig
# Or use the OCaml reference:
# ln -s "$PWD/interp/_build/default/bin/main.exe" "$HOME/.local/bin/two"
export PATH="$HOME/.local/bin:$PATH"
two examples/change.two --main '!main' -- 31
```

[Language spec](doc/two.md) · [Pattern guide](doc/patterns.md) ·
[Examples](examples/README.md) · [Roadmap](doc/roadmap.md) ·
[OCaml reference](interp/README.md) · [Zig runtime](zig/README.md) ·
[Editor setup](editors/README.md) · [SDL3 extension](ext/window/README.md)
