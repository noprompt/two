//! Objects as text, exactly as the OCaml interpreter prints them, so the
//! two implementations can be compared on their output.

const std = @import("std");
const big = std.math.big;
const Writer = std.Io.Writer;

const Heap = @import("heap.zig").Heap;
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
        .set => try items(heap, w, "{", heap.arrayItems(v), "}"),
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
    for (cps) |c| switch (c) {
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
    };
    try w.writeAll("\"");
}

/// The shortest digits that read back as the same double, laid out as C's
/// %g does, with ".0" added to a number that would look like an integer.
fn float(w: *Writer, x: f64) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("nan");
    if (std.math.isInf(x)) return w.writeAll(if (x > 0) "inf" else "-inf");
    // Ryu, in scientific form: "-1.2345e-7"
    var buf: [std.fmt.float.min_buffer_size]u8 = undefined;
    const sci = std.fmt.float.render(&buf, x, .{ .mode = .scientific }) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    const neg = sci[0] == '-';
    var digits_buf: [32]u8 = undefined;
    var nd: usize = 0;
    for (sci[@intFromBool(neg)..e_at]) |c| if (c != '.') {
        digits_buf[nd] = c;
        nd += 1;
    };
    // drop trailing zeros ("1e0" may come as "1.0e0")
    while (nd > 1 and digits_buf[nd - 1] == '0') nd -= 1;
    const digits = digits_buf[0..nd];
    if (neg) try w.writeAll("-");
    const n: i32 = @intCast(nd);
    if (exp < -4 or exp >= n) {
        try w.writeAll(digits[0..1]);
        if (nd > 1) {
            try w.writeAll(".");
            try w.writeAll(digits[1..]);
        }
        try w.print("e{s}{d:0>2}", .{ if (exp < 0) "-" else "+", @abs(exp) });
    } else if (exp < 0) {
        try w.writeAll("0.");
        for (0..@intCast(-exp - 1)) |_| try w.writeAll("0");
        try w.writeAll(digits);
    } else {
        const point: usize = @intCast(exp + 1);
        try w.writeAll(digits[0..point]);
        if (point < nd) {
            try w.writeAll(".");
            try w.writeAll(digits[point..]);
        } else try w.writeAll(".0");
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
        try heap.int(3),                               try heap.sym("o:b"),
        try heap.sym("o:a"),                           try heap.strUtf8("s"),
        try heap.strUtf8("é\n\""),                      try heap.list(&.{ try heap.int(1), try heap.list(&.{try heap.int(2)}) }),
        try heap.entry(try heap.int(1), try heap.int(2)), try heap.int(-5),
        try heap.intConst(huge.toConst()),            try heap.int(std.math.minInt(i64)),
        try heap.bytes("\xff\x00"),                    try heap.float(1.5),
        try heap.list(&.{}),                           try heap.set(&.{}),
        try heap.entry(try heap.sym("o:k"), try heap.set(&.{ try heap.int(2), try heap.int(1) })),
    });
    try expectPrints(&heap, "{-9223372036854775808 -5 3 18446744073709551615 o:a o:b \"s\" \"é\\n\\\"\" [] [1 [2]] (1 2) (o:k {1 2}) {} 1.5 x\"ff00\"}", s);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "floats print as the OCaml interpreter prints them" {
    // two: get [1.5 1500.0 0.0001 0.00001 100.0 -0.0 inf -inf nan 1e300
    //           (0.1 + 0.2) 123456789.0 1e16 5e-324 0.5 2.0]
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const fs = [_]f64{ 1.5, 1500.0, 0.0001, 0.00001, 100.0, -0.0, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), 1e300, 0.30000000000000004, 123456789.0, 1e16, 5e-324, 0.5, 2.0 };
    var vs: [fs.len]Value = undefined;
    for (fs, 0..) |f, i| vs[i] = try heap.float(f);
    try expectPrints(&heap, "[1.5 1.5e+03 0.0001 1e-05 1e+02 -0.0 inf -inf nan 1e+300 0.30000000000000004 123456789.0 1e+16 5e-324 0.5 2.0]", try heap.list(&vs));
}

test "control characters are escaped" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    try expectPrints(&heap, "\"a\\u{1}\\t\\u{7f}\"", try heap.strUtf8("a\x01\t\x7f"));
}
