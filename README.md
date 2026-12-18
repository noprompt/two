# Two

Hello, and welcome! 👋

**Two** is a small, experimental programming language built around one
idea: *every pattern runs both ways.*

- `get` uses a pattern to **build** an object.
- `set` uses the same pattern to **take one apart**, finding *every* way
  that pattern could have built it.

So `get ?'front . ?'back` joins two lists, and `set ?'front . ?'back`
finds every way to cut a list in two. Search is honest (you get every
answer, duplicates included) and unbiased (a seed decides the order of the
answers, never which answers there are). Programs are concatenative: each
step passes one object on to the next.

Two is a research project and still changing, so expect sharp edges. If
any of this makes you curious, you're in the right place.

## A taste

Save this as `halves.two`:

```two
/// "every way to cut a list in two"
.halves
{  set ?'front . ?'back
   get [?'front ?'back] }
```

Then ask Two for every answer:

```console
$ two halves.two --main .halves --input '[1 2 3]'
[[1 2 3] []]
[[1 2] [3]]
[[] [1 2 3]]
[[1] [2 3]]
```

Your answers may come out in a different order. That's on purpose: Two
promises *which* answers you get, not their order.

Search works on numbers too. [`examples/change.two`](examples/change.two)
finds three coins that add up to an amount. It doesn't say how to
search; it says that the amount *is* a sum of three coins, and `set`
does the rest:

```two
^coin {1 5 10 25}

.three-coins
{  set ?'a + ?'b + ?'c
   get [?'a ?'b ?'c]
   set [in(^coin) in(^coin) in(^coin)] }
```

```console
$ two examples/change.two --main '!main' -- 31
5 + 25 + 1
1 + 5 + 25
1 + 25 + 5
25 + 1 + 5
5 + 1 + 25
25 + 5 + 1
```

Every ordering shows up, because each one is a different way to make 31.
When you only want one, say so with `one ( … )`.

## Getting started

Two has two implementations that agree on every answer:

- **The OCaml interpreter** in [`interp/`](interp/README.md) is the
  reference: when the two disagree, it is right.
- **The Zig runtime** in [`zig/`](zig/README.md) is the faster one
  ([benchmarks](zig/bench/README.md)). It also
  ships the formatter, checker, language server, compiler, and native
  extension loader.

Pick either one (or both).

**Zig** (needs Zig 0.17.1):

```sh
(cd zig && zig build)
```

**OCaml** (needs OCaml 4.14 or later, Dune 3, and Zarith):

```sh
(cd interp && dune build)
```

Then put `two` on your `PATH`. These commands use `~/.local/bin`:

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/zig/zig-out/bin/two" "$HOME/.local/bin/two"
# or the OCaml one:
# ln -s "$PWD/interp/_build/default/bin/main.exe" "$HOME/.local/bin/two"
```

Say hello:

```sh
two examples/hello.two --main '!main'
```

## Where to go next

- **[Patterns by example](doc/patterns.md)** is the friendliest start:
  every pattern, run both ways, with real answers.
- **[Examples](examples/README.md)** are whole programs: JSON, `grep`, a
  small database, sets and permutations, an MCP server, and more.
- **[The spec](doc/two.md)** describes the whole language.
- **[The roadmap](doc/roadmap.md)** shows what's done, which design
  decisions are settled, and what's next.
- **[Editor support](editors/README.md)** covers Neovim (with the
  language server), Vim, Emacs, and a Tree-sitter grammar.
- **[The SDL3 extension](ext/window/README.md)** opens a window and
  draws in it.

## What's in here

| Directory | What it holds |
|---|---|
| [`doc/`](doc/) | The spec, the pattern guide, and the roadmap |
| [`examples/`](examples/README.md) | Example programs |
| [`interp/`](interp/README.md) | The OCaml reference interpreter, its language server, and the shared test suite |
| [`zig/`](zig/README.md) | The Zig runtime, compiler, language server, and C API (`include/two.h`) |
| [`ext/window/`](ext/window/README.md) | A native extension for SDL3 windows |
| [`editors/`](editors/README.md) | Neovim, Vim, Emacs, and Tree-sitter support |

## Running the tests

Both implementations run the same shared suite, which needs Python 3 and
localhost TCP access. It builds and tests the OCaml interpreter by default:

```sh
interp/test/run.sh
```

To run it against the Zig runtime instead:

```sh
(cd zig && zig build && zig build test)
TWO="$PWD/zig/zig-out/bin/two" interp/test/run.sh --no-build
```

[`CLAUDE.md`](CLAUDE.md) lists every check in the repository.

## Saying hi

Questions, ideas, odd answers, and bug reports are all welcome: please
[open an issue](https://github.com/noprompt/two/issues). The design is
still moving, so if something seems surprising, asking "why does it work
this way?" is a perfectly good issue too.
