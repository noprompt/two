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
        \\{ set ?'resource
        \\  job ( die "child stopped" )
        \\  exe std/job!wait
        \\  set [std/job:died "child stopped"]
        \\  get ?'resource }
        \\!parent
        \\{ set ?'resource
        \\  job ( exe !worker )
        \\  set ?'job
        \\  get [?'job ?'resource]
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

test "nested picks from a listed integer set release the search on cutoff" {
    try run("test/edge", "search.nested-pick", "[^u8]", 1, &.{"search:picked"}, null);
}

test "nested search interleaves and releases suspended branches on cutoff" {
    const root = "test/edge";
    try run(root, "search.unbound-get", "[]", 1, &.{}, null);
    try run(root, "search.nested-pick", "[^u256]", 1, &.{"search:picked"}, null);
    try run(root, "search.nested-splits", "[\"abcdefghijklmnop\"]", 1, &.{"search:split"}, null);
    try run(root, "search.fair", "[0]", 3, &.{ "search:small", "search:large", "search:large" }, null);
    try run(root, "search.diagonal", "[0 0]", 3, &.{ "[0 0]", "[0 1]", "[1 0]" }, null);
}

test "arithmetic matches large integer domains and rounded float runs" {
    const root = "test/edge";
    const wide = "[680564733841876926926749214863536422912^u256]";
    try run(root, "search.wide-sum", wide, 2, &.{"680564733841876926926749214863536422912"}, null);
    try run(root, "search.wide-product", wide, 2, &.{"340282366920938463463374607431768211456"}, null);
    try run(root, "search.extrema", "[1000000]", 1, &.{"search:extreme"}, null);
    try run(root, "search.known-float-max", "0.0", 2, &.{"search:matched"}, null);
    try run(root, "search.known-float-max", "-0.0", 1, &.{}, null);
    try run(root, "search.free-float-max", "1.0", 1, &.{}, "unsupported: matching max( or min( of floats with an unknown operand is not supported yet");
    try run(root, "search.fit-first", "[]", 2, &.{"1.0"}, null);
    try run(root, "search.float-run", "[0.0]", 1, &.{"search:rounded"}, null);
    try run(root, "search.scaled-sum", "18446744073709551615", 3, &.{
        "[1844674407370955161 5]", "[1844674407370955160 15]",
    }, null);
}

test "float parsing and showing preserve the reference edge cases" {
    const root = "test/edge";
    for ([_][]const u8{
        "\"0x1p0\"", "\"-nan\"",
        "\" 1\"",    "\"1.0junk\"",
    }) |input| try run(root, "search.float-parse-show", input, 1, &.{}, null);
    for ([_][2][]const u8{
        .{ "\"1e1000000000000000000\"", "\"inf\"" },
        .{ "\"-1e-1000000000000000000\"", "\"-0.0\"" },
        .{ "\"0e4611686018427387904\"", "\"0.0\"" },
        .{ "\"1e-4611686018427387904\"", "\"0.0\"" },
        .{ "\"-0e99999999999999999999\"", "\"-0.0\"" },
        .{ "\"1e10000\"", "\"inf\"" },
        .{ "\"-1e-10000\"", "\"-0.0\"" },
        .{ "\"-0\"", "\"-0.0\"" },
        .{ "\"nan\"", "\"nan\"" },
        .{ "\"--1\"", "\"1.0\"" },
        .{ "\"--+1\"", "\"1.0\"" },
        .{ "\"22508590318004926877886146288706978124795163538571209121460273328855340322214162e-79\"", "\"2.2508590318004926\"" },
    }) |case| try run(root, "search.float-parse-show", case[0], 2, &.{case[1]}, null);
    try run(root, "std/float.show", "5e-324", 2, &.{"\"5e-324\""}, null);
}
