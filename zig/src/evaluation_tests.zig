const std = @import("std");
const value = @import("value.zig");
const load = @import("load.zig");
const eval = @import("eval.zig");
const seed = @import("seed.zig");
const testing = std.testing;

fn run(root: []const u8, name: []const u8, input: []const u8, limit: usize, expected: []const []const u8, runtime_error: ?[]const u8) !void {
    const allocator = testing.allocator;
    var vm: @import("ext.zig").Vm = .{ .heap = value.Heap.init(allocator) };
    const heap = &vm.heap;
    defer vm.deinit();
    var registry: @import("ext.zig").Registry = .{ .vm = &vm };
    defer registry.deinit();
    try @import("lib.zig").register(&registry);
    {
        var diag: load.Diagnostic = .{};
        defer diag.deinit(allocator);
        var program = try load.project(allocator, heap, testing.io, .{
            .files = &.{},
            .root = root,
            .main = name,
            .input = input,
            .registry = &registry,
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
            defer answer.deinit(heap);
            const printed = try value.toOwned(heap, answer.object);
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

fn releaseHandle(data: ?*anyopaque) callconv(.c) void {
    const released: *usize = @ptrCast(@alignCast(data.?));
    released.* += 1;
}

const test_handle = value.HandleType{ .name = "test/resource", .release = releaseHandle };

test "effect jobs release captured values and pending mail after die" {
    const allocator = testing.allocator;
    var vm: @import("ext.zig").Vm = .{ .heap = value.Heap.init(allocator) };
    defer vm.deinit();
    var registry: @import("ext.zig").Registry = .{ .vm = &vm };
    defer registry.deinit();
    try @import("lib.zig").register(&registry);
    const heap = &vm.heap;
    const syntax = @import("syntax.zig");
    const Resolver = @import("load/resolve.zig").Resolver;
    const source =
        \\req std/job
        \\!worker { get {1} exe std/job!take }
        \\!child
        \\{ set ?/resource
        \\  job ( die "child stopped" )
        \\  exe std/job!wait
        \\  set [std/job:died "child stopped"]
        \\  get ?/resource }
        \\!parent
        \\{ set ?/resource
        \\  job ( exe !worker )
        \\  set ?/job
        \\  get [?/job ?/resource]
        \\  exe std/job!send
        \\  die "parent stopped" }
    ;
    var load_diag: load.Diagnostic = .{};
    defer load_diag.deinit(allocator);
    var syntax_diag: syntax.Diagnostic = .{};
    defer syntax_diag.deinit(allocator);
    {
        var program = load.Program.init(allocator, heap);
        defer program.deinit();
        program.registry = &registry;
        try program.addSource("life", try syntax.parseProgram(allocator, heap, source, &syntax_diag));
        const resolver: Resolver = .{ .program = &program, .allocator = allocator, .diag = &load_diag };
        try resolver.resolve();
        const baseline = heap.live;
        var released: usize = 0;
        for ([_][]const u8{ "!child", "!parent" }, 1..) |name, expected_releases| {
            program.entry = try resolver.entry(.{ .path = "life", .name = name });
            var ctx: eval.Context = .{ .program = &program };
            defer if (ctx.message) |message| allocator.free(message);
            {
                const input = try heap.handle(&test_handle, &released);
                defer heap.release(input);
                const result = eval.runEffect(&ctx, input, seed.Key.ofSeed("0"));
                if (expected_releases == 1) {
                    try testing.expectEqual(0, try result);
                } else {
                    try testing.expectError(error.Runtime, result);
                    try testing.expectEqualStrings("die: parent stopped", ctx.message.?);
                }
                try testing.expectEqual(expected_releases - 1, released);
            }
            try testing.expectEqual(expected_releases, released);
            try testing.expectEqual(baseline, heap.live);
        }
    }
    try testing.expectEqual(0, heap.live);
}
