//! Cardinality analysis following compile.ml's semideterministic pass.
const std = @import("std");
const load = @import("../load.zig");
const syntax = @import("../syntax.zig");
const eval = @import("../eval.zig");
const value = @import("../value.zig");
const Key = @import("../seed.zig").Key;
const Pattern = syntax.Pattern;
const Control = syntax.Control;
const Allocator = std.mem.Allocator;

pub const Word = struct {
    name: []const u8,
    body: *const Control,
    kind: Kind = .function,
    reason: ?[]const u8 = null,
};
const Kind = enum { function, stream, interpreted };
const Names = std.StringHashMapUnmanaged(void);
const Finding = struct { kind: Kind, reason: []const u8 };

fn patternChildren(p: *const Pattern, buffer: *[3]*const Pattern) []const *const Pattern {
    return switch (p.*) {
        .list_item, .set_item, .char, .in, .byte, .language => |*q| @as(*const [1]*const Pattern, @ptrCast(q)),
        .int_width => @as(*const [1]*const Pattern, @ptrCast(&p.int_width.pattern)),
        .float_width => @as(*const [1]*const Pattern, @ptrCast(&p.float_width.pattern)),
        .pack => @as(*const [1]*const Pattern, @ptrCast(&p.pack.pattern)),
        .entry, .sized => |*items| items,
        .operation => |op| op.items,
        .vector => |items| items,
        .repeat => |rep| blk: {
            buffer.* = .{ rep.pattern, rep.lo, rep.hi };
            break :blk buffer;
        },
        else => &.{},
    };
}

fn contains(p: *const Pattern, tag: std.meta.Tag(Pattern)) bool {
    if (p.* == tag) return true;
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (contains(child, tag)) return true;
    return false;
}

// The reference regards membership inside a language or repetition as
// part of that pattern, rather than an enumerating get.
fn enumerates(p: *const Pattern) bool {
    if (p.* == .in) return true;
    if (p.* == .language or p.* == .repeat) return false;
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (enumerates(child)) return true;
    return false;
}

fn known(p: *const Pattern, env: Names) bool {
    if (p.* == .variable) return env.contains(p.variable);
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (!known(child, env)) return false;
    return true;
}

const Shape = struct {
    category: enum { list, text, number, symbol, bytes, entry, vector, empty, set },
    pre: []const Atom = &.{},
    post: []const Atom = &.{},
    rest: ?[]const u8 = null,
};
const Atom = union(enum) { pattern: *const Pattern, point: u21, char: *const Pattern, class: *const Pattern };

const State = struct {
    arena: Allocator,
    program: *const load.Program,
    words: std.StringHashMapUnmanaged(*Word) = .empty,
    inline_stack: Names = .empty,
    failed_pattern: ?*const Pattern = null,

    fn format(self: *State, p: *const Pattern) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        var diag: syntax.Diagnostic = .{};
        defer diag.deinit(self.program.heap.gpa);
        try syntax.formatPattern(self.program.heap.gpa, self.program.heap, p, &out.writer, &diag);
        return out.written();
    }

    fn isClass(self: *State, p: *const Pattern) Allocator.Error!bool {
        if (!known(p, .{})) return false;
        var ctx: eval.Context = .{ .program = self.program };
        const object = (eval.build(&ctx, p, null) catch |err| switch (err) {
            error.Runtime => {
                if (ctx.message) |message| ctx.heap().gpa.free(message);
                return false;
            },
            error.OutOfMemory => return error.OutOfMemory,
        }) orelse return false;
        defer ctx.heap().release(object);
        return switch (ctx.heap().tag(object)) {
            .set => blk: {
                if (!object.isPointer()) break :blk false;
                if (object.header().kind == .chars) break :blk true;
                if (object.header().kind != .set) break :blk false;
                for (ctx.heap().arrayItems(object)) |item| {
                    if (ctx.heap().tag(item) != .str or ctx.heap().strItems(item).len != 1) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn shape(self: *State, p: *const Pattern) Allocator.Error!?Shape {
        return switch (p.*) {
            .number => .{ .category = .number },
            .symbol => .{ .category = .symbol },
            .bytes => .{ .category = .bytes },
            .entry => .{ .category = .entry },
            .vector => .{ .category = .vector },
            .empty => .{ .category = .empty },
            .set_item => .{ .category = .set },
            .nil => .{ .category = .list },
            .list_item, .string, .char => self.series(&.{p}, p.* == .list_item),
            .operation => |op| blk: {
                if (op.op == .disj or op.op == .cat) {
                    for (op.items) |item| if (item.* == .set_item) break :blk .{ .category = .set };
                }
                if (op.op != .cat) break :blk null;
                break :blk (try self.series(op.items, true)) orelse try self.series(op.items, false);
            },
            else => null,
        };
    }

    fn series(self: *State, items: []const *const Pattern, list: bool) Allocator.Error!?Shape {
        var parts: std.ArrayList(Atom) = .empty;
        var boundary: ?usize = null;
        var rest: ?[]const u8 = null;
        var has_piece = false;
        for (items) |item| {
            if (item.* == .variable) {
                if (rest != null) return null;
                boundary = parts.items.len;
                rest = item.variable;
                continue;
            }
            has_piece = has_piece or item.* != .nil;
            if (list) {
                switch (item.*) {
                    .nil => {},
                    .list_item => |q| try parts.append(self.arena, .{ .pattern = q }),
                    else => return null,
                }
            } else switch (item.*) {
                .char => |q| try parts.append(self.arena, .{ .char = q }),
                .string => |points| for (points) |cp| try parts.append(self.arena, .{ .point = cp }),
                .in => |q| {
                    if (!try self.isClass(q)) return null;
                    try parts.append(self.arena, .{ .class = q });
                },
                else => return null,
            }
        }
        if (!has_piece) return null;
        if (rest) |name| for (parts.items) |part| switch (part) {
            .pattern, .char => |q| {
                if (uses(q, name)) return null;
            },
            else => {},
        };
        const split = boundary orelse parts.items.len;
        return .{ .category = if (list) .list else .text, .pre = parts.items[0..split], .post = parts.items[split..], .rest = rest };
    }

    fn atomApart(self: *State, a: Atom, b: Atom) anyerror!bool {
        if (a == .pattern and b == .pattern) return self.apart(a.pattern, b.pattern);
        const pa = point(self.program.heap, a);
        const pb = point(self.program.heap, b);
        if (pa != null and pb != null) return pa.? != pb.?;
        if (pa != null and b == .class) return self.excludes(b.class, pa.?);
        if (pb != null and a == .class) return self.excludes(a.class, pb.?);
        return false;
    }

    fn excludes(self: *State, p: *const Pattern, cp: u21) !bool {
        var ctx: eval.Context = .{ .program = self.program };
        defer if (ctx.message) |m| ctx.heap().gpa.free(m);
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &bytes) catch return false;
        const str = ctx.heap().strUtf8(bytes[0..len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        defer ctx.heap().release(str);
        const test_pattern: Pattern = .{ .in = p };
        const test_control: Control = .{ .set = &test_pattern };
        const stream = try eval.Stream.control(&ctx, &test_control, .{ .object = str }, Key.ofSeed("compile"));
        defer stream.destroy(&ctx);
        var budget: usize = 2000;
        const result = stream.probe(&ctx, &budget) catch |err| switch (err) {
            error.Runtime => return false,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (result == .answer) result.answer.deinit(ctx.heap());
        return result == .exhausted;
    }

    fn apart(self: *State, a: *const Pattern, b: *const Pattern) anyerror!bool {
        const x = (try self.shape(a)) orelse return false;
        const y = (try self.shape(b)) orelse return false;
        if ((x.category == .empty and y.category == .set) or (y.category == .empty and x.category == .set)) return true;
        if (x.category == .empty or y.category == .empty or x.category == .set or y.category == .set) return false;
        if (x.category != y.category) return true;
        switch (x.category) {
            .list, .text => {
                const nx = x.pre.len + x.post.len;
                const ny = y.pre.len + y.post.len;
                if ((x.rest == null and ny > nx) or (y.rest == null and nx > ny)) return true;
                for (x.pre[0..@min(x.pre.len, y.pre.len)], y.pre[0..@min(x.pre.len, y.pre.len)]) |l, r| {
                    if (try self.atomApart(l, r)) return true;
                }
                return false;
            },
            .entry, .vector => {
                var l_buf: [3]*const Pattern = undefined;
                var r_buf: [3]*const Pattern = undefined;
                const l = patternChildren(a, &l_buf);
                const r = patternChildren(b, &r_buf);
                if (l.len != r.len) return true;
                for (l, r) |lp, rp| if (try self.apart(lp, rp)) return true;
                return false;
            },
            .number, .symbol, .bytes => {
                var ctx: eval.Context = .{ .program = self.program };
                defer if (ctx.message) |m| ctx.heap().gpa.free(m);
                const l = (try eval.build(&ctx, a, null)) orelse return false;
                defer ctx.heap().release(l);
                const r = (try eval.build(&ctx, b, null)) orelse return false;
                defer ctx.heap().release(r);
                return !value.equal(ctx.heap(), l, r);
            },
            else => unreachable,
        }
    }

    fn imply(self: *State, ctx: *eval.Context, a: *const Pattern, b: *const Pattern, env: *eval.Env) anyerror!void {
        if (b.* == .variable and simple(a)) {
            const v = (try eval.build(ctx, a, null)) orelse return;
            defer ctx.heap().release(v);
            try addKnown(ctx, env, b.variable, v);
            return;
        }
        const x = (try self.shape(a)) orelse return;
        const y = (try self.shape(b)) orelse return;
        if (x.category != y.category) return;
        switch (x.category) {
            .list, .text => {
                const n = @min(x.pre.len, y.pre.len);
                for (x.pre[0..n], y.pre[0..n]) |l, r| {
                    if (l == .pattern and r == .pattern) try self.imply(ctx, l.pattern, r.pattern, env);
                    if (l == .point and r == .char and r.char.* == .variable)
                        try addKnown(ctx, env, r.char.variable, try ctx.heap().int(l.point));
                }
            },
            .entry => for (a.entry, b.entry) |l, r| try self.imply(ctx, l, r, env),
            else => {},
        }
    }

    fn refutes(self: *State, pa: *const Pattern, pb: *const Pattern, b: *const Control) anyerror!bool {
        var steps: std.ArrayList(*const Control) = .empty;
        try flatten(self.arena, b, &steps);
        if (steps.items.len == 0 or steps.items[0].* != .set or steps.items[0].set != pb) return false;
        var ctx: eval.Context = .{ .program = self.program };
        const heap = ctx.heap();
        defer if (ctx.message) |message| heap.gpa.free(message);
        var env: eval.Env = null;
        defer eval.release(heap, env);
        try self.imply(&ctx, pa, pb, &env);
        if (env == null) return false;
        var current: ?value.Value = null;
        defer if (current) |v| heap.release(v);
        const key = Key.ofSeed("compile");
        var budget: usize = 20000;
        for (steps.items[1..]) |step| switch (step.*) {
            .get => |p| {
                if (enumerates(p) or contains(p, .custom)) return false;
                if (current) |v| heap.release(v);
                current = null;
                if (knownValues(p, env)) {
                    current = eval.build(&ctx, p, env) catch |err| switch (err) {
                        error.Runtime => return false,
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    if (current == null) return true;
                }
            },
            .set, .exe => {
                if (step.* == .exe and !self.safeCall(step.exe, 0)) return false;
                const object = current orelse return false;
                const stream = try eval.Stream.control(&ctx, step, .{ .object = object, .env = env }, key);
                defer stream.destroy(&ctx);
                const result = stream.probe(&ctx, &budget) catch |err| switch (err) {
                    error.Runtime => return false,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                switch (result) {
                    .exhausted => return true,
                    .unknown => return false,
                    .answer => |answer| {
                        defer answer.deinit(heap);
                        const again = stream.probe(&ctx, &budget) catch |err| switch (err) {
                            error.Runtime => return false,
                            error.OutOfMemory => return error.OutOfMemory,
                        };
                        if (again == .answer) again.answer.deinit(heap);
                        if (again != .exhausted) return false;
                        heap.release(object);
                        current = heap.retain(answer.object);
                        if (step.* == .set) {
                            const copy = answer.clone(heap);
                            heap.release(copy.object);
                            eval.release(heap, env);
                            env = copy.env;
                        }
                    },
                }
            },
            else => return false,
        };
        return false;
    }

    fn safeCall(self: *State, name: syntax.Name, depth: usize) bool {
        if (depth == 16 or load.isEffect(name.name)) return false;
        const key = std.fmt.allocPrint(self.arena, "{s}.{s}", .{ name.path, name.name }) catch return false;
        const body = self.program.word(key) orelse return false;
        return switch (body) {
            .native => false,
            .block, .inline_body => |ctl| self.safeControl(ctl, depth + 1),
        };
    }

    fn safeControl(self: *State, ctl: *const Control, depth: usize) bool {
        return switch (ctl.*) {
            .exe => |name| self.safeCall(name, depth),
            .set, .get => |p| !contains(p, .custom),
            .new, .job => false,
            .group, .block, .all, .one, .any => |q| self.safeControl(q, depth),
            .sequence, .alternative, .soft_cut => |items| blk: {
                for (items) |q| if (!self.safeControl(q, depth)) break :blk false;
                break :blk true;
            },
            else => true,
        };
    }

    fn semiMatch(self: *State, p: *const Pattern, env: *Names, number: bool) anyerror!bool {
        const ok = try self.semiMatchInner(p, env, number);
        if (!ok and self.failed_pattern == null) self.failed_pattern = p;
        return ok;
    }

    fn semiMatchInner(self: *State, p: *const Pattern, env: *Names, number: bool) anyerror!bool {
        if (simple(p) or p.* == .empty) return true;
        switch (p.*) {
            .variable => |name| {
                try env.put(self.arena, name, {});
                return true;
            },
            .entry, .vector => {
                var buffer: [3]*const Pattern = undefined;
                for (patternChildren(p, &buffer)) |q| if (!try self.semiMatch(q, env, false)) return false;
                return true;
            },
            .in => |q| return known(q, env.*),
            .operation => |op| switch (op.op) {
                .add => {
                    var literal = number;
                    var unknown: ?[]const u8 = null;
                    for (op.items) |q| {
                        literal = literal or q.* == .number;
                        if (known(q, env.*) and !enumerates(q)) continue;
                        const operand = if (q.* == .int_width) q.int_width.pattern else q;
                        if (operand.* != .variable or unknown != null) return false;
                        unknown = operand.variable;
                    }
                    if (!literal or unknown == null) return false;
                    try env.put(self.arena, unknown.?, {});
                    return true;
                },
                .disj => if (op.items.len == 2) {
                    const item = if (op.items[0].* == .set_item) op.items[0] else op.items[1];
                    const rest = if (op.items[0].* == .set_item) op.items[1] else op.items[0];
                    if (item.* == .set_item and item.set_item.* == .entry and rest.* == .variable and !env.contains(rest.variable)) {
                        const key, const v = item.set_item.entry;
                        if (known(key, env.*) and !enumerates(key) and !uses(v, rest.variable)) {
                            if (!try self.semiMatch(v, env, false)) return false;
                            try env.put(self.arena, rest.variable, {});
                            return true;
                        }
                    }
                },
                else => {},
            },
            else => {},
        }
        const s = (try self.shape(p)) orelse return false;
        if (s.category != .list and s.category != .text) return false;
        if (s.rest) |name| if (env.contains(name)) return false;
        for ([_][]const Atom{ s.pre, s.post }) |parts| for (parts) |part| switch (part) {
            .pattern, .char => |q| if (!try self.semiMatch(q, env, false)) return false,
            else => {},
        };
        if (s.rest) |name| try env.put(self.arena, name, {});
        return true;
    }

    fn inspect(self: *State, ctl: *const Control, env: *Names, current: *?*const Pattern) anyerror!?Finding {
        switch (ctl.*) {
            .nop, .comment => {},
            .get, .set, .die => |p| {
                if (contains(p, .custom)) return .{ .kind = .interpreted, .reason = "a kind" };
                if (ctl.* == .set) {
                    self.failed_pattern = null;
                    if (!try self.semiMatch(p, env, current.* != null and current.*.?.* == .number))
                        return .{ .kind = .stream, .reason = try std.fmt.allocPrint(self.arena, "set set {s}", .{try self.format(self.failed_pattern.?)}) };
                } else if (ctl.* == .get) {
                    if (enumerates(p)) return .{ .kind = .stream, .reason = "get in(…)" };
                    current.* = p;
                }
            },
            .sequence => |items| for (items) |child| {
                if (try self.inspect(child, env, current)) |finding| return finding;
            },
            .group, .all => |child| return self.inspect(child, env, current),
            .block => |child| {
                var local: Names = .empty;
                return self.inspect(child, &local, current);
            },
            .alternative, .soft_cut => |items| {
                if (ctl.* == .alternative) {
                    var arms: std.ArrayList(*const Control) = .empty;
                    try alternatives(self.arena, ctl, &arms);
                    for (arms.items, 0..) |left, i| for (arms.items[i + 1 ..]) |right| {
                        const a = lead(left);
                        const b = lead(right);
                        if (a != null and b != null and
                            (try self.apart(a.?, b.?) or try self.refutes(a.?, b.?, right) or try self.refutes(b.?, a.?, left))) continue;
                        var reason: std.Io.Writer.Allocating = .init(self.arena);
                        try reason.writer.writeAll("arms that can both match: ");
                        for (arms.items, 0..) |arm, j| {
                            if (j > 0) try reason.writer.writeAll(" | ");
                            try reason.writer.writeAll(if (lead(arm)) |p| try self.format(p) else "…");
                        }
                        return .{ .kind = .stream, .reason = reason.written() };
                    };
                }
                var common: ?Names = null;
                for (items) |child| {
                    var branch = try env.clone(self.arena);
                    var input = current.*;
                    if (try self.inspect(child, &branch, &input)) |finding| return finding;
                    if (common) |*previous| {
                        var intersection: Names = .empty;
                        var iter = previous.keyIterator();
                        while (iter.next()) |name| {
                            if (branch.contains(name.*)) try intersection.put(self.arena, name.*, {});
                        }
                        previous.* = intersection;
                    } else common = branch;
                }
                env.* = common orelse env.*;
                current.* = null;
            },
            .one => |child| {
                if (takeApart(child)) |parts| {
                    if (!env.contains(parts.rest) and !uses(parts.element, parts.rest) and !enumerates(parts.element) and try self.semiMatch(parts.element, env, false)) {
                        try env.put(self.arena, parts.rest, {});
                        return null;
                    }
                }
                return self.inspect(child, env, current);
            },
            .any => return .{ .kind = .interpreted, .reason = "any" },
            .new => return .{ .kind = .interpreted, .reason = "new" },
            .job => return .{ .kind = .interpreted, .reason = "job" },
            .exe => |name| {
                if (load.isEffect(name.name)) return .{ .kind = .interpreted, .reason = "a call to an effect word" };
                const key = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ name.path, name.name });
                const body = self.program.word(key) orelse return .{
                    .kind = .interpreted,
                    .reason = try std.fmt.allocPrint(self.arena, "the unknown word {s}", .{key}),
                };
                switch (body) {
                    .inline_body => |child| {
                        const existed = try self.inline_stack.fetchPut(self.arena, key, {});
                        if (existed != null) return .{ .kind = .interpreted, .reason = "an inline word that calls itself" };
                        defer _ = self.inline_stack.remove(key);
                        return self.inspect(child, env, current);
                    },
                    .block => if (self.words.get(key).?.kind != .function) return .{
                        .kind = .stream,
                        .reason = try std.fmt.allocPrint(self.arena, "exe {s}", .{key}),
                    },
                    .native => if (!std.mem.startsWith(u8, name.path, "std/")) return .{
                        .kind = .stream,
                        .reason = try std.fmt.allocPrint(self.arena, "exe {s}", .{key}),
                    },
                }
                current.* = null;
            },
        }
        return null;
    }

    fn flow(self: *State, ctl: *const Control, env: *Flow) Allocator.Error!bool {
        switch (ctl.*) {
            .set, .get, .die => |p| {
                var names: Names = .empty;
                try collect(self.arena, p, &names, false);
                var it = names.keyIterator();
                while (it.next()) |name| {
                    if (env.seen.contains(name.*) and !env.bound.contains(name.*)) return false;
                    if (ctl.* == .set) try env.seen.put(self.arena, name.*, {});
                }
                if (ctl.* == .set) try collect(self.arena, p, &env.bound, true);
            },
            .sequence => |items| for (items) |child| {
                if (!try self.flow(child, env)) return false;
            },
            .alternative, .soft_cut => |items| {
                var common: ?Names = null;
                var seen = try env.seen.clone(self.arena);
                for (items) |child| {
                    var branch: Flow = .{
                        .seen = try env.seen.clone(self.arena),
                        .bound = try env.bound.clone(self.arena),
                    };
                    if (!try self.flow(child, &branch)) return false;
                    var it = branch.seen.keyIterator();
                    while (it.next()) |name| try seen.put(self.arena, name.*, {});
                    if (common) |previous| {
                        var shared: Names = .empty;
                        it = previous.keyIterator();
                        while (it.next()) |name| {
                            if (branch.bound.contains(name.*)) try shared.put(self.arena, name.*, {});
                        }
                        common = shared;
                    } else common = branch.bound;
                }
                env.* = .{ .seen = seen, .bound = common orelse env.bound };
            },
            .block => |child| {
                var local: Flow = .{};
                return self.flow(child, &local);
            },
            .group, .all, .one => |child| return self.flow(child, env),
            .exe => |name| {
                const key = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ name.path, name.name });
                if (self.program.word(key)) |body| {
                    if (body == .inline_body) return self.flow(body.inline_body, env);
                }
            },
            else => {},
        }
        return true;
    }

    fn unsupported(self: *State, ctl: *const Control) Allocator.Error!?[]const u8 {
        switch (ctl.*) {
            .get, .set, .die => |p| return if (contains(p, .custom)) "a kind" else null,
            .nop, .comment => {},
            .new, .job, .any => return @tagName(ctl.*),
            .exe => |name| {
                if (load.isEffect(name.name)) return "a call to an effect word";
                const key = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ name.path, name.name });
                const body = self.program.word(key) orelse return try std.fmt.allocPrint(self.arena, "the unknown word {s}", .{key});
                if (body == .inline_body) {
                    if ((try self.inline_stack.fetchPut(self.arena, key, {})) != null) return "an inline word that calls itself";
                    defer _ = self.inline_stack.remove(key);
                    return self.unsupported(body.inline_body);
                }
            },
            .group, .all, .one, .block => |q| return self.unsupported(q),
            .sequence, .alternative, .soft_cut => |items| for (items) |q| {
                if (try self.unsupported(q)) |reason| return reason;
            },
        }
        return null;
    }
};

const Flow = struct { seen: Names = .empty, bound: Names = .empty };

fn collect(arena: Allocator, p: *const Pattern, names: *Names, binding: bool) Allocator.Error!void {
    if (p.* == .variable) return names.put(arena, p.variable, {});
    if (binding and (p.* == .in or p.* == .language)) return;
    var buffer: [3]*const Pattern = undefined;
    const children = patternChildren(p, &buffer);
    for (if (binding and p.* == .repeat) children[1..] else children) |child|
        try collect(arena, child, names, binding);
}

fn simple(p: *const Pattern) bool {
    switch (p.*) {
        .number, .string, .symbol, .nil, .bytes => return true,
        .list_item, .entry, .vector => {},
        else => return false,
    }
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (!simple(child)) return false;
    return true;
}

fn uses(p: *const Pattern, name: []const u8) bool {
    if (p.* == .variable) return std.mem.eql(u8, p.variable, name);
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (uses(child, name)) return true;
    return false;
}

fn knownValues(p: *const Pattern, env: eval.Env) bool {
    if (p.* == .variable) return eval.lookup(env, p.variable) != null;
    var buffer: [3]*const Pattern = undefined;
    for (patternChildren(p, &buffer)) |child| if (!knownValues(child, env)) return false;
    return true;
}

fn addKnown(ctx: *eval.Context, env: *eval.Env, name: []const u8, v: value.Value) !void {
    const next = try eval.bind(ctx.heap(), env.*, name, v);
    eval.release(ctx.heap(), env.*);
    env.* = next;
}

fn point(heap: *value.Heap, atom: Atom) ?u21 {
    return switch (atom) {
        .point => |cp| cp,
        .char => |p| blk: {
            if (p.* != .number) break :blk null;
            var buffer: value.integer.Buffer = undefined;
            break :blk heap.intView(p.number, &buffer).toInt(u21) catch null;
        },
        else => null,
    };
}

fn lead(ctl: *const Control) ?*const Pattern {
    return switch (ctl.*) {
        .set => |p| p,
        .sequence => |items| blk: {
            for (items) |q| {
                if (q.* == .nop or q.* == .comment) continue;
                break :blk lead(q);
            }
            break :blk null;
        },
        .group, .block, .one => |q| lead(q),
        else => null,
    };
}

fn flatten(arena: Allocator, ctl: *const Control, out: *std.ArrayList(*const Control)) Allocator.Error!void {
    switch (ctl.*) {
        .sequence => |items| for (items) |q| try flatten(arena, q, out),
        .group => |q| try flatten(arena, q, out),
        .nop, .comment => {},
        else => try out.append(arena, ctl),
    }
}

fn alternatives(arena: Allocator, ctl: *const Control, out: *std.ArrayList(*const Control)) Allocator.Error!void {
    switch (ctl.*) {
        .alternative => |items| for (items) |q| try alternatives(arena, q, out),
        .group => |q| if (q.* == .alternative) try alternatives(arena, q, out) else try out.append(arena, ctl),
        else => try out.append(arena, ctl),
    }
}

fn takeApart(ctl: *const Control) ?struct { element: *const Pattern, rest: []const u8 } {
    if (ctl.* == .group) return takeApart(ctl.group);
    if (ctl.* != .set or ctl.set.* != .operation) return null;
    const op = ctl.set.operation;
    if (op.op != .disj or op.items.len != 2) return null;
    const item = if (op.items[0].* == .set_item) op.items[0] else op.items[1];
    const rest = if (op.items[0].* == .set_item) op.items[1] else op.items[0];
    return if (item.* == .set_item and rest.* == .variable) .{ .element = item.set_item, .rest = rest.variable } else null;
}

pub fn analyze(arena: Allocator, program: *const load.Program) ![]const Word {
    var words: std.ArrayList(Word) = .empty;
    for (program.words.keys(), program.words.values()) |name, word| {
        if (word.body == .block and !load.isEffect(word.name))
            try words.append(arena, .{ .name = name, .body = word.body.block });
    }
    std.mem.sort(Word, words.items, {}, struct {
        fn less(_: void, a: Word, b: Word) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var state: State = .{ .arena = arena, .program = program };
    for (words.items) |*word| try state.words.put(arena, word.name, word);
    var changed = true;
    while (changed) {
        changed = false;
        for (words.items) |*word| {
            if (word.kind != .function) continue;
            var scratch = std.heap.ArenaAllocator.init(arena);
            defer scratch.deinit();
            state.arena = scratch.allocator();
            state.inline_stack = .empty;
            var env: Names = .empty;
            var current: ?*const Pattern = null;
            const finding: ?Finding = if (try state.unsupported(word.body)) |reason|
                .{ .kind = .interpreted, .reason = reason }
            else
                try state.inspect(word.body, &env, &current);
            if (finding) |f| {
                var flow: Flow = .{};
                if (f.kind == .stream and !try state.flow(word.body, &flow)) {
                    word.kind = .interpreted;
                    word.reason = "a variable bound in only some arms";
                } else {
                    word.kind = f.kind;
                    word.reason = try arena.dupe(u8, f.reason);
                }
                changed = true;
            }
        }
    }
    return words.items;
}
