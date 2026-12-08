//! Definite bindings and pattern warnings (two --check, doc/two.md §5.7).
pub const analyze = @import("check/analyze.zig").analyze;

test {
    _ = @import("check/shape.zig");
    _ = @import("check/term.zig");
    _ = @import("check/summary.zig");
    _ = @import("check/effect_format.zig");
    _ = @import("check/effect_reduce.zig");
    _ = @import("check/effect_fixpoint.zig");
}
