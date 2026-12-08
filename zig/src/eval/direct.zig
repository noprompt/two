//! Destructuring for pattern shapes with a unique split. Bindings own
//! their values, while the object and its elements are borrowed.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const c = @import("common.zig");
const build = @import("build.zig");
const matcher = @import("match.zig");
const Pattern = syntax.Pattern;
const Value = value.Value;

pub fn supports(p: *const Pattern, matching: bool) bool {
    return if (matching) supportsMatch(p) else supportsBuild(p);
}

fn supportsMatch(p: *const Pattern) bool {
    return switch (p.*) {
        .variable, .number, .bytes, .nil, .empty, .string, .symbol => true,
        .entry => |pair| supportsMatch(pair[0]) and supportsMatch(pair[1]),
        .vector => |items| all(items, supportsMatch),
        .list_item, .char => |q| supportsMatch(q),
        .in => |q| q.* == .set_ref,
        .operation => |op| blk: {
            if (op.op != .cat) break :blk false;
            var segments: usize = 0;
            var list = false;
            var text = false;
            for (op.items) |part| switch (part.*) {
                .variable => segments += 1,
                .list_item => |q| {
                    list = true;
                    if (!supportsMatch(q)) break :blk false;
                },
                .nil => list = true,
                .string => text = true,
                .char => |q| {
                    text = true;
                    if (!supportsMatch(q)) break :blk false;
                },
                .in => |q| {
                    text = true;
                    if (!literalClass(q)) break :blk false;
                },
                else => break :blk false,
            };
            break :blk list != text and segments <= 1;
        },
        else => false,
    };
}

// A get with no selections or custom rules is just construction.
fn supportsBuild(p: *const Pattern) bool {
    return switch (p.*) {
        .in, .custom => false,
        .list_item, .set_item, .char, .byte, .language => |q| supportsBuild(q),
        .int_width => |w| supportsBuild(w.pattern),
        .float_width => |w| supportsBuild(w.pattern),
        .pack => |w| supportsBuild(w.pattern),
        .repeat => |r| supportsBuild(r.pattern) and supportsBuild(r.lo) and supportsBuild(r.hi),
        .entry, .sized => |qs| all(&qs, supportsBuild),
        .vector => |qs| all(qs, supportsBuild),
        .operation => |op| all(op.items, supportsBuild),
        else => true,
    };
}

fn literalClass(p: *const Pattern) bool {
    return switch (p.*) {
        .set_item => |q| q.* == .string and q.string.len == 1,
        .operation => |op| blk: {
            if (op.op != .cat) break :blk false;
            for (op.items) |q| if (!literalClass(q)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn classContains(p: *const Pattern, cp: u21) bool {
    if (p.* == .set_item) return p.set_item.string[0] == cp;
    for (p.operation.items) |q| if (classContains(q, cp)) return true;
    return false;
}

fn textMatch(ctx: *c.Context, parts: []const *const Pattern, object: Value, env: *c.Env) c.Error!bool {
    const heap = ctx.heap();
    const points = heap.strItems(object);
    var fixed: usize = 0;
    var segment = false;
    for (parts) |part| switch (part.*) {
        .string => |s| fixed += s.len,
        .char, .in => fixed += 1,
        .variable => segment = true,
        else => return false,
    };
    if (points.len < fixed or (!segment and points.len != fixed)) return false;
    const rest = points.len - fixed;
    var offset: usize = 0;
    for (parts) |part| switch (part.*) {
        .string => |s| {
            if (!std.mem.eql(u21, points[offset..][0..s.len], s)) return false;
            offset += s.len;
        },
        .char => |q| {
            if (!try match(ctx, q, .small(points[offset]), env)) return false;
            offset += 1;
        },
        .in => |q| {
            if (!classContains(q, points[offset])) return false;
            offset += 1;
        },
        .variable => {
            const middle = try heap.slice(object, offset, rest);
            defer heap.release(middle);
            if (!try match(ctx, part, middle, env)) return false;
            offset += rest;
        },
        else => unreachable,
    };
    return true;
}

fn referenceMember(ctx: *c.Context, p: *const Pattern, object: Value, env: c.Env) c.Error!bool {
    const heap = ctx.heap();
    const name = p.set_ref;
    var buffer: [128]u8 = undefined;
    const key_text = if (name.tableKey()) |key| key else std.fmt.bufPrint(&buffer, "{s}^{s}", .{ name.path, name.name });
    if (key_text) |key| {
        // Extensions take precedence over a standard set, as in build.
        if (ctx.program.registry) |registry| {
            if (registry.sets.get(key)) |set| return matcher.setMember(ctx, set, object);
        }
        if (value.sets.builtinCharIntervals(key)) |intervals| {
            const cp = value.sets.codeOf(heap, object) orelse return false;
            for (intervals) |range| {
                if (cp >= range.lo and cp <= range.hi) return true;
            }
            return false;
        }
    } else |_| {}
    const set = (try build.build(ctx, p, env)) orelse return false;
    defer heap.release(set);
    return matcher.setMember(ctx, set, object);
}

fn all(items: []const *const Pattern, comptime supported: fn (*const Pattern) bool) bool {
    for (items) |p| if (!supported(p)) return false;
    return true;
}

pub fn destructure(ctx: *c.Context, comptime tag: std.meta.Tag(Pattern), p: *const Pattern, object: Value, env: *c.Env) c.Error!bool {
    const heap = ctx.heap();
    switch (tag) {
        .variable => {
            if (c.lookup(env.*, p.variable)) |previous| return value.equal(heap, previous, object);
            const next = try c.bind(heap, env.*, p.variable, object);
            c.release(heap, env.*);
            env.* = next;
            return true;
        },
        .nil => return heap.tag(object) == .list and heap.listItems(object).len == 0,
        .empty => return matcher.setIsEmpty(ctx, object),
        .number, .bytes => return value.equal(heap, @field(p.*, @tagName(tag)), object),
        .entry => {
            if (heap.tag(object) != .entry) return false;
            return try match(ctx, p.entry[0], heap.entryKey(object), env) and
                try match(ctx, p.entry[1], heap.entryVal(object), env);
        },
        .vector => {
            if (heap.tag(object) != .vec) return false;
            const items = heap.arrayItems(object);
            if (items.len != p.vector.len) return false;
            for (p.vector, items) |part, item| if (!try match(ctx, part, item, env)) return false;
            return true;
        },
        .list_item => {
            if (heap.tag(object) != .list or heap.listItems(object).len != 1) return false;
            return match(ctx, p.list_item, heap.listItems(object)[0], env);
        },
        .char => {
            if (heap.tag(object) != .str or heap.strItems(object).len != 1) return false;
            return match(ctx, p.char, Value.small(heap.strItems(object)[0]), env);
        },
        .operation => {
            if (heap.tag(object) == .str) return textMatch(ctx, p.operation.items, object, env);
            if (heap.tag(object) != .list) return false;
            const items = heap.listItems(object);
            var fixed: usize = 0;
            var segment = false;
            for (p.operation.items) |part| switch (part.*) {
                .list_item => fixed += 1,
                .variable => segment = true,
                .nil => {},
                else => return false,
            };
            if (items.len < fixed or (!segment and items.len != fixed)) return false;
            var offset: usize = 0;
            for (p.operation.items) |part| switch (part.*) {
                .list_item => |child| {
                    if (!try match(ctx, child, items[offset], env)) return false;
                    offset += 1;
                },
                .variable => {
                    const len = items.len - fixed;
                    const middle = try heap.slice(object, offset, len);
                    defer heap.release(middle);
                    if (!try match(ctx, part, middle, env)) return false;
                    offset += len;
                },
                .nil => {},
                else => unreachable,
            };
            return true;
        },
        .string => return heap.tag(object) == .str and std.mem.eql(u21, heap.strItems(object), p.string),
        .in => return referenceMember(ctx, p.in, object, env.*),
        .symbol => {
            const expected = (try build.build(ctx, p, env.*)) orelse return false;
            defer heap.release(expected);
            return value.equal(heap, expected, object);
        },
        else => unreachable,
    }
}

pub fn match(ctx: *c.Context, p: *const Pattern, object: Value, env: *c.Env) c.Error!bool {
    return switch (p.*) {
        inline .variable, .number, .bytes, .nil, .empty, .string, .symbol, .entry, .vector, .list_item, .char, .operation, .in => |_, tag| destructure(ctx, tag, p, object, env),
        else => unreachable,
    };
}
