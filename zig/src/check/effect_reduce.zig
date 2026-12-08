//! Bounded summary reduction (effects.ml's shrink).
const std = @import("std");
const value = @import("../value.zig");
const term = @import("term.zig");
const summary = @import("summary.zig");
const format = @import("effect_format.zig");

const Allocator = std.mem.Allocator;
const Entry = summary.Entry;
const Error = format.Error;

const max_entries = 12;
const per_skeleton = 3;

const Candidate = struct {
    entry: Entry,
    printed: []const u8,
    skeleton: []const u8,
};

fn topOf(terms: term.Terms, h: term.Substitution, t: term.Term) Allocator.Error![]const u8 {
    return switch (try terms.normalize(h, t)) {
        .variable => |id| blk: {
            const s = try terms.shapeOf(h, .{ .variable = id });
            var buf: [6]u8 = undefined;
            var len: usize = 1;
            buf[0] = 'v';
            for ([_]bool{ s.num != null, s.kinds.contains(.string), s.kinds.contains(.list), s.kinds.contains(.set), s.sym != .none }, "nslSy") |include, tag| {
                if (include) {
                    buf[len] = tag;
                    len += 1;
                }
            }
            break :blk try terms.allocator.dupe(u8, buf[0..len]);
        },
        .number, .operation => "n",
        .symbol => |s| s,
        .sequence => |seq| blk: {
            if (seq.kind == .string) break :blk "s";
            if (seq.segments.len != 0 and seq.segments[0] == .atom) {
                const head = try terms.normalize(h, seq.segments[0].atom);
                if (head == .symbol) break :blk try std.fmt.allocPrint(terms.allocator, "l:{s}", .{head.symbol});
            }
            break :blk "l";
        },
        .entry => "e",
        .set => "S",
        .vector => |items| std.fmt.allocPrint(terms.allocator, "v{d}", .{items.len}),
    };
}

pub fn skeleton(terms: term.Terms, entry: Entry) Allocator.Error![]const u8 {
    const input = try topOf(terms, entry.bindings, entry.input);
    const output = try topOf(terms, entry.bindings, entry.output);
    return std.fmt.allocPrint(terms.allocator, "{s}/{s}", .{ input, output });
}

fn candidate(gpa: Allocator, allocator: Allocator, heap: *value.Heap, entry: Entry) Error!Candidate {
    var out: std.Io.Writer.Allocating = .init(allocator);
    try format.write(gpa, heap, entry, &out.writer);
    const terms: term.Terms = .{ .allocator = allocator };
    return Candidate{
        .entry = entry,
        .printed = out.written(),
        .skeleton = try skeleton(terms, entry),
    };
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn eliminate(gpa: Allocator, items: *std.ArrayList(Candidate)) Allocator.Error!void {
    var i: usize = 0;
    while (i < items.items.len) : (i += 1) {
        var j = i + 1;
        while (j < items.items.len) {
            if (equal(items.items[i].printed, items.items[j].printed)) {
                _ = items.orderedRemove(j);
            } else j += 1;
        }
    }
    i = 0;
    while (i < items.items.len) {
        for (items.items, 0..) |other, j| {
            if (j != i and try summary.containsEntry(gpa, other.entry, items.items[i].entry)) {
                _ = items.orderedRemove(i);
                break;
            }
        } else i += 1;
    }
}

fn crowded(items: []const Candidate) bool {
    for (items, 0..) |item, i| {
        var count: usize = 1;
        for (items[i + 1 ..]) |other| {
            if (equal(item.skeleton, other.skeleton)) count += 1;
            if (count > per_skeleton) return true;
        }
    }
    return false;
}

/// Copies the retained entries into the caller's generation. Trial merges
/// use a resettable arena so their terms cannot accumulate across pairs.
pub fn shrink(gpa: Allocator, dest: *term.Terms, heap: *value.Heap, entries: []const Entry) Error![]const Entry {
    var work = std.heap.ArenaAllocator.init(gpa);
    defer work.deinit();
    var trial = std.heap.ArenaAllocator.init(gpa);
    defer trial.deinit();
    const allocator = work.allocator();
    var terms: term.Terms = .{ .allocator = allocator };
    var items: std.ArrayList(Candidate) = .empty;
    try items.ensureTotalCapacity(allocator, entries.len);
    for (entries) |entry| items.appendAssumeCapacity(try candidate(gpa, allocator, heap, entry));
    while (true) {
        try eliminate(gpa, &items);
        if (items.items.len <= max_entries and !crowded(items.items)) break;
        var best: struct { score: usize, i: usize, j: usize } = .{ .score = 0, .i = 0, .j = 1 };
        for (items.items, 0..) |left, i| {
            for (items.items[i + 1 ..], i + 1..) |right, j| {
                defer _ = trial.reset(.retain_capacity);
                var temporary: term.Terms = .{ .allocator = trial.allocator() };
                const merged = try summary.mergeEntries(gpa, &temporary, left.entry, right.entry);
                var out: std.Io.Writer.Allocating = .init(trial.allocator());
                try format.write(gpa, heap, merged, &out.writer);
                const score = out.written().len + @as(usize, if (equal(left.skeleton, right.skeleton)) 100000 else 0);
                if (score > best.score) best = .{ .score = score, .i = i, .j = j };
            }
        }
        const merged = try summary.mergeEntries(gpa, &terms, items.items[best.i].entry, items.items[best.j].entry);
        _ = items.orderedRemove(best.j);
        _ = items.orderedRemove(best.i);
        try items.insert(allocator, 0, try candidate(gpa, allocator, heap, merged));
    }
    const result = try dest.allocator.alloc(Entry, items.items.len);
    for (result, items.items) |*entry, item| entry.* = try summary.copyEntry(gpa, dest, null, item.entry, false);
    return result;
}

test "reduction eliminates duplicates and entries covered by another relation" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: term.Terms = .{ .allocator = arena.allocator() };
    var bindings: term.Substitution = null;
    const shape = @import("shape.zig");
    const x = try terms.fresh(&bindings, shape.top);
    const n: term.Term = .{ .number = shape.integer(7) };
    const m: term.Term = .{ .number = shape.integer(8) };
    const same: Entry = .{ .bindings = bindings, .input = x, .output = x };
    const known: Entry = .{ .bindings = null, .input = n, .output = n };
    const other: Entry = .{ .bindings = null, .input = n, .output = m };
    const result = try shrink(gpa, &terms, &heap, &.{ known, other, same, known });
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqual(other.output.number.order(result[0].output.number), .eq);
    try std.testing.expectEqual(result[1].input.variable, result[1].output.variable);
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}

test "reduction merges a crowded skeleton while preserving aliases" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: term.Terms = .{ .allocator = arena.allocator() };
    const domain = @import("shape.zig");
    const nums = [_]term.Term{
        .{ .number = domain.integer(300) },
        .{ .number = domain.integer(301) },
        .{ .number = domain.integer(302) },
        .{ .number = domain.integer(303) },
    };
    var entries: [nums.len]Entry = undefined;
    for (nums, &entries) |n, *entry| entry.* = .{ .bindings = null, .input = n, .output = n };
    const reduced = try shrink(gpa, &terms, &heap, &entries);
    try std.testing.expectEqual(@as(usize, 1), reduced.len);
    try std.testing.expectEqual(reduced[0].input.variable, reduced[0].output.variable);
    for (entries) |entry| try std.testing.expect(try summary.containsEntry(gpa, reduced[0], entry));
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}
