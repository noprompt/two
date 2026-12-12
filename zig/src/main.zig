//! The `two` command.

const std = @import("std");
const Io = std.Io;
const two = @import("two");
const generated = @import("generated");
const extensions = @import("extensions.zig");

const version = "0.0.0";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var buf: [1024]u8 = undefined;
    var out: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const w = &out.interface;
    defer w.flush() catch {};

    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try w.print("two {s} (Zig runtime)\n", .{version});
        return;
    }
    const status = try run(init, w, args[1..]);
    try w.flush();
    if (status != 0) std.process.exit(status);
}

const usage =
    "usage: two FILE... --main MODULE.WORD [--input PATTERN | --input-file FILE] [--root DIR] [--ext LIBRARY] [--seed TEXT] [--first N] [--quiet] [--no-index] [--stats] [-- ARG...]\n" ++
    "       two --fmt FILE...\n" ++
    "       two --check FILE...\n" ++
    "       two --effects FILE...\n" ++
    "       two --compile FILE... | --compile-report FILE...\n";

fn writeStderr(io: Io, message: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var out: Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
    try out.interface.writeAll(message);
    try out.interface.flush();
}

fn run(init: std.process.Init, out: *Io.Writer, args: []const [:0]const u8) !u8 {
    const arena = init.arena.allocator();
    var libraries: std.ArrayList([:0]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var root: ?[]const u8 = null;
    var entry: ?[]const u8 = if (generated.enabled) generated.entry else null;
    var compile: enum { off, code, report } = .off;
    var input: []const u8 = "[]";
    var format = false;
    var check = false;
    var effects = false;
    var cover: ?[]const u8 = null;
    var lsp = false;
    var quiet = false;
    var stats = false;
    var use_index = true;
    var seed: []const u8 = "0";
    var first: ?usize = null;
    var diag: two.load.Diagnostic = .{};
    defer diag.deinit(init.gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--fmt")) {
            format = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--lsp")) {
            lsp = true;
            break;
        }
        if (std.mem.eql(u8, arg, "--check")) {
            check = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--effects")) {
            effects = true;
            continue;
        }
        if (!generated.enabled and std.mem.eql(u8, arg, "--compile")) {
            compile = .code;
            continue;
        }
        if (!generated.enabled and std.mem.eql(u8, arg, "--compile-report")) {
            compile = .report;
            continue;
        }
        if (std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--stats")) {
            stats = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-index")) {
            use_index = false;
            continue;
        }
        const option = std.StaticStringMap(enum { root, main, input, input_file, seed, first, ext, cover }).initComptime(.{
            .{ "--root", .root },
            .{ "--main", .main },
            .{ "--input", .input },
            .{ "--input-file", .input_file },
            .{ "--seed", .seed },
            .{ "--first", .first },
            .{ "--ext", .ext },
            .{ "--cover", .cover },
        });
        if (option.get(arg)) |kind| {
            if (i + 1 < args.len) {
                i += 1;
                const text = args[i];
                switch (kind) {
                    .ext => try libraries.append(arena, text),
                    .cover => cover = text,
                    .root => root = text,
                    .main => entry = text,
                    .input => input = text,
                    .input_file => input = two.load.readFile(init.io, arena, text) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {
                            if (two.load.fileError(&diag, init.gpa, text, err) == error.OutOfMemory) return error.OutOfMemory;
                            try writeStderr(init.io, diag.message);
                            return diag.status;
                        },
                    },
                    .seed => seed = text,
                    .first => {
                        const n = parseFirst(text) orelse return badFirst(init.io);
                        first = if (n >= 0) @intCast(n) else null;
                    },
                }
                continue;
            }
        }
        if (arg.len > 0 and arg[0] != '-') {
            try files.append(arena, arg);
        } else {
            try writeStderr(init.io, try std.fmt.allocPrint(arena, "unknown argument {s}\n" ++ usage, .{arg}));
            return 2;
        }
    }
    if (format and !lsp) {
        for (files.items) |file| {
            const status = try formatFile(init, out, file);
            if (status != 0) return status;
        }
        return 0;
    }
    if (generated.enabled and files.items.len != 0) {
        try writeStderr(init.io, "error: the compiled program already contains its source files\n");
        return 2;
    }
    // The project root: --root, or the nearest directory from the first
    // file (or the current one) upward that holds two.ton, or the first
    // file's directory. two.ton may name the entry word and extensions.
    if (!lsp and !generated.enabled) {
        const start = if (files.items.len == 0) "." else two.load.config.dirname(files.items[0]);
        var config_heap = two.value.Heap.init(init.gpa);
        defer {
            std.debug.assert(config_heap.live == 0);
            config_heap.deinit();
        }
        const located = two.load.config.locate(arena, &config_heap, init.io, root, start, &diag) catch |err| switch (err) {
            error.InvalidProgram => {
                try writeStderr(init.io, diag.message);
                return if (check or effects or compile != .off) 2 else 1;
            },
            else => |e| return e,
        };
        root = located.root;
        if (entry == null) entry = located.settings.main;
        var from_config: std.ArrayList([:0]const u8) = .empty;
        for (located.settings.ext) |library| {
            const sep = if (located.root.len != 0 and located.root[located.root.len - 1] == '/') "" else "/";
            try from_config.append(arena, if (std.fs.path.isAbsolutePosix(library))
                try arena.dupeSentinel(u8, library, 0)
            else
                try std.fmt.allocPrintSentinel(arena, "{s}{s}{s}", .{ located.root, sep, library }, 0));
        }
        try libraries.insertSlice(arena, 0, from_config.items);
    }
    if (!lsp and !check and !effects and compile == .off and entry == null) {
        try writeStderr(init.io, usage);
        return 2;
    }
    var loaded: extensions.Libraries = .{};
    defer loaded.deinit(init.gpa);
    var vm: two.ext.Vm = .{ .heap = two.value.Heap.init(init.gpa), .args = if (i < args.len) args[i + 1 ..] else &.{} };
    const heap = &vm.heap;
    defer {
        vm.deinit();
        if (generated.enabled or effects or lsp) std.debug.assert(heap.live == 0);
        if (stats and (generated.enabled or libraries.items.len != 0)) {
            var buffer: [64]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "heap.live {d}\n", .{heap.live}) catch unreachable;
            writeStderr(init.io, message) catch {};
        }
    }
    var registry: two.ext.Registry = .{ .vm = &vm };
    defer registry.deinit();
    try two.lib.register(&registry);
    for (libraries.items) |path| {
        if (try loaded.open(init.gpa, &registry, path)) |message| {
            try writeStderr(init.io, try std.fmt.allocPrint(arena, "error: extension {s}: {s}\n", .{ path, message }));
            return 2;
        }
    }
    if (lsp) {
        var buffer: [8192]u8 = undefined;
        var in: Io.File.Reader = .initStreaming(.stdin(), init.io, &buffer);
        try two.lsp.serve(init.gpa, init.io, heap, &registry, &in.interface, out);
        return 0;
    }
    var program = two.load.project(init.gpa, heap, init.io, .{
        .files = files.items,
        .embedded = if (generated.enabled) generated.sources else null,
        .image = if (generated.enabled and libraries.items.len == 0 and !check and !effects and entry != null) generated.loadImage else null,
        .root = root,
        .main = if (check or effects) null else entry,
        .input = input,
        .registry = &registry,
    }, &diag) catch |err| switch (err) {
        error.InvalidProgram => {
            try writeStderr(init.io, diag.message);
            return if (check or effects) 2 else diag.status;
        },
        else => |e| return e,
    };
    defer program.deinit();
    if (effects) {
        var inferred = try two.check.effects(init.gpa, &program);
        defer inferred.deinit();
        if (cover) |path| {
            const runs = two.load.readFile(init.io, arena, path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    if (two.load.fileError(&diag, init.gpa, path, err) == error.OutOfMemory) return error.OutOfMemory;
                    try writeStderr(init.io, diag.message);
                    return 2;
                },
            };
            const status = two.check.cover(init.gpa, &program, &inferred, runs, use_index, out, &diag) catch |err| switch (err) {
                error.InvalidProgram => {
                    try writeStderr(init.io, diag.message);
                    return 2;
                },
                else => return err,
            };
            return status;
        }
        try inferred.write(out);
        return 0;
    }
    if (compile != .off) {
        const words = try two.compile.analyze(arena, &program);
        switch (compile) {
            .off => unreachable,
            .code => try two.compile.emit(out, &program, words, libraries.items.len == 0),
            .report => try two.compile.report(out, words),
        }
        return 0;
    }
    if (check) {
        const warnings = try two.check.analyze(arena, &program);
        for (warnings) |warning| {
            try out.print("{s}: {s}\n    {s}\n", .{ warning.where, warning.message, warning.at });
        }
        try out.print("{d} warning{s}\n", .{ warnings.len, if (warnings.len == 1) "" else "s" });
        return if (warnings.len == 0) 0 else 1;
    }
    var ctx: two.eval.Context = .{ .program = &program, .use_index = use_index };
    defer ctx.lowered.deinit(init.gpa);
    defer ctx.compiled_words.deinit(init.gpa);
    if (generated.enabled) try two.compile.install(&ctx, generated.words);
    defer if (ctx.message) |message| heap.gpa.free(message);
    const status = evaluate(&ctx, out, seed, first, quiet) catch |err| switch (err) {
        error.Runtime => {
            try out.flush();
            try writeStderr(init.io, try std.fmt.allocPrint(arena, "{s}\n", .{ctx.message.?}));
            return 1;
        },
        else => return err,
    };
    if (stats) try writeStderr(init.io, try std.fmt.allocPrint(arena, "examined {d}\n", .{ctx.examined}));
    return status;
}

fn evaluate(ctx: *two.eval.Context, out: *Io.Writer, seed: []const u8, first: ?usize, quiet: bool) !u8 {
    const heap = ctx.heap();
    const input = try two.eval.build(ctx, ctx.program.input.?.root, null) orelse
        return ctx.fail("error: the input must be a ground object (no variables, no two entries with one key)", .{});
    defer heap.release(input);
    const key = two.seed.Key.ofSeed(seed);
    if (two.load.isEffect(ctx.program.entry.?.name)) {
        defer two.lib.flush();
        return two.eval.runEffect(ctx, input, key);
    }
    const stream = try two.eval.Stream.start(ctx, ctx.program.entry.?, input, key);
    defer stream.destroy(ctx);
    var count: usize = 0;
    while (first == null or count < first.?) : (count += 1) {
        const answer = try stream.next(ctx) orelse break;
        defer answer.deinit(heap);
        if (!quiet) {
            try two.value.write(heap, out, answer.object);
            try out.writeByte('\n');
        }
    }
    return 0;
}

fn parseFirst(text: []const u8) ?i63 {
    if (text.len == 0) return null;
    const signed = switch (text[0]) {
        '+', '-' => text[1..],
        else => text,
    };
    const base: u8 = if (signed.len >= 2 and signed[0] == '0') switch (std.ascii.toLower(signed[1])) {
        'b' => 2,
        'o' => 8,
        'x' => 16,
        'u' => 10,
        else => 0,
    } else 0;
    if (base != 0) {
        const bits = std.fmt.parseInt(u63, std.mem.trimEnd(u8, signed[2..], "_"), base) catch return null;
        const n: i63 = @bitCast(bits);
        return if (text[0] == '-') -%n else n;
    }
    return std.fmt.parseInt(i63, std.mem.trimEnd(u8, text, "_"), 10) catch null;
}

fn badFirst(io: Io) !u8 {
    try writeStderr(io, "Fatal error: exception Failure(\"int_of_string\")\n");
    return 2;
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
    var stderr: Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
    if (diag.fatal) {
        try stderr.interface.print("{s}\n", .{diag.message});
    } else {
        try stderr.interface.print("line {d}: {s}\n", .{ diag.line, diag.message });
    }
    try stderr.interface.flush();
    return if (diag.fatal) 2 else 1;
}
