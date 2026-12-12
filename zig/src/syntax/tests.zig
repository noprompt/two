const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const testing = std.testing;
const allocator = testing.allocator;

// Literal spellings and diagnostics captured from OCaml two --fmt /dev/stdin.
test "lex numeric spellings, byte payloads and width adjacency" {
    const source =
        \\.lex { get < -00042 001.20E+003 x"AB cd" b"A\x00\n" 1^u0008 > }
    ;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(allocator);
    const tokens = try syntax.lexer.tokenize(arena.allocator(), source, allocator, &diag);
    try testing.expectEqualStrings("-42", tokens[4].kind.number);
    try testing.expectEqualStrings("001.20e003", tokens[5].kind.float);
    try testing.expectEqualStrings("\xab\xcd", tokens[6].kind.bytes);
    try testing.expectEqualStrings("A\x00\n", tokens[7].kind.bytes);
    try testing.expectEqual(@as(u62, 8), tokens[9].kind.int_type.bits);
    try testing.expect(!tokens[9].ws);
    try testing.expect(tokens[10].ws);
    try testing.expectEqual(.eof, tokens[tokens.len - 1].kind);
    try expectFormat(source, ".lex\n{ get <-42 001.20e003 x\"abcd\" x\"41000a\" 1^u8> }\n");
}

test "lexer error quotes the whole malformed number and its line" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(allocator);
    const got = syntax.lexer.tokenize(arena.allocator(), "\n.a { get -12E+03oops }\n", allocator, &diag);
    try testing.expectError(error.InvalidSyntax, got);
    try expectDiagnostic(diag, "line 2: malformed number -12E+03oops\n");
}

test "parse and format comments, controls, repetitions and kind rules" {
    try expectFormat(
        \\/// "header"
        \\.test { get ([1]. [2]) /// many(byte(5) 000 18446744073709551615) ; one (set char(65) | exe std/io!read) }
        \\req std/io
        \\@k { get { get 0 } new { get 1 } get { get 2 } }
    ,
        \\req std/io
        \\
        \\/// "header"
        \\.test
        \\{  get [1 2]
        \\   /// many(byte(5))
        \\;  one (  set char(65)
        \\       |  exe std/io!read ) }
        \\
        \\@k
        \\{  new
        \\   { get 1 }
        \\
        \\   get
        \\   { get 2 } }
        \\
    );
}

test "standalone pattern and word results borrow from owned source" {
    var heap = value.Heap.init(allocator);
    defer heap.deinit();
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(allocator);
    {
        var source = "std/io!read".*;
        var word = try syntax.parseWord(allocator, &heap, &source, &diag);
        defer word.deinit();
        @memset(&source, 0);
        try testing.expectEqualStrings("std/io", word.root.path);
        try testing.expectEqualStrings("!read", word.root.name);

        var pattern = try syntax.parsePattern(allocator, &heap, "1 . (2 . 999999999999999999999999)", &diag);
        defer pattern.deinit();
        try testing.expectEqual(.cat, pattern.root.operation.op);
        try testing.expectEqual(@as(usize, 3), pattern.root.operation.items.len);
        try testing.expectEqual(@as(usize, 1), heap.live);
    }
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "parser diagnostics and literal cleanup after parse failure" {
    const cases = [_][2][]const u8{
        .{ ".a { get char()\n}\n", "line 2: char( takes exactly one pattern\n" },
        .{ ".a { get \"bad\xff\"\n}\n", "line 2: a string literal is not valid UTF-8\n" },
        .{ ".a { get many(1 -1 ?'max)\n}\n", "line 2: many(p n m) needs 0 ≤ n\n" },
        .{ ".a { get <99999999999999999999999 x\"aa\"> }\n.b {get char()\n}", "line 3: char( takes exactly one pattern\n" },
    };
    for (cases) |case| {
        var heap = value.Heap.init(allocator);
        defer heap.deinit();
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(allocator);
        try testing.expectError(error.InvalidSyntax, syntax.parseProgram(allocator, &heap, case[0], &diag));
        try expectDiagnostic(diag, case[1]);
        try testing.expectEqual(@as(usize, 0), heap.live);
    }
}

fn expectDiagnostic(diag: syntax.Diagnostic, expected: []const u8) !void {
    const got = try std.fmt.allocPrint(allocator, "line {d}: {s}\n", .{ diag.line, diag.message });
    defer allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn expectFormat(source: []const u8, expected: []const u8) !void {
    var heap = value.Heap.init(allocator);
    defer heap.deinit();
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(allocator);
    {
        var document = try syntax.parseProgram(allocator, &heap, source, &diag);
        defer document.deinit();
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        try syntax.formatProgram(allocator, &document, &output.writer, &diag);
        try testing.expectEqualStrings(expected, output.written());
    }
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "all parser allocation failures release owned literals and syntax" {
    var counter = testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    try parseWithAllocator(counter.allocator());
    for (0..counter.alloc_index) |index| {
        var failing = testing.FailingAllocator.init(allocator, .{
            .fail_index = index,
            .resize_fail_index = 0,
        });
        // Arena growth can recover from a failed allocation by retrying with
        // a smaller chunk. Either outcome must free all allocations.
        parseWithAllocator(failing.allocator()) catch |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn parseWithAllocator(gpa: std.mem.Allocator) !void {
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    defer std.debug.assert(heap.live == 0);
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(gpa);
    const source = ".a { get <999999999999999999999999999 x\"aabb\" many([1 2])> }";
    var document = try syntax.parseProgram(gpa, &heap, source, &diag);
    defer document.deinit();
}
