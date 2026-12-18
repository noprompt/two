# Two

**What if every program could also run backwards?**

Most code runs one way: give a function its inputs, get back an output.
In Two, the pattern that *builds* a value can also *take one apart*, and
when there is more than one way to take it apart, Two finds every one.

Join `[1 2]` and `[3]` and you get `[1 2 3]`. Run that same join
backwards on `[1 2 3]` and Two hands you every way it could have been
made: `[]` and `[1 2 3]`, `[1]` and `[2 3]`, `[1 2]` and `[3]`,
`[1 2 3]` and `[]`. There are no loops and no indexes. You describe what
an answer looks like, and Two goes looking for it.

That's the whole idea, and everything below builds on it. If you know the
territory, here's where Two sits on the map:

- **Concatenative**, like Forth and Joy. A program is a row of steps, and
  each step hands one value to the next.
- **Logic programming**, like Prolog and miniKanren. A question can have
  many answers, and Two searches for all of them.
- **Invertible.** Every pattern has two readings. `get` builds with it,
  and `set` matches with it as its exact inverse.
- **Honest search.** You get every answer, duplicates included. Add up
  `{1 2 3}` by picking out one number at a time and you get `6` six
  times, once for each order the picks could happen in. When you want just one, you say so.
- **Unbiased search.** A seed shuffles the order of the answers and never
  changes which answers there are, so a program can't come to lean on
  whichever answer happened to come first.

If none of those words mean anything to you yet, that's fine: you don't
need them. The examples below are the whole story, and they're short.

Two is a research project and still changing, so expect sharp edges. If
you're curious, you're in the right place. 👋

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
