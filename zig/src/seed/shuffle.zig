//! Fisher–Yates using the OCaml 5.2 Random.State stream used by Prp.shuffle.

const std = @import("std");
const Key = @import("../seed.zig").Key;
const Md5 = std.crypto.hash.Md5;
const max_draw = (1 << 30) - 1;

/// Reorders the caller's slice in place. OCaml Random.State.int uses 30-bit draws.
pub fn shuffle(key: Key, items: anytype) error{ShuffleTooLarge}!void {
    if (items.len > max_draw) return error.ShuffleTooLarge;
    if (items.len < 2) return;
    var random = Random.init(key);
    var i = items.len - 1;
    while (i > 0) : (i -= 1) {
        const j = random.below(i + 1);
        const saved = items[i];
        items[i] = items[j];
        items[j] = saved;
    }
}

const Random = struct {
    increment: u64,
    lcg: u64,
    x0: u64,
    x1: u64,

    fn init(key: Key) Random {
        const digest = key.digest();
        var input: [65]u8 = undefined;
        for (0..8) |i| {
            const word = std.mem.readInt(u32, digest[i * 4 ..][0..4], .little);
            std.mem.writeInt(u64, input[i * 8 ..][0..8], word, .little);
        }
        var first: [16]u8 = undefined;
        var second: [16]u8 = undefined;
        input[64] = 1;
        Md5.hash(&input, &first, .{});
        input[64] = 2;
        Md5.hash(&input, &second, .{});
        const x0 = std.mem.readInt(u64, second[0..8], .little);
        const x1 = std.mem.readInt(u64, second[8..16], .little);
        return .{
            .increment = std.mem.readInt(u64, first[0..8], .little) | 1,
            .lcg = std.mem.readInt(u64, first[8..16], .little),
            .x0 = if (x0 == 0) 1 else x0,
            .x1 = if (x1 == 0) 2 else x1,
        };
    }

    // L64X128 from Steele and Vigna, OOPSLA 2021.
    fn next(state: *Random) u64 {
        var z = state.lcg +% state.x0;
        z = (z ^ (z >> 32)) *% 0xdaba0b6eb09322e3;
        z = (z ^ (z >> 32)) *% 0xdaba0b6eb09322e3;
        state.lcg = state.lcg *% 0xd1342543de82ef95 +% state.increment;
        const x = state.x1 ^ state.x0;
        state.x0 = std.math.rotl(u64, state.x0, 24) ^ x ^ (x << 16);
        state.x1 = std.math.rotl(u64, x, 37);
        return z ^ (z >> 32);
    }

    fn below(state: *Random, bound: usize) usize {
        while (true) {
            const draw: usize = @intCast(state.next() & max_draw);
            const result = draw % bound;
            if (draw - result <= max_draw - bound + 1) return result;
        }
    }
};
