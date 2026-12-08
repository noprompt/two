//! The `two` command. Evaluation still runs in the OCaml interpreter.

const std = @import("std");
const Io = std.Io;
const two = @import("two");

const version = "0.0.0";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var buf: [1024]u8 = undefined;
    var out: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const w = &out.interface;
    defer w.flush() catch {};

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--fmt")) {
        for (args[2..]) |path| {
            const status = try formatFile(init, w, path);
            if (status != 0) {
                try w.flush();
                std.process.exit(status);
            }
        }
        return;
    }

    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try w.print("two {s} (Zig runtime: values and syntax)\n", .{version});
        return;
    }
    try w.writeAll(
        \\usage: two --version
        \\       two --fmt FILE...
        \\
        \\This is the Zig runtime, in progress (zig/README.md). It has objects,
        \\memory, the C interface and a formatter. To run programs, use the
        \\OCaml interpreter in interp/ for that.
        \\
    );
}

fn formatFile(init: std.process.Init, out: *Io.Writer, path: []const u8) !u8 {
    const file = try Io.Dir.cwd().openFile(init.io, path, .{});
    defer file.close(init.io);
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(init.io, &buffer);
    const source = try reader.interface.allocRemaining(init.gpa, .unlimited);
    defer init.gpa.free(source);

    var heap = two.value.Heap.init(init.gpa);
    defer heap.deinit();
    var diag: two.syntax.Diagnostic = .{};
    defer diag.deinit(init.gpa);
    var document = two.syntax.parseProgram(init.gpa, &heap, source, &diag) catch |err| switch (err) {
        error.InvalidSyntax => return printDiagnostic(init.io, diag),
        else => return err,
    };
    defer document.deinit();
    two.syntax.formatProgram(init.gpa, &document, out, &diag) catch |err| switch (err) {
        error.InvalidSyntax => return printDiagnostic(init.io, diag),
        else => return err,
    };
    return 0;
}

fn printDiagnostic(io: Io, diag: two.syntax.Diagnostic) !u8 {
    var buffer: [1024]u8 = undefined;
    var stderr: Io.File.Writer = .init(.stderr(), io, &buffer);
    if (diag.fatal) {
        try stderr.interface.print("{s}\n", .{diag.message});
    } else {
        try stderr.interface.print("line {d}: {s}\n", .{ diag.line, diag.message });
    }
    try stderr.interface.flush();
    return if (diag.fatal) 2 else 1;
}
