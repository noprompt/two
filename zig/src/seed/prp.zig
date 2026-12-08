//! Swap-or-not on nonnegative integer domains. Rounds are prepared once per
//! choice point so each rank can be visited independently.

const std = @import("std");
const seed = @import("../seed.zig");
const value = @import("../value.zig");
const Heap = value.Heap;
const Value = value.Value;
const big = std.math.big;
const Allocator = std.mem.Allocator;
const Int = big.int.Managed;

const Round = struct {
    offset: Value,
    coin_key: [16]u8,
};

pub const Permutation = struct {
    size: Value,
    rounds: []const Round,

    /// Takes ownership of size, including on allocation failure.
    pub fn init(heap: *Heap, key: seed.Key, size: Value) Allocator.Error!Permutation {
        errdefer heap.release(size);
        var size_buffer: value.integer.Buffer = undefined;
        const n = heap.intView(size, &size_buffer);
        if (n.orderAgainstScalar(1) != .gt) return .{ .size = size, .rounds = &.{} };

        const bits = n.bitCountAbs();
        const rounds = try heap.gpa.alloc(Round, 6 * bits + 6);
        errdefer heap.gpa.free(rounds);
        var initialized: usize = 0;
        errdefer for (rounds[0..initialized]) |round| heap.release(round.offset);

        var divisor = try Int.initCapacity(heap.gpa, n.limbs.len);
        defer divisor.deinit();
        @memcpy(divisor.limbs[0..n.limbs.len], n.limbs);
        divisor.setMetadata(true, n.limbs.len);
        var random = try Int.init(heap.gpa);
        defer random.deinit();
        var block = try Int.init(heap.gpa);
        defer block.deinit();
        var quotient = try Int.init(heap.gpa);
        defer quotient.deinit();
        var remainder = try Int.init(heap.gpa);
        defer remainder.deinit();

        for (rounds, 0..) |*round, r| {
            try random.set(0);
            for (0..std.math.divCeil(usize, bits + 64, 256) catch unreachable) |i| {
                const digest = key.child(@intCast(r), @intCast(i)).digest();
                try block.set(std.mem.readInt(u256, &digest, .little));
                try random.shiftLeft(&random, 256);
                try random.bitOr(&random, &block);
            }
            try quotient.divTrunc(&remainder, &random, &divisor);
            round.* = .{
                .offset = try heap.intConst(remainder.toConst()),
                .coin_key = key.child(1000, @intCast(r)).digest()[0..16].*,
            };
            initialized += 1;
        }
        return .{ .size = size, .rounds = rounds };
    }

    pub fn deinit(permutation: *Permutation, heap: *Heap) void {
        for (permutation.rounds) |round| heap.release(round.offset);
        if (permutation.rounds.len != 0) heap.gpa.free(permutation.rounds);
        heap.release(permutation.size);
        permutation.* = undefined;
    }

    /// Borrows the index and returns an owned result. For sizes above one,
    /// the index must be in [0, size).
    pub fn at(permutation: *const Permutation, heap: *Heap, index: Value) Allocator.Error!Value {
        return permutation.apply(heap, index, false);
    }

    /// Inverts at by visiting the same involutions in reverse order.
    pub fn rank(permutation: *const Permutation, heap: *Heap, index: Value) Allocator.Error!Value {
        return permutation.apply(heap, index, true);
    }

    fn apply(permutation: *const Permutation, heap: *Heap, index: Value, inverse: bool) Allocator.Error!Value {
        if (permutation.rounds.len == 0) return heap.retain(index);
        var size_buffer: value.integer.Buffer = undefined;
        var index_buffer: value.integer.Buffer = undefined;
        const n = heap.intView(permutation.size, &size_buffer);
        var x = heap.intView(index, &index_buffer);
        std.debug.assert(x.positive and x.order(n) == .lt);

        const capacity = n.limbs.len + 1;
        var local_limbs: [10]big.Limb = undefined;
        const limbs = if (2 * capacity <= local_limbs.len)
            local_limbs[0 .. 2 * capacity]
        else
            try heap.gpa.alloc(big.Limb, 2 * capacity);
        defer if (2 * capacity > local_limbs.len) heap.gpa.free(limbs);

        // Zarith on the 64-bit reference pads Z.to_bits to full 64-bit limbs.
        // The explicit small-index encoding in Prp.coin is also eight bytes.
        const message_capacity = 8 * ((n.bitCountAbs() + 63) / 64);
        var local_message: [32]u8 = undefined;
        const message = if (message_capacity <= local_message.len)
            local_message[0..message_capacity]
        else
            try heap.gpa.alloc(u8, message_capacity);
        defer if (message_capacity > local_message.len) heap.gpa.free(message);

        var partner = big.int.Mutable.init(limbs[0..capacity], 0);
        var scratch = big.int.Mutable.init(limbs[capacity..], 0);
        for (0..permutation.rounds.len) |step| {
            const r = if (inverse) permutation.rounds.len - 1 - step else step;
            const round = permutation.rounds[r];
            var offset_buffer: value.integer.Buffer = undefined;
            partner.sub(heap.intView(round.offset, &offset_buffer), x);
            if (!partner.positive) partner.add(partner.toConst(), n);
            const hi = if (x.order(partner.toConst()) == .lt) partner.toConst() else x;
            const length = 8 * @max(1, (hi.bitCountAbs() + 63) / 64);
            const limb_bytes = @sizeOf(big.Limb);
            @memset(message[0..length], 0);
            for (hi.limbs, 0..) |limb, i| {
                std.mem.writeInt(big.Limb, message[i * limb_bytes ..][0..limb_bytes], limb, .little);
            }
            if (seed.coin(&round.coin_key, message[0..length])) {
                x = partner.toConst();
                std.mem.swap(big.int.Mutable, &partner, &scratch);
            }
        }
        return heap.intConst(x);
    }
};
