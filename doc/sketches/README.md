# Sketches: effect words and devices

These programs show what I/O would look like with effect words (`!word`)
and devices (custom variables with effectful rules, `@file!in`), as
described in `doc/two.md` §11. **They don't run yet**: the interpreter has
neither, and `mcp.two` also needs negative numbers.

The library they assume: `@file` is a device kind whose first `set` opens it
(`:stdin`, `:stdout`, `:stderr`, or a handle from `/io!open`), later `set`s
write a string, `get` reads the next line including its newline (failing at
end of input), and `end` closes it.

| File | Shows |
|---|---|
| `hello.two` | opening is binding: the first `set` opens, the second writes |
| `cat.two` | `get @file!in  set @file!out` copies a line |
| `grep.two` | `one ( … )` collapsing a search with several answers before an effect |
| `mcp.two` | a JSON-RPC server: one effect word, everything else pure, dispatch by entry patterns |
