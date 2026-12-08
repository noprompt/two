//! Fixed-width binary and text encodings used by patterns.
const std = @import("std");
const value = @import("../value.zig");
const c = @import("common.zig");
const Heap = value.Heap;
const Value = value.Value;
const eql = std.mem.eql;

pub fn size(name: []const u8) ?usize {
    if (eql(u8, name, "u8") or eql(u8, name, "i8")) return 1;
    if (name.len < 5 or (name[0] != 'f' and name[0] != 'u' and name[0] != 'i')) return null;
    if (name[0] == 'f' and std.mem.startsWith(u8, name, "utf")) return null;
    return (std.fmt.parseInt(usize, name[1 .. name.len - 2], 10) catch return null) / 8;
}

pub fn encode(heap: *Heap, name: []const u8, v: Value) c.Error!?Value {
    const little = !std.mem.endsWith(u8, name, "be");
    if (size(name)) |len| {
        const bits = len * 8;
        const n: u64 = if (name[0] == 'f') blk: {
            if (heap.tag(v) != .float) return null;
            const x = heap.floatValue(v);
            if (len == 8) break :blk @bitCast(x);
            if (!value.fl.representable(.f32, x)) return null;
            break :blk @as(u32, @bitCast(@as(f32, @floatCast(x))));
        } else blk: {
            if (!c.fits(heap, v, .{ .signed = name[0] == 'i', .bits = @intCast(bits) })) return null;
            break :blk @truncate(@as(u128, @bitCast(c.asInt(heap, v).?)));
        };
        var output: [8]u8 = undefined;
        for (output[0..len], 0..) |*byte, i| byte.* = @truncate(n >> @as(u6, @intCast(8 * if (little) i else len - 1 - i)));
        return try heap.bytes(output[0..len]);
    }
    if (heap.tag(v) != .str) return null;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(heap.gpa);
    for (heap.strItems(v)) |cp| {
        var buf: [4]u8 = undefined;
        const len: usize = if (eql(u8, name, "latin1")) blk: {
            buf[0] = std.math.cast(u8, cp) orelse return null;
            break :blk 1;
        } else if (eql(u8, name, "utf8"))
            std.unicode.utf8Encode(cp, &buf) catch return null
        else blk: {
            const endian: std.builtin.Endian = if (little) .little else .big;
            if (cp < 0x10000) {
                std.mem.writeInt(u16, buf[0..2], @intCast(cp), endian);
                break :blk 2;
            }
            const n = cp - 0x10000;
            std.mem.writeInt(u16, buf[0..2], 0xd800 | @as(u16, @intCast(n >> 10)), endian);
            std.mem.writeInt(u16, buf[2..4], 0xdc00 | @as(u16, @intCast(n & 1023)), endian);
            break :blk 4;
        };
        try output.appendSlice(heap.gpa, buf[0..len]);
    }
    return try heap.bytes(output.items);
}

pub fn decode(heap: *Heap, name: []const u8, bytes: []const u8) c.Error!?Value {
    const little = !std.mem.endsWith(u8, name, "be");
    if (size(name)) |len| {
        if (bytes.len != len) return null;
        var n: u64 = 0;
        for (0..len) |i| n = (n << 8) | bytes[if (little) len - 1 - i else i];
        if (name[0] == 'f') {
            const x: f64 = if (len == 4) @as(f32, @bitCast(@as(u32, @truncate(n)))) else @bitCast(n);
            return try heap.float(x);
        }
        const bits = len * 8;
        const signed: i128 = if (name[0] == 'i' and (n >> @as(u6, @intCast(bits - 1))) != 0)
            @as(i128, n) - (@as(i128, 1) << @as(u7, @intCast(bits)))
        else
            n;
        return try c.integer(heap, signed);
    }
    if (eql(u8, name, "utf8")) return heap.strUtf8(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    var points: std.ArrayList(u21) = .empty;
    defer points.deinit(heap.gpa);
    if (eql(u8, name, "latin1")) {
        for (bytes) |b| try points.append(heap.gpa, b);
    } else {
        if (bytes.len % 2 != 0) return null;
        const endian: std.builtin.Endian = if (little) .little else .big;
        var i: usize = 0;
        while (i < bytes.len) {
            const hi = std.mem.readInt(u16, bytes[i..][0..2], endian);
            i += 2;
            if (hi < 0xd800 or hi > 0xdfff) {
                try points.append(heap.gpa, hi);
                continue;
            }
            if (hi > 0xdbff or i == bytes.len) return null;
            const lo = std.mem.readInt(u16, bytes[i..][0..2], endian);
            i += 2;
            if (lo < 0xdc00 or lo > 0xdfff) return null;
            try points.append(heap.gpa, 0x10000 + ((@as(u21, hi) - 0xd800) << 10) + lo - 0xdc00);
        }
    }
    return @import("build.zig").string(heap, points.items);
}
