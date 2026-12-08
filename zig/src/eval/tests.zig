const std = @import("std");
const value = @import("../value.zig");
const load = @import("../load.zig");
const eval = @import("../eval.zig");
const seed = @import("../seed.zig");
const testing = std.testing;

fn run(root: []const u8, name: []const u8, input: []const u8, limit: usize, expected: []const []const u8, runtime_error: ?[]const u8) !void {
    const allocator = testing.allocator;
    var heap = value.Heap.init(allocator);
    defer heap.deinit();
    {
        var diag: load.Diagnostic = .{};
        defer diag.deinit(allocator);
        var program = try load.project(allocator, &heap, testing.io, .{
            .files = &.{},
            .root = root,
            .main = name,
            .input = input,
        }, &diag);
        defer program.deinit();

        var ctx: eval.Context = .{ .program = &program };
        defer if (ctx.message) |message| allocator.free(message);
        const object = (try eval.build(&ctx, program.input.?.root, null)).?;
        defer heap.release(object);
        const stream = try eval.Stream.start(&ctx, program.entry.?, object, seed.Key.ofSeed("0"));
        defer stream.destroy(&ctx);
        var n: usize = 0;
        while (n < limit) : (n += 1) {
            const answer = stream.next(&ctx) catch |err| {
                try testing.expectEqual(error.Runtime, err);
                try testing.expectEqualStrings(runtime_error.?, ctx.message.?);
                break;
            } orelse {
                try testing.expectEqual(null, runtime_error);
                break;
            };
            defer answer.deinit(&heap);
            const printed = try value.toOwned(&heap, answer.object);
            defer allocator.free(printed);
            try testing.expect(n < expected.len);
            try testing.expectEqualStrings(expected[n], printed);
        }
        try testing.expectEqual(expected.len, n);
    }
    try testing.expectEqual(0, heap.live);
}

test "evaluation releases branches after exhaustion, first, failure and die" {
    try run("../examples", "lists.member", "[1 [1 2 1]]", 3, &.{ "1", "1" }, null);
    try run("../examples", "lists.member", "[1 [1 2 1]]", 1, &.{"1"}, null);
    try run("../examples", "lists.member", "[3 [1 2 1]]", 1, &.{}, null);
    try run("../examples", "rand.any-u32", "[]", 1, &.{"133353486"}, null);
    try run("../examples", "patterns.fifo", "[]", 2, &.{"[1 2]"}, null);
    try run("../interp/test", "lang.die-later", "[]", 2, &.{"3"}, null);
    try run("../interp/test", "lang.die", "[]", 1, &.{}, "die: the config file is missing");
    try run("../interp/test", "text.words", "\"  the quick\\t brown \"", 2, &.{"[\"the\" \"quick\" \"brown\"]"}, null);
}
