//! Projects and names (doc/two.md §5.4): finding module files from the
//! root, following req, resolving names, and checking declared sets.
//! Uses value and syntax. Port of load.ml and resolve.ml.
pub const Program = @import("load/resolve.zig").Program;
pub const isEffect = @import("load/resolve.zig").isEffect;
pub const Diagnostic = @import("load/diagnostic.zig").Diagnostic;
pub const EmbeddedSource = project_impl.EmbeddedSource;
pub const Overlay = project_impl.Overlay;
pub const Options = project_impl.Options;
pub const project = project_impl.load;
pub const readFile = project_impl.readFile;
pub const fileError = project_impl.fileError;
pub const config = @import("load/config.zig");

const project_impl = @import("load/project.zig");

test {
    _ = @import("load/tests.zig");
}
