# Editor support

Both Two implementations provide an LSP server, including hover with
inferred effects and documentation. Follow the [build and PATH instructions](../README.md)
to make either executable available as `two`. Neovim can also launch
either executable by absolute path through the `cmd` option below.

Variables use `kind'var`, for example `?'x` and `@mut'x`. A custom kind
from a required module keeps its full path, as in `mod/a@k'v`.

Write prose as `/// "text"`. The editor highlights the full operand,
including nested patterns. Closing brackets can follow the operand
on the same line.

## The language server

`two --lsp` speaks LSP on standard input and output.

| Feature | What it does |
|---|---|
| Diagnostics | syntax errors, load errors (an unknown word, a missing module) and the analyzer's warnings (`two --check`), as you type |
| Hover | declaration documentation from preceding `/// p` controls, plus inferred effects on word names (`two --effects`) |
| Go to definition | on a word's name, in this module or another |
| Document symbols | the file's words, sets and kinds |
| Formatting | the standard layout (`two --fmt`) |

The project root is the workspace folder the editor reports, or the file's
directory. Unsaved text in open files is what gets checked. A load error
has no position yet, so it is shown on the first line.

## Neovim

The plugin in `editors/nvim` requires Neovim 0.11 or later. It detects
`.two` files, sets up the `/// "%s"` comment template, and uses Tree-sitter for highlighting
and folding when the parser is installed. It uses the Vim syntax file
as a fallback. The grammar also ships locals queries. Run `require('two').setup()` to enable `two --lsp`.

### Install the plugin

Keep the Two checkout intact so the Neovim runtime can use the shared
Tree-sitter queries and Vim syntax file.

For lazy.nvim, add a local plugin spec with the path to your checkout:

```lua
{
  dir = "/path/to/two/editors/nvim",
  name = "two",
  lazy = false,
  config = function()
    require("two").setup()
  end,
}
```

For a native Neovim package, run these commands from the checkout root:

```bash
site="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site"
mkdir -p "$site/pack/two/start"
ln -s "$PWD/editors/nvim" "$site/pack/two/start/two"
```

Add `require("two").setup()` to your `init.lua`. A native start package
does not need a plugin manager.

### Build the parser

On Linux, from the checkout root, build the committed parser with a C
compiler:

```bash
site="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site"
mkdir -p "$site/parser"
cc -O2 -fPIC -shared -I editors/tree-sitter-two/src \
  editors/tree-sitter-two/src/parser.c -o "$site/parser/two.so"
```

With a recent Tree-sitter CLI and host compiler, you can also run
`tree-sitter build editors/tree-sitter-two -o "$site/parser/two.so"`.
Restart Neovim after installation. The plugin looks for
`parser/two.so` on the runtime path. Use `parser_path` to point to a
parser library elsewhere. After editing `grammar.js`, regenerate the
parser with `tree-sitter generate --abi 15` from
`editors/tree-sitter-two` with the Tree-sitter CLI and Node.

### Language server and options

```lua
require("two").setup({
  cmd = { "two", "--lsp" },
  lsp = true,
  root_markers = { ".two-root" },
  format_on_save = false,
  format_timeout_ms = 2000,
  folds = true,
  -- parser_path = "/absolute/path/to/two.so",
})
```

Replace `"two"` in `cmd` with the absolute path to either built binary
if it is outside your editor’s PATH. Use `:TwoFormat` to format the current buffer through the attached server.
Set `format_on_save = true` to format synchronously before writing. Set
`folds = false` to keep your own fold settings.

The interpreter resolves module paths from `--root DIR` or the directory
of the first input file. The plugin uses the file's directory by default.
For a nested project, place an empty `.two-root` in the directory that
you would pass to `--root`. The plugin searches upward for that marker and
sends its directory as the LSP workspace root. Set `root_markers` if your
project uses a different marker.

Run `:checkhealth two` to check PATH, the parser and the server's LSP
initialization. See `:help two` in Neovim.

### Editor tests

From the checkout root:

```bash
(cd interp && dune build)
(cd editors/tree-sitter-two && tree-sitter test)
editors/tree-sitter-two/test/parse-corpus.sh
editors/nvim/test/run.sh
```

The corpus checker uses the checkout’s OCaml formatter to identify
reference syntax rejections and checks that the accepted files parse
without errors or missing nodes. The Neovim tests use `two` on PATH
with the local OCaml executable as a fallback. They use the OCaml build
directory for scratch space and compile the parser into a temporary
runtime. To test the other server, select its executable on PATH and
rerun `editors/nvim/test/run.sh`.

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
