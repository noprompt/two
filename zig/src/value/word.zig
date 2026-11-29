//! A value is one machine word (doc/two.md §12.2).
//!
//!   ...xxx1   a small integer: the other 63 bits, signed
//!   ...x010   a symbol: an index into the heap's table of names
//!   ...x100   a job handle: the job's number
//!   ...x000   a pointer to a block on the heap (never 0)
//!   0         no value: what a constructor gives when it cannot make one
//!
//! Small integers, symbols and job handles cost nothing to copy or drop.

const std = @import("std");
const Header = @import("heap.zig").Header;

pub const Value = extern struct {
    bits: u64,

    pub const none: Value = .{ .bits = 0 };

    pub const small_min: i64 = -(1 << 62);
    pub const small_max: i64 = (1 << 62) - 1;

    const tag_mask: u64 = 0b111;
    const tag_sym: u64 = 0b010;
    const tag_job: u64 = 0b100;

    pub fn isNone(v: Value) bool {
        return v.bits == 0;
    }

    pub fn fitsSmall(n: i64) bool {
        return n >= small_min and n <= small_max;
    }

    pub fn small(n: i64) Value {
        std.debug.assert(fitsSmall(n));
        return .{ .bits = (@as(u64, @bitCast(n)) << 1) | 1 };
    }

    pub fn isSmall(v: Value) bool {
        return v.bits & 1 == 1;
    }

    pub fn smallValue(v: Value) i64 {
        return @as(i64, @bitCast(v.bits)) >> 1;
    }

    pub fn symbol(id: u32) Value {
        return .{ .bits = (@as(u64, id) << 3) | tag_sym };
    }

    pub fn isSymbol(v: Value) bool {
        return v.bits & tag_mask == tag_sym;
    }

    pub fn symbolId(v: Value) u32 {
        return @intCast(v.bits >> 3);
    }

    pub fn job(id: u32) Value {
        return .{ .bits = (@as(u64, id) << 3) | tag_job };
    }

    pub fn isJob(v: Value) bool {
        return v.bits & tag_mask == tag_job;
    }

    pub fn jobId(v: Value) u32 {
        return @intCast(v.bits >> 3);
    }

    pub fn isPointer(v: Value) bool {
        return v.bits != 0 and v.bits & tag_mask == 0;
    }

    pub fn header(v: Value) *Header {
        std.debug.assert(v.isPointer());
        return @ptrFromInt(v.bits);
    }

    pub fn fromHeader(h: *Header) Value {
        return .{ .bits = @intFromPtr(h) };
    }
};

/// The kinds of object a program can tell apart (doc/two.md §2), in the
/// order the canonical order puts them: every number before every symbol,
/// and so on. The numbers are the ranks the OCaml interpreter uses.
pub const Tag = enum(u8) {
    int = 0,
    sym = 1,
    str = 2,
    list = 3,
    entry = 4,
    set = 5,
    handle = 6,
    vec = 7,
    float = 8,
    bytes = 9,
    job = 10,
};

test "small integers keep their sign" {
    for ([_]i64{ 0, 1, -1, Value.small_min, Value.small_max, 12345, -98765 }) |n| {
        const v = Value.small(n);
        try std.testing.expect(v.isSmall());
        try std.testing.expect(!v.isPointer());
        try std.testing.expectEqual(n, v.smallValue());
    }
    try std.testing.expect(!Value.fitsSmall(Value.small_max + 1));
}

test "the tags do not collide" {
    const s = Value.symbol(7);
    const j = Value.job(7);
    try std.testing.expect(s.isSymbol() and !s.isJob() and !s.isSmall() and !s.isPointer());
    try std.testing.expect(j.isJob() and !j.isSymbol() and !j.isSmall() and !j.isPointer());
    try std.testing.expectEqual(@as(u32, 7), s.symbolId());
    try std.testing.expect(!Value.none.isPointer());
}
