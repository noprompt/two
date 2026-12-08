# Two

Two is a concatenative, pattern-matching language in which every pattern
runs both ways and search is exhaustive, reproducible and unbiased.

- **Two verbs.** `get p` builds an object from a pattern; `set p` finds
  every way that pattern could have built the current object. Each way is
  an answer.
- **Unbiased search.** A seed decides the order answers come in, never
  which ones exist.
- **Everything is finite or testable.** Numbers have widths, floats are
  finite sets of values, and infinite sets can be tested but not listed.
- **No functions, booleans or exceptions.** Success and failure are the
  truth values, expected problems are data, and `die` is the only hard
  stop.
- **Effects are marked.** Pure words explore; `!` words act on the world.
- **Jobs share nothing.** `job ( … )` runs an effect word alongside the
  others; jobs talk through mailboxes, and the seed picks whose turn it is.

```
/// the coins there are
^coin {1 5 10 25}

/// an amount → [a b c], three coins that add up to it
.three-coins
{  set ?/a + ?/b + ?/c
   get [?/a ?/b ?/c]
   set [in(^coin) in(^coin) in(^coin)] }
```

`set ?/a + ?/b + ?/c` runs addition backwards: every way to split the
amount into three numbers is an answer, and the last line keeps the splits
made of coins. The whole program is `examples/change.two`.

The same idea reads and writes binary data with one pattern:

```
set b"DATA" . u16le(?/count) . u32le(?/offset) . ?/rest
```

## Where things are

| Path | What |
|---|---|
| `doc/two.md` | the language: objects, patterns, matching, control, effects, the standard modules, and what is still open |
| `doc/roadmap.md` | where each part stands, the settled design decisions, the plan for the Zig runtime, and what is open |
| `doc/patterns.md` | every pattern by example, with answers produced by the interpreter |
| `editors/` | syntax files for Vim, Neovim and Emacs, and how to use the language server (`two --lsp`) |
| `interp/` | the reference interpreter and the compiler (`twoc`), in OCaml, with their tests (`interp/README.md`) |
| `zig/` | the Zig runtime in progress: objects, memory and the C interface for extensions (`zig/README.md`) |
| `examples/` | programs: a JSON codec, a JSON-RPC server, command-line tools, a TCP echo server, small searches (`examples/README.md`) |

## Trying it

Needs OCaml (4.14 or later), dune and Zarith.

```bash
cd interp && dune build
```

```bash
./_build/default/bin/main.exe ../examples/change.two --main !main -- 31
```

```bash
./test/run.sh
```

For the Zig runtime and native extensions, see [zig/README.md](zig/README.md).
The [SDL3 window example](ext/window/README.md) shows how to build and
load an extension.

Two is experimental: the design is still moving, and the interpreter
favours being right over being fast.
