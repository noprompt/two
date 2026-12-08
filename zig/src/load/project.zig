//! Find and parse the modules reachable from explicit files and the entry.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const builtin = @import("builtins.zig");
const resolve = @import("resolve.zig");
const diagnostic = @import("diagnostic.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Overlay = struct { file: []const u8, text: []const u8 };

pub const EmbeddedSource = struct { module: []const u8, text: []const u8 };

pub const Options = struct {
    files: []const []const u8 = &.{},
    root: ?[]const u8 = null,
    main: ?[]const u8 = null,
    embedded: ?[]const EmbeddedSource = null,
    image: ?*const fn (*resolve.Program) Allocator.Error!void = null,
    overlays: []const Overlay = &.{},
    input: []const u8 = "[]",
    registry: ?*const @import("../ext.zig").Registry = null,
};

/// Borrows the options and takes ownership of the documents it reads.
pub fn load(allocator: Allocator, heap: *value.Heap, io: Io, options: Options, diag: *diagnostic.Diagnostic) !resolve.Program {
    var program = resolve.Program.init(allocator, heap);
    errdefer program.deinit();
    program.registry = options.registry;
    if (options.image) |image| {
        program.image_storage = .init(allocator, heap);
        try image(&program);
        const resolver: resolve.Resolver = .{ .program = &program, .allocator = allocator, .diag = diag };
        var parse_diag: syntax.Diagnostic = .{};
        defer parse_diag.deinit(allocator);
        const word = options.main.?;
        var main = syntax.parseWord(allocator, heap, word, &parse_diag) catch |err| switch (err) {
            error.InvalidSyntax => return diag.syntaxError(allocator, "--main", parse_diag),
            else => |e| return e,
        };
        defer main.deinit();
        var entry = main.root;
        if (entry.path.len == 0) {
            const sources = options.embedded.?;
            if (sources.len == 0) return diag.fail(allocator, "error: --main {s} needs a module: write module.word, or name the file", .{word});
            entry.path = sources[0].module;
        }
        if (!program.modules.contains(entry.path))
            return diag.fail(allocator, "error: no module {s} in the compiled program", .{entry.path});
        try resolveInput(&program, resolver, entry, options.input, &parse_diag);
        return program;
    }
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const root = options.root orelse if (options.files.len == 0) "." else dirname(options.files[0]);
    const cwd = try std.process.currentPathAlloc(io, temp);
    var project: Project = .{
        .allocator = allocator,
        .temp = temp,
        .io = io,
        .diag = diag,
        .root = root,
        .cwd = cwd,
        .normalized_root = try std.fs.path.resolveAllocPosix(temp, &.{ cwd, root }),
        .program = &program,
        .embedded = options.embedded,
    };

    var parse_diag: syntax.Diagnostic = .{};
    defer parse_diag.deinit(allocator);
    var entry: ?syntax.Name = null;
    var main = if (options.main) |word| syntax.parseWord(allocator, heap, word, &parse_diag) catch |err| switch (err) {
        error.InvalidSyntax => return diag.syntaxError(allocator, "--main", parse_diag),
        else => |e| return e,
    } else null;
    defer if (main) |*parsed| parsed.deinit();
    if (main) |parsed| {
        entry = parsed.root;
        if (entry.?.path.len == 0) {
            if (options.files.len > 0) {
                entry.?.path = try project.moduleOf(options.files[0]);
            } else if (options.embedded) |sources| {
                if (sources.len != 0) entry.?.path = sources[0].module;
            }
            if (entry.?.path.len == 0)
                return project.fail("--main {s} needs a module: write module.word, or name the file", .{options.main.?});
        }
    }

    // Open files outside this project do not participate in loading.
    for (options.overlays) |overlay| {
        const module = project.moduleOf(overlay.file) catch |err| switch (err) {
            error.InvalidProgram => {
                diag.deinit(allocator);
                continue;
            },
            else => return err,
        };
        try project.overlays.put(temp, module, overlay.text);
    }

    try project.parse("", "", builtin.prelude);
    for (options.files) |file| try project.visit(try project.moduleOf(file), file);
    if (options.embedded) |sources| for (sources) |source| {
        try project.visit(source.module, try project.fileOf(source.module));
    };
    if (entry) |ref| try project.visit(ref.path, try project.fileOf(ref.path));

    for (builtin.result_modules) |module| {
        try project.parse(module, module, builtin.result_source);
        program.sources.items[program.sources.items.len - 1].builtin = true;
    }

    const resolver: resolve.Resolver = .{ .program = &program, .allocator = allocator, .diag = diag };
    try resolver.resolve();

    if (entry) |ref| try resolveInput(&program, resolver, ref, options.input, &parse_diag);
    return program;
}

fn resolveInput(program: *resolve.Program, resolver: resolve.Resolver, ref: syntax.Name, input: []const u8, parse_diag: *syntax.Diagnostic) !void {
    program.input = syntax.parsePattern(resolver.allocator, program.heap, input, parse_diag) catch |err| switch (err) {
        error.InvalidSyntax => return resolver.diag.syntaxError(resolver.allocator, "--input", parse_diag.*),
        else => |e| return e,
    };
    program.input.?.root = try resolver.pattern(null, program.input.?.root, false);
    program.entry = try resolver.entry(ref);
}

// Filename.dirname strips repeated separators before the basename.
fn dirname(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 and path.len != 0) return "/";
    const dir = std.fs.path.dirnamePosix(trimmed) orelse return ".";
    const clean = std.mem.trimEnd(u8, dir, "/");
    return if (clean.len == 0) "/" else clean;
}

pub fn readFile(io: Io, allocator: Allocator, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(allocator, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}

/// Sys_error is uncaught in Driver.main, so OCaml reports it as fatal.
pub fn fileError(diag: *diagnostic.Diagnostic, allocator: Allocator, file: []const u8, err: anyerror) diagnostic.Error {
    const message = switch (err) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.NotDir => "Not a directory",
        error.IsDir => "Is a directory",
        error.SymLinkLoop => "Too many levels of symbolic links",
        error.NameTooLong => "File name too long",
        else => @errorName(err),
    };
    diag.status = 2;
    return diag.fail(allocator, "Fatal error: exception Sys_error(\"{s}: {s}\")", .{ file, message });
}

const Project = struct {
    allocator: Allocator,
    temp: Allocator,
    io: Io,
    diag: *diagnostic.Diagnostic,
    root: []const u8,
    cwd: []const u8,
    normalized_root: []const u8,
    program: *resolve.Program,
    embedded: ?[]const EmbeddedSource,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    overlays: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn fail(self: *Project, comptime fmt: []const u8, args: anytype) diagnostic.Error {
        return self.diag.fail(self.allocator, "error: " ++ fmt, args);
    }

    fn moduleOf(self: *Project, file: []const u8) diagnostic.Error![]const u8 {
        const normalized = try std.fs.path.resolveAllocPosix(self.temp, &.{ self.cwd, file });
        const root = self.normalized_root;
        const prefix = if (std.mem.eql(u8, root, "/")) 0 else root.len;
        if (normalized.len <= prefix + 1 or !std.mem.startsWith(u8, normalized, root) or normalized[prefix] != '/')
            return self.fail("{s} is not inside the project root {s}", .{ file, self.root });
        const relative = normalized[prefix + 1 ..];
        if (!std.mem.endsWith(u8, relative, ".two"))
            return self.fail("{s}: a module's file ends in .two", .{file});
        const module = relative[0 .. relative.len - ".two".len];
        if (module.len == 0 or std.mem.endsWith(u8, module, "/"))
            return self.fail("{s}: a module path is made of letters, digits, _ and -", .{file});
        for (module) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '/' and c != '_' and c != '-')
                return self.fail("{s}: a module path is made of letters, digits, _ and -", .{file});
        }
        return module;
    }

    fn fileOf(self: *Project, module: []const u8) Allocator.Error![]const u8 {
        const sep = if (self.root.len == 0 or std.mem.endsWith(u8, self.root, "/")) "" else "/";
        return std.fmt.allocPrint(self.temp, "{s}{s}{s}.two", .{ self.root, sep, module });
    }

    fn parse(self: *Project, module: []const u8, file: []const u8, text: []const u8) diagnostic.Error!void {
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(self.allocator);
        const document = syntax.parseProgram(self.allocator, self.program.heap, text, &diag) catch |err| switch (err) {
            error.InvalidSyntax => return self.diag.syntaxError(self.allocator, file, diag),
            else => |e| return e,
        };
        try self.program.addSource(module, document);
    }

    fn visit(self: *Project, module: []const u8, file: []const u8) diagnostic.Error!void {
        for (builtin.modules) |built_in| {
            if (std.mem.eql(u8, built_in.path, module)) return;
        }
        if (self.program.registry) |registry| {
            if (registry.hasModule(module)) {
                if (self.embedded) |sources| {
                    for (sources) |source| {
                        if (std.mem.eql(u8, source.module, module))
                            return self.fail("module {s} is registered by an extension and provided by the program", .{module});
                    }
                    return;
                }
                if (!std.mem.startsWith(u8, module, "std/")) {
                    if (Io.Dir.cwd().statFile(self.io, file, .{})) |stat| {
                        if (stat.kind != .directory) return self.fail("module {s} is registered by an extension and provided by {s}", .{ module, file });
                    } else |err| switch (err) {
                        error.FileNotFound, error.NotDir => {},
                        else => return fileError(self.diag, self.allocator, file, err),
                    }
                }
                return;
            }
        }
        const slot = try self.seen.getOrPut(self.temp, module);
        if (slot.found_existing) return;
        if (self.embedded) |sources| {
            for (sources) |source| {
                if (!std.mem.eql(u8, source.module, module)) continue;
                try self.parse(module, file, source.text);
                return self.visitRequirements();
            }
            return self.fail("no module {s} in the compiled program", .{module});
        }
        if (self.overlays.get(module)) |text| {
            try self.parse(module, file, text);
            return self.visitRequirements();
        }
        _ = Io.Dir.cwd().statFile(self.io, file, .{}) catch |err| switch (err) {
            error.Canceled => return fileError(self.diag, self.allocator, file, err),
            else => return self.fail("no module {s}: {s} does not exist", .{ module, file }),
        };
        const text = readFile(self.io, self.allocator, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fileError(self.diag, self.allocator, file, err),
        };
        defer self.allocator.free(text);
        try self.parse(module, file, text);
        try self.visitRequirements();
    }

    fn visitRequirements(self: *Project) diagnostic.Error!void {
        const declarations = self.program.sources.items[self.program.sources.items.len - 1].document.declarations;
        for (declarations) |decl| {
            if (decl == .req) try self.visit(decl.req, try self.fileOf(decl.req));
        }
    }
};
