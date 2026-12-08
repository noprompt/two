//! The project-wide iteration from Effects.analyze. Transfer runs one word
//! using the summaries currently visible, including updates in this round.
const std = @import("std");
const load = @import("../load.zig");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const term = @import("term.zig");
const summary = @import("summary.zig");
const format = @import("effect_format.zig");
const reduce = @import("effect_reduce.zig");

const Allocator = std.mem.Allocator;
const Entry = summary.Entry;
const Error = format.Error;

const Word = struct {
    key: []const u8,
    body: syntax.Body,
    arena: std.heap.ArenaAllocator,
    entries: []const Entry = &.{},
    printed: []const []const u8 = &.{},

    fn less(_: void, a: Word, b: Word) bool {
        return textLess({}, a.key, b.key);
    }
};

pub const Project = struct {
    gpa: Allocator,
    words: []Word,
    settled: bool = false,

    pub fn deinit(self: *Project) void {
        for (self.words) |*word| word.arena.deinit();
        self.gpa.free(self.words);
        self.* = undefined;
    }

    /// Summaries borrow their owning word's arena.
    pub fn lookup(self: *const Project, key: []const u8) []const Entry {
        const index = std.sort.binarySearch(Word, self.words, key, compareKey) orelse return &.{};
        return self.words[index].entries;
    }

    pub fn write(self: *const Project, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.words) |word| {
            try out.print("{s}\n", .{word.key});
            if (word.printed.len == 0) {
                try out.writeAll("    {}\n");
                continue;
            }
            for (word.printed, 0..) |entry, i| {
                try out.print("{s}{s}{s}\n", .{
                    if (i == 0) "    {" else "     ",
                    entry,
                    if (i + 1 == word.printed.len) "}" else "",
                });
            }
        }
        if (!self.settled) try out.writeAll("(the analysis did not settle; effects may be incomplete)\n");
    }

    fn compareKey(key: []const u8, word: Word) std.math.Order {
        return std.mem.order(u8, key, word.key);
    }
};

fn textLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sameEffect(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

/// Transfer supplies runWord(terms, summaries, body). Its temporary terms
/// live only for that word's transfer. The result owns the retained entries
/// and borrows keys and bodies from program.
pub fn solve(gpa: Allocator, program: *const load.Program, transfer: anytype) Error!Project {
    var count: usize = 0;
    for (program.words.values()) |word| count += @intFromBool(word.body != .native);
    var result: Project = .{ .gpa = gpa, .words = try gpa.alloc(Word, count) };
    var i: usize = 0;
    for (program.words.keys(), program.words.values()) |key, word| {
        if (word.body == .native) continue;
        result.words[i] = .{ .key = key, .body = word.body, .arena = .init(gpa) };
        i += 1;
    }
    errdefer result.deinit();
    std.mem.sort(Word, result.words, {}, Word.less);
    for (1..41) |round| {
        var changed = false;
        for (result.words) |*word| {
            changed = (try update(gpa, program.heap, &result, word, transfer, round > 20)) or changed;
        }
        if (!changed) {
            result.settled = true;
            break;
        }
    }
    return result;
}

fn update(gpa: Allocator, heap: *value.Heap, project: *const Project, word: *Word, transfer: anytype, keep_old: bool) Error!bool {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var temporary: term.Terms = .{ .allocator = scratch.allocator() };
    const inferred = try transfer.runWord(&temporary, project, word.body);
    const entries = if (keep_old)
        try std.mem.concat(scratch.allocator(), Entry, &.{ word.entries, inferred })
    else
        inferred;

    var next = std.heap.ArenaAllocator.init(gpa);
    var kept = false;
    defer if (!kept) next.deinit();
    var dest: term.Terms = .{ .allocator = next.allocator() };
    const reduced = try reduce.shrink(gpa, &dest, heap, entries);
    const printed = try dest.allocator.alloc([]const u8, reduced.len);
    for (reduced, printed) |entry, *slot| {
        var out: std.Io.Writer.Allocating = .init(dest.allocator);
        try format.write(gpa, heap, entry, &out.writer);
        slot.* = out.written();
    }
    std.mem.sort([]const u8, printed, {}, textLess);
    if (sameEffect(word.printed, printed)) return false;
    word.arena.deinit();
    word.arena = next;
    word.entries = reduced;
    word.printed = printed;
    kept = true;
    return true;
}

test "project iteration revisits an earlier caller after its callee gains an entry" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var program = load.Program.init(gpa, &heap);
    defer program.deinit();
    const caller: syntax.Control = .{ .exe = .{ .path = "example", .name = "z-callee" } };
    const callee: syntax.Control = .{ .get = &.nil };
    try program.words.put(program.arena.allocator(), "example.a-caller", .{ .module = "example", .name = "a-caller", .body = .{ .block = &caller } });
    try program.words.put(program.arena.allocator(), "example.z-callee", .{ .module = "example", .name = "z-callee", .body = .{ .block = &callee } });
    // Insert the caller first but give it the earlier key: the result must
    // be revisited after an initially empty callee summary.
    const Transfer = struct {
        calls: usize = 0,

        fn runWord(self: *@This(), terms: *term.Terms, project: *const Project, body: syntax.Body) Error![]const Entry {
            self.calls += 1;
            if (body.block.* == .exe) return project.lookup("example.z-callee");
            var h: term.Substitution = null;
            const input = try terms.fresh(&h, @import("shape.zig").top);
            return terms.allocator.dupe(Entry, &.{.{ .bindings = h, .input = input, .output = term.Term.seq(.list, &.{}) }});
        }
    };
    var transfer: Transfer = .{};
    var effects = try solve(gpa, &program, &transfer);
    defer effects.deinit();
    try std.testing.expect(effects.settled);
    try std.testing.expectEqual(@as(usize, 1), effects.lookup("example.a-caller").len);
    try std.testing.expectEqual(@as(usize, 6), transfer.calls);
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}
