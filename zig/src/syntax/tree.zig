//! Unresolved syntax (§3, §5). A Document owns its nodes, source and literals.
const std = @import("std");
const value = @import("../value.zig");

pub const Name = struct {
    absolute: bool = false,
    // The module path is still slash-separated, as written in the source.
    path: []const u8 = "",
    name: []const u8,
    linked: bool = false,

    /// A compiled image can store a single string for the name and its key.
    pub fn withKey(key: []const u8, separator: usize) Name {
        return .{ .absolute = true, .path = key[0..separator], .name = key[separator + 1 ..], .linked = true };
    }

    pub fn tableKey(ref: Name) ?[]const u8 {
        if (!ref.linked) return null;
        // withKey retains both slices into the same immutable string.
        return ref.path.ptr[0 .. ref.path.len + 1 + ref.name.len];
    }
};

pub const Width = struct { signed: bool, bits: u62 };
pub const Operator = enum { cat, disj, max, min, mul, add };
pub const rep_max = "18446744073709551615";

pub const Pattern = union(enum) {
    number: value.Value,
    string: []const u21,
    bytes: value.Value,
    float: []const u8,
    float_type: []const u8,
    int_type: Width,
    symbol: Name,
    word_ref: Name, // Only in parsed comment operands.
    variable: []const u8,
    custom: struct { kind: Name, variable: []const u8 },
    set_ref: Name,
    nil,
    empty,
    list_item: *const Pattern,
    set_item: *const Pattern,
    entry: [2]*const Pattern,
    vector: []const *const Pattern,
    char: *const Pattern,
    in: *const Pattern,
    byte: *const Pattern,
    pack: struct { name: []const u8, pattern: *const Pattern },
    sized: [2]*const Pattern,
    language: *const Pattern,
    repeat: struct { pattern: *const Pattern, lo: *const Pattern, hi: *const Pattern },
    operation: struct { op: Operator, items: []const *const Pattern },
    int_width: struct { pattern: *const Pattern, width: Width },
    float_width: struct { pattern: *const Pattern, format: []const u8 },
};

pub const Control = union(enum) {
    get: *const Pattern,
    set: *const Pattern,
    die: *const Pattern,
    new: *const Pattern,
    exe: Name,
    comment: *const Pattern,
    group: *const Control,
    block: *const Control,
    all: *const Control,
    any: *const Control,
    one: *const Control,
    job: *const Control,
    sequence: []const *const Control,
    alternative: []const *const Control,
    soft_cut: []const *const Control,
};

pub const Rule = enum { new, set, get, end };
pub const Body = union(enum) { block: *const Control, inline_body: *const Control, native: []const u8 };
pub const Declaration = union(enum) {
    req: []const u8,
    comment: *const Pattern,
    set: struct { name: []const u8, pattern: *const Pattern },
    word: struct { name: []const u8, body: Body },
    kind: struct {
        name: []const u8,
        rules: [4]?*const Control,
        rule_docs: [4][]const *const Pattern,
        trailing_docs: []const *const Pattern,
    },
};

pub const Storage = struct {
    arena: std.heap.ArenaAllocator,
    heap: *value.Heap,
    literals: std.ArrayList(value.Value) = .empty,

    pub fn init(gpa: std.mem.Allocator, heap: *value.Heap) Storage {
        return .{ .arena = .init(gpa), .heap = heap };
    }

    pub fn deinit(self: *Storage) void {
        self.heap.releaseAll(self.literals.items);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn allocator(self: *Storage) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Takes ownership even when recording the literal fails.
    pub fn own(self: *Storage, literal: value.Value) !value.Value {
        errdefer self.heap.release(literal);
        try self.literals.append(self.allocator(), literal);
        return literal;
    }
};

pub const Site = struct {
    label: []const u8,
    offset: usize,
    line: usize,
    kind: enum { word, set, kind, rule, req },
    docs: []const *const Pattern,
};

pub const Document = struct {
    storage: Storage,
    declarations: []const Declaration,
    sites: []const Site = &.{},
    text: []const u8,

    pub fn deinit(self: *Document) void {
        self.storage.deinit();
    }
};

pub const Diagnostic = struct {
    line: usize = 1,
    message: []const u8 = "",
    // Set where OCaml reports an uncaught exception (exit status 2).
    fatal: bool = false,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        self.* = .{};
    }

    pub fn fail(self: *Diagnostic, allocator: std.mem.Allocator, line: usize, comptime fmt: []const u8, args: anytype) Error {
        self.message = std.fmt.allocPrint(allocator, fmt, args) catch return error.OutOfMemory;
        self.line = line;
        return error.InvalidSyntax;
    }
};

pub const Error = std.mem.Allocator.Error || error{InvalidSyntax};
