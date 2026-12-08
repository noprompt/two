//! Run and choice-point keys, SipHash coins, and seeded permutations (§7.3, §8).

const std = @import("std");
const Blake2s = std.crypto.hash.blake2.Blake2s256;
const SipHash = std.crypto.auth.siphash.SipHash64(2, 4);

pub const Permutation = @import("seed/prp.zig").Permutation;
pub const shuffle = @import("seed/shuffle.zig").shuffle;

pub const Key = struct {
    words: [4]u64,

    /// Hashes every byte, including embedded NULs and invalid UTF-8.
    pub fn ofSeed(seed: []const u8) Key {
        var hash = Blake2s.init(.{});
        hash.update("two seed\x00");
        hash.update(seed);
        return fromBytes(hash.finalResult());
    }

    pub fn bytes(key: Key) [32]u8 {
        var result: [32]u8 = undefined;
        for (key.words, 0..) |word, i| std.mem.writeInt(u64, result[i * 8 ..][0..8], word, .little);
        return result;
    }

    fn fromBytes(d: [32]u8) Key {
        var key: Key = undefined;
        for (&key.words, 0..) |*word, i| word.* = std.mem.readInt(u64, d[i * 8 ..][0..8], .little);
        return key;
    }

    fn round(key: *Key) void {
        const v0, const v1, const v2, const v3 = key.words;
        const a = v0 +% v1;
        const b = v2 +% v3;
        const c = std.math.rotl(u64, v1, 13) ^ a;
        const d = std.math.rotl(u64, v3, 16) ^ b;
        const e = std.math.rotl(u64, a, 32) +% d;
        const f = b +% c;
        key.words = .{
            e,
            std.math.rotl(u64, c, 17) ^ f,
            std.math.rotl(u64, f, 32),
            std.math.rotl(u64, d, 21) ^ e,
        };
    }

    fn absorb(key: *Key, word: u64) void {
        key.words[3] ^= word;
        key.round();
        key.round();
        key.words[0] ^= word;
    }

    pub fn child(parent: Key, tag: i64, index: i64) Key {
        var key = parent;
        key.absorb(@bitCast(tag));
        key.absorb(@bitCast(index));
        return key;
    }

    pub fn childString(key: Key, address: []const u8) Key {
        var hash = Blake2s.init(.{});
        hash.update(&key.bytes());
        hash.update("\x01");
        hash.update(address);
        return fromBytes(hash.finalResult());
    }

    pub fn digest(key: Key) [32]u8 {
        var result: [32]u8 = undefined;
        Blake2s.hash(&key.bytes(), &result, .{});
        return result;
    }

    pub fn bit(key: Key) bool {
        return key.digest()[0] & 1 != 0;
    }
};

pub fn sipHash24(key: *const [16]u8, message: []const u8) u64 {
    return SipHash.toInt(message, key);
}

pub fn coin(key: *const [16]u8, message: []const u8) bool {
    return sipHash24(key, message) & 1 != 0;
}

test {
    _ = @import("seed/tests.zig");
}
