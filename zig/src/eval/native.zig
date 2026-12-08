//! Native pure words used by the evaluator.
const std = @import("std");
const value = @import("../value.zig");
const c = @import("common.zig");
const Value = value.Value;

pub fn run(ctx: *c.Context, name: []const u8, input: Value) c.Error!?Value {
    const heap = ctx.heap();
    const eql = struct {
        fn call(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.call;
    const tag = heap.tag(input);
    const args = if (tag == .list) heap.listItems(input) else &.{};
    if (std.mem.startsWith(u8, name, "std/text.")) return @import("text.zig").run(ctx, name["std/text.".len..], input);
    if (std.mem.startsWith(u8, name, "std/vec.")) return @import("vector.zig").run(ctx, name["std/vec.".len..], input);
    if (std.mem.startsWith(u8, name, "std/time.")) return @import("time.zig").run(ctx, name["std/time.".len..], input);
    if (std.mem.startsWith(u8, name, "std/path.")) return paths(ctx, name["std/path.".len..], input);
    if (std.mem.startsWith(u8, name, "std/bits.")) return bits(ctx, name["std/bits.".len..], input);
    if (std.mem.startsWith(u8, name, "std/float.")) return floats(ctx, name["std/float.".len..], input);
    if (eql(name, "std/bytes.length")) {
        if (tag != .bytes) return null;
        return try c.integer(heap, c.size(heap, input).?);
    }
    if (eql(name, "std/bytes.list")) {
        if (tag != .bytes) return null;
        const bytes = heap.bytesItems(input);
        const items = try heap.gpa.alloc(Value, bytes.len);
        defer heap.gpa.free(items);
        for (bytes, items) |b, *item| item.* = .small(b);
        return try heap.list(items);
    }
    if (eql(name, "std/bytes.from-list")) {
        if (tag != .list) return null;
        const bytes = try heap.gpa.alloc(u8, args.len);
        defer heap.gpa.free(bytes);
        for (args, bytes) |arg, *b| b.* = std.math.cast(u8, c.asInt(heap, arg) orelse return null) orelse return null;
        return try heap.bytes(bytes);
    }
    if (eql(name, "std/bytes.hex")) {
        if (tag != .bytes) return null;
        const bytes = heap.bytesItems(input);
        const text = try heap.gpa.alloc(u8, 2 * bytes.len);
        defer heap.gpa.free(text);
        const digits = "0123456789abcdef";
        for (bytes, 0..) |b, i| {
            text[2 * i] = digits[b >> 4];
            text[2 * i + 1] = digits[b & 15];
        }
        return textValue(heap, text);
    }
    if (eql(name, "std/bytes.from-hex")) {
        if (tag != .str) return null;
        const digits = heap.strItems(input);
        if (digits.len % 2 != 0) return null;
        const bytes = try heap.gpa.alloc(u8, digits.len / 2);
        defer heap.gpa.free(bytes);
        for (bytes, 0..) |*b, i| {
            const hi = std.fmt.charToDigit(std.math.cast(u8, digits[i * 2]) orelse return null, 16) catch return null;
            const lo = std.fmt.charToDigit(std.math.cast(u8, digits[i * 2 + 1]) orelse return null, 16) catch return null;
            b.* = hi * 16 + lo;
        }
        return try heap.bytes(bytes);
    }
    if (eql(name, "std/bytes.at") or eql(name, "std/bytes.slice")) {
        const slice = eql(name, "std/bytes.slice");
        if (args.len != @as(usize, if (slice) 3 else 2) or heap.tag(args[0]) != .bytes) return null;
        const bytes = heap.bytesItems(args[0]);
        const i = std.math.cast(usize, c.asInt(heap, args[1]) orelse return null) orelse return null;
        if (!slice) return if (i < bytes.len) Value.small(bytes[i]) else null;
        const j = std.math.cast(usize, c.asInt(heap, args[2]) orelse return null) orelse return null;
        return if (i <= j and j <= bytes.len) try heap.slice(args[0], i, j - i) else null;
    }
    if (std.mem.startsWith(u8, name, "std/int.")) {
        const word = name["std/int.".len..];
        const with_base = std.mem.endsWith(u8, word, "-base");
        if (with_base and args.len != 2) return null;
        const base = if (with_base) std.math.cast(u8, c.asInt(heap, args[1]) orelse return null) orelse return null else 10;
        if (base < 2 or base > 36) return null;
        const v = if (with_base) args[0] else input;
        if (std.mem.startsWith(u8, word, "parse")) {
            if (heap.tag(v) != .str) return null;
            const chars = heap.strItems(v);
            const negative = chars.len != 0 and chars[0] == '-';
            const digits = if (negative) chars[1..] else chars;
            if (digits.len == 0) return null;
            var number: i128 = 0;
            for (digits) |char| {
                const digit = std.fmt.charToDigit(std.math.cast(u8, char) orelse return null, base) catch return null;
                number = number * base + digit;
                if (number > std.math.maxInt(u64)) return null;
            }
            if (negative) number = -number;
            if (number < std.math.minInt(i64)) return null;
            return try c.integer(heap, number);
        }
        const n = c.asInt(heap, v) orelse return null;
        var buffer: [130]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        writer.printIntAny(n, base, .lower, .{}) catch unreachable;
        return textValue(heap, writer.buffered());
    }
    return ctx.fail("runtime error: native pure word {s} is not implemented", .{name});
}

fn textValue(heap: *value.Heap, text: []const u8) c.Error!?Value {
    return heap.strUtf8(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
}

fn floats(ctx: *c.Context, word: []const u8, input: Value) c.Error!?Value {
    const heap = ctx.heap();
    const tag = heap.tag(input);
    const commands = std.StaticStringMap(enum {
        sub,
        div,
        pow,
        atan2,
        rem,
        neg,
        abs,
        sqrt,
        exp,
        log,
        sin,
        cos,
        tan,
        asin,
        acos,
        atan,
        lt,
        le,
        eq,
        ne,
        floor,
        ceil,
        trunc,
        round,
        pi,
        e,
        from_int,
        is_nan,
        is_finite,
        parse,
        show,
        bits,
        from_bits,
    }).initComptime(.{
        .{ "sub", .sub },     .{ "div", .div },           .{ "pow", .pow },             .{ "atan2", .atan2 },         .{ "rem", .rem },
        .{ "neg", .neg },     .{ "abs", .abs },           .{ "sqrt", .sqrt },           .{ "exp", .exp },             .{ "log", .log },
        .{ "sin", .sin },     .{ "cos", .cos },           .{ "tan", .tan },             .{ "asin", .asin },           .{ "acos", .acos },
        .{ "atan", .atan },   .{ "lt", .lt },             .{ "le", .le },               .{ "eq", .eq },               .{ "ne", .ne },
        .{ "floor", .floor }, .{ "ceil", .ceil },         .{ "trunc", .trunc },         .{ "round", .round },         .{ "pi", .pi },
        .{ "e", .e },         .{ "from-int", .from_int }, .{ "is-nan", .is_nan },       .{ "is-finite", .is_finite }, .{ "parse", .parse },
        .{ "show", .show },   .{ "bits", .bits },         .{ "from-bits", .from_bits },
    });
    const cmd = commands.get(word) orelse return null;
    switch (cmd) {
        .pi => return try heap.float(std.math.pi),
        .e => return try heap.float(@exp(@as(f64, 1))),
        .from_int => {
            if (tag != .int) return null;
            var buf: value.integer.Buffer = undefined;
            const Int = std.math.big.int.Managed;
            var numerator = try Int.init(heap.gpa);
            defer numerator.deinit();
            try numerator.copy(heap.intView(input, &buf));
            var denominator = try Int.initSet(heap.gpa, 1);
            defer denominator.deinit();
            return try heap.float(try value.fl.round(heap.gpa, .f64, numerator, denominator));
        },
        .from_bits => {
            const n = std.math.cast(u64, c.asInt(heap, input) orelse return null) orelse return null;
            return try heap.float(@bitCast(n));
        },
        .parse => {
            if (tag != .str) return null;
            const points = heap.strItems(input);
            const text = try heap.gpa.alloc(u8, points.len);
            defer heap.gpa.free(text);
            for (points, text) |cp, *b| b.* = std.math.cast(u8, cp) orelse return null;
            if (!std.mem.eql(u8, text, "inf") and !std.mem.eql(u8, text, "-inf") and !std.mem.eql(u8, text, "nan")) {
                for (text) |b| if (!std.ascii.isDigit(b) and std.mem.indexOfScalar(u8, ".-+eE", b) == null) return null;
            }
            const n = value.fl.ofLiteral(heap.gpa, .f64, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            return if (n) |x| try heap.float(x) else null;
        },
        .sub, .div, .pow, .atan2, .rem, .lt, .le, .eq, .ne => {
            if (tag != .list) return null;
            const xs = heap.listItems(input);
            if (xs.len != 2 or heap.tag(xs[0]) != .float or heap.tag(xs[1]) != .float) return null;
            const a = heap.floatValue(xs[0]);
            const b = heap.floatValue(xs[1]);
            return switch (cmd) {
                .lt => if (a < b) heap.retain(input) else null,
                .le => if (a <= b) heap.retain(input) else null,
                .eq => if (a == b) heap.retain(input) else null,
                .ne => if (a != b) heap.retain(input) else null,
                .sub => try heap.float(a - b),
                .div => try heap.float(a / b),
                .pow => try heap.float(std.math.pow(f64, a, b)),
                .atan2 => try heap.float(std.math.atan2(a, b)),
                .rem => try heap.float(if (b == 0 or std.math.isInf(a)) value.fl.nan else if (std.math.isInf(b)) a else @rem(a, b)),
                else => unreachable,
            };
        },
        else => {},
    }
    if (tag != .float) return null;
    const x = heap.floatValue(input);
    switch (cmd) {
        .is_nan => return if (std.math.isNan(x)) heap.retain(input) else null,
        .is_finite => return if (std.math.isFinite(x)) heap.retain(input) else null,
        .bits => return try c.integer(heap, @as(u64, @bitCast(x))),
        .show => {
            const text = value.toOwned(heap, input) catch return error.OutOfMemory;
            defer heap.gpa.free(text);
            return textValue(heap, text);
        },
        .floor, .ceil, .trunc, .round => {
            const n = switch (cmd) {
                .floor => @floor(x),
                .ceil => @ceil(x),
                .trunc => @trunc(x),
                .round => @round(x),
                else => unreachable,
            };
            if (!std.math.isFinite(n) or n < -0x1p63 or n >= 0x1p64) return null;
            return try c.integer(heap, @intFromFloat(n));
        },
        else => return try heap.float(switch (cmd) {
            .neg => -x,
            .abs => @abs(x),
            .sqrt => @sqrt(x),
            .exp => @exp(x),
            .log => @log(x),
            .sin => @sin(x),
            .cos => @cos(x),
            .tan => @tan(x),
            .asin => std.math.asin(x),
            .acos => std.math.acos(x),
            .atan => std.math.atan(x),
            else => unreachable,
        }),
    }
}

fn paths(ctx: *c.Context, word: []const u8, input: Value) c.Error!?Value {
    const heap = ctx.heap();
    const tag = heap.tag(input);
    const eql = std.mem.eql;
    if (eql(u8, word, "join")) {
        if (tag != .list or heap.listItems(input).len == 0) return null;
        var points: std.ArrayList(u21) = .empty;
        defer points.deinit(heap.gpa);
        for (heap.listItems(input)) |part| {
            if (heap.tag(part) != .str) return null;
            if (points.items.len > 0 and points.items[points.items.len - 1] != '/') try points.append(heap.gpa, '/');
            try points.appendSlice(heap.gpa, heap.strItems(part));
        }
        return @import("build.zig").string(heap, points.items);
    }
    if (tag != .str) return null;
    const original = heap.strItems(input);
    const name = std.mem.trimEnd(u21, original, &.{'/'});
    const slash = std.mem.lastIndexOfScalar(u21, name, '/');
    const base = if (slash) |i| name[i + 1 ..] else name;
    if (eql(u8, word, "dir")) {
        const parent: []const u21 = if (slash) |i| std.mem.trimEnd(u21, name[0..i], &.{'/'}) else &.{};
        return @import("build.zig").string(heap, if (parent.len != 0) parent else if (slash != null or (name.len == 0 and original.len != 0)) &.{'/'} else &.{'.'});
    }
    const extension = std.mem.lastIndexOfScalar(u21, base, '.');
    const split = if (extension) |i| if (i == 0) base.len else i else base.len;
    if (eql(u8, word, "ext")) return @import("build.zig").string(heap, base[split..]);
    if (base.len == 0) return @import("build.zig").string(heap, if (original.len == 0) &.{'.'} else &.{'/'});
    return @import("build.zig").string(heap, if (eql(u8, word, "stem")) base[0..split] else base);
}

fn bits(ctx: *c.Context, word: []const u8, input: Value) c.Error!?Value {
    const heap = ctx.heap();
    if (std.mem.eql(u8, word, "count")) {
        if (heap.tag(input) != .int) return null;
        var buffer: value.integer.Buffer = undefined;
        const n = heap.intView(input, &buffer);
        if (!n.positive) return null;
        var count: usize = 0;
        for (n.limbs) |limb| count += @popCount(limb);
        return try c.integer(heap, count);
    }
    if (heap.tag(input) != .list) return null;
    const args = heap.listItems(input);
    if (args.len != 2 or heap.tag(args[0]) != .int or heap.tag(args[1]) != .int) return null;
    const op = std.StaticStringMap(enum { and_bits, or_bits, xor_bits, shl, shr, not }).initComptime(.{
        .{ "and", .and_bits }, .{ "or", .or_bits }, .{ "xor", .xor_bits }, .{ "shl", .shl }, .{ "shr", .shr }, .{ "not", .not },
    }).get(word) orelse return null;
    const result = switch (op) {
        .and_bits => try value.integer.bitwise(heap, .and_bits, args[0], args[1]),
        .or_bits => try value.integer.bitwise(heap, .or_bits, args[0], args[1]),
        .xor_bits => try value.integer.bitwise(heap, .xor_bits, args[0], args[1]),
        .shl, .shr => blk: {
            const n = std.math.cast(usize, c.asInt(heap, args[1]) orelse return null) orelse return null;
            if (n > 128) return null;
            break :blk try value.integer.shift(heap, if (op == .shl) .left else .right, args[0], n);
        },
        .not => blk: {
            const n = std.math.cast(u7, c.asInt(heap, args[1]) orelse return null) orelse return null;
            if (n == 0 or n > 64) return null;
            const a = c.asInt(heap, args[0]) orelse return null;
            const mask = (@as(i128, 1) << n) - 1;
            if (a < 0 or a > mask) return null;
            break :blk try c.integer(heap, a ^ mask);
        },
    };
    if (c.fits(heap, result, null)) return result;
    heap.release(result);
    return null;
}
