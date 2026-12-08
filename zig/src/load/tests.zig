const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const resolve = @import("resolve.zig");
const builtin = @import("builtins.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const testing = std.testing;
const allocator = testing.allocator;

fn source(program: *resolve.Program, path: []const u8, text: []const u8) !void {
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(allocator);
    const document = try syntax.parseProgram(allocator, program.heap, text, &diag);
    try program.addSource(path, document);
}

fn expectError(path: []const u8, text: []const u8, expected: []const u8) !void {
    var heap = value.Heap.init(allocator);
    defer heap.deinit();
    {
        var program = resolve.Program.init(allocator, &heap);
        defer program.deinit();
        try source(&program, path, text);
        var diag: Diagnostic = .{};
        defer diag.deinit(allocator);
        const resolver: resolve.Resolver = .{ .program = &program, .allocator = allocator, .diag = &diag };
        try testing.expectError(error.InvalidProgram, resolver.resolve());
        try testing.expectEqualStrings(expected, diag.message);
    }
    try testing.expectEqual(0, heap.live);
}

test "resolution diagnostics from the OCaml runner" {
    try expectError("missing-req", ".x { exe a.twice }", "error: module missing-req uses a without requiring it: add req a\n");
    try expectError("set-cycle", "^a ^b\n^b ^a", "error: the set set-cycle^a refers to itself without consuming anything: set-cycle^a → set-cycle^b → set-cycle^a\n");
    try expectError("charset-old", ".x { get ^digit }", "error: unknown set digit in module charset-old; the character sets live in modules now: std/ascii^digit or std/unicode^digit (with req)\n");
    try expectError("pure-calls-effect", "req std/io\n.x { exe std/io!print }", "error: the pure word pure-calls-effect.x calls the effect word std/io.!print; make it an effect word (!x)\n");
}

test "resolved words, kinds, symbols and set patterns stay alive with the program" {
    var heap = value.Heap.init(allocator);
    defer heap.deinit();
    {
        var program = resolve.Program.init(allocator, &heap);
        defer program.deinit();
        try source(&program, "", builtin.prelude);
        try source(&program, "mod/a",
            \\req std/ascii
            \\^tree ^([] . [in(^tree)])
            \\^digits std/ascii^digit
            \\.word { get [?/x :ok @mut/v 18446744073709551616] }
        );
        try source(&program, "app",
            \\req mod/a
            \\.main { exe mod/a.word }
        );
        var diag: Diagnostic = .{};
        defer diag.deinit(allocator);
        const resolver: resolve.Resolver = .{ .program = &program, .allocator = allocator, .diag = &diag };
        try resolver.resolve();

        const call = program.word("app.main").?.block.exe;
        try testing.expect(call.absolute);
        try testing.expectEqualStrings("mod/a", call.path);
        try testing.expectEqualStrings("word", call.name);
        const items = program.word("mod/a.word").?.block.get.operation.items;
        const symbol = items[1].list_item.symbol;
        try testing.expect(symbol.absolute);
        try testing.expectEqualStrings("mod/a", symbol.path);
        const kind = items[2].list_item.custom.kind;
        try testing.expect(kind.absolute);
        try testing.expectEqualStrings("", kind.path);
        try testing.expect(program.kind("@mut").?[0] != null);
        try testing.expect(program.hasBuiltinSet("std/unicode^id-start"));
        try testing.expectEqualStrings("std/ascii", program.declaredSet("mod/a^digits").?.in.set_ref.path);
        try testing.expect(program.declaredSet("mod/a^tree").?.* == .operation);
        try testing.expect(heap.live > 0);
    }
    try testing.expectEqual(0, heap.live);
}
