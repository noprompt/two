//! Exact integer operations on borrowed values.
const std = @import("std");
const Heap = @import("heap.zig").Heap;
const Value = @import("word.zig").Value;
const Int = std.math.big.int.Managed;
const Limb = std.math.big.Limb;

pub const Buffer = [std.math.big.int.calcTwosCompLimbCount(64)]Limb;

pub fn parse(heap: *Heap, digits: []const u8, base: u8) !Value {
    var n = try Int.init(heap.gpa);
    defer n.deinit();
    try n.setString(base, digits);
    return heap.intConst(n.toConst());
}

pub const Operation = enum { add, sub, mul };

pub fn calculate(heap: *Heap, op: Operation, a: Value, b: Value) std.mem.Allocator.Error!Value {
    if (a.isSmall() and b.isSmall()) {
        const x: i128 = a.smallValue();
        const y: i128 = b.smallValue();
        const n = switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
        };
        if (n >= Value.small_min and n <= Value.small_max) return Value.small(@intCast(n));
        var limbs: [std.math.big.int.calcTwosCompLimbCount(128)]Limb = undefined;
        return heap.intConst(std.math.big.int.Mutable.init(&limbs, n).toConst());
    }
    var ab: Buffer = undefined;
    var bb: Buffer = undefined;
    const x = heap.intView(a, &ab);
    const y = heap.intView(b, &bb);
    const capacity = switch (op) {
        .add, .sub => @max(x.limbs.len, y.limbs.len) + 1,
        .mul => x.limbs.len + y.limbs.len,
    };
    const limbs = try heap.gpa.alloc(Limb, capacity);
    defer heap.gpa.free(limbs);
    var result = std.math.big.int.Mutable.init(limbs, 0);
    switch (op) {
        .add => result.add(x, y),
        .sub => result.sub(x, y),
        .mul => result.mulNoAlias(x, y, heap.gpa),
    }
    return heap.intConst(result.toConst());
}

pub const Division = enum { trunc, floor, euclidean };

/// Returns owned quotient and remainder. Euclidean division has a
/// nonnegative remainder even when the divisor is negative.
pub fn divide(heap: *Heap, mode: Division, a: Value, b: Value) ![2]Value {
    var ab: Buffer = undefined;
    var bb: Buffer = undefined;
    var x = try managed(heap, heap.intView(a, &ab));
    defer x.deinit();
    var y = try managed(heap, heap.intView(b, &bb));
    defer y.deinit();
    if (y.eqlZero()) return error.DivisionByZero;
    var q = try Int.init(heap.gpa);
    defer q.deinit();
    var r = try Int.init(heap.gpa);
    defer r.deinit();
    if (mode == .floor) {
        try q.divFloor(&r, &x, &y);
    } else {
        try q.divTrunc(&r, &x, &y);
        if (mode == .euclidean and !r.isPositive() and !r.eqlZero()) {
            try q.addScalar(&q, @as(i32, if (y.isPositive()) -1 else 1));
            y.abs();
            try r.add(&r, &y);
        }
    }
    const quotient = try heap.intConst(q.toConst());
    errdefer heap.release(quotient);
    return .{ quotient, try heap.intConst(r.toConst()) };
}

fn managed(heap: *Heap, n: std.math.big.int.Const) !Int {
    var result = try Int.initCapacity(heap.gpa, n.limbs.len);
    @memcpy(result.limbs[0..n.limbs.len], n.limbs);
    result.setMetadata(n.positive, n.limbs.len);
    return result;
}

pub const BitOp = enum { and_bits, or_bits, xor_bits };

pub fn bitwise(heap: *Heap, op: BitOp, a: Value, b: Value) std.mem.Allocator.Error!Value {
    var ab: Buffer = undefined;
    var bb: Buffer = undefined;
    const x = heap.intView(a, &ab);
    const y = heap.intView(b, &bb);
    const limbs = try heap.gpa.alloc(Limb, @max(x.limbs.len, y.limbs.len) + 1);
    defer heap.gpa.free(limbs);
    var n = std.math.big.int.Mutable.init(limbs, 0);
    switch (op) {
        .and_bits => n.bitAnd(x, y),
        .or_bits => n.bitOr(x, y),
        .xor_bits => n.bitXor(x, y),
    }
    return heap.intConst(n.toConst());
}

pub const Direction = enum { left, right };

pub fn shift(heap: *Heap, dir: Direction, value: Value, bits: usize) std.mem.Allocator.Error!Value {
    var buf: Buffer = undefined;
    const a = heap.intView(value, &buf);
    if (a.eqlZero()) return Value.small(0);
    if (bits == 0) return heap.retain(value);
    const capacity = switch (dir) {
        .left => a.limbs.len + bits / @bitSizeOf(Limb) + 1,
        .right => (a.limbs.len -| (bits / @bitSizeOf(Limb))) + 1,
    };
    const limbs = try heap.gpa.alloc(Limb, capacity);
    defer heap.gpa.free(limbs);
    var n = std.math.big.int.Mutable.init(limbs, 0);
    switch (dir) {
        .left => n.shiftLeft(a, bits),
        .right => n.shiftRight(a, bits),
    }
    return heap.intConst(n.toConst());
}
