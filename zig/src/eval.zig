//! Pure programs: construction, matching, and fair answer streams (§3–7).
pub const Context = @import("eval/common.zig").Context;
pub const Stream = @import("eval/stream.zig").Stream;
pub const build = @import("eval/build.zig").build;

test {
    _ = @import("eval/tests.zig");
}
