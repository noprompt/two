//! Standard layout (§5.5) for the unresolved syntax tree.
const std = @import("std");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const value = @import("../value.zig");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Pattern = tree.Pattern;
const Control = tree.Control;
const Declaration = tree.Declaration;
const Line = []const u8;
const Lines = std.ArrayList(Line);
const Error = tree.Error || Writer.Error;

pub fn program(allocator: Allocator, document: *const tree.Document, out: *Writer, diag: *tree.Diagnostic) Error!void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const fmt: Formatter = .{
        .arena = scratch.allocator(),
        .heap = document.storage.heap,
        .diag_allocator = allocator,
        .diag = diag,
    };

    var parts: std.ArrayList([]const Line) = .empty;
    var reqs: Lines = .empty;
    var pending: Lines = .empty;
    try parts.append(fmt.arena, &.{});
    for (document.declarations) |decl| {
        try fmt.declaration(&pending, decl);
        switch (decl) {
            .comment => continue,
            .req => try reqs.appendSlice(fmt.arena, pending.items),
            else => try parts.append(fmt.arena, pending.items),
        }
        pending = .empty;
    }
    if (pending.items.len != 0) try parts.append(fmt.arena, pending.items);
    parts.items[0] = reqs.items;
    const blocks = if (reqs.items.len == 0) parts.items[1..] else parts.items;
    for (blocks, 0..) |part, i| {
        if (i != 0) try out.writeAll("\n\n");
        for (part, 0..) |line, j| {
            if (j != 0) try out.writeByte('\n');
            try out.writeAll(line);
        }
    }
    try out.writeByte('\n');
}

const Formatter = struct {
    arena: Allocator,
    heap: *const value.Heap,
    diag_allocator: Allocator,
    diag: *tree.Diagnostic,

    fn nameRef(out: *Writer, sep: u8, ref: tree.Name) Writer.Error!void {
        try out.writeAll(ref.path);
        if (!std.mem.startsWith(u8, ref.name, "!")) try out.writeByte(sep);
        try out.writeAll(ref.name);
    }

    fn width(out: *Writer, w: tree.Width) Writer.Error!void {
        try out.print("^{c}{d}", .{ if (w.signed) @as(u8, 'i') else 'u', w.bits });
    }

    fn compound(p: *const Pattern) bool {
        if (p.* != .operation) return false;
        const op = p.operation;
        return switch (op.op) {
            .max, .min => false,
            .disj, .mul, .add => true,
            .cat => blk: {
                const first = std.meta.activeTag(op.items[0].*);
                if (first != .list_item and first != .set_item) break :blk true;
                for (op.items[1..]) |item_node| {
                    if (std.meta.activeTag(item_node.*) != first) break :blk true;
                }
                break :blk false;
            },
        };
    }

    fn item(self: Formatter, out: *Writer, p: *const Pattern) Error!void {
        const wrap = compound(p);
        if (wrap) try out.writeByte('(');
        try self.pattern(out, p);
        if (wrap) try out.writeByte(')');
    }

    fn items(self: Formatter, out: *Writer, ps: []const *const Pattern) Error!void {
        for (ps, 0..) |p, i| {
            if (i > 0) try out.writeByte(' ');
            try self.item(out, p);
        }
    }

    fn call(self: Formatter, out: *Writer, name: []const u8, p: *const Pattern) Error!void {
        try out.print("{s}(", .{name});
        try self.pattern(out, p);
        try out.writeByte(')');
    }

    fn quote(self: Formatter, out: *Writer, cps: []const u21) Error!void {
        try out.writeByte('"');
        for (cps) |cp| switch (cp) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\t' => try out.writeAll("\\t"),
            '\r' => try out.writeAll("\\r"),
            0...8, 11, 12, 14...31, 127 => try out.print("\\u{{{x}}}", .{cp}),
            else => {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch {
                    self.diag.fatal = true;
                    return self.diag.fail(self.diag_allocator, 1, "Fatal error: exception Invalid_argument(\"{X} is not a Unicode scalar value\")", .{cp});
                };
                try out.writeAll(buf[0..len]);
            },
        };
        try out.writeByte('"');
    }

    fn isNumber(self: Formatter, p: *const Pattern, n: u64) bool {
        if (p.* != .number) return false;
        var buffer: value.integer.Buffer = undefined;
        return self.heap.intView(p.number, &buffer).orderAgainstScalar(n) == .eq;
    }

    fn pattern(self: Formatter, out: *Writer, p: *const Pattern) Error!void {
        switch (p.*) {
            .number, .bytes => |literal| try value.write(self.heap, out, literal),
            .string => |cps| try self.quote(out, cps),
            .float => |text| try out.writeAll(text),
            .float_type => |format| try out.print("^{s}", .{format}),
            .int_type => |w| try width(out, w),
            .symbol => |ref| try nameRef(out, ':', ref),
            .word_ref => |ref| try nameRef(out, '.', ref),
            .set_ref => |ref| try nameRef(out, '^', ref),
            .variable => |name| try out.print("?'{s}", .{name}),
            .custom => |ref| try out.print("{s}@{s}'{s}", .{ ref.kind.path, ref.kind.name, ref.variable }),
            .nil => try out.writeAll("[]"),
            .empty => try out.writeAll("{}"),
            .list_item, .set_item => |q| {
                try out.writeByte(if (p.* == .list_item) '[' else '{');
                try self.item(out, q);
                try out.writeByte(if (p.* == .list_item) ']' else '}');
            },
            .entry, .sized => |ps| {
                try out.writeAll(if (p.* == .entry) "(" else "sized(");
                try self.items(out, &ps);
                try out.writeByte(')');
            },
            .vector => |ps| {
                try out.writeByte('<');
                try self.items(out, ps);
                try out.writeByte('>');
            },
            .char => |q| try self.call(out, "char", q),
            .in => |q| try self.call(out, "in", q),
            .byte => |q| try self.call(out, "byte", q),
            .pack => |pack| try self.call(out, pack.name, pack.pattern),
            .language => |q| try self.call(out, "^", q),
            .repeat => |repeat| {
                const ps = [_]*const Pattern{ repeat.pattern, repeat.lo, repeat.hi };
                const default_hi = self.isNumber(repeat.hi, std.math.maxInt(u64));
                const count: usize = if (!default_hi) 3 else if (self.isNumber(repeat.lo, 0)) 1 else 2;
                try out.writeAll("many(");
                try self.items(out, ps[0..count]);
                try out.writeByte(')');
            },
            .int_width => |sized| {
                try self.item(out, sized.pattern);
                try width(out, sized.width);
            },
            .float_width => |sized| {
                try self.item(out, sized.pattern);
                try out.print("^{s}", .{sized.format});
            },
            .operation => |op| {
                if (op.op == .max or op.op == .min) {
                    try out.print("{s}(", .{@tagName(op.op)});
                    try self.items(out, op.items);
                    try out.writeByte(')');
                } else try self.operands(out, op.op, op.items);
            },
        }
    }

    fn operands(self: Formatter, out: *Writer, op: tree.Operator, ps: []const *const Pattern) Error!void {
        const sep = switch (op) {
            .cat => " . ",
            .disj => " \\. ",
            .add => " + ",
            .mul => " * ",
            else => unreachable,
        };
        var i: usize = 0;
        while (i < ps.len) {
            if (i != 0) try out.writeAll(sep);
            const p = ps[i];
            const tag = std.meta.activeTag(p.*);
            if (op == .cat and (tag == .list_item or tag == .set_item)) {
                try out.writeByte(if (tag == .list_item) '[' else '{');
                const start = i;
                while (i < ps.len and std.meta.activeTag(ps[i].*) == tag) : (i += 1) {
                    if (i != start) try out.writeByte(' ');
                    try self.item(out, if (tag == .list_item) ps[i].list_item else ps[i].set_item);
                }
                try out.writeByte(if (tag == .list_item) ']' else '}');
            } else {
                if (op != .mul and p.* == .operation and p.operation.op == .mul) {
                    try self.pattern(out, p);
                } else try self.item(out, p);
                i += 1;
            }
        }
    }

    fn add(self: Formatter, lines: *Lines, comptime spec: []const u8, args: anytype) Allocator.Error!void {
        try lines.append(self.arena, try std.fmt.allocPrint(self.arena, spec, args));
    }

    fn patternLine(self: Formatter, lines: *Lines, leader: []const u8, p: *const Pattern) Error!void {
        var output: Writer.Allocating = .init(self.arena);
        defer output.deinit();
        try output.writer.print("{s} ", .{leader});
        try self.pattern(&output.writer, p);
        try lines.append(self.arena, try output.toOwnedSlice());
    }

    fn prefix(self: Formatter, lines: []Line, leader: []const u8) Allocator.Error!void {
        lines[0] = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ leader, lines[0] });
        for (lines[1..]) |*line| {
            const padded = try self.arena.alloc(u8, leader.len + line.len);
            @memset(padded[0..leader.len], ' ');
            @memcpy(padded[leader.len..], line.*);
            line.* = padded;
        }
    }

    fn close(self: Formatter, lines: *Lines, closing: []const u8) Allocator.Error!void {
        const last = &lines.items[lines.items.len - 1];
        last.* = try std.fmt.allocPrint(self.arena, "{s} {s}", .{ last.*, closing });
    }

    fn body(self: Formatter, lines: *Lines, comptime opening: []const u8, comptime closing: []const u8, c: *const Control) Error!void {
        const arms, const sep = switch (c.*) {
            .alternative => |arms| .{ arms, "|  " },
            .soft_cut => |arms| .{ arms, ";  " },
            else => .{ @as([]const *const Control, &.{c}), "" },
        };
        for (arms, 0..) |arm, i| {
            const start = lines.items.len;
            if (arm.* == .sequence) {
                for (arm.sequence) |part| try self.control(lines, part);
            } else try self.control(lines, arm);
            const arm_lines = lines.items[start..];
            if (arms.len == 1 and arm_lines.len == 1) {
                try self.prefix(arm_lines, opening ++ " ");
            } else {
                try self.prefix(arm_lines, if (i == 0) opening ++ "  " else sep);
            }
        }
        try self.close(lines, closing);
    }

    fn control(self: Formatter, lines: *Lines, c: *const Control) Error!void {
        switch (c.*) {
            .get, .set, .die, .new => |p| try self.patternLine(lines, @tagName(c.*), p),
            .exe => |ref| {
                var output: Writer.Allocating = .init(self.arena);
                defer output.deinit();
                try output.writer.writeAll("exe ");
                try nameRef(&output.writer, '.', ref);
                try lines.append(self.arena, try output.toOwnedSlice());
            },
            .comment => |p| try self.patternLine(lines, "///", p),
            .group => |q| try self.body(lines, "(", ")", q),
            .block => |q| try self.body(lines, "{", "}", q),
            .sequence, .alternative, .soft_cut => try self.body(lines, "(", ")", c),
            .all, .any, .one, .job => |q| {
                const start = lines.items.len;
                try self.control(lines, q);
                const leader = switch (c.*) {
                    .all => "all ",
                    .any => "any ",
                    .one => "one ",
                    .job => "job ",
                    else => unreachable,
                };
                try self.prefix(lines.items[start..], leader);
            },
        }
    }

    fn declaration(self: Formatter, lines: *Lines, decl: Declaration) Error!void {
        switch (decl) {
            .comment => |p| try self.patternLine(lines, "///", p),
            .req => |path| try self.add(lines, "req {s}", .{path}),
            .set => |set| {
                var output: Writer.Allocating = .init(self.arena);
                defer output.deinit();
                try output.writer.print("^{s} ", .{set.name});
                try self.pattern(&output.writer, set.pattern);
                try lines.append(self.arena, try output.toOwnedSlice());
            },
            .word => |word| {
                if (word.body == .native) return;
                const dot = if (std.mem.startsWith(u8, word.name, "!")) "" else ".";
                try self.add(lines, "{s}{s}", .{ dot, word.name });
                switch (word.body) {
                    .block => |c| try self.body(lines, "{", "}", c),
                    .inline_body => |c| try self.body(lines, "(", ")", c),
                    .native => unreachable,
                }
            },
            .kind => |kind| {
                try self.add(lines, "@{s}", .{kind.name});
                const start = lines.items.len;
                for (kind.rules, 0..) |maybe_rule, i| {
                    if (maybe_rule) |rule| {
                        if (lines.items.len != start) try lines.append(self.arena, "");
                        for (kind.rule_docs[i]) |p| try self.patternLine(lines, "///", p);
                        const name: tree.Rule = @fromBackingInt(@intCast(i));
                        try lines.append(self.arena, @tagName(name));
                        try self.body(lines, "{", "}", rule);
                    }
                }
                if (kind.trailing_docs.len != 0 and lines.items.len != start) try lines.append(self.arena, "");
                for (kind.trailing_docs) |p| try self.patternLine(lines, "///", p);
                if (lines.items.len == start) {
                    try lines.append(self.arena, "{}");
                } else {
                    const block = lines.items[start..];
                    try self.prefix(block, "{  ");
                    for (block) |*line| if (lexer.trim(line.*).len == 0) {
                        line.* = "";
                    };
                    try self.close(lines, "}");
                }
            },
        }
    }
};

/// Formats one pattern, including absolute names in resolved syntax.
pub fn pattern(allocator: Allocator, heap: *const value.Heap, p: *const Pattern, out: *Writer, diag: *tree.Diagnostic) Error!void {
    const fmt: Formatter = .{
        .arena = allocator,
        .heap = heap,
        .diag_allocator = allocator,
        .diag = diag,
    };
    try fmt.pattern(out, p);
}

/// The first line of a control in the standard layout.
pub fn firstControlLine(allocator: Allocator, heap: *const value.Heap, ctl: *const Control) Error![]const u8 {
    var diag: tree.Diagnostic = .{};
    defer diag.deinit(allocator);
    const fmt: Formatter = .{
        .arena = allocator,
        .heap = heap,
        .diag_allocator = allocator,
        .diag = &diag,
    };
    var lines: Lines = .empty;
    try fmt.control(&lines, ctl);
    return if (lines.items.len == 0) "" else lines.items[0];
}

/// A control on one line, as used in evaluation diagnostics.
pub fn showControl(allocator: Allocator, heap: *const value.Heap, ctl: *const Control, out: *Writer) Error!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: tree.Diagnostic = .{};
    defer diag.deinit(allocator);
    const fmt: Formatter = .{
        .arena = arena.allocator(),
        .heap = heap,
        .diag_allocator = allocator,
        .diag = &diag,
    };
    const items = if (ctl.* == .sequence) ctl.sequence else &.{ctl};
    for (items, 0..) |item, i| {
        if (i != 0) try out.writeAll("  ");
        var lines: Lines = .empty;
        try fmt.control(&lines, item);
        for (lines.items, 0..) |line, j| {
            if (j != 0) try out.writeByte(' ');
            try out.writeAll(std.mem.trim(u8, line, " \t\r\n"));
        }
    }
}
