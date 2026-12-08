//! The Two runtime as a library: its layers, bottom to top. A layer uses
//! only layers above it in this list (zig/README.md).

pub const value = @import("value.zig"); // objects and memory
pub const ext = @import("ext.zig"); // the C interface (include/two.h): its types and value functions
pub const seed = @import("seed.zig"); // keys and permutations
pub const syntax = @import("syntax.zig"); // lexer, parser, formatter
pub const load = @import("load.zig"); // modules and names
pub const eval = @import("eval.zig"); // get, set, search, effect words, jobs
pub const check = @import("check.zig"); // the analyzer and effects
pub const lib = @import("lib.zig"); // the standard library, on the C interface
pub const lsp = @import("lsp.zig"); // the language server
pub const compile = @import("compile.zig"); // the compiler

// the C functions are exported whether or not Zig code calls them
comptime {
    _ = ext;
}

test {
    _ = value;
    _ = ext;
    _ = seed;
    _ = syntax;
    _ = load;
    _ = eval;
    _ = lsp;
    _ = @import("evaluation_tests.zig");
}
