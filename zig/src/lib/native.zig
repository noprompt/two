//! Native pure words used by the evaluator.
const std = @import("std");
const abi = @import("abi.zig");
const Value = abi.Value;

// Use the same platform libm entry points as OCaml for f64 native words.
extern "m" fn pow(x: f64, y: f64) f64;
extern "m" fn atan2(y: f64, x: f64) f64;
extern "c" fn two_libm_fmod(x: f64, y: f64) f64;
extern "c" fn two_libm_exp(x: f64) f64;
extern "c" fn two_libm_log(x: f64) f64;
extern "c" fn two_libm_sin(x: f64) f64;
extern "c" fn two_libm_cos(x: f64) f64;
extern "c" fn two_libm_tan(x: f64) f64;
extern "m" fn asin(x: f64) f64;
extern "m" fn acos(x: f64) f64;
extern "m" fn atan(x: f64) f64;

pub fn run(heap: *const abi.Values, name: []const u8, input: Value) abi.Error!?Value {
    const eql = struct {
        fn call(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.call;
    const tag = heap.tag(input);
    const args = if (tag == .list) heap.listItems(input) else &.{};
    if (std.mem.startsWith(u8, name, "std/text.")) return @import("text.zig").run(heap, name["std/text.".len..], input);
    if (std.mem.startsWith(u8, name, "std/vec.")) return @import("vector.zig").run(heap, name["std/vec.".len..], input);
    if (std.mem.startsWith(u8, name, "std/time.")) return @import("time.zig").run(heap, name["std/time.".len..], input);
    if (std.mem.startsWith(u8, name, "std/path.")) return paths(heap, name["std/path.".len..], input);
    if (std.mem.startsWith(u8, name, "std/bits.")) return bits(heap, name["std/bits.".len..], input);
    if (std.mem.startsWith(u8, name, "std/float.")) return floats(heap, name["std/float.".len..], input);
    if (eql(name, "std/bytes.length")) {
        if (tag != .bytes) return null;
        return try heap.integer(heap.bytesItems(input).len);
    }
    if (eql(name, "std/bytes.list")) {
        if (tag != .bytes) return null;
        const bytes = heap.bytesItems(input);
        const items = try heap.gpa.alloc(Value, bytes.len);
        defer heap.gpa.free(items);
        for (bytes, items, 0..) |b, *item, i| {
            item.* = heap.int(b) catch |err| {
                heap.releaseAll(items[0..i]);
                return err;
            };
        }
        return try heap.list(items);
    }
    if (eql(name, "std/bytes.from-list")) {
        if (tag != .list) return null;
        const bytes = try heap.gpa.alloc(u8, args.len);
        defer heap.gpa.free(bytes);
        for (args, bytes) |arg, *b| b.* = std.math.cast(u8, heap.asInt(arg) orelse return null) orelse return null;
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
        const i = std.math.cast(usize, heap.asInt(args[1]) orelse return null) orelse return null;
        if (!slice) return if (i < bytes.len) try heap.int(bytes[i]) else null;
        const j = std.math.cast(usize, heap.asInt(args[2]) orelse return null) orelse return null;
        return if (i <= j and j <= bytes.len) try heap.slice(args[0], i, j - i) else null;
    }
    if (std.mem.startsWith(u8, name, "std/int.")) {
        const word = name["std/int.".len..];
        const with_base = std.mem.endsWith(u8, word, "-base");
        if (with_base and args.len != 2) return null;
        const base = if (with_base) std.math.cast(u8, heap.asInt(args[1]) orelse return null) orelse return null else 10;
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
            return try heap.integer(number);
        }
        return if (heap.tag(v) == .int) try heap.intText(v, base) else null;
    }
    return null;
}

fn textValue(heap: *const abi.Values, text: []const u8) abi.Error!?Value {
    return try heap.strUtf8(text);
}

fn floats(heap: *const abi.Values, word: []const u8, input: Value) abi.Error!?Value {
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
        .e => return try heap.float(two_libm_exp(1)),
        .from_int => return if (tag == .int) heap.numeric(.to_float, input, 0, 0) else null,
        .from_bits => {
            const n = std.math.cast(u64, heap.asInt(input) orelse return null) orelse return null;
            return try heap.float(@bitCast(n));
        },
        .parse => {
            if (tag != .str) return null;
            const points = heap.strItems(input);
            if (points.len == 0) return null;
            const text = try heap.gpa.alloc(u8, points.len);
            defer heap.gpa.free(text);
            for (points, text) |cp, *b| b.* = std.math.cast(u8, cp) orelse return null;
            if (!std.mem.eql(u8, text, "inf") and !std.mem.eql(u8, text, "-inf") and !std.mem.eql(u8, text, "nan")) {
                for (text) |b| if (!std.ascii.isDigit(b) and std.mem.indexOfScalar(u8, ".-+eE", b) == null) return null;
            }
            const n = try heap.parseFloat(text);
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
                .pow => try heap.float(pow(a, b)),
                .atan2 => try heap.float(atan2(a, b)),
                .rem => try heap.float(two_libm_fmod(a, b)),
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
        .bits => return try heap.integer(@as(u64, @bitCast(x))),
        .show => {
            const text = try heap.format(input);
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
            return try heap.integer(@intFromFloat(n));
        },
        else => return try heap.float(switch (cmd) {
            .neg => -x,
            .abs => @abs(x),
            .sqrt => @sqrt(x),
            .exp => two_libm_exp(x),
            .log => two_libm_log(x),
            .sin => two_libm_sin(x),
            .cos => two_libm_cos(x),
            .tan => two_libm_tan(x),
            .asin => asin(x),
            .acos => acos(x),
            .atan => atan(x),
            else => unreachable,
        }),
    }
}

fn paths(heap: *const abi.Values, word: []const u8, input: Value) abi.Error!?Value {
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
        return heap.string(points.items);
    }
    if (tag != .str) return null;
    const original = heap.strItems(input);
    if (eql(u8, word, "ext") and original.len > 0 and original[original.len - 1] == '/') return heap.string(&.{});
    const name = std.mem.trimEnd(u21, original, &.{'/'});
    const slash = std.mem.lastIndexOfScalar(u21, name, '/');
    const base = if (slash) |i| name[i + 1 ..] else name;
    if (eql(u8, word, "dir")) {
        const parent: []const u21 = if (slash) |i| std.mem.trimEnd(u21, name[0..i], &.{'/'}) else &.{};
        return heap.string(if (parent.len != 0) parent else if (slash != null or (name.len == 0 and original.len != 0)) &.{'/'} else &.{'.'});
    }
    const extension = std.mem.lastIndexOfScalar(u21, base, '.');
    const split = if (extension) |i| if (i == 0) base.len else i else base.len;
    if (eql(u8, word, "ext")) return heap.string(base[split..]);
    if (base.len == 0) return heap.string(if (original.len == 0) &.{'.'} else &.{'/'});
    return heap.string(if (eql(u8, word, "stem")) base[0..split] else base);
}

fn bits(heap: *const abi.Values, word: []const u8, input: Value) abi.Error!?Value {
    if (std.mem.eql(u8, word, "count")) {
        return if (heap.tag(input) == .int) heap.numeric(.count, input, 0, 0) else null;
    }
    if (heap.tag(input) != .list) return null;
    const args = heap.listItems(input);
    if (args.len != 2 or heap.tag(args[0]) != .int or heap.tag(args[1]) != .int) return null;
    const op = std.StaticStringMap(enum { and_bits, or_bits, xor_bits, shl, shr, not }).initComptime(.{
        .{ "and", .and_bits }, .{ "or", .or_bits }, .{ "xor", .xor_bits }, .{ "shl", .shl }, .{ "shr", .shr }, .{ "not", .not },
    }).get(word) orelse return null;
    const result = switch (op) {
        .and_bits => try heap.numeric(.and_bits, args[0], args[1], 0) orelse return null,
        .or_bits => try heap.numeric(.or_bits, args[0], args[1], 0) orelse return null,
        .xor_bits => try heap.numeric(.xor_bits, args[0], args[1], 0) orelse return null,
        .shl, .shr => blk: {
            const n = std.math.cast(usize, heap.asInt(args[1]) orelse return null) orelse return null;
            if (n > 128) return null;
            break :blk try heap.numeric(if (op == .shl) .shl else .shr, args[0], 0, n) orelse return null;
        },
        .not => blk: {
            const n = std.math.cast(u7, heap.asInt(args[1]) orelse return null) orelse return null;
            if (n == 0 or n > 64) return null;
            const a = heap.asInt(args[0]) orelse return null;
            const mask = (@as(i128, 1) << n) - 1;
            if (a < 0 or a > mask) return null;
            break :blk try heap.integer(a ^ mask);
        },
    };
    if (heap.asInt(result) != null) return result;
    heap.release(result);
    return null;
}
