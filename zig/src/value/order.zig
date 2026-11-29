//! The canonical order of objects (doc/two.md §2): kinds first, by Tag,
//! then within a kind. Sets are sorted by it, and printing follows it, so
//! it must agree with the OCaml interpreter's exactly.

const std = @import("std");
const big = std.math.big;
const Order = std.math.Order;

const heap_ = @import("heap.zig");
const Heap = heap_.Heap;
const Value = @import("word.zig").Value;

pub fn compare(heap: *const Heap, a: Value, b: Value) Order {
    if (a.bits == b.bits) return .eq;
    const ta = heap.tag(a);
    const tb = heap.tag(b);
    if (ta != tb) return std.math.order(@intFromEnum(ta), @intFromEnum(tb));
    return switch (ta) {
        .int => compareInt(heap, a, b),
        .sym => std.mem.order(u8, heap.symName(a), heap.symName(b)),
        .str => std.mem.order(u21, heap.strItems(a), heap.strItems(b)),
        .bytes => std.mem.order(u8, heap.bytesItems(a), heap.bytesItems(b)),
        .list => compareSlices(heap, heap.listItems(a), heap.listItems(b)),
        .vec, .set => compareSlices(heap, heap.arrayItems(a), heap.arrayItems(b)),
        .entry => switch (compare(heap, heap.entryKey(a), heap.entryKey(b))) {
            .eq => compare(heap, heap.entryVal(a), heap.entryVal(b)),
            else => |o| o,
        },
        .float => std.math.order(floatKey(heap.floatValue(a)), floatKey(heap.floatValue(b))),
        .handle => std.math.order(heap.handleBlock(a).id, heap.handleBlock(b).id),
        .job => std.math.order(a.jobId(), b.jobId()),
    };
}

pub fn equal(heap: *const Heap, a: Value, b: Value) bool {
    return compare(heap, a, b) == .eq;
}

fn compareInt(heap: *const Heap, a: Value, b: Value) Order {
    if (a.isSmall() and b.isSmall()) return std.math.order(a.smallValue(), b.smallValue());
    var ba: [big.int.calcTwosCompLimbCount(64)]big.Limb = undefined;
    var bb: [big.int.calcTwosCompLimbCount(64)]big.Limb = undefined;
    return heap.intView(a, &ba).order(heap.intView(b, &bb));
}

/// Element by element; a list that runs out first is smaller.
fn compareSlices(heap: *const Heap, xs: []const Value, ys: []const Value) Order {
    for (xs[0..@min(xs.len, ys.len)], ys[0..@min(xs.len, ys.len)]) |x, y| {
        const o = compare(heap, x, y);
        if (o != .eq) return o;
    }
    return std.math.order(xs.len, ys.len);
}

/// totalOrder (IEEE 754): -inf < … < -0 < +0 < … < +inf < NaN, as a
/// signed integer.
fn floatKey(x: f64) i64 {
    const b: i64 = @bitCast(x);
    return if (b < 0) b ^ std.math.maxInt(i64) else b;
}

const testing = std.testing;

test "kinds come in their order, and within a kind by value" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const xs = [_]Value{
        try heap.int(-5),          try heap.sym("o:a"),
        try heap.strUtf8("s"),     try heap.list(&.{}),
        try heap.entry(try heap.int(1), try heap.int(2)),
        try heap.set(&.{}),        try heap.float(1.5),
        try heap.bytes("\x00"),    Value.job(0),
    };
    defer for (xs) |x| heap.release(x);
    for (xs[0 .. xs.len - 1], xs[1..]) |a, b| try testing.expectEqual(Order.lt, compare(&heap, a, b));
}

test "floats follow totalOrder" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const fs = [_]f64{ -std.math.inf(f64), -1.0, -0.0, 0.0, 1e-300, 1.0, std.math.inf(f64), std.math.nan(f64) };
    var vs: [fs.len]Value = undefined;
    for (fs, 0..) |f, i| vs[i] = try heap.float(f);
    defer for (vs) |v| heap.release(v);
    for (vs[0 .. vs.len - 1], vs[1..]) |a, b| try testing.expectEqual(Order.lt, compare(&heap, a, b));
}

test "big and small integers compare as numbers" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const a = try heap.int(std.math.minInt(i64));
    const b = try heap.int(-1);
    const c = try heap.int(std.math.maxInt(i64));
    defer for ([_]Value{ a, c }) |v| heap.release(v);
    try testing.expectEqual(Order.lt, compare(&heap, a, b));
    try testing.expectEqual(Order.lt, compare(&heap, b, c));
    try testing.expectEqual(Order.gt, compare(&heap, c, a));
}
