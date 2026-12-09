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
    if (ta != tb) return std.math.order(@backingInt(ta), @backingInt(tb));
    return switch (ta) {
        .int => compareInt(heap, a, b),
        .sym => std.mem.order(u8, heap.symName(a), heap.symName(b)),
        .str => std.mem.order(u21, heap.strItems(a), heap.strItems(b)),
        .bytes => std.mem.order(u8, heap.bytesItems(a), heap.bytesItems(b)),
        .list => compareSlices(heap, heap.listItems(a), heap.listItems(b)),
        .set => compareSets(heap, a, b),
        .vec => compareSlices(heap, heap.arrayItems(a), heap.arrayItems(b)),
        .entry => switch (compare(heap, heap.entryKey(a), heap.entryKey(b))) {
            .eq => compare(heap, heap.entryVal(a), heap.entryVal(b)),
            else => |o| o,
        },
        .float => std.math.order(@import("fl.zig").key(heap.floatValue(a)), @import("fl.zig").key(heap.floatValue(b))),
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

fn setRank(kind: heap_.Kind) u8 {
    return switch (kind) {
        .set => 0,
        .range => 1,
        .chars => 2,
        .named => 3,
        .union_set => 4,
        .language => 5,
        .floats => 6,
        else => unreachable,
    };
}

fn compareSets(heap: *const Heap, a: Value, b: Value) Order {
    const ka = a.header().kind;
    const kb = b.header().kind;
    if (ka != kb) return std.math.order(setRank(ka), setRank(kb));
    return switch (ka) {
        .set, .union_set => compareSlices(heap, heap.arrayItems(a), heap.arrayItems(b)),
        .range => blk: {
            const x = heap.rangeView(a);
            const y = heap.rangeView(b);
            const lo = compareInt(heap, x.lo, y.lo);
            if (lo != .eq) break :blk lo;
            const hi = compareInt(heap, x.hi, y.hi);
            if (hi != .eq) break :blk hi;
            break :blk compareSlices(heap, x.excluded, y.excluded);
        },
        .chars => blk: {
            const xs = heap.charIntervals(a);
            const ys = heap.charIntervals(b);
            // OCaml's structural comparison of arrays compares length first.
            if (xs.len != ys.len) break :blk std.math.order(xs.len, ys.len);
            for (xs, ys) |x, y| {
                if (x.lo != y.lo) break :blk std.math.order(x.lo, y.lo);
                if (x.hi != y.hi) break :blk std.math.order(x.hi, y.hi);
            }
            break :blk .eq;
        },
        .named => std.mem.order(u8, heap.namedName(a), heap.namedName(b)),
        .floats => blk: {
            const x = heap.floatView(a);
            const y = heap.floatView(b);
            const format = std.mem.order(u8, @tagName(x.format), @tagName(y.format));
            if (format != .eq) break :blk format;
            break :blk compareSlices(heap, x.excluded, y.excluded);
        },
        .language => blk: {
            const x = heap.languageView(a);
            const y = heap.languageView(b);
            if (x.kind != y.kind) break :blk std.math.order(@backingInt(x.kind), @backingInt(y.kind));
            const rx = compareRx(heap, x.rx, y.rx);
            if (rx != .eq) break :blk rx;
            break :blk compareSlices(heap, x.excluded, y.excluded);
        },
        else => unreachable,
    };
}

pub fn compareRx(heap: *const Heap, a: heap_.Rx, b: heap_.Rx) Order {
    if (a.value.bits == b.value.bits) return .eq;
    const x = a.data().node;
    const y = b.data().node;
    const xt = @backingInt(std.meta.activeTag(x));
    const yt = @backingInt(std.meta.activeTag(y));
    if (xt != yt) return std.math.order(xt, yt);
    return switch (x) {
        .none, .eps => .eq,
        .atom => |s| compare(heap, s, y.atom),
        .in => |r| compareRx(heap, r.rx, y.in.rx),
        inline .cat, .alt => |rs, tag| blk: {
            const ys = if (tag == .cat) y.cat else y.alt;
            const left = compareRx(heap, rs[0], ys[0]);
            break :blk if (left == .eq) compareRx(heap, rs[1], ys[1]) else left;
        },
        .rep => |r| blk: {
            const inner = compareRx(heap, r.rx, y.rep.rx);
            if (inner != .eq) break :blk inner;
            const lo = compareInt(heap, r.lo, y.rep.lo);
            break :blk if (lo == .eq) compareInt(heap, r.hi, y.rep.hi) else lo;
        },
    };
}

const testing = std.testing;

test "kinds come in their order, and within a kind by value" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const xs = [_]Value{
        try heap.int(-5),                                 try heap.sym("o:a"),
        try heap.strUtf8("s"),                            try heap.list(&.{}),
        try heap.entry(try heap.int(1), try heap.int(2)), try heap.set(&.{}),
        try heap.float(1.5),                              try heap.bytes("\x00"),
        Value.job(0),
    };
    defer for (xs) |x| heap.release(x);
    for (xs[0 .. xs.len - 1], xs[1..]) |a, b| try testing.expectEqual(Order.lt, compare(&heap, a, b));
}

test "floats follow totalOrder" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const fs = [_]f64{ -std.math.inf(f64), -1.0, -0.0, 0.0, 1e-300, 1.0, std.math.inf(f64), std.math.nan(f64) };
    var vs: [fs.len]Value = undefined;
    for (fs, 0..) |f, i| vs[i] = try heap.float(f);
    defer for (vs) |v| heap.release(v);
    for (vs[0 .. vs.len - 1], vs[1..]) |a, b| try testing.expectEqual(Order.lt, compare(&heap, a, b));
}

test "big and small integers compare as numbers" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const a = try heap.int(std.math.minInt(i64));
    const b = try heap.int(-1);
    const c = try heap.int(std.math.maxInt(i64));
    defer for ([_]Value{ a, c }) |v| heap.release(v);
    try testing.expectEqual(Order.lt, compare(&heap, a, b));
    try testing.expectEqual(Order.lt, compare(&heap, b, c));
    try testing.expectEqual(Order.gt, compare(&heap, c, a));
}
