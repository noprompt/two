# Sketches: I/O on the base

Programs showing I/O with only the base described in `doc/two.md` §11:
handles made by `/io!open`, the primitive builtins (`/io!read`, `/io!write`,
`/io!close`, …), and effect words (`!word`), with handles passed around in
the object. There are no devices and nothing closes implicitly. The
interpreter parses and formats these (`two --fmt`), but **doesn't run them
yet**: effect words and the `/io!…` builtins aren't implemented, and
`mcp.two` also needs negative numbers.

| File | Shows |
|---|---|
| `io.two` | the part of the `io` module written in Two: `!stdin`, `!stdout` and `!stderr` open the process streams through `!open` |
| `lines.two` | a library of ordinary effect words over handles: `/lines!read` reads a line, `/lines!write` writes text |
| `hello.two` | open stdout (`/io!stdout`), write, close: every step's error is an answer, asserted with `set [/io:ok]` |
| `cat.two` | a read loop as a `{ }` word, with the handles in the object |
| `grep.two` | `one ( … )` collapsing a search with several answers before an effect |
| `nl.two` | opening a file, errors as data, and `\|` as case analysis inside an effect word |
| `mcp.two` | a JSON-RPC server: one effect loop, everything else pure, dispatch by entry patterns |
