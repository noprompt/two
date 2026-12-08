//! Pure text words operate on Unicode code points.
const std = @import("std");
const abi = @import("abi.zig");
const case = @import("case.zig");
const Value = abi.Value;
const Heap = abi.Values;

const names = std.StaticStringMap(enum {
    length,
    chars,
    split,
    join,
    lines,
    words,
    trim,
    trim_start,
    trim_end,
    find,
    contains,
    starts,
    ends,
    replace,
    upper,
    lower,
    repeat,
    reverse,
    at,
    slice,
    pad_start,
    pad_end,
}).initComptime(.{
    .{ "length", .length },       .{ "chars", .chars },     .{ "split", .split },       .{ "join", .join },
    .{ "lines", .lines },         .{ "words", .words },     .{ "trim", .trim },         .{ "trim-start", .trim_start },
    .{ "trim-end", .trim_end },   .{ "find", .find },       .{ "contains", .contains }, .{ "starts", .starts },
    .{ "ends", .ends },           .{ "replace", .replace }, .{ "upper", .upper },       .{ "lower", .lower },
    .{ "repeat", .repeat },       .{ "reverse", .reverse }, .{ "at", .at },             .{ "slice", .slice },
    .{ "pad-start", .pad_start }, .{ "pad-end", .pad_end },
});

pub fn run(heap: *const abi.Values, name: []const u8, input: Value) abi.Error!?Value {
    const command = names.get(name) orelse return null;
    const tag = heap.tag(input);
    var result: std.ArrayList(u21) = .empty;
    defer result.deinit(heap.gpa);
    var parts: std.ArrayList(Value) = .empty;
    defer parts.deinit(heap.gpa);
    defer heap.releaseAll(parts.items);

    switch (command) {
        .length, .chars, .lines, .words, .trim, .trim_start, .trim_end, .upper, .lower, .reverse => {
            if (tag != .str) return null;
            const text = heap.strItems(input);
            switch (command) {
                .length => return try heap.integer(text.len),
                .chars => {
                    for (text, 0..) |_, i| try appendOwned(heap, &parts, try heap.slice(input, i, 1));
                    return try heap.list(take(&parts));
                },
                .lines => {
                    var begin: usize = 0;
                    while (begin < text.len) {
                        const end = std.mem.indexOfScalarPos(u21, text, begin, '\n') orelse text.len;
                        const cut = if (end > begin and text[end - 1] == '\r') end - 1 else end;
                        try appendOwned(heap, &parts, try heap.slice(input, begin, cut - begin));
                        begin = end + 1;
                    }
                    return try heap.list(take(&parts));
                },
                .words, .trim, .trim_start, .trim_end => {
                    var begin: usize = 0;
                    var end = text.len;
                    if (command != .trim_end) while (begin < end and isSpace(text[begin])) {
                        begin += 1;
                    };
                    if (command == .words) {
                        while (begin < end) {
                            var stop = begin;
                            while (stop < end and !isSpace(text[stop])) : (stop += 1) {}
                            try appendOwned(heap, &parts, try heap.slice(input, begin, stop - begin));
                            begin = stop;
                            while (begin < end and isSpace(text[begin])) : (begin += 1) {}
                        }
                        return try heap.list(take(&parts));
                    }
                    if (command != .trim_start) while (end > begin and isSpace(text[end - 1])) {
                        end -= 1;
                    };
                    return try heap.slice(input, begin, end - begin);
                },
                .upper, .lower, .reverse => {
                    const points = try heap.gpa.alloc(u21, text.len);
                    defer heap.gpa.free(points);
                    for (points, 0..) |*cp, i| cp.* = switch (command) {
                        .upper => mapped(&case.upper, text[i]),
                        .lower => mapped(&case.lower, text[i]),
                        .reverse => text[text.len - 1 - i],
                        else => unreachable,
                    };
                    return heap.string(points);
                },
                else => unreachable,
            }
        },
        else => {},
    }

    if (tag != .list) return null;
    const args = heap.listItems(input);
    const expected: usize = switch (command) {
        .replace, .slice, .pad_end, .pad_start => 3,
        else => 2,
    };
    if (args.len != expected) return null;
    if (command == .join) {
        if (heap.tag(args[0]) != .list or heap.tag(args[1]) != .str) return null;
        const sep = heap.strItems(args[1]);
        for (heap.listItems(args[0]), 0..) |part, i| {
            if (heap.tag(part) != .str) return null;
            if (i != 0) try result.appendSlice(heap.gpa, sep);
            try result.appendSlice(heap.gpa, heap.strItems(part));
        }
        return heap.string(result.items);
    }
    if (heap.tag(args[0]) != .str) return null;
    const text = heap.strItems(args[0]);
    switch (command) {
        .at, .slice, .repeat, .pad_start, .pad_end => {
            const n = index(heap, args[1]) orelse return null;
            switch (command) {
                .at => return if (n < text.len) try heap.slice(args[0], n, 1) else null,
                .slice => {
                    const end = index(heap, args[2]) orelse return null;
                    return if (n <= end and end <= text.len) try heap.slice(args[0], n, end - n) else null;
                },
                .repeat => {
                    if (n > 100_000_000 / @max(1, text.len)) return null;
                    try result.ensureTotalCapacity(heap.gpa, n * text.len);
                    if (text.len != 0) for (0..n) |_| result.appendSliceAssumeCapacity(text);
                },
                .pad_start, .pad_end => {
                    if (heap.tag(args[2]) != .str or heap.strItems(args[2]).len != 1) return null;
                    if (n <= text.len) return heap.retain(args[0]);
                    const padding = heap.strItems(args[2])[0];
                    try result.ensureTotalCapacity(heap.gpa, n);
                    if (command == .pad_end) result.appendSliceAssumeCapacity(text);
                    for (text.len..n) |_| result.appendAssumeCapacity(padding);
                    if (command == .pad_start) result.appendSliceAssumeCapacity(text);
                },
                else => unreachable,
            }
            return heap.string(result.items);
        },
        else => {},
    }
    if (heap.tag(args[1]) != .str) return null;
    const needle = heap.strItems(args[1]);
    switch (command) {
        .find => return if (std.mem.indexOf(u21, text, needle)) |n| try heap.integer(n) else null,
        .contains => return if (std.mem.indexOf(u21, text, needle) != null) heap.retain(input) else null,
        .starts => return if (std.mem.startsWith(u21, text, needle)) heap.retain(input) else null,
        .ends => return if (std.mem.endsWith(u21, text, needle)) heap.retain(input) else null,
        .replace, .split => {
            if (needle.len == 0) return null;
            if (command == .replace and heap.tag(args[2]) != .str) return null;
            var start: usize = 0;
            while (true) {
                const found = std.mem.indexOfPos(u21, text, start, needle);
                const end = found orelse text.len;
                if (command == .split) {
                    try appendOwned(heap, &parts, try heap.slice(args[0], start, end - start));
                } else {
                    try result.appendSlice(heap.gpa, text[start..end]);
                    if (found != null) try result.appendSlice(heap.gpa, heap.strItems(args[2]));
                }
                if (found == null) break;
                start = end + needle.len;
            }
            return if (command == .split) try heap.list(take(&parts)) else heap.string(result.items);
        },
        else => unreachable,
    }
}

fn index(heap: *const Heap, v: Value) ?usize {
    const n = std.math.cast(usize, heap.asInt(v) orelse return null) orelse return null;
    return if (n <= 100_000_000) n else null;
}

fn appendOwned(heap: *const Heap, list: *std.ArrayList(Value), v: Value) abi.Error!void {
    errdefer heap.release(v);
    try list.append(heap.gpa, v);
}

fn take(list: *std.ArrayList(Value)) []const Value {
    const owned = list.items;
    list.items.len = 0;
    return owned;
}

fn mapped(table: []const case.Range, cp: u21) u21 {
    var lo: usize = 0;
    var hi = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = table[mid];
        if (cp < r.start) {
            hi = mid;
        } else if (cp > r.end) {
            lo = mid + 1;
        } else {
            return if ((cp - r.start) % r.stride == 0) @intCast(@as(i32, cp) + r.delta) else cp;
        }
    }
    return cp;
}

fn isSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0d,
        0x20,
        0x85,
        0xa0,
        0x1680,
        0x2000...0x200a,
        0x2028,
        0x2029,
        0x202f,
        0x205f,
        0x3000,
        => true,
        else => false,
    };
}
