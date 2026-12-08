//! Shape lattice for the symbolic terms in effect inference (effects.ml).
//! Integers and nested shapes are immutable. The inference allocator owns
//! any limbs, slices, and shapes created here. Lattice operations borrow
//! their operands, which must live at least as long as their results.
const std = @import("std");
const syntax = @import("../syntax.zig");
const Allocator = std.mem.Allocator;
const Int = std.math.big.int.Const;
const Limb = std.math.big.Limb;

pub fn integer(comptime n: comptime_int) Int {
    const constant = struct {
        const limbs = blk: {
            var result: [std.math.big.int.calcTwosCompLimbCount(@typeInfo(@TypeOf(@as(std.math.IntFittingRange(n, n), n))).int.bits + 1)]Limb = undefined;
            const view = std.math.big.int.Mutable.init(&result, n);
            break :blk result[0..view.len].*;
        };
    };
    return .{ .limbs = &constant.limbs, .positive = n >= 0 };
}

fn le(a: Int, b: Int) bool {
    return a.order(b) != .gt;
}

fn min(a: Int, b: Int) Int {
    return if (le(a, b)) a else b;
}

fn max(a: Int, b: Int) Int {
    return if (le(a, b)) b else a;
}

pub const Range = struct {
    lo: Int,
    hi: Int,

    pub fn constant(comptime lo: comptime_int, comptime hi: comptime_int) Range {
        return .{ .lo = integer(lo), .hi = integer(hi) };
    }

    pub fn width(allocator: Allocator, w: syntax.Width) Allocator.Error!Range {
        const bits = w.bits - @intFromBool(w.signed);
        const limb_bits = @bitSizeOf(Limb);
        const hi_count = @max(1, (bits + limb_bits - 1) / limb_bits);
        const hi = try allocator.alloc(Limb, hi_count);
        @memset(hi, std.math.maxInt(Limb));
        if (bits == 0) {
            hi[0] = 0;
        } else if (bits % limb_bits != 0) {
            hi[hi.len - 1] = (@as(Limb, 1) << @intCast(bits % limb_bits)) - 1;
        }
        if (!w.signed) return .{ .lo = integer(0), .hi = .{ .limbs = hi, .positive = true } };

        const lo = try allocator.alloc(Limb, bits / limb_bits + 1);
        @memset(lo, 0);
        lo[lo.len - 1] = @as(Limb, 1) << @intCast(bits % limb_bits);
        return .{ .lo = .{ .limbs = lo, .positive = false }, .hi = .{ .limbs = hi, .positive = true } };
    }

    pub fn intersect(a: ?Range, b: ?Range) ?Range {
        const x = a orelse return null;
        const y = b orelse return null;
        const lo = max(x.lo, y.lo);
        const hi = min(x.hi, y.hi);
        return if (le(lo, hi)) .{ .lo = lo, .hi = hi } else null;
    }

    pub fn hull(a: ?Range, b: ?Range) ?Range {
        const x = a orelse return b;
        const y = b orelse return a;
        return .{ .lo = min(x.lo, y.lo), .hi = max(x.hi, y.hi) };
    }

    fn subset(a: ?Range, b: ?Range) bool {
        const x = a orelse return true;
        const y = b orelse return false;
        return le(y.lo, x.lo) and le(x.hi, y.hi);
    }

    fn eql(a: Range, b: Range) bool {
        return a.lo.order(b.lo) == .eq and a.hi.order(b.hi) == .eq;
    }
};

const Names = []const []const u8;
const Symbols = union(enum) { none, finite: Names, any };
pub const Kind = enum { string, list, set, entry, handle, vector, float, bytes };
pub const Kinds = std.EnumSet(Kind);
const all_chars = Range.constant(0, 0x10ffff);
pub const full = Range.constant(-(@as(comptime_int, 1) << 63), (@as(comptime_int, 1) << 64) - 1);
pub const any_num: Shape = .{ .num = full };
pub const code_point: Shape = .{ .num = all_chars };
pub const top: Shape = .{ .num = full, .kinds = Kinds.full, .sym = .any };

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn contains(names: Names, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn subset(a: Names, b: Names) bool {
    for (a) |name| {
        if (!contains(b, name)) return false;
    }
    return true;
}

fn unionNames(allocator: Allocator, a: Names, b: Names) Allocator.Error!Names {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(allocator, a);
    for (b) |name| {
        if (!contains(a, name)) try names.append(allocator, name);
    }
    std.mem.sort([]const u8, names.items, {}, less);
    return names.items;
}

fn intersectNames(allocator: Allocator, a: Names, b: Names) Allocator.Error!Names {
    var names: std.ArrayList([]const u8) = .empty;
    for (a) |name| {
        if (contains(b, name)) try names.append(allocator, name);
    }
    return names.items;
}

fn meetSymbols(allocator: Allocator, a: Symbols, b: Symbols) Allocator.Error!Symbols {
    return switch (a) {
        .none => .none,
        .any => b,
        .finite => |x| switch (b) {
            .none => .none,
            .any => a,
            .finite => |y| blk: {
                const names = try intersectNames(allocator, x, y);
                break :blk if (names.len == 0) .none else .{ .finite = names };
            },
        },
    };
}

fn joinSymbols(allocator: Allocator, a: Symbols, b: Symbols) Allocator.Error!Symbols {
    return switch (a) {
        .none => b,
        .any => .any,
        .finite => |x| switch (b) {
            .none => a,
            .any => .any,
            .finite => |y| blk: {
                const names = try unionNames(allocator, x, y);
                break :blk if (names.len > 8) .any else .{ .finite = names };
            },
        },
    };
}

pub const Shape = struct {
    num: ?Range = null,
    kinds: Kinds = Kinds.empty,
    sym: Symbols = .none,
    members: Names = &.{},
    // A null alphabet means the string is empty.
    chars: ?Range = all_chars,
    // A null element shape means list elements are unrestricted.
    elem: ?*const Shape = null,

    pub fn only(kind: Kind) Shape {
        return .{ .kinds = Kinds.initOne(kind) };
    }

    pub fn isEmpty(s: Shape) bool {
        return s.num == null and s.kinds.count() == 0 and s.sym == .none;
    }

    pub fn store(s: Shape, allocator: Allocator) Allocator.Error!*const Shape {
        const result = try allocator.create(Shape);
        result.* = s;
        return result;
    }

    pub fn cap(s: Shape, allocator: Allocator, depth: usize) Allocator.Error!Shape {
        var result = s;
        result.elem = if (depth == 3) null else if (s.elem) |e|
            try (try e.cap(allocator, depth + 1)).store(allocator)
        else
            null;
        return result;
    }

    pub fn meet(a: Shape, b: Shape, allocator: Allocator) Allocator.Error!Shape {
        return .{
            .num = Range.intersect(a.num, b.num),
            .kinds = a.kinds.intersectWith(b.kinds),
            .sym = try meetSymbols(allocator, a.sym, b.sym),
            .members = try unionNames(allocator, a.members, b.members),
            .chars = Range.intersect(a.chars, b.chars),
            .elem = if (a.elem) |x| (if (b.elem) |y|
                try (try x.meet(y.*, allocator)).store(allocator)
            else
                x) else b.elem,
        };
    }

    pub fn join(a: Shape, b: Shape, allocator: Allocator) Allocator.Error!Shape {
        return .{
            .num = Range.hull(a.num, b.num),
            .kinds = a.kinds.unionWith(b.kinds),
            .sym = try joinSymbols(allocator, a.sym, b.sym),
            .members = try intersectNames(allocator, a.members, b.members),
            .chars = if (!a.kinds.contains(.string)) b.chars else if (!b.kinds.contains(.string)) a.chars else Range.hull(a.chars, b.chars),
            .elem = if (!a.kinds.contains(.list)) b.elem else if (!b.kinds.contains(.list)) a.elem else if (a.elem) |x|
                (if (b.elem) |y| try (try x.join(y.*, allocator)).store(allocator) else null)
            else
                null,
        };
    }

    pub fn widen(a: Shape, b: Shape, allocator: Allocator) Allocator.Error!Shape {
        var result = try (try a.join(b, allocator)).cap(allocator, 0);
        const x = a.num orelse return result;
        const y = b.num orelse return result;
        if (x.eql(y)) return result;
        const ladder = [_]Range{
            Range.constant(0, 1),
            Range.constant(0, 255),
            Range.constant(0, 0x1fffff),
            Range.constant(0, 0xffffffff),
            Range.constant(0, 0xffffffffffffffff),
            Range.constant(-128, 127),
            Range.constant(-0x80000000, 0x7fffffff),
            Range.constant(-0x8000000000000000, 0x7fffffffffffffff),
            full,
        };
        for (ladder) |r| {
            if (Range.subset(result.num, r)) {
                result.num = r;
                break;
            }
        }
        return result;
    }

    pub fn isSubset(a: Shape, b: Shape) bool {
        if (!Range.subset(a.num, b.num) or !a.kinds.subsetOf(b.kinds)) return false;
        if (a.kinds.contains(.string) and !Range.subset(a.chars, b.chars)) return false;
        if (a.kinds.contains(.list)) {
            if (b.elem) |y| {
                const x = a.elem orelse return false;
                if (!x.isSubset(y.*)) return false;
            }
        }
        if (!subset(b.members, a.members)) return false;
        return switch (a.sym) {
            .none => true,
            .any => b.sym == .any,
            .finite => |x| switch (b.sym) {
                .none => false,
                .any => true,
                .finite => |y| subset(x, y),
            },
        };
    }
};

test "effect shape meet, join, and threshold widening" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const byte: Shape = .{ .num = Range.constant(0, 255) };
    const ascii: Shape = .{ .num = Range.constant(0, 127) };
    const string = Shape.only(.string);
    try std.testing.expect((try byte.meet(string, allocator)).isEmpty());
    try std.testing.expect(ascii.isSubset(byte));
    try std.testing.expect(!(byte.isSubset(ascii)));
    const both = try byte.join(string, allocator);
    try std.testing.expect(byte.isSubset(both) and string.isSubset(both));
    try std.testing.expect(Range.eql((try ascii.widen(byte, allocator)).num.?, byte.num.?));
    try std.testing.expect(Range.eql((try byte.meet(ascii, allocator)).num.?, ascii.num.?));

    const narrow_list: Shape = .{ .kinds = Kinds.initOne(.list), .elem = &ascii };
    const byte_list: Shape = .{ .kinds = Kinds.initOne(.list), .elem = &byte };
    try std.testing.expect(narrow_list.isSubset(byte_list));
    try std.testing.expect((try narrow_list.join(byte_list, allocator)).isSubset(byte_list));

    const known: Shape = .{ .members = &.{"m^known"}, .sym = .{ .finite = &.{ "m:a", "m:b" } } };
    const possible: Shape = .{ .sym = .{ .finite = &.{ "m:b", "m:c" } } };
    const common = try known.meet(possible, allocator);
    try std.testing.expectEqualStrings("m:b", common.sym.finite[0]);
    try std.testing.expect(common.isSubset(known) and common.isSubset(possible));
    try std.testing.expectEqual(@as(usize, 0), (try known.join(possible, allocator)).members.len);
}

test "effect ranges preserve integer widths beyond the default range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expect(Range.eql(try Range.width(allocator, .{ .signed = true, .bits = 1 }), Range.constant(-1, 0)));
    try std.testing.expect(Range.eql(try Range.width(allocator, .{ .signed = false, .bits = 64 }), Range.constant(0, 0xffffffffffffffff)));
    try std.testing.expect(Range.eql(
        try Range.width(allocator, .{ .signed = true, .bits = 192 }),
        Range.constant(-(@as(comptime_int, 1) << 191), (@as(comptime_int, 1) << 191) - 1),
    ));
}
