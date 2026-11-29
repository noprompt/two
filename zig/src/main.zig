//! The `two` command. For now it only says what this build can do: the
//! language itself still runs in the OCaml interpreter (interp/).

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

    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try w.print("two {s} (Zig runtime: objects and memory only)\n", .{version});
        return;
    }
    try w.writeAll(
        \\usage: two --version
        \\
        \\This is the Zig runtime, in progress (zig/README.md). It has objects,
        \\memory and the C interface; it cannot run programs yet. Use the
        \\OCaml interpreter in interp/ for that.
        \\
    );
}
