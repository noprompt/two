//! LSP framing, full-text document sync and editor queries.
const std = @import("std");
const value = @import("../value.zig");
const syntax = @import("../syntax.zig");
const load = @import("../load.zig");
const check = @import("../check.zig");
const ext = @import("../ext.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const eql = std.mem.eql;

fn field(json: Json, name: []const u8) Json {
    return if (json == .object) json.object.get(name) orelse .null else .null;
}

fn string(json: Json) []const u8 {
    return if (json == .string) json.string else "";
}

fn unsigned(json: Json) usize {
    return if (json == .integer) std.math.cast(usize, json.integer) orelse 0 else 0;
}

fn fileOfUri(arena: Allocator, uri: []const u8) ![]const u8 {
    const text = if (std.mem.startsWith(u8, uri, "file://")) uri["file://".len..] else uri;
    var path: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            try path.append(arena, std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch '%');
            i += 2;
        } else try path.append(arena, text[i]);
    }
    return path.items;
}

fn nameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn wordByte(c: u8) bool {
    return nameByte(c) or c == '/' or c == '.' or c == '!';
}

fn defLine(lines: []const []const u8, name: []const u8) ?usize {
    for (lines, 0..) |line, i| {
        if (std.mem.startsWith(u8, line, name) and (line.len == name.len or !nameByte(line[name.len]))) return i;
    }
    return null;
}

fn siteColumn(text: []const u8, site: syntax.Site) usize {
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..site.offset], '\n')) |i| i + 1 else 0;
    return site.offset - start;
}

fn linesOf(arena: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |line| try lines.append(arena, line);
    return lines.items;
}

const Position = struct { line: usize, character: usize };
const Range = struct { start: Position, end: Position };
const Location = struct { uri: []const u8, range: Range };

fn range(line: usize, start: usize, end: usize) Range {
    return .{ .start = .{ .line = line, .character = start }, .end = .{ .line = line, .character = end } };
}

const Diagnostic = struct {
    range: Range,
    severity: u8,
    source: []const u8 = "two",
    message: []const u8,

    fn at(lines: []const []const u8, line: usize, severity: u8, message: []const u8) Diagnostic {
        const index = @min(line, lines.len - 1);
        const text = lines[index];
        return .{
            .range = range(index, text.len - syntax.lexer.trim(text).len, text.len),
            .severity = severity,
            .message = message,
        };
    }
};

const Hover = struct {
    contents: struct { kind: []const u8 = "markdown", value: []const u8 },
};

const HoverCache = struct {
    arena: std.heap.ArenaAllocator,
    stamp: [32]u8,
    effects: std.StringHashMapUnmanaged([]const []const u8) = .empty,
};

const State = struct {
    gpa: Allocator,
    io: Io,
    output: *Io.Writer,
    heap: *value.Heap,
    registry: *const ext.Registry,
    root: ?[]const u8 = null,
    docs: std.StringHashMapUnmanaged([]const u8) = .empty,
    hover_cache: ?HoverCache = null,

    fn deinit(self: *State) void {
        if (self.hover_cache) |*cache| cache.arena.deinit();
        if (self.root) |root| self.gpa.free(root);
        var iter = self.docs.iterator();
        while (iter.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.docs.deinit(self.gpa);
    }

    fn put(self: *State, uri: []const u8, text: []const u8) !void {
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        if (self.docs.getPtr(uri)) |previous| {
            self.gpa.free(previous.*);
            previous.* = copy;
        } else {
            const key = try self.gpa.dupe(u8, uri);
            errdefer self.gpa.free(key);
            try self.docs.putNoClobber(self.gpa, key, copy);
        }
    }

    fn send(self: *State, arena: Allocator, message: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(arena, message, .{});
        try self.output.print("Content-Length: {d}\r\n\r\n{s}", .{ bytes.len, bytes });
        try self.output.flush();
    }

    fn reply(self: *State, arena: Allocator, id: Json, result: anytype) !void {
        try self.send(arena, .{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    /// The nearest two.ton upward from the file marks its root; otherwise
    /// the client's root, otherwise the file's directory.
    fn rootOf(self: *State, arena: Allocator, file: []const u8) ![]const u8 {
        if (try load.config.find(arena, self.io, load.config.dirname(file))) |dir| return dir;
        return self.root orelse std.fs.path.dirnamePosix(file) orelse ".";
    }

    fn overlays(self: *State, arena: Allocator) ![]const load.Overlay {
        var items: std.ArrayList(load.Overlay) = .empty;
        var docs = self.docs.iterator();
        while (docs.next()) |entry| try items.append(arena, .{
            .file = try fileOfUri(arena, entry.key_ptr.*),
            .text = entry.value_ptr.*,
        });
        return items.items;
    }

    fn diagnostics(self: *State, arena: Allocator, uri: []const u8, text: []const u8, lines: []const []const u8) ![]const Diagnostic {
        var parse_diag: syntax.Diagnostic = .{};
        defer parse_diag.deinit(arena);
        var doc = syntax.parseProgram(arena, self.heap, text, &parse_diag) catch |err| switch (err) {
            error.InvalidSyntax => {
                if (parse_diag.fatal) return &.{};
                const result = try arena.alloc(Diagnostic, 1);
                result[0] = .at(lines, parse_diag.line -| 1, 1, try arena.dupe(u8, parse_diag.message));
                return result;
            },
            else => return err,
        };
        doc.deinit();

        const file = try fileOfUri(arena, uri);
        var diag: load.Diagnostic = .{};
        defer diag.deinit(arena);
        var program = load.project(arena, self.heap, self.io, .{
            .files = &.{file},
            .root = try self.rootOf(arena, file),
            .registry = self.registry,
            .overlays = try self.overlays(arena),
        }, &diag) catch |err| switch (err) {
            error.InvalidProgram => {
                const message = diag.message[0 .. diag.message.len - 1];
                const detail = if (diag.syntax_message_offset) |offset|
                    try std.fmt.allocPrint(arena, "in a module this file needs: {s}", .{message[offset..]})
                else if (std.mem.startsWith(u8, message, "error: "))
                    try arena.dupe(u8, message["error: ".len..])
                else
                    return &.{};
                const result = try arena.alloc(Diagnostic, 1);
                result[0] = .at(lines, 0, 1, detail);
                return result;
            },
            else => return err,
        };
        defer program.deinit();
        if (program.sources.items.len < 2) return &.{};
        const module = program.sources.items[1].path;

        var result: std.ArrayList(Diagnostic) = .empty;
        const warnings = try check.analyze(arena, &program);
        for (warnings) |warning| {
            if (!std.mem.startsWith(u8, warning.where, module) or warning.where.len <= module.len) continue;
            var name = warning.where[module.len..];
            if (name[0] != '.' and name[0] != '!') continue;
            if (std.mem.startsWith(u8, name, ".!")) name = name[1..];
            const start = defLine(lines, name) orelse 0;
            const first = syntax.lexer.trim(warning.at);
            var hit = start;
            for (lines[start..], start..) |line, i| {
                if (i != start and line.len != 0 and (line[0] == '.' or line[0] == '!')) break;
                if (first.len != 0 and std.mem.indexOf(u8, line, first) != null) {
                    hit = i;
                    break;
                }
            }
            try result.append(arena, .at(lines, hit, 2, warning.message));
        }
        return result.items;
    }

    fn publish(self: *State, arena: Allocator, uri: []const u8) !void {
        const text = self.docs.get(uri) orelse "";
        const diagnostics_out = try self.diagnostics(arena, uri, text, try linesOf(arena, text));
        try self.send(arena, .{
            .jsonrpc = "2.0",
            .method = "textDocument/publishDiagnostics",
            .params = .{ .uri = uri, .diagnostics = diagnostics_out },
        });
    }

    fn wordAt(self: *State, arena: Allocator, uri: []const u8, pos: Json) !?syntax.ParsedWord {
        const lines = try linesOf(arena, self.docs.get(uri) orelse "");
        const i = unsigned(field(pos, "line"));
        if (i >= lines.len) return null;
        const line = lines[i];
        // lsp.ml indexes the UTF-8 bytes in a line.
        const cursor = @min(line.len, unsigned(field(pos, "character")));
        var start = cursor;
        var end = cursor;
        while (start > 0 and wordByte(line[start - 1])) start -= 1;
        while (end < line.len and wordByte(line[end])) end += 1;
        if (start == end) return null;
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(arena);
        return syntax.parseWord(arena, self.heap, line[start..end], &diag) catch |err| switch (err) {
            error.InvalidSyntax => return null,
            else => return err,
        };
    }

    fn writeDoc(self: *State, arena: Allocator, out: *Io.Writer, p: *const syntax.Pattern) !void {
        if (p.* == .string) {
            for (p.string) |cp| {
                var bytes: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidSyntax;
                try out.writeAll(bytes[0..len]);
            }
        } else {
            var diag: syntax.Diagnostic = .{};
            defer diag.deinit(arena);
            try syntax.formatPattern(arena, self.heap, p, out, &diag);
        }
    }

    fn locatedDocument(self: *State, arena: Allocator, text: []const u8) !?syntax.Document {
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(arena);
        return syntax.parseProgramWithSites(arena, self.heap, text, &diag) catch |err| switch (err) {
            error.InvalidSyntax => return null,
            else => return err,
        };
    }

    fn declarationHover(self: *State, arena: Allocator, uri: []const u8, pos: Json) !?Hover {
        const text = self.docs.get(uri) orelse "";
        var doc = (try self.locatedDocument(arena, text)) orelse return null;
        defer doc.deinit();
        const line = unsigned(field(pos, "line"));
        const column = unsigned(field(pos, "character"));
        for (doc.sites) |site| {
            if (site.line != line + 1 or site.docs.len == 0) continue;
            const start = siteColumn(text, site);
            if (column < start or column > start + site.label.len) continue;
            var contents: Io.Writer.Allocating = .init(arena);
            defer contents.deinit();
            for (site.docs, 0..) |p, i| {
                if (i != 0) try contents.writer.writeByte('\n');
                self.writeDoc(arena, &contents.writer, p) catch |err| switch (err) {
                    error.InvalidSyntax => return null,
                    else => return err,
                };
            }
            return .{ .contents = .{ .value = try contents.toOwnedSlice() } };
        }
        return null;
    }

    fn writeWordDoc(self: *State, arena: Allocator, out: *Io.Writer, program: *const load.Program, module: []const u8, name: []const u8) !void {
        for (program.sources.items) |source| {
            if (!eql(u8, source.path, module)) continue;
            const declarations = source.document.declarations;
            var start: usize = 0;
            for (declarations, 0..) |decl, i| {
                if (decl == .comment) continue;
                if (decl == .word and eql(u8, decl.word.name, name)) {
                    for (declarations[start..i], 0..) |doc, j| {
                        try out.writeAll(if (j == 0) "\n\n" else "\n");
                        try self.writeDoc(arena, out, doc.comment);
                    }
                    return;
                }
                start = i + 1;
            }
            return;
        }
    }

    fn hover(self: *State, arena: Allocator, uri: []const u8, pos: Json) !?Hover {
        return (try self.wordHover(arena, uri, pos)) orelse try self.declarationHover(arena, uri, pos);
    }

    fn wordHover(self: *State, arena: Allocator, uri: []const u8, pos: Json) !?Hover {
        var word = (try self.wordAt(arena, uri, pos)) orelse return null;
        defer word.deinit();
        const file = try fileOfUri(arena, uri);
        var diag: load.Diagnostic = .{};
        defer diag.deinit(arena);
        var program = load.project(arena, self.heap, self.io, .{
            .files = &.{file},
            .root = try self.rootOf(arena, file),
            .registry = self.registry,
            .overlays = try self.overlays(arena),
        }, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer program.deinit();
        if (program.sources.items.len < 2) return null;

        // The reference caches printed effects by the open documents, even
        // when the next hover loads a different set of reachable modules.
        var hash = std.crypto.hash.Blake3.init(.{});
        var docs = self.docs.iterator();
        while (docs.next()) |doc| {
            hash.update(doc.key_ptr.*);
            hash.update("\x00");
            hash.update(doc.value_ptr.*);
            hash.update("\x00");
        }
        var stamp: [32]u8 = undefined;
        hash.final(&stamp);
        if (self.hover_cache == null or !eql(u8, &self.hover_cache.?.stamp, &stamp)) {
            var next: HoverCache = .{ .arena = .init(self.gpa), .stamp = stamp };
            errdefer next.arena.deinit();
            const allocator = next.arena.allocator();
            var effects = try check.effects(self.gpa, &program);
            defer effects.deinit();
            for (effects.words) |entry| {
                const key = try allocator.dupe(u8, entry.key);
                const printed = try allocator.alloc([]const u8, entry.printed.len);
                for (entry.printed, printed) |line, *slot| slot.* = try allocator.dupe(u8, line);
                try next.effects.put(allocator, key, printed);
            }
            if (self.hover_cache) |*cache| cache.arena.deinit();
            self.hover_cache = next;
        }

        const module = if (word.root.path.len == 0) program.sources.items[1].path else word.root.path;
        const key = try std.fmt.allocPrint(arena, "{s}.{s}", .{ module, word.root.name });
        const entries = self.hover_cache.?.effects.get(key) orelse return null;
        const body = try std.mem.join(arena, "\n ", entries);
        var contents: Io.Writer.Allocating = .init(arena);
        defer contents.deinit();
        try contents.writer.print("`{s}`: every `(in out)` it can have\n```two\n{{{s}}}\n```", .{ key, body });
        self.writeWordDoc(arena, &contents.writer, &program, module, word.root.name) catch |err| switch (err) {
            error.InvalidSyntax => return null,
            else => return err,
        };
        return .{ .contents = .{ .value = try contents.toOwnedSlice() } };
    }

    fn definition(self: *State, arena: Allocator, uri: []const u8, pos: Json) !?Location {
        var word = (try self.wordAt(arena, uri, pos)) orelse return null;
        defer word.deinit();
        const current = try fileOfUri(arena, uri);
        const file = if (word.root.path.len == 0) current else try std.fs.path.join(arena, &.{
            try self.rootOf(arena, current), try std.fmt.allocPrint(arena, "{s}.two", .{word.root.path}),
        });
        const target_uri = if (word.root.path.len == 0) uri else blk: {
            const cwd = try std.process.currentPathAlloc(self.io, arena);
            const absolute = try std.fs.path.resolveAllocPosix(arena, &.{ cwd, file });
            break :blk try std.fmt.allocPrint(arena, "file://{s}", .{absolute});
        };
        const text = self.docs.get(target_uri) orelse load.readFile(self.io, arena, file) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        const name = if (load.isEffect(word.root.name)) word.root.name else try std.fmt.allocPrint(arena, ".{s}", .{word.root.name});
        const found = defLine(try linesOf(arena, text), name) orelse return null;
        return .{ .uri = target_uri, .range = range(found, 0, name.len) };
    }

    fn symbols(self: *State, arena: Allocator, uri: []const u8) ![]const Symbol {
        var result: std.ArrayList(Symbol) = .empty;
        const text = self.docs.get(uri) orelse "";
        if (try self.locatedDocument(arena, text)) |document| {
            var doc = document;
            defer doc.deinit();
            for (doc.sites) |site| {
                const kind: u8 = switch (site.kind) {
                    .word => 12,
                    .set => 13,
                    .kind => 5,
                    .req, .rule => continue,
                };
                const start = siteColumn(text, site);
                try result.append(arena, .{
                    .name = try arena.dupe(u8, site.label),
                    .kind = kind,
                    .location = .{ .uri = uri, .range = range(site.line - 1, start, start + site.label.len) },
                });
            }
            return result.items;
        }
        const lines = try linesOf(arena, text);
        for (lines, 0..) |line, i| {
            if (line.len < 2) continue;
            const kind: u8 = switch (line[0]) {
                '^' => 13,
                '@' => 5,
                '.', '!' => 12,
                else => continue,
            };
            var end: usize = 1;
            while (end < line.len and nameByte(line[end])) end += 1;
            if (end == 1) continue;
            try result.append(arena, .{ .name = line[0..end], .kind = kind, .location = .{ .uri = uri, .range = range(i, 0, end) } });
        }
        return result.items;
    }

    const Symbol = struct { name: []const u8, kind: u8, location: Location };
    const Edit = struct { range: Range, newText: []const u8 };

    fn formatting(self: *State, arena: Allocator, uri: []const u8) !?[]const Edit {
        const text = self.docs.get(uri) orelse "";
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(arena);
        var doc = syntax.parseProgram(arena, self.heap, text, &diag) catch |err| switch (err) {
            error.InvalidSyntax => return null,
            else => return err,
        };
        defer doc.deinit();
        var out: Io.Writer.Allocating = .init(arena);
        defer out.deinit();
        syntax.formatProgram(arena, &doc, &out.writer, &diag) catch |err| switch (err) {
            error.InvalidSyntax => return null,
            else => return err,
        };
        if (eql(u8, text, out.written())) return &.{};
        const edits = try arena.alloc(Edit, 1);
        edits[0] = .{
            .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = std.mem.count(u8, text, "\n") + 1, .character = 0 } },
            .newText = try out.toOwnedSlice(),
        };
        return edits;
    }

    fn handle(self: *State, arena: Allocator, message: Json) !bool {
        const id = field(message, "id");
        const params = field(message, "params");
        const doc = field(params, "textDocument");
        const uri = string(field(doc, "uri"));
        const Method = enum { initialize, open, change, save, close, definition, hover, symbols, format, shutdown, exit };
        const methods = std.StaticStringMap(Method).initComptime(.{
            .{ "initialize", .initialize },
            .{ "textDocument/didOpen", .open },
            .{ "textDocument/didChange", .change },
            .{ "textDocument/didSave", .save },
            .{ "textDocument/didClose", .close },
            .{ "textDocument/definition", .definition },
            .{ "textDocument/hover", .hover },
            .{ "textDocument/documentSymbol", .symbols },
            .{ "textDocument/formatting", .format },
            .{ "shutdown", .shutdown },
            .{ "exit", .exit },
        });
        if (methods.get(string(field(message, "method")))) |method| switch (method) {
            .initialize => {
                const root_uri = field(params, "rootUri");
                const root_path = field(params, "rootPath");
                const root = if (root_uri == .string) try fileOfUri(arena, root_uri.string) else if (root_path == .string) root_path.string else null;
                if (root) |path| {
                    const copy = try self.gpa.dupe(u8, path);
                    if (self.root) |previous| self.gpa.free(previous);
                    self.root = copy;
                }
                try self.reply(arena, id, .{
                    .capabilities = .{
                        .textDocumentSync = 1,
                        .definitionProvider = true,
                        .hoverProvider = true,
                        .documentSymbolProvider = true,
                        .documentFormattingProvider = true,
                    },
                    .serverInfo = .{ .name = "two" },
                });
            },
            .open => {
                try self.put(uri, string(field(doc, "text")));
                try self.publish(arena, uri);
            },
            .change => {
                const changes = field(params, "contentChanges");
                if (changes == .array and changes.array.items.len > 0)
                    try self.put(uri, string(field(changes.array.items[changes.array.items.len - 1], "text")));
                try self.publish(arena, uri);
            },
            .save => try self.publish(arena, uri),
            .close => if (self.docs.fetchRemove(uri)) |removed| {
                self.gpa.free(removed.key);
                self.gpa.free(removed.value);
            },
            .definition => try self.reply(arena, id, try self.definition(arena, uri, field(params, "position"))),
            .hover => try self.reply(arena, id, try self.hover(arena, uri, field(params, "position"))),
            .symbols => try self.reply(arena, id, try self.symbols(arena, uri)),
            .format => try self.reply(arena, id, try self.formatting(arena, uri)),
            .shutdown => try self.reply(arena, id, Null),
            .exit => return false,
        } else if (id != .null) {
            try self.send(arena, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "not supported" } });
        }
        return true;
    }
};

const Null: ?u8 = null;

pub fn serve(gpa: Allocator, io: Io, heap: *value.Heap, registry: *const ext.Registry, input: *Io.Reader, output: *Io.Writer) !void {
    var state: State = .{ .gpa = gpa, .io = io, .heap = heap, .registry = registry, .output = output };
    defer state.deinit();
    while (true) {
        var length: ?usize = null;
        while (true) {
            const raw = (try input.takeDelimiter('\n')) orelse return;
            const line = syntax.lexer.trim(raw);
            if (line.len == 0) break;
            const key = "content-length:";
            if (line.len > key.len and std.ascii.eqlIgnoreCase(line[0..key.len], key))
                length = try std.fmt.parseInt(usize, syntax.lexer.trim(line[key.len..]), 10);
        }
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const bytes = try arena.alloc(u8, length orelse return error.MissingContentLength);
        try input.readSliceAll(bytes);
        const message = try std.json.parseFromSliceLeaky(Json, arena, bytes, .{ .allocate = .alloc_if_needed, .max_value_len = bytes.len });
        if (!try state.handle(arena, message)) return;
    }
}

test "full-text LSP edits and hovers release parsed values on every request" {
    const gpa = std.testing.allocator;
    var vm: ext.Vm = .{ .heap = value.Heap.init(gpa) };
    defer vm.deinit();
    var registry: ext.Registry = .{ .vm = &vm };
    defer registry.deinit();

    var session: Io.Writer.Allocating = .init(gpa);
    defer session.deinit();
    const uri = "file:///virtual/main.two";
    const publish = struct {
        fn message(writer: *Io.Writer, body: []const u8) !void {
            try writer.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        }
    }.message;
    try publish(&session.writer,
        \\{"method":"initialize","id":1,"params":{"rootUri":"file:///virtual"}}
    );
    try publish(&session.writer,
        \\{"method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///virtual/main.two","text":"/// [18446744073709551615 .missing] .main { /// 18446744073709551615 }\n"}}}
    );
    const hover =
        \\{"method":"textDocument/hover","id":2,"params":{"textDocument":{"uri":"file:///virtual/main.two"},"position":{"line":0,"character":37}}}
    ;
    try publish(&session.writer, hover);
    try publish(&session.writer, hover);
    for (0..256) |i| {
        const edit = if (i % 2 == 0)
            \\{"method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///virtual/main.two"},"contentChanges":[{"text":"/// [18446744073709551615 .missing] .main { set [?'a ?'b] get [18446744073709551615 ?'b] }\n"}]}}
        else
            \\{"method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///virtual/main.two"},"contentChanges":[{"text":".main { get [18446744073709551615\n"}]}}
        ;
        try publish(&session.writer, edit);
        try publish(&session.writer, hover);
    }
    try publish(&session.writer,
        \\{"method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///virtual/main.two"}}}
    );
    try publish(&session.writer,
        \\{"method":"exit"}
    );

    var reader = Io.Reader.fixed(session.written());
    var response: Io.Writer.Allocating = .init(gpa);
    defer response.deinit();
    try serve(gpa, std.testing.io, &vm.heap, &registry, &reader, &response.writer);
    try std.testing.expectEqual(@as(usize, 0), vm.heap.live);
    try std.testing.expectEqual(@as(usize, 257), std.mem.count(u8, response.written(), "textDocument/publishDiagnostics"));
    try std.testing.expectEqual(@as(usize, 130), std.mem.count(u8, response.written(), "every `(in out)` it can have"));
    try std.testing.expect(std.mem.indexOf(u8, response.written(), "[18446744073709551615 .missing]") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.written(), uri) != null);
}
