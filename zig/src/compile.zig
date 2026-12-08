//! The compiler (doc/two.md §5.8). Generated Zig specializes pure controls
//! and uses the evaluator's scheduler and pattern operations.
pub const analyze = @import("compile/analysis.zig").analyze;
pub const report = @import("compile/emit.zig").report;
pub const emit = @import("compile/emit.zig").emit;
pub const install = @import("compile/emit.zig").install;
pub const Code = @import("compile/emit.zig").Code;
