//! Float formats and round-to-nearest, ties-to-even (interp/src/fl.ml).
const std = @import("std");
const Int = std.math.big.int.Managed;
const Allocator = std.mem.Allocator;

pub const Format = enum {
    f8,
    f8e5m2,
    f16,
    f32,
    f64,

    pub fn find(name: []const u8) ?Format {
        if (std.mem.eql(u8, name, "f8e4m3")) return .f8;
        return std.meta.stringToEnum(Format, name);
    }

    const Info = struct { p: i32, emin: i32, emax: i32, max: f64 };

    fn info(fmt: Format) Info {
        return switch (fmt) {
            .f8 => .{ .p = 4, .emin = -6, .emax = 8, .max = 448 },
            .f8e5m2 => .{ .p = 3, .emin = -14, .emax = 15, .max = 57344 },
            .f16 => .{ .p = 11, .emin = -14, .emax = 15, .max = 65504 },
            .f32 => .{ .p = 24, .emin = -126, .emax = 127, .max = 0x1.fffffep127 },
            .f64 => .{ .p = 53, .emin = -1022, .emax = 1023, .max = 0x1.fffffffffffffp1023 },
        };
    }

    pub fn hasInf(fmt: Format) bool {
        return fmt != .f8;
    }

    fn overflow(fmt: Format) f64 {
        return if (fmt.hasInf()) std.math.inf(f64) else fmt.info().max;
    }
};

pub const nan: f64 = @bitCast(@as(u64, 0x7ff8000000000001));

pub fn canon(x: f64) f64 {
    return if (std.math.isNan(x)) nan else x;
}

pub fn key(x: f64) i64 {
    const bits: i64 = @bitCast(canon(x));
    return if (bits < 0) bits ^ std.math.maxInt(i64) else bits;
}

const Dyadic = struct {
    mantissa: u64,
    exponent: i32,
    negative: bool,

    fn from(x: f64) Dyadic {
        const bits: u64 = @bitCast(x);
        const exp: i32 = @intCast((bits >> 52) & 0x7ff);
        return .{
            .mantissa = (bits & 0xfffffffffffff) | (if (exp == 0) @as(u64, 0) else 1 << 52),
            .exponent = @as(i32, @max(exp, 1)) - 1075,
            .negative = bits >> 63 != 0,
        };
    }
};

fn finish(fmt: Format, mantissa: u64, exponent: i32) f64 {
    const x = std.math.ldexp(@as(f64, @floatFromInt(mantissa)), exponent);
    return if (x > fmt.info().max) fmt.overflow() else x;
}

fn signed(x: f64, negative: bool) f64 {
    return if (negative) -x else x;
}

fn roundDyadic(fmt: Format, mantissa: anytype, exponent: i32) f64 {
    const T = @TypeOf(mantissa);
    if (mantissa == 0) return 0;
    const bits: i32 = @intCast(@bitSizeOf(T) - @clz(mantissa));
    const f = fmt.info();
    const e = exponent + bits - 1;
    if (e > f.emax) return fmt.overflow();
    const quantum = @max(e, f.emin) - (f.p - 1);
    const shift = quantum - exponent;
    if (shift > bits) return 0;
    if (shift <= 0) return finish(fmt, @as(u64, @intCast(mantissa)) << @intCast(-shift), quantum);
    const half: T = @as(T, 1) << @intCast(shift - 1);
    const lower = mantissa & (half | (half - 1));
    const whole: u64 = @intCast((mantissa >> @intCast(shift - 1)) >> 1);
    return finish(fmt, whole + @intFromBool(lower > half or (lower == half and whole & 1 != 0)), quantum);
}

pub fn fit(fmt: Format, x: f64) f64 {
    if (std.math.isNan(x)) return canon(x);
    if (std.math.isInf(x)) return signed(fmt.overflow(), std.math.signbit(x));
    if (x == 0 or fmt == .f64) return x;
    const d = Dyadic.from(x);
    return signed(roundDyadic(fmt, d.mantissa, d.exponent), d.negative);
}

pub fn representable(fmt: Format, x: f64) bool {
    return std.math.isNan(x) or fit(fmt, x) == x;
}

pub fn add(fmt: Format, a: f64, b: f64) f64 {
    if (fmt == .f64 or !std.math.isFinite(a) or !std.math.isFinite(b)) return fit(fmt, a + b);
    const x = Dyadic.from(a);
    const y = Dyadic.from(b);
    const exp = @min(x.exponent, y.exponent);
    // A finite double spans bits -1074 through 1023, plus a carry on addition.
    const left = @as(i2100, x.mantissa) << @intCast(x.exponent - exp);
    const right = @as(i2100, y.mantissa) << @intCast(y.exponent - exp);
    const sum = (if (x.negative) -left else left) + (if (y.negative) -right else right);
    return if (sum == 0) a + b else signed(roundDyadic(fmt, @abs(sum), exp), sum < 0);
}

pub fn mul(fmt: Format, a: f64, b: f64) f64 {
    if (fmt == .f64 or !std.math.isFinite(a) or !std.math.isFinite(b) or a == 0 or b == 0)
        return fit(fmt, a * b);
    const x = Dyadic.from(a);
    const y = Dyadic.from(b);
    return signed(roundDyadic(fmt, @as(u128, x.mantissa) * y.mantissa, x.exponent + y.exponent), x.negative != y.negative);
}

/// Round an exact rational with a positive denominator.
pub fn round(gpa: Allocator, fmt: Format, numerator: Int, denominator: Int) !f64 {
    if (numerator.toConst().eqlZero()) return 0;
    var n = try numerator.cloneWithDifferentAllocator(gpa);
    defer n.deinit();
    var d = try denominator.cloneWithDifferentAllocator(gpa);
    defer d.deinit();
    const negative = !n.isPositive();
    n.abs();
    const f = fmt.info();
    var e = @as(i64, @intCast(n.bitCountAbs())) - @as(i64, @intCast(d.bitCountAbs()));
    if (e > f.emax + 1) return signed(fmt.overflow(), negative);
    if (e < f.emin - f.p) return signed(0, negative);
    var tmp = try Int.init(gpa);
    defer tmp.deinit();
    if (e >= 0) {
        try tmp.shiftLeft(&d, @intCast(e));
        if (Int.order(n, tmp) == .lt) e -= 1;
    } else {
        try tmp.shiftLeft(&n, @intCast(-e));
        if (Int.order(tmp, d) == .lt) e -= 1;
    }
    if (e > f.emax) return signed(fmt.overflow(), negative);
    const quantum: i32 = @intCast(@max(e, f.emin) - (f.p - 1));
    if (quantum >= 0) try d.shiftLeft(&d, @intCast(quantum)) else try n.shiftLeft(&n, @intCast(-quantum));
    var remainder = try Int.init(gpa);
    defer remainder.deinit();
    try tmp.divTrunc(&remainder, &n, &d);
    const whole = tmp.toConst().toInt(u64) catch unreachable;
    try remainder.shiftLeft(&remainder, 1);
    const cmp = Int.order(remainder, d);
    return signed(finish(fmt, whole + @intFromBool(cmp == .gt or (cmp == .eq and whole & 1 != 0)), quantum), negative);
}

// For a leading digit at 10^d, match the conservative cutoffs in fl.ml.
fn decimalCutoffs(fmt: Format) struct { lower: i32, upper: i32 } {
    return switch (fmt) {
        .f8 => .{ .lower = -4, .upper = 3 },
        .f8e5m2 => .{ .lower = -6, .upper = 5 },
        .f16 => .{ .lower = -8, .upper = 5 },
        .f32 => .{ .lower = -46, .upper = 39 },
        .f64 => .{ .lower = -324, .upper = 309 },
    };
}

fn decimalExponent(text: []const u8) ?i128 {
    if (text.len == 0) return null;
    const negative = text[0] == '-';
    const digits = text[@intFromBool(negative or text[0] == '+')..];
    if (digits.len == 0) return null;
    var magnitude: i128 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        magnitude = magnitude *| 10 +| (c - '0');
    }
    return if (negative) -magnitude else magnitude;
}

pub fn ofLiteral(gpa: Allocator, fmt: Format, text: []const u8) !?f64 {
    if (std.mem.eql(u8, text, "nan")) return nan;
    if (std.mem.eql(u8, text, "inf")) return if (fmt.hasInf()) std.math.inf(f64) else null;
    if (std.mem.eql(u8, text, "-inf")) return if (fmt.hasInf()) -std.math.inf(f64) else null;
    const negative = std.mem.startsWith(u8, text, "-");
    const body = text[@intFromBool(negative)..];
    if (std.mem.startsWith(u8, body, "0x") or std.mem.startsWith(u8, body, "0X"))
        return fit(fmt, std.fmt.parseFloat(f64, text) catch return null);

    const e_at = std.mem.indexOfAny(u8, body, "eE") orelse body.len;
    const exp = if (e_at == body.len) 0 else decimalExponent(body[e_at + 1 ..]) orelse return null;
    const mant = body[0..e_at];
    const point = std.mem.indexOfScalar(u8, mant, '.') orelse mant.len;
    const digits = try gpa.alloc(u8, mant.len);
    defer gpa.free(digits);
    var combined_len: usize = 0;
    for (mant, 0..) |c, i| {
        if (i == point) continue;
        digits[combined_len] = c;
        combined_len += 1;
    }
    var body_digits = digits[0..combined_len];
    const mantissa_negative = std.mem.startsWith(u8, body_digits, "-");
    if (mantissa_negative) body_digits = body_digits[1..];
    if (std.mem.startsWith(u8, body_digits, "+")) body_digits = body_digits[1..];
    if (std.mem.startsWith(u8, body_digits, "_")) return null;
    var len: usize = 0;
    for (body_digits) |c| {
        if (c == '_') continue;
        if (!std.ascii.isDigit(c)) return null;
        digits[len] = c;
        len += 1;
    }
    const sign = negative != mantissa_negative;
    const significant = std.mem.trimStart(u8, digits[0..len], "0");
    if (significant.len == 0) return signed(0, negative);
    const fractional = mant.len -| (point + 1);
    // A slice length cannot cancel a saturated i128 exponent back into range.
    const offset = @as(i128, significant.len) - @as(i128, fractional) - 1;
    const d10 = exp +| offset;
    const cutoffs = decimalCutoffs(fmt);
    if (d10 >= cutoffs.upper) return signed(fmt.overflow(), sign);
    if (d10 < cutoffs.lower) return signed(0, sign);
    const exponent = d10 - (@as(i128, significant.len) - 1);

    var n = try Int.init(gpa);
    defer n.deinit();
    try n.setString(10, significant);
    var d = try Int.initSet(gpa, 1);
    defer d.deinit();
    var ten = try Int.initSet(gpa, 10);
    defer ten.deinit();
    if (exponent >= 0) {
        try d.pow(&ten, @intCast(exponent));
        try n.mul(&n, &d);
        try d.set(1);
    } else try d.pow(&ten, @intCast(-exponent));
    return signed(try round(gpa, fmt, n, d), sign);
}

/// The ordinal of a finite, representable value. Signed zeros are adjacent.
pub fn index(fmt: Format, x: f64) i64 {
    const f = fmt.info();
    const a = @abs(x);
    const half: i64 = @as(i64, 1) << @intCast(f.p - 1);
    const d = Dyadic.from(a);
    const e = d.exponent + 52;
    const k: i64 = if (e < f.emin)
        @intFromFloat(std.math.ldexp(a, f.p - 1 - f.emin))
    else
        (e - f.emin) * half + @as(i64, @intFromFloat(std.math.ldexp(a, f.p - 1 - e)));
    return if (std.math.signbit(x)) -1 - k else k;
}

pub fn top(fmt: Format) i64 {
    return index(fmt, fmt.info().max);
}

pub fn domainLo(fmt: Format) i64 {
    return -top(fmt) - (if (fmt.hasInf()) @as(i64, 2) else 1);
}

pub fn domainHi(fmt: Format) i64 {
    return top(fmt) + (if (fmt.hasInf()) @as(i64, 2) else 1);
}

pub fn domainIndex(fmt: Format, x: f64) i64 {
    if (std.math.isNan(x)) return domainHi(fmt);
    if (x == -std.math.inf(f64)) return domainLo(fmt);
    if (x == std.math.inf(f64)) return domainHi(fmt) - 1;
    return index(fmt, x);
}

pub fn domainValue(fmt: Format, i: i64) f64 {
    if (i == domainHi(fmt)) return nan;
    if (fmt.hasInf() and i == domainLo(fmt)) return -std.math.inf(f64);
    if (fmt.hasInf() and i == domainHi(fmt) - 1) return std.math.inf(f64);
    return atIndex(fmt, i);
}

pub fn atIndex(fmt: Format, i: i64) f64 {
    const f = fmt.info();
    const k = if (i < 0) -1 - i else i;
    const half: i64 = @as(i64, 1) << @intCast(f.p - 1);
    const block = @divTrunc(k, half);
    const mant = @rem(k, half) + if (block == 0) @as(i64, 0) else half;
    const exp = @as(i32, @intCast(@max(0, block - 1))) + f.emin - (f.p - 1);
    return signed(std.math.ldexp(@as(f64, @floatFromInt(mant)), exp), i < 0);
}

/// The inclusive run of finite inputs mapped to target by a monotone function.
pub fn solve(fmt: Format, context: anytype, comptime eval: fn (@TypeOf(context), f64) f64, target: f64) ?[2]i64 {
    const hi = top(fmt);
    const lo = -1 - hi;
    const descending = key(eval(context, atIndex(fmt, lo))) > key(eval(context, atIndex(fmt, hi)));
    var boundaries: [2]i64 = undefined;
    for (0..2) |i| {
        var a = lo;
        var b = hi + 1;
        while (a < b) {
            const mid: i64 = @intCast(@divFloor(@as(i128, a) + b, 2));
            const k = key(eval(context, atIndex(fmt, if (descending) -1 - mid else mid)));
            if (k > key(target) or (i == 0 and k == key(target))) b = mid else a = mid + 1;
        }
        boundaries[i] = a;
    }
    const a = boundaries[0];
    const b = boundaries[1] - 1;
    if (a > b) return null;
    return if (descending) .{ -1 - b, -1 - a } else .{ a, b };
}
