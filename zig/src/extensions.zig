//! The command line's shared-library loader. Keep libraries mapped until
//! both the registry and VM have finished calling their destructors.

const std = @import("std");
const two = @import("two");
// Keep these in step with the constants in two.h.
const abi_version = 1;
const abi_mismatch = 1;
const Init = *const fn (*two.ext.Registry, c_int) callconv(.c) c_int;

pub const Libraries = struct {
    handles: std.ArrayList(*anyopaque) = .empty,

    pub fn deinit(self: *Libraries, allocator: std.mem.Allocator) void {
        while (self.handles.pop()) |handle| _ = std.c.dlclose(handle);
        self.handles.deinit(allocator);
    }

    pub fn open(self: *Libraries, allocator: std.mem.Allocator, registry: *two.ext.Registry, path: [:0]const u8) !?[]const u8 {
        // A bare filename, like any relative path, is relative to cwd.
        const filename = if (std.mem.indexOfScalar(u8, path, '/') == null)
            try std.fmt.allocPrintSentinel(allocator, "./{s}", .{path}, 0)
        else
            path;
        defer if (filename.ptr != path.ptr) allocator.free(filename);

        try self.handles.ensureUnusedCapacity(allocator, 1);
        const handle = std.c.dlopen(filename, .{ .NOW = true }) orelse
            return if (std.c.dlerror()) |message| std.mem.span(message) else "could not open shared library";
        self.handles.appendAssumeCapacity(handle);

        const symbol = std.c.dlsym(handle, "two_extension_init") orelse
            return "missing entry point two_extension_init";
        const initialize: Init = @ptrCast(symbol);
        registry.extension_start = registry.modules.items.len;
        registry.registration_error = null;
        defer registry.extension_start = null;
        const status = initialize(registry, abi_version);
        if (registry.registration_error) |reason| return reason;
        if (status == abi_mismatch) return "incompatible Two extension ABI";
        if (status != 0) return "two_extension_init failed";
        return null;
    }
};
