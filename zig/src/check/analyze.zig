//! Definite bindings and suspicious patterns (§5.7), ported from analyze.ml.
const std = @import("std");
const syntax = @import("../syntax.zig");
const load = @import("../load.zig");
const value = @import("../value.zig");
const Pattern = syntax.Pattern;
const Control = syntax.Control;
const Names = []const []const u8;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error || error{ InvalidSyntax, WriteFailed };

pub const Warning = struct {
    where: []const u8,
    message: []const u8,
    at: []const u8,
};

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn contains(names: Names, name: []const u8) bool {
    for (names) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

const VariableUse = enum { binds, needs, all, in };

fn children(p: *const Pattern, single: *[1]*const Pattern) []const *const Pattern {
    switch (p.*) {
        .entry, .sized => |*pair| return pair,
        .vector => |ps| return ps,
        .operation => |op| return op.items,
        .list_item, .set_item, .char, .byte, .in, .language => |q| single[0] = q,
        .pack => |q| single[0] = q.pattern,
        .int_width => |q| single[0] = q.pattern,
        .float_width => |q| single[0] = q.pattern,
        else => return &.{},
    }
    return single;
}

fn collect(gpa: Allocator, result: *std.ArrayList([]const u8), p: *const Pattern, use: VariableUse) Allocator.Error!void {
    switch (p.*) {
        .variable => |name| if ((use == .binds or use == .all) and !contains(result.items, name)) {
            try result.append(gpa, name);
        },
        .in => |q| switch (use) {
            .binds => {},
            .all => try collect(gpa, result, q, .all),
            .needs, .in => {
                try collect(gpa, result, q, .binds);
                try collect(gpa, result, q, .needs);
            },
        },
        .language => |q| if (use == .all or use == .needs) try collect(gpa, result, q, .all),
        .repeat => |r| if (use == .binds or use == .all) {
            for ([_]*const Pattern{ r.pattern, r.lo, r.hi }) |q| try collect(gpa, result, q, use);
        },
        else => {
            var single: [1]*const Pattern = undefined;
            for (children(p, &single)) |q| try collect(gpa, result, q, use);
        },
    }
}

fn kind(p: *const Pattern) ?u4 {
    return switch (p.*) {
        .number, .int_width => 0,
        .symbol => 1,
        .string, .char => 2,
        .nil, .list_item => 3,
        .entry => 4,
        .empty, .set_item, .int_type, .float_type, .language, .set_ref => 5,
        .vector => 7,
        .float => 8,
        .bytes, .byte, .pack => 9,
        .sized => |pair| kind(pair[1]),
        .float_width => |q| if (kind(q.pattern)) |k| (if (k == 7) 7 else 8) else null,
        .operation => |op| blk: {
            if (op.op == .cat or op.op == .disj) {
                for (op.items) |q| if (kind(q)) |k| break :blk k;
                break :blk null;
            }
            var ints = true;
            var floats = true;
            for (op.items) |q| {
                const k = kind(q);
                if (k == 7) break :blk 7;
                ints = ints and k == 0;
                floats = floats and k == 8;
            }
            break :blk if (ints) 0 else if (floats) 8 else null;
        },
        else => null,
    };
}

fn unbounded(heap: *const value.Heap, p: *const Pattern) bool {
    switch (p.*) {
        .repeat => |r| {
            const empty = r.pattern.* == .nil or (r.pattern.* == .string and r.pattern.string.len == 0);
            return (r.hi.* == .number and !empty and value.compare(heap, r.hi.number, value.Value.small(4096)) == .gt) or unbounded(heap, r.pattern);
        },
        .list_item, .char, .language => |q| return unbounded(heap, q),
        .operation => |op| for (op.items) |q| {
            if (unbounded(heap, q)) return true;
        },
        else => {},
    }
    return false;
}

fn listsInfinite(heap: *const value.Heap, p: *const Pattern) bool {
    if (p.* == .in) return p.in.* == .language and unbounded(heap, p.in.language);
    if (p.* == .language) return false;
    var single: [1]*const Pattern = undefined;
    for (children(p, &single)) |q| if (listsInfinite(heap, q)) return true;
    return false;
}

// Standard effect words whose result tables include an exception answer.
fn exceptionModule(ref: syntax.Name) ?[]const u8 {
    const words: Names = if (std.mem.eql(u8, ref.path, "std/io"))
        &.{ "!open", "!read", "!read-bytes", "!unread", "!write", "!flush", "!close" }
    else if (std.mem.eql(u8, ref.path, "std/fs"))
        &.{ "!list", "!info", "!read-file", "!write-file", "!append-file", "!read-bytes", "!write-bytes", "!mkdir", "!remove", "!rename", "!temp-dir" }
    else if (std.mem.eql(u8, ref.path, "std/net"))
        &.{ "!connect", "!listen", "!accept" }
    else if (std.mem.eql(u8, ref.path, "std/proc"))
        &.{"!run"}
    else
        return null;
    return if (contains(words, ref.name)) ref.path else null;
}

fn rejectsKind(expected: u4, p: *const Pattern) bool {
    return if (kind(p)) |k| k != expected else false;
}

fn rejectsException(heap: *const value.Heap, module: []const u8, p: *const Pattern) bool {
    if (p.* == .nil or p.* == .list_item) return true;
    if (p.* == .sized) {
        const size, const inner = p.sized;
        return (size.* == .number and value.compare(heap, size.number, value.Value.small(2)) != .eq) or
            rejectsException(heap, module, inner);
    }
    if (p.* == .operation and (p.operation.op == .cat or p.operation.op == .disj)) {
        var count: usize = 0;
        var fixed = true;
        var first = true;
        for (p.operation.items) |part| {
            if (part.* == .nil) continue;
            if (part.* == .list_item) {
                count += 1;
                if (first) {
                    const head = part.list_item;
                    if (head.* == .symbol) {
                        if (!std.mem.eql(u8, head.symbol.path, module) or !std.mem.eql(u8, head.symbol.name, "error"))
                            return true;
                    } else if (rejectsKind(1, head)) return true;
                }
            } else fixed = false;
            first = false;
        }
        if (count > 2 or (fixed and count != 2)) return true;
    }
    return rejectsKind(3, p);
}

const Scope = struct {
    where: []const u8,
    stack: Names,
    open: bool = false,
    effect: bool = false,
    quiet: bool = false,
};

const Analyzer = struct {
    allocator: Allocator,
    program: *const load.Program,
    warnings: std.ArrayList(Warning) = .empty,

    fn variables(self: *Analyzer, p: *const Pattern, use: VariableUse) Allocator.Error!Names {
        var result: std.ArrayList([]const u8) = .empty;
        try collect(self.allocator, &result, p, use);
        return result.items;
    }

    const SetOp = enum { merge, intersection, difference };

    fn combine(self: *Analyzer, a: Names, b: Names, op: SetOp) Allocator.Error!Names {
        if (a.len == 0) return if (op == .merge) b else a;
        if (b.len == 0) return if (op == .intersection) b else a;
        var result: std.ArrayList([]const u8) = .empty;
        if (op == .merge) try result.appendSlice(self.allocator, b);
        for (a) |name| {
            if (contains(b, name) == (op == .intersection)) try result.append(self.allocator, name);
        }
        return result.items;
    }

    fn showNames(self: *Analyzer, names: Names) Error![]const u8 {
        const sorted = try self.allocator.dupe([]const u8, names);
        std.mem.sort([]const u8, sorted, {}, less);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        for (sorted, 0..) |name, i| {
            if (i != 0) try out.writer.writeAll(", ");
            try out.writer.print("?'{s}", .{name});
        }
        return out.toOwnedSlice();
    }

    fn warn(self: *Analyzer, scope: Scope, c: *const Control, message: []const u8) Error!void {
        if (scope.quiet) return;
        const line = try syntax.firstControlLine(self.allocator, self.program.heap, c);
        try self.warnings.append(self.allocator, .{ .where = scope.where, .message = message, .at = line });
    }

    fn warnNames(self: *Analyzer, scope: Scope, c: *const Control, names: Names, comptime message: []const u8) Error!void {
        if (scope.quiet) return;
        try self.warn(scope, c, try std.fmt.allocPrint(self.allocator, message, .{
            try self.showNames(names), if (names.len == 1) "is" else "are",
        }));
    }

    fn kinds(self: *Analyzer, scope: Scope, c: *const Control, p: *const Pattern) Error!void {
        if (p.* == .operation) {
            const op = p.operation;
            var mask: u16 = 0;
            for (op.items) |q| if (kind(q)) |k| {
                mask |= @as(u16, 1) << k;
            };
            const numbers: u16 = (1 << 0) | (1 << 8);
            const vector: u16 = 1 << 7;
            const single = @popCount(mask) <= 1;
            const ok = switch (op.op) {
                .mul => (mask & ~(numbers | vector)) == 0 and (mask & numbers) != numbers,
                .add => single and (mask & ~(numbers | vector)) == 0,
                .max, .min => single and (mask & ~numbers) == 0,
                .cat, .disj => single,
            };
            if (!ok) try self.warn(scope, c, "this pattern mixes kinds of objects, so it can never match or build");
        }
        if (p.* == .language) return;
        var single: [1]*const Pattern = undefined;
        for (children(p, &single)) |q| try self.kinds(scope, c, q);
    }

    fn unbound(self: *Analyzer, bound: Names, p: *const Pattern) Allocator.Error!bool {
        for (try self.variables(p, .binds)) |name| if (!contains(bound, name)) return true;
        return false;
    }

    fn several(self: *Analyzer, bound: Names, p: *const Pattern) Allocator.Error!bool {
        switch (p.*) {
            .operation => |op| {
                var open_parts: usize = 0;
                for (op.items) |q| {
                    switch (op.op) {
                        .cat, .disj => {
                            if ((q.* == .variable or q.* == .operation) and try self.unbound(bound, q)) open_parts += 1;
                            if (q.* == .set_item and op.items.len > 1 and try self.unbound(bound, q.set_item)) return true;
                        },
                        .max, .min => if (try self.unbound(bound, q)) return true,
                        .add, .mul => if (try self.unbound(bound, q)) {
                            open_parts += 1;
                        },
                    }
                    if (open_parts >= 2) return true;
                    if (op.op != .max and op.op != .min and try self.several(bound, q)) return true;
                }
            },
            .repeat => return self.unbound(bound, p),
            .in, .language => {},
            else => {
                var single: [1]*const Pattern = undefined;
                for (children(p, &single)) |q| if (try self.several(bound, q)) return true;
            },
        }
        return false;
    }

    fn bindings(self: *Analyzer, bound: Names, c: *const Control) Allocator.Error!Names {
        return switch (c.*) {
            .set => |p| self.combine(bound, try self.variables(p, .binds), .merge),
            .sequence => |parts| blk: {
                var result = bound;
                for (parts) |part| result = try self.bindings(result, part);
                break :blk result;
            },
            .alternative, .soft_cut => |arms| blk: {
                var result = try self.bindings(bound, arms[0]);
                for (arms[1..]) |arm| result = try self.combine(result, try self.bindings(bound, arm), .intersection);
                break :blk result;
            },
            .group, .one, .any, .all => |body| self.bindings(bound, body),
            else => bound,
        };
    }

    fn reads(self: *Analyzer, bound: Names, c: *const Control) Allocator.Error!Names {
        switch (c.*) {
            .get, .set => |p| {
                const b = try self.variables(p, .binds);
                const n = try self.variables(p, .needs);
                return if (c.* == .get)
                    self.combine(try self.combine(b, n, .merge), bound, .difference)
                else
                    self.combine(n, try self.combine(bound, b, .merge), .difference);
            },
            .sequence, .alternative, .soft_cut => |parts| {
                var result: Names = &.{};
                var current = bound;
                for (parts) |part| {
                    result = try self.combine(result, try self.reads(current, part), .merge);
                    if (c.* == .sequence) current = try self.bindings(current, part);
                }
                return result;
            },
            .group, .one, .any, .all, .job => |body| return self.reads(bound, body),
            else => return &.{},
        }
    }

    fn dropsException(self: *Analyzer, module: []const u8, c: *const Control, seen: Names) Error!bool {
        switch (c.*) {
            .set => |p| return rejectsException(self.program.heap, module, p),
            .sequence => |steps| return self.dropsException(module, steps[0], seen),
            .group, .block => |body| return self.dropsException(module, body, seen),
            .alternative, .soft_cut => |arms| {
                for (arms) |arm| {
                    if (!try self.dropsException(module, arm, seen)) return false;
                }
                return true;
            },
            .exe => |ref| {
                if (seen.len == 8 or load.isEffect(ref.name)) return false;
                const key = ref.tableKey() orelse try wordKey(self.allocator, ref);
                if (contains(seen, key)) return false;
                const body = switch (self.program.word(key) orelse return false) {
                    .block, .inline_body => |body| body,
                    .native => return false,
                };
                var stack: [8][]const u8 = undefined;
                @memcpy(stack[0..seen.len], seen);
                stack[seen.len] = key;
                return self.dropsException(module, body, stack[0 .. seen.len + 1]);
            },
            else => return false,
        }
    }

    fn control(self: *Analyzer, scope: Scope, bound: Names, c: *const Control) Error!Names {
        switch (c.*) {
            .comment => {},
            .die, .get => |p| {
                if (c.* == .get) {
                    try self.kinds(scope, c, p);
                    if (listsInfinite(self.program.heap, p))
                        try self.warn(scope, c, "this lists the members of an infinite ^(…) set, which never finishes: test membership with set in(…) instead");
                }
                if (!scope.open) {
                    const needed = try self.combine(try self.variables(p, .binds), try self.variables(p, .needs), .merge);
                    const missing = try self.combine(needed, bound, .difference);
                    if (missing.len != 0) {
                        if (c.* == .die)
                            try self.warnNames(scope, c, missing, "{s} {s} not bound here, so this die cannot build its message")
                        else
                            try self.warnNames(scope, c, missing, "{s} {s} not bound here, so this get never succeeds");
                    }
                }
            },
            .set => |p| {
                try self.kinds(scope, c, p);
                if (p.* == .operation and p.operation.op == .cat) {
                    var item = false;
                    var variable = false;
                    for (p.operation.items) |q| {
                        item = item or q.* == .set_item;
                        variable = variable or q.* == .variable;
                    }
                    if (item and variable)
                        try self.warn(scope, c, "with ., each picked element comes out twice (the rest may keep it); \\. takes it out once");
                }
                if (scope.effect and try self.several(bound, p))
                    try self.warn(scope, c, "this set can match in several ways inside an effect word, which stops the program when it does: choose with one ( … ) or all ( … )");
                const b = try self.variables(p, .binds);
                const again = try self.combine(b, bound, .intersection);
                if (again.len >= 2)
                    try self.warnNames(scope, c, again, "{s} {s} already bound, so this set compares them instead of binding new values");
                const after = try self.combine(bound, b, .merge);
                const missing = try self.combine(try self.variables(p, .needs), after, .difference);
                if (!scope.open and !scope.quiet and missing.len != 0) {
                    const in = try self.combine(missing, try self.variables(p, .in), .intersection);
                    try self.warn(scope, c, try std.fmt.allocPrint(self.allocator, "{s} needs {s}, which is never bound: this {s}", .{
                        if (in.len == 0) "^(…)" else "in(…)",
                        try self.showNames(missing),
                        if (in.len == 0) "set never matches" else "flounders",
                    }));
                }
                return after;
            },
            .sequence => |parts| {
                var result = bound;
                for (parts, 0..) |part, i| {
                    if (!scope.quiet and part.* == .exe and i + 1 < parts.len) {
                        if (exceptionModule(part.exe)) |module| {
                            if (try self.dropsException(module, parts[i + 1], &.{})) {
                                try self.warn(scope, part, try std.fmt.allocPrint(
                                    self.allocator,
                                    "the [{s}:error why] answer of {s}{s} is dropped here: handle it, or exe {s}.ok",
                                    .{ module, module, part.exe.name, module },
                                ));
                            }
                        }
                    }
                    result = try self.control(scope, result, part);
                }
                return result;
            },
            .soft_cut => |parts| {
                var left = try self.control(scope, bound, parts[0]);
                for (parts[1..]) |part| {
                    const only = try self.combine(left, bound, .difference);
                    const used = try self.combine(try self.reads(bound, part), only, .intersection);
                    if (used.len != 0)
                        try self.warnNames(scope, part, used, "{s} {s} bound only by the left arm of ;, but this right arm uses them: ; applies to the whole sequence on its left, so bind them before the parentheses");
                    const right = try self.control(scope, try self.combine(bound, used, .merge), part);
                    left = try self.combine(left, right, .intersection);
                }
                return left;
            },
            .alternative => |arms| {
                var result = try self.control(scope, bound, arms[0]);
                for (arms[1..]) |arm| result = try self.combine(result, try self.control(scope, bound, arm), .intersection);
                return result;
            },
            .any, .one, .all => |body| {
                var inner = scope;
                inner.effect = false;
                return self.control(inner, bound, body);
            },
            .job => |body| _ = try self.control(scope, bound, body),
            .group => |body| return self.control(scope, bound, body),
            .block => |body| _ = try self.control(scope, &.{}, body),
            .new => |p| return self.combine(bound, try self.variables(p, .binds), .merge),
            .exe => |ref| {
                const key = try wordKey(self.allocator, ref);
                if (self.program.word(key)) |body| {
                    if (body == .inline_body and !contains(scope.stack, key)) {
                        const stack = try self.allocator.alloc([]const u8, scope.stack.len + 1);
                        @memcpy(stack[0..scope.stack.len], scope.stack);
                        stack[scope.stack.len] = key;
                        var inner = scope;
                        inner.stack = stack;
                        inner.quiet = true;
                        return self.control(inner, bound, body.inline_body);
                    }
                }
            },
        }
        return bound;
    }

    fn loopBindings(self: *Analyzer, c: *const Control, key: []const u8, recursive: *bool) Allocator.Error!Names {
        switch (c.*) {
            .set => |p| return self.variables(p, .binds),
            .exe => |ref| recursive.* = recursive.* or std.mem.eql(u8, key, try wordKey(self.allocator, ref)),
            .group, .one, .any, .all => |body| return self.loopBindings(body, key, recursive),
            .sequence, .alternative, .soft_cut => |parts| {
                var result: Names = &.{};
                for (parts) |part| result = try self.combine(result, try self.loopBindings(part, key, recursive), .merge);
                return result;
            },
            else => {},
        }
        return &.{};
    }
};

fn wordKey(allocator: Allocator, ref: syntax.Name) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ ref.path, ref.name });
}

/// Warnings borrow program keys and live in the caller's analysis arena.
pub fn analyze(arena: Allocator, program: *const load.Program) Error![]const Warning {
    var analyzer: Analyzer = .{ .allocator = arena, .program = program };
    const words = try arena.dupe([]const u8, program.words.keys());
    std.mem.sort([]const u8, words, {}, less);
    for (words) |key| {
        const word = program.words.get(key).?;
        var scope: Scope = .{ .where = key, .stack = &.{key}, .effect = load.isEffect(word.name) };
        switch (word.body) {
            .block => |body| _ = try analyzer.control(scope, &.{}, body),
            .inline_body => |body| {
                scope.open = true;
                _ = try analyzer.control(scope, &.{}, body);
                var recursive = false;
                const names = try analyzer.loopBindings(body, key, &recursive);
                if (recursive and names.len != 0) try analyzer.warnings.append(arena, .{
                    .where = key,
                    .message = try std.fmt.allocPrint(arena, "{s} bound by set in this recursive ( ) word: they bind once, so later calls compare against the first values (fine if intended; a custom variable such as @mut rebinds)", .{try analyzer.showNames(names)}),
                    .at = try std.fmt.allocPrint(arena, "({s})", .{key}),
                });
            },
            .native => {},
        }
    }
    const kinds = try arena.dupe([]const u8, program.kinds.keys());
    std.mem.sort([]const u8, kinds, {}, less);
    for (kinds) |key| {
        const rules = program.kind(key).?;
        for (std.enums.values(syntax.Rule)) |rule| {
            if (rules[@backingInt(rule)]) |body| {
                const where = try std.fmt.allocPrint(arena, "{s} {s}", .{ key, @tagName(rule) });
                _ = try analyzer.control(.{ .where = where, .stack = &.{} }, &.{}, body);
            }
        }
    }
    return analyzer.warnings.items;
}
