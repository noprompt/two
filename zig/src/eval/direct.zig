//! Destructuring for pattern shapes with a unique split. Bindings own
//! their values, while the object and its elements are borrowed.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const c = @import("common.zig");
const build = @import("build.zig");
const Pattern = syntax.Pattern;
const Value = value.Value;

pub fn supports(p: *const Pattern, matching: bool) bool {
    return switch (p.*) {
        .variable, .number, .bytes, .nil, .string, .symbol => true,
        .empty => !matching,
        .entry => |pair| supports(pair[0], matching) and supports(pair[1], matching),
        .vector => |items| all(items, matching),
        .list_item, .char => |q| supports(q, matching),
        .operation => |op| blk: {
            if (op.op != .cat) break :blk false;
            var segments: usize = 0;
            var list = false;
            for (op.items) |part| switch (part.*) {
                .variable => segments += 1,
                .list_item => |q| {
                    list = true;
                    if (!supports(q, matching)) break :blk false;
                },
                .nil => list = true,
                else => break :blk false,
            };
            break :blk list and segments <= 1;
        },
        else => false,
    };
}

fn all(items: []const *const Pattern, matching: bool) bool {
    for (items) |p| if (!supports(p, matching)) return false;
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
            if (heap.tag(object) != .list) return false;
            const items = heap.listItems(object);
            var fixed: usize = 0;
            var segment = false;
            for (p.operation.items) |part| {
                fixed += @intFromBool(part.* == .list_item);
                segment = segment or part.* == .variable;
            }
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
        .symbol, .string => {
            const expected = (try build.build(ctx, p, env.*)) orelse return false;
            defer heap.release(expected);
            return value.equal(heap, expected, object);
        },
        else => unreachable,
    }
}

pub fn match(ctx: *c.Context, p: *const Pattern, object: Value, env: *c.Env) c.Error!bool {
    return switch (p.*) {
        inline .variable, .number, .bytes, .nil, .string, .symbol, .entry, .vector, .list_item, .char, .operation => |_, tag| destructure(ctx, tag, p, object, env),
        else => unreachable,
    };
}
