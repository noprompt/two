# Two

Two is a concatenative pattern-matching language with built-in search.
A program is a sequence of steps, each passing one object to the next,
as in Forth or Joy. The basic steps use a pattern in one of two directions:
`get` builds an object from the pattern, and `set` matches an object
against it, finding every way the pattern could have built it. The two
are exact inverses.

Because `set` can succeed in more than one way, a program can have many
answers, as in Prolog or miniKanren. For example, `get ?'front . ?'back`
joins two lists, and `set ?'front . ?'back` cuts `[1 2 3]` into all four
pairs of a front and a back.

Search in Two is honest and unbiased. It produces every answer,
duplicates included, and a seed decides the order of the answers without
changing which answers there are. To get one answer, a program asks for
one.

Two is experimental, and the language is still changing.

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

The answers may come out in a different order: Two fixes which answers
there are, not their order.

Search works on numbers too. [`examples/change.two`](examples/change.two)
finds three coins that add up to an amount. It states that the amount is
a sum of three coins and lets `set` find them:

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

Each ordering is a different way to make 31, so each is an answer.
`one ( … )` keeps a single answer.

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

- **[Patterns by example](doc/patterns.md)** is the place to start:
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

## Feedback

Questions, ideas, and bug reports are welcome as
[issues](https://github.com/noprompt/two/issues), including questions
about why the design is the way it is.
