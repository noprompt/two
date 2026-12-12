//! The project file two.ton (doc/two.md §5.4): it marks the project root
//! and holds settings as one constant map. Port of config.ml.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const diagnostic = @import("diagnostic.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pattern = syntax.Pattern;

pub const name = "two.ton";

pub const Settings = struct {
    ext: []const []const u8 = &.{},
    main: ?[]const u8 = null,
};

pub const Located = struct { root: []const u8, settings: Settings };

/// `dir/two.ton`, written as config.ml writes it.
pub fn path(allocator: Allocator, dir: []const u8) Allocator.Error![]const u8 {
    const sep = if (dir.len != 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ dir, sep, name });
}

/// Filename.dirname: the directory part, "." without one, "/" at the top.
pub fn dirname(p: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, p, "/");
    if (trimmed.len == 0 and p.len != 0) return "/";
    const dir = std.fs.path.dirnamePosix(trimmed) orelse return ".";
    const clean = std.mem.trimEnd(u8, dir, "/");
    return if (clean.len == 0) "/" else clean;
}

fn basename(p: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, p, "/");
    if (trimmed.len == 0) return p;
    return std.fs.path.basenamePosix(trimmed);
}

/// The directory above `dir`, written the way `dir` is.
fn up(allocator: Allocator, dir: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return "..";
    if (std.mem.eql(u8, basename(dir), "..")) return std.fmt.allocPrint(allocator, "{s}/..", .{dir});
    return dirname(dir);
}

fn exists(io: Io, file: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    return true;
}

/// The nearest directory from `dir` upward that holds two.ton.
pub fn find(allocator: Allocator, io: Io, dir: []const u8) !?[]const u8 {
    const cwd = try std.process.currentPathAlloc(io, allocator);
    var abs: []const u8 = try std.fs.path.resolveAllocPosix(allocator, &.{ cwd, dir });
    var written = dir;
    while (true) {
        if (exists(io, try path(allocator, abs))) return written;
        if (std.mem.eql(u8, abs, "/")) return null;
        written = try up(allocator, written);
        abs = dirname(abs);
    }
}

fn elements(allocator: Allocator, p: *const Pattern, out: *std.ArrayList(*const Pattern)) Allocator.Error!bool {
    switch (p.*) {
        .empty => return true,
        .set_item => |e| {
            try out.append(allocator, e);
            return true;
        },
        .operation => |op| {
            if (op.op != .cat) return false;
            for (op.items) |item| if (!try elements(allocator, item, out)) return false;
            return true;
        },
        else => return false,
    }
}

fn strings(allocator: Allocator, p: *const Pattern, out: *std.ArrayList([]const u8)) Allocator.Error!bool {
    switch (p.*) {
        .nil => return true,
        .list_item => |e| switch (e.*) {
            .string => |s| {
                try out.append(allocator, try text(allocator, s));
                return true;
            },
            else => return false,
        },
        .operation => |op| {
            if (op.op != .cat) return false;
            for (op.items) |item| if (!try strings(allocator, item, out)) return false;
            return true;
        },
        else => return false,
    }
}

fn text(allocator: Allocator, cps: []const u21) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cps) |c| {
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buffer) catch unreachable;
        try out.appendSlice(allocator, buffer[0..n]);
    }
    return out.items;
}

// A format string: the braces are escaped.
const map_example = "such as {{(:main \"!main\")}}";

/// Read the settings in `dir`/two.ton. Results live in `allocator`, an arena.
pub fn read(allocator: Allocator, heap: *value.Heap, io: Io, dir: []const u8, diag: *diagnostic.Diagnostic) !Settings {
    const file = try path(allocator, dir);
    const source = @import("project.zig").readFile(io, allocator, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return diag.fail(heap.gpa, "error: {s}: cannot read the project file", .{file}),
    };
    var parse_diag: syntax.Diagnostic = .{};
    defer parse_diag.deinit(heap.gpa);
    var parsed = syntax.parsePattern(heap.gpa, heap, source, &parse_diag) catch |err| switch (err) {
        error.InvalidSyntax => return diag.fail(heap.gpa, "error: {s}:{d}: {s}", .{ file, parse_diag.line, parse_diag.message }),
        else => |e| return e,
    };
    defer parsed.deinit();
    var items: std.ArrayList(*const Pattern) = .empty;
    if (!try elements(allocator, parsed.root, &items))
        return diag.fail(heap.gpa, "error: {s}: expected a map of settings, " ++ map_example, .{file});
    var settings: Settings = .{};
    var seen_ext = false;
    var seen_main = false;
    for (items.items) |item| {
        const entry = switch (item.*) {
            .entry => |e| e,
            else => return diag.fail(heap.gpa, "error: {s}: expected a map of settings, " ++ map_example, .{file}),
        };
        const key = switch (entry[0].*) {
            .symbol => |s| if (!s.absolute and s.path.len == 0) s.name else null,
            else => null,
        } orelse return diag.fail(heap.gpa, "error: {s}: expected a map of settings, " ++ map_example, .{file});
        if (std.mem.eql(u8, key, "ext")) {
            if (seen_ext) return diag.fail(heap.gpa, "error: {s}: :ext is set twice", .{file});
            seen_ext = true;
            var list: std.ArrayList([]const u8) = .empty;
            if (!try strings(allocator, entry[1], &list))
                return diag.fail(heap.gpa, "error: {s}: :ext takes a list of library paths, such as [\"ext/window/window.so\"]", .{file});
            settings.ext = list.items;
        } else if (std.mem.eql(u8, key, "main")) {
            if (seen_main) return diag.fail(heap.gpa, "error: {s}: :main is set twice", .{file});
            seen_main = true;
            settings.main = switch (entry[1].*) {
                .string => |s| try text(allocator, s),
                else => return diag.fail(heap.gpa, "error: {s}: :main takes a word written as a string, such as \"!main\" or \"app.main\"", .{file}),
            };
        } else return diag.fail(heap.gpa, "error: {s}: unknown setting :{s} (the settings are :ext and :main)", .{ file, key });
    }
    return settings;
}

/// The project root and its settings: `root` if given, else the nearest
/// directory from `start` upward that holds two.ton, else `start`.
pub fn locate(allocator: Allocator, heap: *value.Heap, io: Io, root: ?[]const u8, start: []const u8, diag: *diagnostic.Diagnostic) !Located {
    if (root) |r| {
        const settings: Settings = if (exists(io, try path(allocator, r))) try read(allocator, heap, io, r, diag) else .{};
        return .{ .root = r, .settings = settings };
    }
    if (try find(allocator, io, start)) |dir| return .{ .root = dir, .settings = try read(allocator, heap, io, dir, diag) };
    return .{ .root = start, .settings = .{} };
}
