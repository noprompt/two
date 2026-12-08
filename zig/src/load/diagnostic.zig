const std = @import("std");
const syntax = @import("../syntax.zig");

pub const Error = std.mem.Allocator.Error || error{InvalidProgram};

/// Owns the complete stderr text, including its newline.
pub const Diagnostic = struct {
    message: []const u8 = "",
    status: u8 = 1,
    syntax_message_offset: ?usize = null,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        self.* = .{};
    }

    pub fn fail(self: *Diagnostic, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Error {
        self.message = std.fmt.allocPrint(allocator, fmt ++ "\n", args) catch return error.OutOfMemory;
        return error.InvalidProgram;
    }

    pub fn syntaxError(self: *Diagnostic, allocator: std.mem.Allocator, where: []const u8, diag: syntax.Diagnostic) Error {
        if (diag.fatal) {
            self.status = 2;
            return self.fail(allocator, "{s}", .{diag.message});
        }
        const err = if (where.len == 0)
            self.fail(allocator, "line {d}: {s}", .{ diag.line, diag.message })
        else
            self.fail(allocator, "{s}:{d}: {s}", .{ where, diag.line, diag.message });
        if (err == error.InvalidProgram) self.syntax_message_offset = self.message.len - diag.message.len - 1;
        return err;
    }
};
