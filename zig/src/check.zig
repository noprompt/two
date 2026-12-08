//! Definite bindings, pattern warnings and inferred effects (doc/two.md §5.7).
pub const analyze = @import("check/analyze.zig").analyze;

test {
    _ = @import("check/shape.zig");
    _ = @import("check/term.zig");
    _ = @import("check/summary.zig");
    _ = @import("check/effect_format.zig");
    _ = @import("check/effect_reduce.zig");
    _ = @import("check/effect_fixpoint.zig");
    _ = @import("check/effect_transfer.zig");
}

const std = @import("std");
const load = @import("load.zig");
const fixpoint = @import("check/effect_fixpoint.zig");
const transfer = @import("check/effect_transfer.zig");

pub const cover = @import("check/effect_cover.zig").cover;

pub fn effects(gpa: std.mem.Allocator, program: *const load.Program) !fixpoint.Project {
    return fixpoint.solve(gpa, program, transfer.Runner{ .program = program });
}
