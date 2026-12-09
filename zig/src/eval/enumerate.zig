//! Mixed-radix plans for get in(…). Plans own sets and permutation
//! parameters, and materialize just the selected combination.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const seed = @import("../seed.zig");
const build = @import("build.zig");
const c = @import("common.zig");
const Value = value.Value;
const Pattern = syntax.Pattern;

const Digit = struct { pattern: *const Pattern, set: Value, size: Value };

pub const Plan = struct {
    pattern: *const Pattern,
    digits: std.ArrayList(Digit) = .empty,
    permutation: ?seed.Permutation = null,
    index: Value = .small(0),
    order: []usize = &.{},
    cursor: usize = 0,

    pub fn init(ctx: *c.Context, p: *const Pattern, env: c.Env, key: seed.Key) c.Error!?Plan {
        const heap = ctx.heap();
        var plan: Plan = .{ .pattern = p };
        var moved = false;
        defer if (!moved) plan.deinit(heap);
        if (!try plan.collect(ctx, p, env) or plan.digits.items.len == 0) return null;
        var total: Value = .small(1);
        defer heap.release(total);
        for (plan.digits.items) |*digit| {
            digit.size = try cardinal(ctx, digit.set);
            const product = try value.integer.calculate(heap, .mul, total, digit.size);
            heap.release(total);
            total = product;
        }
        plan.permutation = try seed.Permutation.init(heap, key.child(15, 0), heap.retain(total));
        if (c.asInt(heap, total)) |n| {
            if (n <= 2000) {
                plan.order = try heap.gpa.alloc(usize, @intCast(n));
                for (plan.order, 0..) |*slot, i| slot.* = i;
                seed.shuffle(key, plan.order) catch unreachable;
            }
        }
        moved = true;
        return plan;
    }

    pub fn deinit(plan: *Plan, heap: *value.Heap) void {
        for (plan.digits.items) |digit| {
            heap.release(digit.set);
            heap.release(digit.size);
        }
        plan.digits.deinit(heap.gpa);
        if (plan.permutation) |*perm| perm.deinit(heap);
        heap.release(plan.index);
        heap.gpa.free(plan.order);
    }

    fn collect(plan: *Plan, ctx: *c.Context, p: *const Pattern, env: c.Env) c.Error!bool {
        switch (p.*) {
            .in => |q| {
                const heap = ctx.heap();
                const set = try build.build(ctx, q, env) orelse return false;
                var stored = false;
                defer if (!stored) heap.release(set);
                if (heap.tag(set) != .set) return false;
                try plan.digits.append(heap.gpa, .{ .pattern = p, .set = set, .size = .small(0) });
                stored = true;
                return true;
            },
            .list_item, .set_item, .char, .byte => |q| return plan.collect(ctx, q, env),
            .pack => |pck| return plan.collect(ctx, pck.pattern, env),
            .int_width => |w| return plan.collect(ctx, w.pattern, env),
            .float_width => |w| return plan.collect(ctx, w.pattern, env),
            .sized, .entry => |qs| {
                for (qs) |q| if (!try plan.collect(ctx, q, env)) return false;
            },
            .vector => |qs| for (qs) |q| {
                if (!try plan.collect(ctx, q, env)) return false;
            },
            .operation => |op| for (op.items) |q| {
                if (!try plan.collect(ctx, q, env)) return false;
            },
            else => {},
        }
        return true;
    }

    pub fn finished(plan: *const Plan, heap: *value.Heap) bool {
        return value.compare(heap, plan.index, plan.permutation.?.size) != .lt;
    }

    pub fn next(plan: *Plan, ctx: *c.Context, env: c.Env) c.Error!?Value {
        const heap = ctx.heap();
        const i = if (plan.order.len > 0) Value.small(@intCast(plan.order[plan.cursor])) else plan.index;
        var rank = try plan.permutation.?.at(heap, i);
        defer heap.release(rank);
        const next_index = try value.integer.calculate(heap, .add, plan.index, .small(1));
        heap.release(plan.index);
        plan.index = next_index;
        plan.cursor +%= 1;

        const selections = try heap.gpa.alloc(c.Selection, plan.digits.items.len);
        defer heap.gpa.free(selections);
        var initialized = selections.len;
        defer for (selections[initialized..]) |selection| heap.release(selection.object);
        while (initialized != 0) {
            const j = initialized - 1;
            const digit = plan.digits.items[j];
            const quotient, const remainder = value.integer.divide(heap, .euclidean, rank, digit.size) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
            defer heap.release(remainder);
            heap.release(rank);
            rank = quotient;
            selections[j] = .{ .pattern = digit.pattern, .object = try unrank(ctx, digit.set, remainder) };
            initialized = j;
        }
        const previous = ctx.selections;
        defer ctx.selections = previous;
        ctx.selections = selections;
        return build.build(ctx, plan.pattern, env);
    }
};

pub fn cardinal(ctx: *c.Context, set: Value) c.Error!Value {
    const heap = ctx.heap();
    switch (set.header().kind) {
        .set => return c.integer(heap, heap.arrayItems(set).len),
        .chars => return c.integer(heap, value.sets.charSize(heap.charIntervals(set))),
        .range => {
            const r = heap.rangeView(set);
            const difference = try value.integer.calculate(heap, .sub, r.hi, r.lo);
            defer heap.release(difference);
            const adjust = try c.integer(heap, 1 - @as(i128, @intCast(r.excluded.len)));
            defer heap.release(adjust);
            return value.integer.calculate(heap, .add, difference, adjust);
        },
        .named => return ctx.fail("unsupported: listing the members of {s}, which is described, not listed", .{heap.namedName(set)}),
        .union_set => return ctx.fail("unsupported: listing the members of a union of described sets", .{}),
        .floats => {
            const f = heap.floatView(set);
            return c.integer(heap, value.sets.floatSize(f.format, f.excluded.len));
        },
        .language => return ctx.fail("unsupported: listing the members of an infinite set, which never finishes", .{}),
        else => unreachable,
    }
}

pub fn unrank(ctx: *c.Context, set: Value, index: Value) c.Error!Value {
    const heap = ctx.heap();
    switch (set.header().kind) {
        .set => return heap.retain(heap.arrayItems(set)[@intCast(c.asInt(heap, index).?)]),
        .floats => return value.sets.floatUnrank(heap, heap.floatView(set), c.asInt(heap, index).?),
        .chars => {
            var rank: usize = @intCast(c.asInt(heap, index).?);
            for (heap.charIntervals(set)) |interval| {
                const count = @as(usize, interval.hi) - interval.lo + 1;
                if (rank < count) return (try build.string(heap, &.{interval.lo + @as(u21, @intCast(rank))})).?;
                rank -= count;
            }
            unreachable;
        },
        .range => {
            const r = heap.rangeView(set);
            var result = try value.integer.calculate(heap, .add, r.lo, index);
            errdefer heap.release(result);
            for (r.excluded) |excluded| {
                if (value.compare(heap, excluded, result) == .gt) break;
                const successor = try value.integer.calculate(heap, .add, result, .small(1));
                heap.release(result);
                result = successor;
            }
            return result;
        },
        else => unreachable,
    }
}
