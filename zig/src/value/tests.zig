const std = @import("std");
const testing = std.testing;
const blocks = @import("heap.zig");
const Heap = blocks.Heap;
const Value = @import("word.zig").Value;
const fl = @import("fl.zig");
const integer = @import("integer.zig");
const sets = @import("sets.zig");
const order = @import("order.zig");
const print = @import("print.zig");

fn expectPrint(heap: *Heap, v: Value, expected: []const u8) !void {
    const got = print.toOwned(heap, v) catch return error.OutOfMemory;
    defer heap.gpa.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn strAtom(heap: *Heap, c: u21) !blocks.Rx {
    return heap.regex(.{ .atom = try heap.set(&.{Value.small(c)}) });
}

fn abcs(heap: *Heap, excluded: []const Value) !Value {
    // This helper takes exclusions independently of the regex construction.
    defer heap.releaseAll(excluded);
    const a = try strAtom(heap, 'a');
    defer heap.release(a.value);
    const b = try strAtom(heap, 'b');
    defer heap.release(b.value);
    const ab = try sets.cat(heap, sets.retainRx(heap, a), sets.retainRx(heap, b));
    defer heap.release(ab.value);
    const c = try strAtom(heap, 'c');
    defer heap.release(c.value);
    const max = try integer.parse(heap, "18446744073709551615", 10);
    const cs = try sets.rep(heap, sets.retainRx(heap, c), Value.small(0), max);
    defer heap.release(cs.value);
    const rx = try sets.cat(heap, sets.retainRx(heap, ab), sets.retainRx(heap, cs));
    for (excluded) |x| _ = heap.retain(x);
    return heap.language(.str, rx, excluded, null);
}

fn languageCases(gpa: std.mem.Allocator) !void {
    var heap = Heap.init(gpa);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");

    try heap.pending.ensureTotalCapacity(gpa, 64);
    const word = try heap.strUtf8("abc");
    defer heap.release(word);
    const base = try abcs(&heap, &.{heap.retain(word)});
    defer heap.release(base);
    try testing.expect(!try sets.mem(&heap, base, word));
    const listed = try heap.set(&.{heap.retain(word)});
    const merged = try heap.unionOf(heap.retain(base), listed);
    defer heap.release(merged);
    // Reference output recorded in interp/test/run.sh, lang-union-in.
    try expectPrint(&heap, merged, "^(\"ab\" . many(\"c\"))");
    try testing.expect(try sets.mem(&heap, merged, word));

    const other = try heap.set(&.{try heap.strUtf8("x")});
    const union_set = try heap.unionOf(heap.retain(merged), other);
    defer heap.release(union_set);
    // Reference output recorded in interp/test/run.sh, lang-union-out.
    try expectPrint(&heap, union_set, "(^(\"ab\" . many(\"c\")) . {\"x\"})");
}

test "language and union match the recorded reference output, including on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, languageCases, .{});
}

test "described sets have canonical ranks and own their components" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const listed = try heap.range(Value.small(-2), Value.small(1), &.{});
    defer heap.release(listed);
    // Reference output recorded in interp/test/run.sh, signed-type.
    try expectPrint(&heap, listed, "{-2 -1 0 1}");

    const max = try integer.parse(&heap, "18446744073709551615", 10);
    const range = try heap.range(Value.small(0), max, &.{ Value.small(1), Value.small(1) });
    defer heap.release(range);
    try testing.expect(!try sets.mem(&heap, range, Value.small(1)));
    try testing.expect(try sets.mem(&heap, range, Value.small(2)));
    try testing.expectEqual(@as(usize, 1), heap.rangeView(range).excluded.len);

    const chars = try heap.chars(&.{ .{ .lo = 0xd000, .hi = 0xefff }, .{ .lo = 0xc000, .hi = 0xdfff } });
    defer heap.release(chars);
    try testing.expectEqualSlices(blocks.Interval, &.{ .{ .lo = 0xc000, .hi = 0xd7ff }, .{ .lo = 0xe000, .hi = 0xefff } }, heap.charIntervals(chars));

    const name = try heap.named("people^user");
    defer heap.release(name);
    const union_set = try heap.unionOf(heap.retain(chars), heap.retain(name));
    defer heap.release(union_set);
    const lang = try abcs(&heap, &.{});
    defer heap.release(lang);
    const floats = try heap.floatSet(.f16);
    defer heap.release(floats);
    const shuffled = try heap.set(&.{
        heap.retain(floats), heap.retain(chars),     heap.retain(lang),   heap.retain(name),
        heap.retain(range),  heap.retain(union_set), heap.retain(listed),
    });
    defer heap.release(shuffled);
    // Obj.to_string (Obj.set_of_list [...]) in the OCaml oracle.
    try expectPrint(&heap, shuffled, "{{-2 -1 0 1} ^u64 minus {1} {\"쀀\"..\"퟿\" \"\"..\"\"} people^user ({\"쀀\"..\"퟿\" \"\"..\"\"} . people^user) ^(\"ab\" . many(\"c\")) ^f16}");
    const intervals = try heap.chars(&.{ .{ .lo = 0, .hi = 6000 }, .{ .lo = 0xe000, .hi = 0xefff } });
    defer heap.release(intervals);
    const one_interval = try heap.chars(&.{.{ .lo = 0x3000, .hi = 0x5fff }});
    const char_order = try heap.set(&.{ heap.retain(intervals), one_interval });
    defer heap.release(char_order);
    try expectPrint(&heap, char_order, "{{\"　\"..\"忿\"} {\"\\u{0}\"..\"ᝰ\" \"\"..\"\"}}");
    const hi = heap.rangeView(range).hi;
    const without_two = try heap.range(Value.small(0), heap.retain(hi), &.{Value.small(2)});
    defer heap.release(without_two);
    const full = try heap.range(Value.small(0), heap.retain(hi), &.{});
    defer heap.release(full);
    const from_one = try heap.range(Value.small(0), heap.retain(hi), &.{Value.small(0)});
    defer heap.release(from_one);
    const range_order = try heap.set(&.{ heap.retain(without_two), heap.retain(range), heap.retain(full), heap.retain(from_one) });
    defer heap.release(range_order);
    try expectPrint(&heap, range_order, "{^u64 ^u64 minus {1} ^u64 minus {2} {1..18446744073709551615}}");
}

test "large float sets and the FP8 aliases match the recorded reference output" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const fs = [_]fl.Format{ .f8, fl.Format.find("f8e4m3").?, .f8e5m2, .f16, .f32, .f64 };
    var items: [fs.len]Value = undefined;
    var n: usize = 0;
    errdefer heap.releaseAll(items[0..n]);
    for (fs) |f| {
        items[n] = try heap.floatSet(f);
        n += 1;
    }
    try testing.expectEqual(@as(usize, 255), heap.arrayItems(items[0]).len);
    try testing.expectEqual(@as(usize, 251), heap.arrayItems(items[2]).len);
    n = 0;
    const list = try heap.list(&items);
    defer heap.release(list);
    // Reference output recorded in interp/test/run.sh, flt-types.
    try expectPrint(&heap, list, "[^f8 ^f8 ^f8e5m2 ^f16 ^f32 ^f64]");
}

test "float width exceptions use compact ranks and canonical equality" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");

    const negative_zero = try heap.float(-0.0);
    defer heap.release(negative_zero);
    const positive_zero = try heap.float(0.0);
    defer heap.release(positive_zero);
    const nan = try heap.float(fl.nan);
    defer heap.release(nan);
    const negative_inf = try heap.float(-std.math.inf(f64));
    defer heap.release(negative_inf);
    const cuts = [_]Value{ nan, positive_zero, negative_inf };
    for (cuts) |cut| _ = heap.retain(cut);
    const remainder = try sets.floatRemainder(&heap, .f64, &cuts);
    defer heap.release(remainder);

    try expectPrint(&heap, remainder, "^f64 minus {-inf 0.0 nan}");
    const f = heap.floatView(remainder);
    try testing.expectEqual(@as(i128, (1 << 64) - (1 << 53)), sets.floatSize(f.format, f.excluded.len));
    for (cuts) |cut| try testing.expectEqual(null, sets.floatRank(&heap, f, cut));
    const rank = sets.floatRank(&heap, f, negative_zero).?;
    const after_zero = try sets.floatUnrank(&heap, f, rank + 1);
    defer heap.release(after_zero);
    try testing.expectEqual(@as(u64, 1), @as(u64, @bitCast(heap.floatValue(after_zero))));

    const size = sets.floatSize(f.format, f.excluded.len);
    for ([_]i128{ 0, rank, rank + 1, size - 1 }) |i| {
        const element = try sets.floatUnrank(&heap, f, i);
        defer heap.release(element);
        try testing.expectEqual(i, sets.floatRank(&heap, f, element).?);
    }
    const sorted = try sets.floatRemainder(&heap, .f64, &.{
        heap.retain(negative_inf), heap.retain(positive_zero), heap.retain(nan),
    });
    defer heap.release(sorted);
    try testing.expect(order.equal(&heap, sorted, remainder));
}

test "integer operations cross the immediate boundary and keep exact boxed results" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const x = try integer.parse(&heap, "18446744073709551615", 10);
    defer heap.release(x);
    const result = try integer.calculate(&heap, .add, x, Value.small(1));
    defer heap.release(result);
    // Reference output recorded in interp/test/run.sh, wider.
    try expectPrint(&heap, result, "18446744073709551616");
    const product = try integer.calculate(&heap, .mul, result, result);
    defer heap.release(product);
    const qr = try integer.divide(&heap, .euclidean, product, result);
    defer heap.releaseAll(&qr);
    try testing.expect(order.equal(&heap, qr[0], result));
    try testing.expectEqual(Value.small(0), qr[1]);
    const diff = try integer.calculate(&heap, .sub, result, x);
    defer heap.release(diff);
    try testing.expectEqual(Value.small(1), diff);
    const inverted = try integer.bitwise(&heap, .xor_bits, x, Value.small(-1));
    defer heap.release(inverted);
    const shifted = try integer.shift(&heap, .right, Value.small(-7), 1);
    const operations = try heap.list(&.{ heap.retain(product), heap.retain(inverted), shifted });
    defer heap.release(operations);
    try expectPrint(&heap, operations, "[340282366920938463463374607431768211456 -18446744073709551616 -4]");
    const wide = try integer.shift(&heap, .left, Value.small(1), 64);
    defer heap.release(wide);
    try testing.expect(order.equal(&heap, wide, result));
    const negative = try integer.divide(&heap, .euclidean, Value.small(-7), Value.small(-3));
    defer heap.releaseAll(&negative);
    try testing.expectEqualSlices(Value, &.{ Value.small(3), Value.small(2) }, &negative);
}

test "float rounding is exact at ties, underflow, overflow, and cancellation" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const saturated = try heap.float(fl.add(.f8, 448, 448));
    defer heap.release(saturated);
    // Reference output recorded in interp/test/run.sh, flt-saturate.
    try expectPrint(&heap, saturated, "448.0");
    try testing.expectEqual(@as(?f64, 1.25), try fl.ofLiteral(heap.gpa, .f64, "+1.25"));
    try testing.expectEqual(@as(?f64, null), try fl.ofLiteral(heap.gpa, .f16, "._1"));
    const hex_tie = try heap.float((try fl.ofLiteral(heap.gpa, .f16, "0x1.002000000000001p0")).?);
    defer heap.release(hex_tie);
    try expectPrint(&heap, hex_tie, "1.0");
    const cases = [_]struct { decimal: []const u8, expected: f64 }{
        .{ .decimal = "1.00048828125", .expected = 1.0 },
        .{ .decimal = "1.0004882812500000000000000000001", .expected = 0x1.004p0 },
        .{ .decimal = "-0.0000000298023223876953125", .expected = -0.0 },
        .{ .decimal = "65520", .expected = std.math.inf(f64) },
    };
    var rounded: [cases.len]Value = undefined;
    var n: usize = 0;
    errdefer heap.releaseAll(rounded[0..n]);
    for (cases) |c| {
        const x = (try fl.ofLiteral(heap.gpa, .f16, c.decimal)).?;
        try testing.expectEqual(fl.key(c.expected), fl.key(x));
        rounded[n] = try heap.float(x);
        n += 1;
    }
    n = 0;
    const list = try heap.list(&rounded);
    defer heap.release(list);
    try expectPrint(&heap, list, "[1.0 1.0009765625 -0.0 inf]");
    const nan = try heap.float(@bitCast(@as(u64, 0xfff800000000000a)));
    defer heap.release(nan);
    var limbs: integer.Buffer = undefined;
    const bits = try heap.intConst(std.math.big.int.Mutable.init(&limbs, @as(u64, @bitCast(heap.floatValue(nan)))).toConst());
    defer heap.release(bits);
    try expectPrint(&heap, bits, "9221120237041090561");
    try testing.expectEqual(@as(f64, 0x1.004p0), fl.add(.f16, 0x1.002p0, 0x1p-100));
    try testing.expectEqual(@as(f64, 1.0), fl.add(.f16, 0x1.002p0, -0x1p-100));
    try testing.expectEqual(fl.key(-0.0), fl.key(fl.mul(.f16, -0x1p-20, 0x1p-20)));
    for ([_]fl.Format{ .f8, .f8e5m2, .f16, .f32, .f64 }) |fmt| {
        for ([_]i64{ -1 - fl.top(fmt), -2, -1, 0, 1, fl.top(fmt) }) |i|
            try testing.expectEqual(i, fl.index(fmt, fl.atIndex(fmt, i)));
    }
    const same = struct {
        fn call(_: void, x: f64) f64 {
            return x;
        }
    }.call;
    try testing.expectEqual(@as(?[2]i64, .{ -1, -1 }), fl.solve(.f64, {}, same, -0.0));
}

test "character sets use oracle names for equal built-ins and small exclusions" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const digits = (try heap.builtinChars("std/ascii^digit")).?;
    defer heap.release(digits);
    // Reference runs recorded in doc/patterns.md, "Character sets".
    try expectPrint(&heap, digits, "std/ascii^digit");
    const except_a = try heap.chars(&.{
        .{ .lo = 0, .hi = 'a' - 1 },
        .{ .lo = 'a' + 1, .hi = 0x10ffff },
    });
    defer heap.release(except_a);
    try expectPrint(&heap, except_a, "std/unicode^char minus {\"a\"}");
}

test "language nodes, aliases, and structural order match the oracle" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    defer testing.expectEqual(@as(usize, 0), heap.live) catch @panic("leaked value");
    const abc = try abcs(&heap, &.{});
    defer heap.release(abc);
    const word = try heap.strUtf8("abc");
    defer heap.release(word);
    const with_cut = try abcs(&heap, &.{heap.retain(word)});
    defer heap.release(with_cut);
    const empty_str = try heap.language(.str, try heap.regex(.eps), &.{}, null);
    defer heap.release(empty_str);
    const empty_list = try heap.language(.list, try heap.regex(.eps), &.{}, null);
    const shuffled = try heap.set(&.{ empty_list, heap.retain(abc), heap.retain(with_cut), heap.retain(empty_str) });
    defer heap.release(shuffled);
    try expectPrint(&heap, shuffled, "{^(\"\") ^(\"ab\" . many(\"c\")) ^(\"ab\" . many(\"c\")) minus {\"abc\"} ^([])}");

    const alias = try heap.language(.str, sets.retainRx(&heap, heap.languageView(abc).rx), &.{heap.retain(word)}, "words^test");
    defer heap.release(alias);
    try testing.expect(order.equal(&heap, alias, with_cut));
    try expectPrint(&heap, alias, "words^test minus {\"abc\"}");

    const a = try strAtom(&heap, 'a');
    defer heap.release(a.value);
    const b = try strAtom(&heap, 'b');
    defer heap.release(b.value);
    const input = try heap.regex(.{ .in = .{ .set = try heap.named("r^text"), .rx = sets.retainRx(&heap, b) } });
    defer heap.release(input.value);
    const alternatives = try sets.alt(&heap, sets.retainRx(&heap, a), sets.retainRx(&heap, input));
    const repeated = try sets.rep(&heap, alternatives, Value.small(1), Value.small(2));
    const language = try heap.language(.str, repeated, &.{}, null);
    defer heap.release(language);
    try expectPrint(&heap, language, "^(many((in(^(\"a\") . ^(in(r^text)))) 1 2))");
}
