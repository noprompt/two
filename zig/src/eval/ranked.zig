//! Lazy match sources for a described set pick or one free min/max operand.
const std = @import("std");
const value = @import("../value.zig");
const syntax = @import("../syntax.zig");
const seed = @import("../seed.zig");
const c = @import("common.zig");
const build = @import("build.zig");
const enumerate = @import("enumerate.zig");
const matcher = @import("match.zig");
const Value = value.Value;
const Pattern = syntax.Pattern;

pub const Source = struct {
    pattern: *const Pattern,
    rest: ?*const Pattern,
    lower: Value,
    kind: enum { numeric, pick, range_picks, partition, split, sum } = .numeric,
    perm: seed.Permutation,
    index: Value = .small(0),

    pub fn init(ctx: *c.Context, p: *const Pattern, input: Value, env: c.Env, key: seed.Key) c.Error!?Source {
        const heap = ctx.heap();
        if (p.* != .operation) return null;
        const op = p.operation;
        const tag = heap.tag(input);
        if (op.op == .cat or op.op == .disj or op.op == .add) {
            var all_free = op.items.len != 0;
            for (op.items) |item| {
                const q = if (item.* == .int_width) item.int_width.pattern else item;
                if (q.* != .variable or c.lookup(env, q.variable) != null) {
                    all_free = false;
                    break;
                }
            }
            if (all_free and op.op != .add and c.isListed(input) and op.items.len < 64) {
                const radix = try c.integer(heap, if (op.op == .disj) op.items.len else (@as(i128, 1) << @as(u7, @intCast(op.items.len))) - 1);
                defer heap.release(radix);
                var total: Value = .small(1);
                defer heap.release(total);
                for (heap.arrayItems(input)) |_| {
                    const product = try value.integer.calculate(heap, .mul, total, radix);
                    heap.release(total);
                    total = product;
                }
                if (value.compare(heap, total, .small(2000)) == .gt) return .{
                    .pattern = p,
                    .rest = null,
                    .lower = heap.retain(radix),
                    .kind = .partition,
                    .perm = seed.Permutation.init(heap, key, heap.retain(total)) catch |err| {
                        heap.release(radix);
                        return err;
                    },
                };
            }
            if (all_free and op.op != .add and op.items.len == 2) {
                if (c.size(heap, input)) |len| {
                    if (len >= 2000) return .{
                        .pattern = p,
                        .rest = null,
                        .lower = .small(0),
                        .kind = .split,
                        .perm = try seed.Permutation.init(heap, key, try c.integer(heap, len + 1)),
                    };
                }
            }
            if (all_free and tag == .int and op.items.len == 2) {
                const left = if (op.items[0].* == .int_width) op.items[0].int_width.pattern else op.items[0];
                const right = if (op.items[1].* == .int_width) op.items[1].int_width.pattern else op.items[1];
                if (std.mem.eql(u8, left.variable, right.variable)) return null;
                const a = operandBounds(op.items[0]) orelse return null;
                const b = operandBounds(op.items[1]) orelse return null;
                const target = c.asInt(heap, input) orelse return null;
                const lo = @max(a[0], target -| b[1]);
                const hi = @min(a[1], target -| b[0]);
                if (hi -| lo > 2000) {
                    const lower = try c.integer(heap, lo);
                    errdefer heap.release(lower);
                    return .{
                        .pattern = p,
                        .rest = null,
                        .lower = lower,
                        .kind = .sum,
                        .perm = try seed.Permutation.init(heap, key, try c.integer(heap, hi - lo + 1)),
                    };
                }
            }
        }
        if (op.op == .disj and tag == .set and (input.header().kind == .range or input.header().kind == .chars) and op.items.len == 2) {
            const i: usize = if (op.items[0].* == .set_item) 0 else 1;
            if (op.items[i].* != .set_item or op.items[1 - i].* != .variable or op.items[i].set_item.* != .variable) return null;
            if (c.lookup(env, op.items[i].set_item.variable) != null) return null;
            const size = if (input.header().kind == .range) blk: {
                const r = heap.rangeView(input);
                const diff = try value.integer.calculate(heap, .sub, r.hi, r.lo);
                defer heap.release(diff);
                break :blk try value.integer.calculate(heap, .add, diff, .small(1));
            } else try enumerate.cardinal(ctx, input);
            return .{
                .pattern = op.items[i].set_item,
                .rest = op.items[1 - i],
                .kind = .pick,
                .lower = .small(0),
                .perm = try seed.Permutation.init(heap, key.child(0, 0), size),
            };
        }
        if (op.op == .disj and tag == .set and (input.header().kind == .range or input.header().kind == .chars) and op.items.len > 2) {
            const last = op.items[op.items.len - 1];
            if (last.* != .variable) return null;
            for (op.items[0 .. op.items.len - 1]) |item| {
                if (item.* != .set_item or item.set_item.* != .variable or c.lookup(env, item.set_item.variable) != null) return null;
            }
            const total = try enumerate.cardinal(ctx, input);
            defer heap.release(total);
            var slots: Value = .small(1);
            defer heap.release(slots);
            for (0..op.items.len - 1) |i| {
                const consumed = try c.integer(heap, i);
                defer heap.release(consumed);
                const rest = try value.integer.calculate(heap, .sub, total, consumed);
                defer heap.release(rest);
                if (value.compare(heap, rest, .small(0)) != .gt) return null;
                const product = try value.integer.calculate(heap, .mul, slots, rest);
                heap.release(slots);
                slots = product;
            }
            return .{
                .pattern = p,
                .rest = null,
                .lower = .small(0),
                .kind = .range_picks,
                .perm = try seed.Permutation.init(heap, key, heap.retain(slots)),
            };
        }
        if ((op.op != .max and op.op != .min) or tag != .int) return null;
        const target = c.asInt(heap, input) orelse return null;
        var free: ?*const Pattern = null;
        var reached = false;
        for (op.items) |item| {
            if (try build.build(ctx, item, env)) |fixed| {
                defer heap.release(fixed);
                const n = c.asInt(heap, fixed) orelse return null;
                if ((op.op == .max and n > target) or (op.op == .min and n < target)) return null;
                reached = reached or n == target;
            } else {
                if (free != null) return null;
                free = item;
            }
        }
        const item = free orelse return null;
        if (!reached) return null;
        const binding = if (item.* == .int_width) item.int_width.pattern else item;
        if (binding.* != .variable) return null;
        var lo: i128 = 0;
        var hi: i128 = std.math.maxInt(u64);
        if (item.* == .int_width) {
            const w = item.int_width.width;
            if (w.bits == 0 or w.bits > 100) return null;
            const limit = @as(i128, 1) << @as(u7, @intCast(if (w.signed) w.bits - 1 else w.bits));
            lo = if (w.signed) -limit else 0;
            hi = limit - 1;
        }
        if (op.op == .max) hi = target else lo = target;
        if (hi -| lo <= 2000) return null;
        const lower = try c.integer(heap, lo);
        errdefer heap.release(lower);
        const size = try c.integer(heap, hi - lo + 1);
        return .{
            .pattern = item,
            .rest = null,
            .lower = lower,
            .perm = try seed.Permutation.init(heap, key.childString(if (op.op == .max) "max" else "min"), size),
        };
    }

    pub fn deinit(source: *Source, heap: *value.Heap) void {
        source.perm.deinit(heap);
        heap.releaseAll(&.{ source.lower, source.index });
    }

    pub fn finished(source: *const Source, heap: *value.Heap) bool {
        return value.compare(heap, source.index, source.perm.size) != .lt;
    }

    pub fn next(source: *Source, ctx: *c.Context, object: Value, env: c.Env) c.Error!matcher.Matches {
        const heap = ctx.heap();
        const rank = try source.perm.at(heap, source.index);
        defer heap.release(rank);
        const incremented = try value.integer.calculate(heap, .add, source.index, .small(1));
        heap.release(source.index);
        source.index = incremented;
        switch (source.kind) {
            .partition => return source.partition(ctx, object, rank, env),
            .range_picks => return source.rangePicks(ctx, object, rank, env),
            .split => {
                const index: usize = @intCast(c.asInt(heap, rank).?);
                const left = try heap.slice(object, 0, index);
                defer heap.release(left);
                const right = try heap.slice(object, index, c.size(heap, object).? - index);
                defer heap.release(right);
                return matcher.matchParts(ctx, source.pattern.operation.items, &.{ left, right }, env);
            },
            .sum => {
                const left = try value.integer.calculate(heap, .add, source.lower, rank);
                defer heap.release(left);
                const right = try value.integer.calculate(heap, .sub, object, left);
                defer heap.release(right);
                return matcher.matchParts(ctx, source.pattern.operation.items, &.{ left, right }, env);
            },
            .pick, .numeric => {},
        }
        if (source.rest) |rest| {
            const element = if (object.header().kind == .range)
                try value.integer.calculate(heap, .add, heap.rangeView(object).lo, rank)
            else
                try enumerate.unrank(ctx, object, rank);
            defer heap.release(element);
            ctx.examined += 1;
            const member = value.sets.mem(heap, object, element) catch return error.OutOfMemory;
            if (!member) return .{};
            return matcher.matchPicked(ctx, source.pattern, rest, element, object, env);
        }
        const n = try value.integer.calculate(heap, .add, source.lower, rank);
        defer heap.release(n);
        return matcher.match(ctx, source.pattern, n, env);
    }

    fn rangePicks(source: *const Source, ctx: *c.Context, object: Value, rank: Value, env: c.Env) c.Error!matcher.Matches {
        const heap = ctx.heap();
        const patterns = source.pattern.operation.items;
        const chosen = try heap.gpa.alloc(Value, patterns.len);
        defer heap.gpa.free(chosen);
        var filled: usize = 0;
        defer heap.releaseAll(chosen[0..filled]);
        var remaining = heap.retain(object);
        defer heap.release(remaining);
        var position = heap.retain(rank);
        defer heap.release(position);
        for (chosen[0 .. chosen.len - 1]) |*slot| {
            const size = try enumerate.cardinal(ctx, remaining);
            defer heap.release(size);
            const q, const r = value.integer.divide(heap, .euclidean, position, size) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            heap.release(position);
            position = q;
            defer heap.release(r);
            const element = if (c.isListed(remaining))
                heap.retain(heap.arrayItems(remaining)[@intCast(c.asInt(heap, r).?)])
            else
                try enumerate.unrank(ctx, remaining, r);
            defer heap.release(element);
            slot.* = heap.set(&.{heap.retain(element)}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            filled += 1;
            const rest = try matcher.remove(ctx, remaining, element);
            heap.release(remaining);
            remaining = rest;
        }
        chosen[chosen.len - 1] = heap.retain(remaining);
        filled += 1;
        return matcher.matchParts(ctx, patterns, chosen, env);
    }

    fn partition(source: *const Source, ctx: *c.Context, object: Value, rank: Value, env: c.Env) c.Error!matcher.Matches {
        const heap = ctx.heap();
        const operation = source.pattern.operation;
        const elements = heap.arrayItems(object);
        const masks = try heap.gpa.alloc(u64, elements.len);
        defer heap.gpa.free(masks);
        var index = heap.retain(rank);
        defer heap.release(index);
        for (masks) |*mask| {
            const q, const r = value.integer.divide(heap, .euclidean, index, source.lower) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            heap.release(index);
            index = q;
            defer heap.release(r);
            const digit: u64 = @intCast(c.asInt(heap, r).?);
            mask.* = if (operation.op == .disj) @as(u64, 1) << @as(u6, @intCast(digit)) else digit + 1;
        }
        const out = try heap.gpa.alloc(Value, operation.items.len);
        defer heap.gpa.free(out);
        var filled: usize = 0;
        defer heap.releaseAll(out[0..filled]);
        var selected: std.ArrayList(Value) = .empty;
        defer selected.deinit(heap.gpa);
        for (out, 0..) |*slot, col| {
            selected.clearRetainingCapacity();
            const bit = @as(u64, 1) << @as(u6, @intCast(col));
            for (elements, masks) |item, mask| if (mask & bit != 0) try selected.append(heap.gpa, item);
            for (selected.items) |item| _ = heap.retain(item);
            slot.* = heap.set(selected.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            filled += 1;
        }
        return matcher.matchParts(ctx, operation.items, out, env);
    }
};

fn operandBounds(p: *const Pattern) ?[2]i128 {
    if (p.* != .int_width) return .{ 0, std.math.maxInt(u64) };
    const w = p.int_width.width;
    if (w.bits == 0) return .{ 0, 0 };
    if (w.bits > 100) return null;
    const power = @as(i128, 1) << @as(u7, @intCast(if (w.signed) w.bits - 1 else w.bits));
    return .{ if (w.signed) -power else 0, power - 1 };
}
