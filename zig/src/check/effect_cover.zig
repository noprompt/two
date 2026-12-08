//! Check the first 200 answers of each listed run against its inferred effect.
const std = @import("std");
const load = @import("../load.zig");
const syntax = @import("../syntax.zig");
const eval = @import("../eval.zig");
const seed = @import("../seed.zig");
const value = @import("../value.zig");
const summary = @import("summary.zig");
const Project = @import("effect_fixpoint.zig").Project;
const Resolver = @import("../load/resolve.zig").Resolver;

pub fn cover(gpa: std.mem.Allocator, program: *const load.Program, project: *const Project, runs: []const u8, use_index: bool, out: *std.Io.Writer, diag: *load.Diagnostic) !u8 {
    var lines = std.mem.splitScalar(u8, runs, '\n');
    var status: u8 = 0;
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (!try checkRun(gpa, program, project, line[0..space], line[space + 1 ..], use_index, out, diag)) status = 1;
    }
    return status;
}

fn checkRun(gpa: std.mem.Allocator, program: *const load.Program, project: *const Project, spelling: []const u8, pattern: []const u8, use_index: bool, out: *std.Io.Writer, diag: *load.Diagnostic) !bool {
    const heap = program.heap;
    var parse_diag: syntax.Diagnostic = .{};
    defer parse_diag.deinit(gpa);
    var word = syntax.parseWord(gpa, heap, spelling, &parse_diag) catch |err| switch (err) {
        error.InvalidSyntax => return diag.syntaxError(gpa, "", parse_diag),
        else => return err,
    };
    defer word.deinit();
    // The resolver borrows the project's tables and owns only this run's nodes.
    var view = program.*;
    view.arena = .init(gpa);
    defer view.arena.deinit();
    const resolver: Resolver = .{ .program = &view, .allocator = gpa, .diag = diag };
    const resolved = try resolver.entry(word.root);
    var parsed = syntax.parsePattern(gpa, heap, pattern, &parse_diag) catch |err| switch (err) {
        error.InvalidSyntax => return diag.syntaxError(gpa, "", parse_diag),
        else => return err,
    };
    defer parsed.deinit();
    const input_pattern = try resolver.pattern(null, parsed.root, false);
    var ctx: eval.Context = .{ .program = program, .use_index = use_index };
    defer if (ctx.message) |message| gpa.free(message);
    const input = (eval.build(&ctx, input_pattern, null) catch |err| switch (err) {
        error.Runtime => return true,
        error.OutOfMemory => return error.OutOfMemory,
    }) orelse return true;
    defer heap.release(input);

    const key = try std.fmt.allocPrint(view.arena.allocator(), "{s}.{s}", .{ resolved.path, resolved.name });
    const entries = project.lookup(key);
    const stream = eval.Stream.start(&ctx, resolved, input, seed.Key.ofSeed("0")) catch |err| switch (err) {
        error.Runtime => return true,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer stream.destroy(&ctx);
    var all_covered = true;
    for (0..200) |_| {
        const answer = (stream.next(&ctx) catch |err| switch (err) {
            error.Runtime => break,
            error.OutOfMemory => return error.OutOfMemory,
        }) orelse break;
        defer answer.deinit(heap);
        if (try summary.covered(gpa, heap, entries, input, answer.object)) continue;
        all_covered = false;
        try out.print("not covered: {s} ", .{spelling});
        try value.write(heap, out, input);
        try out.writeAll(" gave ");
        try value.write(heap, out, answer.object);
        try out.writeByte('\n');
    }
    return all_covered;
}
