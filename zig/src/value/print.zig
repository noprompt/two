//! Objects as text, exactly as the OCaml interpreter prints them, so the
//! two implementations can be compared on their output.

const std = @import("std");
const big = std.math.big;
const Writer = std.Io.Writer;

const blocks = @import("heap.zig");
const Heap = blocks.Heap;
const sets = @import("sets.zig");
const integer = @import("integer.zig");
const fl = @import("fl.zig");
const builtins = @import("characters.zig").builtins;
const Value = @import("word.zig").Value;

pub fn write(heap: *const Heap, w: *Writer, v: Value) Writer.Error!void {
    switch (heap.tag(v)) {
        .int => {
            if (v.isSmall()) return w.print("{d}", .{v.smallValue()});
            var buf: [big.int.calcTwosCompLimbCount(64)]big.Limb = undefined;
            try heap.intView(v, &buf).format(w);
        },
        .sym => try w.writeAll(heap.symName(v)),
        .str => try quote(w, heap.strItems(v)),
        .bytes => {
            try w.writeAll("x\"");
            for (heap.bytesItems(v)) |b| try w.print("{x:0>2}", .{b});
            try w.writeAll("\"");
        },
        .list => try items(heap, w, "[", heap.listItems(v), "]"),
        .vec => try items(heap, w, "<", heap.arrayItems(v), ">"),
        .set => try set(heap, w, v),
        .entry => {
            try w.writeAll("(");
            try write(heap, w, heap.entryKey(v));
            try w.writeAll(" ");
            try write(heap, w, heap.entryVal(v));
            try w.writeAll(")");
        },
        .float => try float(w, heap.floatValue(v)),
        .handle => try w.print("<handle {d}>", .{heap.handleBlock(v).id}),
        .job => try w.print("<job {d}>", .{v.jobId()}),
    }
}

fn items(heap: *const Heap, w: *Writer, open: []const u8, xs: []const Value, close: []const u8) Writer.Error!void {
    try w.writeAll(open);
    for (xs, 0..) |x, i| {
        if (i > 0) try w.writeAll(" ");
        try write(heap, w, x);
    }
    try w.writeAll(close);
}

fn quote(w: *Writer, cps: []const u21) Writer.Error!void {
    try w.writeAll("\"");
    for (cps) |c| try quoteChar(w, c);
    try w.writeAll("\"");
}

fn quoteChar(w: *Writer, c: u21) Writer.Error!void {
    switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => try w.print("\\u{{{x}}}", .{c}),
        else => {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
            try w.writeAll(buf[0..n]);
        },
    }
}

extern "c" fn snprintf([*]u8, usize, [*:0]const u8, ...) c_int;
extern "c" fn strtod([*:0]const u8, ?*?[*]u8) f64;

/// Try the same rounded significant-digit counts as Fl.to_string.
fn float(w: *Writer, x: f64) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("nan");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "inf" else "-inf");
    var buf: [128]u8 = undefined;
    const text = for (1..18) |p| {
        const n: usize = @intCast(snprintf(&buf, buf.len, "%.*g", @as(c_int, @intCast(p)), x));
        if (p == 17 or strtod(@ptrCast(&buf), null) == x) break buf[0..n];
    } else unreachable;

    // A host embedding Two can change the C locale's decimal separator.
    const start: usize = @intFromBool(text[0] == '-');
    const split = for (text[start..], start..) |c, i| {
        if (!std.ascii.isDigit(c)) break i;
    } else text.len;
    try w.writeAll(text[0..split]);
    if (split == text.len) return w.writeAll(".0");
    if (text[split] == 'e') return w.writeAll(text[split..]);
    try w.writeByte('.');
    const digits = for (text[split..], split..) |c, i| {
        if (std.ascii.isDigit(c)) break i;
    } else unreachable;
    try w.writeAll(text[digits..]);
}

fn suffix(heap: *const Heap, w: *Writer, excluded: []const Value) Writer.Error!void {
    if (excluded.len != 0) try items(heap, w, " minus {", excluded, "}");
}

fn range(heap: *const Heap, w: *Writer, r: *const blocks.Range) Writer.Error!void {
    var lo_buf: integer.Buffer = undefined;
    var hi_buf: integer.Buffer = undefined;
    const hi = heap.intView(r.hi, &hi_buf);
    const width = if (hi.positive and !hi.eqlZero()) hi.bitCountAbs() else 0;
    var name: ?u8 = null;
    if (hi.positive and allOnes(hi, width)) {
        const lo = heap.intView(r.lo, &lo_buf);
        if (lo.eqlZero()) name = 'u' else if (!lo.positive and lo.bitCountAbs() == width + 1 and powerOfTwo(lo)) name = 'i';
    }
    if (name) |kind| {
        try w.print("^{c}{d}", .{ kind, width + @intFromBool(kind == 'i') });
    } else {
        try w.writeByte('{');
        try write(heap, w, r.lo);
        try w.writeAll("..");
        try write(heap, w, r.hi);
        try w.writeByte('}');
    }
    try suffix(heap, w, r.excluded);
}

fn allOnes(n: big.int.Const, bits: usize) bool {
    if (bits == 0) return n.eqlZero();
    var remaining = bits;
    for (n.limbs) |limb| {
        const used = @min(remaining, @bitSizeOf(big.Limb));
        const expected = if (used == 0) 0 else @as(big.Limb, std.math.maxInt(big.Limb)) >> @intCast(@bitSizeOf(big.Limb) - used);
        if (limb != expected) return false;
        remaining -= used;
    }
    return true;
}

fn powerOfTwo(n: big.int.Const) bool {
    var count: usize = 0;
    for (n.limbs) |limb| count += @popCount(limb);
    return count == 1;
}

fn set(heap: *const Heap, w: *Writer, v: Value) Writer.Error!void {
    switch (v.header().kind) {
        .set => {
            const xs = heap.arrayItems(v);
            if (listedFloatFormat(heap, xs)) |fmt| return w.print("^{s}", .{@tagName(fmt)});
            if (xs.len >= 6 and sets.codeOf(heap, xs[0]) != null) {
                for (builtins) |b| {
                    if (sets.charSize(b.intervals) != xs.len) continue;
                    if (listedCharsEqual(heap, xs, b.intervals)) return w.writeAll(b.name);
                }
            }
            try items(heap, w, "{", xs, "}");
        },
        .range => try range(heap, w, heap.rangeView(v)),
        .chars => try chars(w, heap.charIntervals(v)),
        .named => try w.writeAll(heap.namedName(v)),
        .floats => try w.print("^{s}", .{@tagName(heap.floatFormat(v))}),
        .union_set => {
            try w.writeByte('(');
            for (heap.arrayItems(v), 0..) |p, i| {
                if (i != 0) try w.writeAll(" . ");
                try write(heap, w, p);
            }
            try w.writeByte(')');
        },
        .language => {
            const l = heap.languageView(v);
            if (l.name) |name| {
                try w.writeAll(heap.symName(name));
            } else {
                try w.writeAll("^(");
                try regex(heap, w, l.kind, l.rx);
                try w.writeByte(')');
            }
            try suffix(heap, w, l.excluded);
        },
        else => unreachable,
    }
}

fn listedFloatFormat(heap: *const Heap, xs: []const Value) ?fl.Format {
    if (xs.len <= 200 or heap.tag(xs[0]) != .float) return null;
    for ([_]fl.Format{ .f8, .f8e5m2 }) |fmt| {
        const top = fl.top(fmt);
        const inf: usize = @intFromBool(fmt.hasInf());
        if (xs.len != @as(usize, @intCast(2 * (top + 1))) + 2 * inf + 1) continue;
        for (xs, 0..) |x, i| {
            if (heap.tag(x) != .float) break;
            const expected = if (i == xs.len - 1) std.math.nan(f64) else if (inf != 0 and i == 0) -std.math.inf(f64) else if (inf != 0 and i == xs.len - 2) std.math.inf(f64) else fl.atIndex(fmt, @as(i64, @intCast(i - inf)) - top - 1);
            if (fl.key(heap.floatValue(x)) != fl.key(expected)) break;
        } else return fmt;
    }
    return null;
}

fn listedCharsEqual(heap: *const Heap, xs: []const Value, intervals: []const blocks.Interval) bool {
    var n: usize = 0;
    for (intervals) |iv| {
        for (iv.lo..@as(usize, iv.hi) + 1) |c| {
            if (sets.codeOf(heap, xs[n]) != @as(u21, @intCast(c))) return false;
            n += 1;
        }
    }
    return true;
}

fn chars(w: *Writer, ivs: []const blocks.Interval) Writer.Error!void {
    const size = sets.charSize(ivs);
    for (builtins) |b| {
        if (b.intervals.len != ivs.len) continue;
        for (b.intervals, ivs) |x, y| {
            if (x.lo != y.lo or x.hi != y.hi) break;
        } else return w.writeAll(b.name);
    }
    for (builtins) |b| {
        const n = sets.charSize(b.intervals);
        if (n < size or n - size > 16) continue;
        for (ivs) |iv| {
            if (!sets.charMem(b.intervals, iv.lo) or !sets.charMem(b.intervals, iv.hi)) break;
        } else {
            var gone: [16]u21 = undefined;
            if (charDiff(b.intervals, ivs, &gone) == n - size) {
                try w.writeAll(b.name);
                try w.writeAll(" minus {");
                for (gone[0 .. n - size], 0..) |cp, i| {
                    if (i != 0) try w.writeByte(' ');
                    try quote(w, &.{cp});
                }
                return w.writeByte('}');
            }
        }
    }
    try w.writeByte('{');
    for (ivs, 0..) |iv, i| {
        if (i != 0) try w.writeByte(' ');
        try quote(w, &.{iv.lo});
        try w.writeAll("..");
        try quote(w, &.{iv.hi});
    }
    try w.writeByte('}');
}

fn charDiff(big_ivs: []const blocks.Interval, small: []const blocks.Interval, gone: *[16]u21) usize {
    var n: usize = 0;
    var j: usize = 0;
    for (big_ivs) |iv| {
        var from = iv.lo;
        while (from <= iv.hi) {
            while (j < small.len and small[j].hi < from) j += 1;
            if (j < small.len and small[j].lo <= from) {
                from = small[j].hi + 1;
                continue;
            }
            const end = if (j < small.len) @min(iv.hi, small[j].lo - 1) else iv.hi;
            // The oracle represents long missing intervals by their two endpoints.
            if (end - from > 16) {
                if (n + 2 > gone.len) return gone.len + 1;
                gone[n..][0..2].* = .{ from, end };
                n += 2;
            } else {
                for (from..@as(usize, end) + 1) |cp| {
                    if (n == gone.len) return gone.len + 1;
                    gone[n] = @intCast(cp);
                    n += 1;
                }
            }
            from = end + 1;
        }
    }
    return n;
}

fn setName(heap: *const Heap, w: *Writer, v: Value) Writer.Error!void {
    if (v.isPointer() and v.header().kind == .set) {
        const xs = heap.arrayItems(v);
        if (xs.len > 1 and std.math.isPowerOfTwo(xs.len) and heap.tag(xs[0]) == .int and heap.tag(xs[xs.len - 1]) == .int) {
            const bits = std.math.log2_int(usize, xs.len);
            const n: i64 = @intCast(xs.len);
            var lo: integer.Buffer = undefined;
            var hi: integer.Buffer = undefined;
            const a = heap.intView(xs[0], &lo);
            const b = heap.intView(xs[xs.len - 1], &hi);
            if (a.eqlZero() and b.orderAgainstScalar(n - 1) == .eq) return w.print("^u{d}", .{bits});
            if (a.orderAgainstScalar(-@divExact(n, 2)) == .eq and b.orderAgainstScalar(@divExact(n, 2) - 1) == .eq)
                return w.print("^i{d}", .{bits});
        }
    }
    return write(heap, w, v);
}

fn flatten(heap: *const Heap, rx: blocks.Rx, out: *std.ArrayList(blocks.Rx)) Writer.Error!void {
    if (rx.data().node == .cat) {
        for (rx.data().node.cat) |r| try flatten(heap, r, out);
    } else out.append(heap.gpa, rx) catch return error.WriteFailed;
}

fn single(heap: *const Heap, rx: blocks.Rx) ?Value {
    const node = rx.data().node;
    if (node != .atom or !node.atom.isPointer() or node.atom.header().kind != .set) return null;
    const xs = heap.arrayItems(node.atom);
    return if (xs.len == 1) xs[0] else null;
}

fn scalar(v: Value) ?u21 {
    if (!v.isSmall()) return null;
    const n = v.smallValue();
    return if (n >= 0 and n <= 0x10ffff and (n < 0xd800 or n > 0xdfff)) @intCast(n) else null;
}

fn regex(heap: *const Heap, w: *Writer, kind: blocks.LanguageKind, rx: blocks.Rx) Writer.Error!void {
    var parts: std.ArrayList(blocks.Rx) = .empty;
    defer parts.deinit(heap.gpa);
    try flatten(heap, rx, &parts);
    try regexParts(heap, w, kind, parts.items);
}

fn regexParts(heap: *const Heap, w: *Writer, kind: blocks.LanguageKind, parts: []const blocks.Rx) Writer.Error!void {
    var i: usize = 0;
    while (i < parts.len) {
        if (i != 0) try w.writeAll(" . ");
        if (single(heap, parts[i]) != null) {
            const start = i;
            while (i < parts.len and single(heap, parts[i]) != null) : (i += 1) {}
            try run(heap, w, kind, parts[start..i]);
        } else {
            try regexNode(heap, w, kind, parts[i].data().node);
            i += 1;
        }
    }
}

fn run(heap: *const Heap, w: *Writer, kind: blocks.LanguageKind, parts: []const blocks.Rx) Writer.Error!void {
    if (kind == .list) {
        try w.writeByte('[');
        for (parts, 0..) |r, i| {
            if (i != 0) try w.writeByte(' ');
            try write(heap, w, single(heap, r).?);
        }
        return w.writeByte(']');
    }
    for (parts) |r| {
        if (scalar(single(heap, r).?) == null) break;
    } else {
        try w.writeByte('"');
        for (parts) |r| try quoteChar(w, scalar(single(heap, r).?).?);
        return w.writeByte('"');
    }
    for (parts, 0..) |r, i| {
        if (i != 0) try w.writeAll(" . ");
        try w.writeAll("char(");
        try write(heap, w, single(heap, r).?);
        try w.writeByte(')');
    }
}

fn regexNode(heap: *const Heap, w: *Writer, kind: blocks.LanguageKind, node: blocks.Regex.Node) Writer.Error!void {
    switch (node) {
        .none => try w.writeAll("in({})"),
        .eps => try w.writeAll(if (kind == .str) "\"\"" else "[]"),
        .atom => |s| {
            try w.writeAll(if (kind == .str) "char(in(" else "[in(");
            try setName(heap, w, s);
            try w.writeAll(if (kind == .str) "))" else ")]");
        },
        .in => |r| {
            try w.writeAll("in(");
            try write(heap, w, r.set);
            try w.writeByte(')');
        },
        .alt => |rs| {
            try w.writeAll("in(^(");
            try regex(heap, w, kind, rs[0]);
            try w.writeAll(") . ^(");
            try regex(heap, w, kind, rs[1]);
            try w.writeAll("))");
        },
        .rep => |r| {
            var parts: std.ArrayList(blocks.Rx) = .empty;
            defer parts.deinit(heap.gpa);
            try flatten(heap, r.rx, &parts);
            const single_node = parts.items.len == 1 and (r.rx.data().node == .atom or r.rx.data().node == .in);
            const simple = single_node or for (parts.items) |part| {
                if (single(heap, part) == null) break false;
            } else true;
            try w.writeAll(if (simple) "many(" else "many((");
            try regexParts(heap, w, kind, parts.items);
            if (!simple) try w.writeByte(')');
            var buf: integer.Buffer = undefined;
            const unbounded = heap.intView(r.hi, &buf).orderAgainstScalar(std.math.maxInt(u64)) == .eq;
            if (!unbounded or r.lo.bits != Value.small(0).bits) {
                try w.writeByte(' ');
                try write(heap, w, r.lo);
            }
            if (!unbounded) {
                try w.writeByte(' ');
                try write(heap, w, r.hi);
            }
            try w.writeByte(')');
        },
        .cat => unreachable,
    }
}

pub fn toOwned(heap: *const Heap, v: Value) ![]u8 {
    var aw: Writer.Allocating = .init(heap.gpa);
    defer aw.deinit();
    try write(heap, &aw.writer, v);
    return aw.toOwnedSlice();
}

const testing = std.testing;

fn expectPrints(heap: *Heap, want: []const u8, v: Value) !void {
    defer heap.release(v);
    const got = try toOwned(heap, v);
    defer heap.gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "a set prints as the OCaml interpreter prints it" {
    // two: get {3 :b :a "s" "é\n\"" [1 [2]] (1 2) -5 18446744073709551615
    //           -9223372036854775808 x"ff00" 1.5 [] {} (:k {1 2})}
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    var huge: big.int.Managed = try .initSet(testing.allocator, std.math.maxInt(u64));
    defer huge.deinit();
    const s = try heap.set(&.{
        try heap.int(3),                                                          try heap.sym("o:b"),
        try heap.sym("o:a"),                                                      try heap.strUtf8("s"),
        try heap.strUtf8("é\n\""),
        try heap.list(&.{ try heap.int(1), try heap.list(&.{try heap.int(2)}) }), try heap.entry(try heap.int(1), try heap.int(2)),
        try heap.int(-5),                                                         try heap.intConst(huge.toConst()),
        try heap.int(std.math.minInt(i64)),                                       try heap.bytes("\xff\x00"),
        try heap.float(1.5),                                                      try heap.list(&.{}),
        try heap.set(&.{}),                                                       try heap.entry(try heap.sym("o:k"), try heap.set(&.{ try heap.int(2), try heap.int(1) })),
    });
    try expectPrints(&heap, "{-9223372036854775808 -5 3 18446744073709551615 o:a o:b \"s\" \"é\\n\\\"\" [] [1 [2]] (1 2) (o:k {1 2}) {} 1.5 x\"ff00\"}", s);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "floats print as the OCaml interpreter prints them" {
    // two: get [1.5 1500.0 0.0001 0.00001 100.0 -0.0 inf -inf nan 1e300
    //           (0.1 + 0.2) 123456789.0 1e16 5e-324 0.5 2.0]
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const fs = [_]f64{ 1.5, 1500.0, 0.0001, 0.00001, 100.0, -0.0, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), 1e300, 0.30000000000000004, 123456789.0, 1e16, 5e-324, 0.5, 2.0 };
    var vs: [fs.len]Value = undefined;
    for (fs, 0..) |f, i| vs[i] = try heap.float(f);
    try expectPrints(&heap, "[1.5 1.5e+03 0.0001 1e-05 1e+02 -0.0 inf -inf nan 1e+300 0.30000000000000004 123456789.0 1e+16 5e-324 0.5 2.0]", try heap.list(&vs));
}

test "control characters are escaped" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    try expectPrints(&heap, "\"a\\u{1}\\t\\u{7f}\"", try heap.strUtf8("a\x01\t\x7f"));
}
