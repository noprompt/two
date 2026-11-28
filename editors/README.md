# Editor support

Two parts: files that teach an editor the syntax, and a language server
built into the interpreter (`two --lsp`) that any editor with LSP support
can use. Put `two` on your `PATH` first (after `cd interp && dune build`):

```bash
ln -s "$PWD/interp/_build/default/bin/main.exe" ~/.local/bin/two
```

## The language server

`two --lsp` speaks LSP on standard input and output.

| Feature | What it does |
|---|---|
| Diagnostics | syntax errors, load errors (an unknown word, a missing module) and the analyzer's warnings (`two --check`), as you type |
| Hover | on a word's name: its inferred effect, every `(in out)` it can have (`two --effects`) |
| Go to definition | on a word's name, in this module or another |
| Document symbols | the file's words, sets and kinds |
| Formatting | the standard layout (`two --fmt`) |

The project root is the workspace folder the editor reports, or the file's
directory. Unsaved text in open files is what gets checked. A load error
has no position yet, so it is shown on the first line.

## Neovim

Copy or link `editors/vim` into your runtime path, for example:

```bash
ln -s "$PWD/editors/vim" ~/.local/share/nvim/site/pack/two/start/two
```

and start the server for `.two` files (Neovim 0.8 or later):

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = "two",
  callback = function(ev)
    vim.lsp.start({
      name = "two",
      cmd = { "two", "--lsp" },
      root_dir = vim.fs.dirname(ev.file),
    })
  end,
})
```

`root_dir` should be the project root (the directory module paths start
from); the file's directory is right for a flat project.

## Vim

The same `editors/vim` directory works as a package
(`~/.vim/pack/two/start/two`). It gives highlighting, `///` comments and
`gq` formatting through `two --fmt`. For the language server use an LSP
plugin and give it the command `two --lsp`.

## Emacs

```elisp
(add-to-list 'load-path "/path/to/two/editors/emacs")
(require 'two-mode)
```

`two-mode` gives highlighting and comments, and `M-x two-format-buffer`.
With eglot (built in from Emacs 29), `M-x eglot` in a `.two` buffer starts
the server.

## Other editors

Anything that can start a language server needs only the command
`two --lsp` and the file pattern `*.two`.
