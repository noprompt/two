//! Pure UTC millisecond and civil date conversions from std/time.
const std = @import("std");
const abi = @import("abi.zig");
const Value = abi.Value;

fn daysFromCivil(year: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + d - 1;
    return era * 146097 + yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy - 719468;
}

fn fields(ms: i64) [7]i64 {
    const days = @divFloor(ms, 86_400_000);
    const rest = @mod(ms, 86_400_000);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ if (m <= 2) y + 1 else y, m, d, @divTrunc(rest, 3_600_000), @mod(@divTrunc(rest, 60_000), 60), @mod(@divTrunc(rest, 1000), 60), @mod(rest, 1000) };
}

fn fromFields(parts: [7]i64) ?i64 {
    const y, const m, const d, const h, const min, const sec, const ms = parts;
    if (@abs(y) >= 1_000_000 or m < 1 or m > 12 or d < 1 or d > 31 or h < 0 or h > 23 or min < 0 or min > 59 or sec < 0 or sec > 59 or ms < 0 or ms > 999) return null;
    const t = daysFromCivil(y, m, d) * 86_400_000 + h * 3_600_000 + min * 60_000 + sec * 1000 + ms;
    const roundtrip = fields(t);
    return if (std.mem.eql(i64, roundtrip[0..3], parts[0..3])) t else null;
}

pub fn run(heap: *const abi.Values, name: []const u8, input: Value) abi.Error!?Value {
    const kind = std.StaticStringMap(enum { date, from_date, iso, parse_iso }).initComptime(.{
        .{ "date", .date }, .{ "from-date", .from_date }, .{ "iso", .iso }, .{ "parse-iso", .parse_iso },
    }).get(name) orelse return null;
    switch (kind) {
        .date, .iso => {
            const ms = heap.asInt(input) orelse return null;
            if (@abs(ms) > 100_000_000_000_000_000) return null;
            const f = fields(@intCast(ms));
            if (kind == .date) {
                var items: [7]Value = undefined;
                for (&items, f, 0..) |*v, n, i| {
                    v.* = heap.int(n) catch |err| {
                        heap.releaseAll(items[0..i]);
                        return err;
                    };
                }
                return try heap.list(&items);
            }
            if (f[0] < 0 or f[0] > 9999) return null;
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
                @as(u64, @intCast(f[0])), @as(u64, @intCast(f[1])), @as(u64, @intCast(f[2])),
                @as(u64, @intCast(f[3])), @as(u64, @intCast(f[4])), @as(u64, @intCast(f[5])),
                @as(u64, @intCast(f[6])),
            }) catch unreachable;
            return heap.strUtf8(text) catch return error.OutOfMemory;
        },
        .from_date => {
            if (heap.tag(input) != .list or heap.listItems(input).len != 7) return null;
            var f: [7]i64 = undefined;
            for (&f, heap.listItems(input)) |*part, v| part.* = std.math.cast(i64, heap.asInt(v) orelse return null) orelse return null;
            return if (fromFields(f)) |n| try heap.int(n) else null;
        },
        .parse_iso => {
            if (heap.tag(input) != .str) return null;
            const parts = heap.strItems(input);
            if (parts.len < 20 or parts.len > 24 or parts.len == 21) return null;
            var buffer: [24]u8 = undefined;
            const text = buffer[0..parts.len];
            for (parts, text) |char, *out| out.* = std.math.cast(u8, char) orelse return null;
            if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != ' ') or text[13] != ':' or text[16] != ':' or text[text.len - 1] != 'Z') return null;
            const starts = [_]usize{ 0, 5, 8, 11, 14, 17 };
            var f: [7]i64 = undefined;
            for (f[0..6], starts) |*out, start| out.* = std.fmt.parseInt(i64, text[start..][0..if (start == 0) 4 else 2], 10) catch return null;
            f[6] = 0;
            if (text.len != 20) {
                if (text[19] != '.') return null;
                const digits = text[20 .. text.len - 1];
                const factor: i64 = switch (digits.len) {
                    1 => 100,
                    2 => 10,
                    else => 1,
                };
                f[6] = (std.fmt.parseInt(i64, digits, 10) catch return null) * factor;
            }
            return if (fromFields(f)) |n| try heap.int(n) else null;
        },
    }
}
