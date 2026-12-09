//! Described sets and their normal forms (interp/src/obj.ml).
const std = @import("std");
const blocks = @import("heap.zig");
const Heap = blocks.Heap;
const Error = blocks.Error;
const Interval = blocks.Interval;
const Value = @import("word.zig").Value;
const integer = @import("integer.zig");
const fl = @import("fl.zig");
const order = @import("order.zig");

const small_limit = 4096;

fn contains(heap: *const Heap, xs: []const Value, v: Value) bool {
    for (xs) |x| if (order.equal(heap, x, v)) return true;
    return false;
}

fn less(heap: *Heap, a: Value, b: Value) bool {
    return order.compare(heap, a, b) == .lt;
}

/// Takes both bounds and all exclusions.
pub fn range(heap: *Heap, first: Value, last: Value, excluded: []const Value) Error!Value {
    defer heap.release(first);
    defer heap.release(last);
    var lo = heap.retain(first);
    var hi = heap.retain(last);
    defer heap.release(lo);
    defer heap.release(hi);
    defer heap.releaseAll(excluded);
    while (order.compare(heap, lo, hi) != .gt and contains(heap, excluded, lo)) {
        const next = try integer.calculate(heap, .add, lo, Value.small(1));
        heap.release(lo);
        lo = next;
    }
    while (order.compare(heap, lo, hi) != .gt and contains(heap, excluded, hi)) {
        const prev = try integer.calculate(heap, .sub, hi, Value.small(1));
        heap.release(hi);
        hi = prev;
    }
    if (order.compare(heap, lo, hi) == .gt) return heap.set(&.{});

    const cuts = try heap.gpa.dupe(Value, excluded);
    defer heap.gpa.free(cuts);
    var n: usize = 0;
    for (excluded) |x| {
        // Endpoint exclusions are removed by the oracle before it counts.
        if (order.compare(heap, x, first) != .lt and order.compare(heap, x, lo) == .lt) continue;
        if (order.compare(heap, x, last) != .gt and order.compare(heap, x, hi) == .gt) continue;
        cuts[n] = x;
        n += 1;
    }
    const span = try integer.calculate(heap, .sub, hi, lo);
    defer heap.release(span);
    var buf: integer.Buffer = undefined;
    if (heap.intView(span, &buf).orderAgainstScalar(n +| (small_limit - 1)) != .gt) {
        var xs: std.ArrayList(Value) = .empty;
        defer xs.deinit(heap.gpa);
        errdefer heap.releaseAll(xs.items);
        var x = heap.retain(lo);
        defer heap.release(x);
        while (true) {
            if (!contains(heap, cuts[0..n], x)) {
                try xs.append(heap.gpa, x);
                _ = heap.retain(x);
            }
            if (order.equal(heap, x, hi)) break;
            const next = try integer.calculate(heap, .add, x, Value.small(1));
            heap.release(x);
            x = next;
        }
        const values = xs.items;
        xs.items.len = 0;
        return heap.set(values);
    }

    std.mem.sort(Value, cuts[0..n], heap, less);
    var unique: usize = 0;
    for (cuts[0..n]) |x| {
        if (unique > 0 and order.equal(heap, cuts[unique - 1], x)) continue;
        cuts[unique] = heap.retain(x);
        unique += 1;
    }
    return heap.storeRange(heap.retain(lo), heap.retain(hi), cuts[0..unique]);
}

fn intervalLess(_: void, a: Interval, b: Interval) bool {
    return a.lo < b.lo or (a.lo == b.lo and a.hi < b.hi);
}

pub fn charSize(intervals: []const Interval) usize {
    var size: usize = 0;
    for (intervals) |i| size += @as(usize, i.hi) - i.lo + 1;
    return size;
}

pub fn charMem(intervals: []const Interval, c: u21) bool {
    var lo: usize = 0;
    var hi = intervals.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const i = intervals[mid];
        if (c < i.lo) hi = mid else if (c > i.hi) lo = mid + 1 else return true;
    }
    return false;
}

pub fn chars(heap: *Heap, input: []const Interval) Error!Value {
    var ivs: std.ArrayList(Interval) = .empty;
    defer ivs.deinit(heap.gpa);
    for (input) |i| {
        if (i.lo <= @min(i.hi, 0xd7ff))
            try ivs.append(heap.gpa, .{ .lo = i.lo, .hi = @min(i.hi, 0xd7ff) });
        if (@max(i.lo, 0xe000) <= @min(i.hi, 0x10ffff))
            try ivs.append(heap.gpa, .{ .lo = @max(i.lo, 0xe000), .hi = @min(i.hi, 0x10ffff) });
    }
    std.mem.sort(Interval, ivs.items, {}, intervalLess);
    var n: usize = 0;
    for (ivs.items) |i| {
        if (n > 0 and i.lo <= ivs.items[n - 1].hi + 1) {
            ivs.items[n - 1].hi = @max(i.hi, ivs.items[n - 1].hi);
        } else {
            ivs.items[n] = i;
            n += 1;
        }
    }
    const merged = ivs.items[0..n];
    const size = charSize(merged);
    if (size > small_limit) return heap.storeChars(merged);

    const xs = try heap.gpa.alloc(Value, size);
    defer heap.gpa.free(xs);
    n = 0;
    errdefer heap.releaseAll(xs[0..n]);
    for (merged) |i| {
        for (i.lo..@as(usize, i.hi) + 1) |cp| {
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(cp), &utf8) catch unreachable;
            xs[n] = try heap.strUtf8(utf8[0..len]);
            n += 1;
        }
    }
    n = 0;
    return heap.set(xs);
}

pub fn builtinChars(heap: *Heap, name: []const u8) Error!?Value {
    return if (builtinCharIntervals(name)) |intervals| try chars(heap, intervals) else null;
}

pub fn builtinCharIntervals(name: []const u8) ?[]const Interval {
    for (@import("characters.zig").builtins) |b| {
        if (std.mem.eql(u8, name, b.name)) return b.intervals;
    }
    return null;
}

pub fn floatSet(heap: *Heap, fmt: fl.Format) Error!Value {
    if (fmt != .f8 and fmt != .f8e5m2) return heap.storeFloats(fmt, &.{});
    var xs: [256]Value = undefined;
    var n: usize = 0;
    errdefer heap.releaseAll(xs[0..n]);
    const top = fl.top(fmt);
    var i = -1 - top;
    if (fmt.hasInf()) {
        xs[n] = try heap.float(-std.math.inf(f64));
        n += 1;
    }
    while (i <= top) : (i += 1) {
        xs[n] = try heap.float(fl.atIndex(fmt, i));
        n += 1;
    }
    if (fmt.hasInf()) {
        xs[n] = try heap.float(std.math.inf(f64));
        n += 1;
    }
    xs[n] = try heap.float(fl.nan);
    const values = xs[0 .. n + 1];
    n = 0;
    return heap.set(values);
}

pub fn smallFloatFormat(heap: *const Heap, xs: []const Value) ?fl.Format {
    if (xs.len <= 200 or heap.tag(xs[0]) != .float) return null;
    for ([_]fl.Format{ .f8, .f8e5m2 }) |fmt| {
        const lo = fl.domainLo(fmt);
        if (xs.len != floatSize(fmt, 0)) continue;
        for (xs, 0..) |x, i| {
            if (heap.tag(x) != .float) break;
            const expected = fl.domainValue(fmt, lo + @as(i64, @intCast(i)));
            if (fl.key(heap.floatValue(x)) != fl.key(expected)) break;
        } else return fmt;
    }
    return null;
}

pub fn floatSize(fmt: fl.Format, excluded: usize) i128 {
    return @as(i128, fl.domainHi(fmt)) - fl.domainLo(fmt) + 1 - excluded;
}

pub fn floatRemainder(heap: *Heap, fmt: fl.Format, excluded: []const Value) Error!Value {
    if (excluded.len == 0) return floatSet(heap, fmt);
    if (floatSize(fmt, excluded.len) == 0) {
        heap.releaseAll(excluded);
        return heap.set(&.{});
    }
    return heap.storeFloats(fmt, excluded);
}

pub fn floatRank(heap: *const Heap, set: *const blocks.Floats, x: Value) ?i128 {
    if (heap.tag(x) != .float) return null;
    const v = heap.floatValue(x);
    if (!fl.representable(set.format, v)) return null;
    var rank = @as(i128, fl.domainIndex(set.format, v)) - fl.domainLo(set.format);
    for (set.excluded) |e| switch (order.compare(heap, e, x)) {
        .lt => rank -= 1,
        .eq => return null,
        .gt => break,
    };
    return rank;
}

pub fn floatUnrank(heap: *Heap, set: *const blocks.Floats, rank: i128) error{OutOfMemory}!Value {
    var i = fl.domainLo(set.format) + rank;
    for (set.excluded) |e| {
        if (fl.domainIndex(set.format, heap.floatValue(e)) > i) break;
        i += 1;
    }
    return heap.float(fl.domainValue(set.format, @intCast(i)));
}

pub fn codeOf(heap: *const Heap, v: Value) ?u21 {
    if (heap.tag(v) != .str) return null;
    const cps = heap.strItems(v);
    return if (cps.len == 1) cps[0] else null;
}

fn retainAll(heap: *Heap, values: []const Value) []const Value {
    for (values) |v| _ = heap.retain(v);
    return values;
}

pub fn unionOf(heap: *Heap, a: Value, b: Value) Error!Value {
    defer heap.release(a);
    defer heap.release(b);
    const ak = a.header().kind;
    const bk = b.header().kind;
    if (ak == .set and bk == .set) {
        const xs = try std.mem.concat(heap.gpa, Value, &.{ heap.arrayItems(a), heap.arrayItems(b) });
        defer heap.gpa.free(xs);
        return heap.set(retainAll(heap, xs));
    }
    if ((ak == .range and bk == .set) or (ak == .set and bk == .range)) {
        const r = heap.rangeView(if (ak == .range) a else b);
        const xs = heap.arrayItems(if (ak == .set) a else b);
        for (xs) |x| {
            if (heap.tag(x) != .int or less(heap, x, r.lo) or less(heap, r.hi, x))
                return heap.unionParts(&.{ heap.retain(a), heap.retain(b) });
        }
        return rangeUnion(heap, r, xs, false);
    }
    if (ak == .range and bk == .range) {
        const x = heap.rangeView(a);
        const y = heap.rangeView(b);
        if (order.equal(heap, x.lo, y.lo) and order.equal(heap, x.hi, y.hi))
            return rangeUnion(heap, x, y.excluded, true);
    }
    if ((ak == .floats and bk == .set) or (ak == .set and bk == .floats)) {
        const f = heap.floatView(if (ak == .floats) a else b);
        const xs = heap.arrayItems(if (ak == .set) a else b);
        for (xs) |x| {
            if (heap.tag(x) != .float or !fl.representable(f.format, heap.floatValue(x)))
                return heap.unionParts(&.{ heap.retain(a), heap.retain(b) });
        }
        return floatUnion(heap, f, xs, false);
    }
    if (ak == .floats and bk == .floats) {
        const x = heap.floatView(a);
        const y = heap.floatView(b);
        if (x.format == y.format) return floatUnion(heap, x, y.excluded, true);
    }
    if ((ak == .chars and bk == .set) or (ak == .set and bk == .chars) or (ak == .chars and bk == .chars)) {
        const ivs = heap.charIntervals(if (ak == .chars) a else b);
        const other = if (ak == .chars) b else a;
        if (other.header().kind == .chars) {
            const both = try std.mem.concat(heap.gpa, Interval, &.{ ivs, heap.charIntervals(other) });
            defer heap.gpa.free(both);
            return chars(heap, both);
        }
        const xs = heap.arrayItems(other);
        const both = try heap.gpa.alloc(Interval, ivs.len + xs.len);
        defer heap.gpa.free(both);
        @memcpy(both[0..ivs.len], ivs);
        for (xs, both[ivs.len..]) |x, *i| {
            const cp = codeOf(heap, x) orelse return heap.unionParts(&.{ heap.retain(a), heap.retain(b) });
            i.* = .{ .lo = cp, .hi = cp };
        }
        return chars(heap, both);
    }
    if ((ak == .language and bk == .set) or (ak == .set and bk == .language)) {
        const l = heap.languageView(if (ak == .language) a else b);
        const xs = heap.arrayItems(if (ak == .set) a else b);
        for (xs) |x| {
            if (!try languageMatches(heap, l, x)) return heap.unionParts(&.{ heap.retain(a), heap.retain(b) });
        }
        return languageUnion(heap, l, xs, false);
    }
    if (ak == .language and bk == .language) {
        const x = heap.languageView(a);
        const y = heap.languageView(b);
        if (x.kind == y.kind and order.compareRx(heap, x.rx, y.rx) == .eq)
            return languageUnion(heap, x, y.excluded, true);
    }
    const xs: []const Value = if (ak == .union_set) heap.arrayItems(a) else &.{a};
    const ys: []const Value = if (bk == .union_set) heap.arrayItems(b) else &.{b};
    const all = try std.mem.concat(heap.gpa, Value, &.{ xs, ys });
    defer heap.gpa.free(all);
    return heap.unionParts(retainAll(heap, all));
}

fn rangeUnion(heap: *Heap, r: *const blocks.Range, xs: []const Value, intersection: bool) Error!Value {
    const cuts = try selectCuts(heap, r.excluded, xs, intersection);
    defer heap.gpa.free(cuts);
    return range(heap, heap.retain(r.lo), heap.retain(r.hi), retainAll(heap, cuts));
}

fn floatUnion(heap: *Heap, f: *const blocks.Floats, xs: []const Value, intersection: bool) Error!Value {
    const cuts = try selectCuts(heap, f.excluded, xs, intersection);
    defer heap.gpa.free(cuts);
    return floatRemainder(heap, f.format, retainAll(heap, cuts));
}

fn languageUnion(heap: *Heap, l: *const blocks.Language, xs: []const Value, intersection: bool) Error!Value {
    const cuts = try selectCuts(heap, l.excluded, xs, intersection);
    defer heap.gpa.free(cuts);
    return heap.language(l.kind, retainRx(heap, l.rx), retainAll(heap, cuts), if (l.name) |n| heap.symName(n) else null);
}

fn selectCuts(heap: *Heap, cuts: []const Value, xs: []const Value, intersection: bool) Error![]Value {
    var result: std.ArrayList(Value) = .empty;
    defer result.deinit(heap.gpa);
    for (cuts) |x| if (contains(heap, xs, x) == intersection) try result.append(heap.gpa, x);
    return result.toOwnedSlice(heap.gpa);
}

const Rx = blocks.Rx;
pub fn retainRx(heap: *Heap, rx: Rx) Rx {
    return .{ .value = heap.retain(rx.value) };
}

pub fn cat(heap: *Heap, a: Rx, b: Rx) Error!Rx {
    const x = a.data().node;
    const y = b.data().node;
    const keep_a = x == .none or y == .eps;
    if (keep_a or y == .none or x == .eps) {
        heap.release(if (keep_a) b.value else a.value);
        return if (keep_a) a else b;
    }
    return heap.regex(.{ .cat = .{ a, b } });
}

pub fn alt(heap: *Heap, a: Rx, b: Rx) Error!Rx {
    const keep_a = b.data().node == .none or order.compareRx(heap, a, b) == .eq;
    if (keep_a or a.data().node == .none) {
        heap.release(if (keep_a) b.value else a.value);
        return if (keep_a) a else b;
    }
    return heap.regex(.{ .alt = .{ a, b } });
}

pub fn rep(heap: *Heap, rx: Rx, lo: Value, hi: Value) Error!Rx {
    const node = rx.data().node;
    if (hi.bits == Value.small(0).bits or node == .eps or node == .none) {
        heap.releaseAll(&.{ rx.value, lo, hi });
        return heap.regex(if (hi.bits == Value.small(0).bits or node == .eps or lo.bits == Value.small(0).bits) .eps else .none);
    }
    return heap.regex(.{ .rep = .{ .rx = rx, .lo = lo, .hi = hi } });
}

fn nullable(rx: Rx) bool {
    return switch (rx.data().node) {
        .none, .atom => false,
        .eps => true,
        .cat => |r| nullable(r[0]) and nullable(r[1]),
        .alt => |r| nullable(r[0]) or nullable(r[1]),
        .rep => |r| r.lo.bits == Value.small(0).bits or nullable(r.rx),
        .in => |r| nullable(r.rx),
    };
}

pub fn mem(heap: *Heap, set: Value, value: Value) Error!bool {
    if (heap.tag(set) != .set) return false;
    switch (set.header().kind) {
        .set => {
            const xs = heap.arrayItems(set);
            var lo: usize = 0;
            var hi = xs.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                switch (order.compare(heap, xs[mid], value)) {
                    .eq => return true,
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                }
            }
            return false;
        },
        .range => {
            const r = heap.rangeView(set);
            return heap.tag(value) == .int and !less(heap, value, r.lo) and !less(heap, r.hi, value) and !contains(heap, r.excluded, value);
        },
        .chars => return charMem(heap.charIntervals(set), codeOf(heap, value) orelse return false),
        .floats => return floatRank(heap, heap.floatView(set), value) != null,
        .named => return std.mem.eql(u8, heap.namedName(set), "std/job^job") and value.isJob(),
        .union_set => {
            for (heap.arrayItems(set)) |part| if (try mem(heap, part, value)) return true;
            return false;
        },
        .language => {
            const l = heap.languageView(set);
            return !contains(heap, l.excluded, value) and try languageMatches(heap, l, value);
        },
        else => unreachable,
    }
}

fn languageMatches(heap: *Heap, l: *const blocks.Language, value: Value) Error!bool {
    var rx = retainRx(heap, l.rx);
    defer heap.release(rx.value);
    switch (l.kind) {
        .str => {
            if (heap.tag(value) != .str) return false;
            for (heap.strItems(value)) |cp| {
                const next = try deriv(heap, Value.small(cp), rx);
                heap.release(rx.value);
                rx = next;
            }
        },
        .list => {
            if (heap.tag(value) != .list) return false;
            for (heap.listItems(value)) |item| {
                const next = try deriv(heap, item, rx);
                heap.release(rx.value);
                rx = next;
            }
        },
    }
    return nullable(rx);
}

fn deriv(heap: *Heap, a: Value, rx: Rx) Error!Rx {
    return switch (rx.data().node) {
        .none, .eps => heap.regex(.none),
        .atom => |s| blk: {
            const matched = if (s.isPointer() and s.header().kind == .chars and a.isSmall())
                a.smallValue() >= 0 and a.smallValue() <= 0x10ffff and charMem(heap.charIntervals(s), @intCast(a.smallValue()))
            else
                try mem(heap, s, a);
            break :blk heap.regex(if (matched) .eps else .none);
        },
        .cat => |r| blk: {
            const left = try cat(heap, try deriv(heap, a, r[0]), retainRx(heap, r[1]));
            if (!nullable(r[0])) break :blk left;
            const right = deriv(heap, a, r[1]) catch |err| {
                heap.release(left.value);
                return err;
            };
            break :blk alt(heap, left, right);
        },
        .alt => |r| blk: {
            const left = try deriv(heap, a, r[0]);
            const right = deriv(heap, a, r[1]) catch |err| {
                heap.release(left.value);
                return err;
            };
            break :blk alt(heap, left, right);
        },
        .rep => |r| blk: {
            const one = Value.small(1);
            const lo = if (less(heap, Value.small(0), r.lo)) try integer.calculate(heap, .sub, r.lo, one) else Value.small(0);
            const hi = integer.calculate(heap, .sub, r.hi, one) catch |err| {
                heap.release(lo);
                return err;
            };
            const tail = try rep(heap, retainRx(heap, r.rx), lo, hi);
            const head = deriv(heap, a, r.rx) catch |err| {
                heap.release(tail.value);
                return err;
            };
            break :blk cat(heap, head, tail);
        },
        .in => |r| deriv(heap, a, r.rx),
    };
}
