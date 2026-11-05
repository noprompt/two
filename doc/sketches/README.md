# Sketches: effect words and devices

Programs showing what I/O would look like with effect words (`!word`) and
devices (effectful custom kinds, `@!kind/name`), as described in
`doc/two.md` §11. The interpreter parses and formats them (`two --fmt`),
but **doesn't run them yet**: effect words, `new` and the `/io!…` builtins
aren't implemented, and `mcp.two` also needs negative numbers.

| File | Shows |
|---|---|
| `io.two` | the devices as library code: `@!stdin`, `@!stdout`, `@!stderr` (each opening its stream by name in `new` and closing it in `end`) and `@!lines`, written in Two over the primitive builtins |
| `hello.two` | `new @!stdout/out` initializes; `set` writes |
| `cat.two` | `get @!stdin/in  set @!stdout/out` copies a character |
| `grep.two` | opening stdin by name and reading lines through the handle, and `one ( … )` collapsing a search with several answers before an effect |
| `nl.two` | opening a file with `/io!open`, errors as data, and `\|` as case analysis inside an effect word |
| `mcp.two` | a JSON-RPC server: one effect word, everything else pure, dispatch by entry patterns |
