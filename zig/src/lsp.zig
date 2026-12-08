//! The editor language server over standard input and output.
pub const serve = @import("lsp/server.zig").serve;
test {
    _ = @import("lsp/server.zig");
}
