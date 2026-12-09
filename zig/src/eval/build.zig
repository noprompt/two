//! Deterministic substitution and construction (§3).
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const c = @import("common.zig");
const Value = value.Value;
const Pattern = syntax.Pattern;
const Width = syntax.Width;
const Format = value.fl.Format;
const Context = c.Context;
const Env = c.Env;

pub fn build(ctx: *Context, p: *const Pattern, env: Env) c.Error!?Value {
    return construct(ctx, p, env, null, .f64);
}

pub fn string(heap: *value.Heap, points: []const u21) c.Error!?Value {
    for (points) |cp| if (!std.unicode.utf8ValidCodepoint(cp)) return null;
    return try heap.strCodepoints(points);
}

fn setResult(result: value.Error!Value) c.Error!?Value {
    return result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

pub fn construct(ctx: *Context, p: *const Pattern, env: Env, width: ?Width, fw: Format) c.Error!?Value {
    const heap = ctx.heap();
    switch (p.*) {
        .word_ref => unreachable,
        .number => |v| return if (c.fits(heap, v, width)) heap.retain(v) else null,
        .bytes => |v| return heap.retain(v),
        .string => |v| return string(heap, v),
        .float => |text| return if (value.fl.ofLiteral(heap.gpa, fw, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }) |x| try heap.float(x) else null,
        .symbol => |name| {
            const linked = name.tableKey();
            const key = linked orelse try c.nameKey(heap.gpa, name, ':');
            defer if (linked == null) heap.gpa.free(key);
            return try heap.sym(key);
        },
        .variable => |name| return if (c.lookup(env, name)) |v| heap.retain(v) else null,
        .nil => return try heap.list(&.{}),
        .empty => return setResult(heap.set(&.{})),
        .int_type => |w| return range(ctx, w),
        .float_type => |name| return setResult(heap.floatSet(Format.find(name).?)),
        .set_ref => |name| {
            const linked = name.tableKey();
            const key = linked orelse try c.nameKey(heap.gpa, name, '^');
            defer if (linked == null) heap.gpa.free(key);
            if (ctx.program.registry) |registry| {
                if (registry.sets.get(key)) |set| return heap.retain(set);
            }
            if (heap.builtinChars(key)) |builtin| {
                if (builtin) |v| return v;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            if (std.mem.eql(u8, key, "std/bytes^byte")) {
                var items: [256]Value = undefined;
                var n: usize = 0;
                defer heap.releaseAll(items[0..n]);
                for (&items, 0..) |*item, i| {
                    item.* = try heap.bytes(&.{@intCast(i)});
                    n += 1;
                }
                n = 0;
                return setResult(heap.set(&items));
            }
            if (ctx.program.declaredSet(key)) |decl| return declaredSet(ctx, key, decl);
            if (std.mem.eql(u8, key, "std/job^job")) return setResult(heap.named(key));
            return null;
        },
        .list_item, .set_item => |q| {
            const v = try construct(ctx, q, env, width, fw) orelse return null;
            return if (p.* == .list_item) try heap.list(&.{v}) else setResult(heap.set(&.{v}));
        },
        .entry => |qs| {
            const key = try construct(ctx, qs[0], env, width, fw) orelse return null;
            const val = (construct(ctx, qs[1], env, width, fw) catch |err| {
                heap.release(key);
                return err;
            }) orelse {
                heap.release(key);
                return null;
            };
            return try heap.entry(key, val);
        },
        .int_width => |w| {
            const v = try construct(ctx, w.pattern, env, w.width, fw) orelse return null;
            if (c.fits(heap, v, w.width)) return v;
            heap.release(v);
            return null;
        },
        .float_width => |w| {
            const fmt = Format.find(w.format).?;
            const v = try construct(ctx, w.pattern, env, width, fmt) orelse return null;
            if (floatFits(heap, fmt, v)) return v;
            heap.release(v);
            return null;
        },
        .char, .byte => |q| {
            const v = try construct(ctx, q, env, width, fw) orelse return null;
            defer heap.release(v);
            const n = c.asInt(heap, v) orelse return null;
            if (p.* == .byte) return if (n >= 0 and n <= 255) try heap.bytes(&.{@intCast(n)}) else null;
            return if (n >= 0 and n <= 0x10ffff) string(heap, &.{@intCast(n)}) else null;
        },
        .sized => |qs| {
            const count = try construct(ctx, qs[0], env, width, fw) orelse return null;
            defer heap.release(count);
            const n = c.asInt(heap, count) orelse return null;
            const v = try construct(ctx, qs[1], env, width, fw) orelse return null;
            if (c.size(heap, v)) |len| if (n == len) return v;
            heap.release(v);
            return null;
        },
        .vector, .operation => {
            const qs = if (p.* == .vector) p.vector else p.operation.items;
            if (p.* == .operation and (p.operation.op == .cat or p.operation.op == .disj)) {
                var count: usize = 0;
                for (qs) |q| {
                    if (q.* != .list_item and q.* != .nil) break;
                    count += @intFromBool(q.* == .list_item);
                } else if (qs.len != 0) {
                    const items = try heap.gpa.alloc(Value, count);
                    var owned = true;
                    var filled: usize = 0;
                    defer if (owned) {
                        heap.releaseAll(items[0..filled]);
                        heap.gpa.free(items);
                    };
                    for (qs) |q| if (q.* == .list_item) {
                        items[filled] = try construct(ctx, q.list_item, env, width, fw) orelse return null;
                        filled += 1;
                    };
                    owned = false;
                    return try heap.listOwned(items);
                }
            }
            var scratch: [8]Value = undefined;
            const parts = if (qs.len <= scratch.len) scratch[0..qs.len] else try heap.gpa.alloc(Value, qs.len);
            defer if (qs.len > scratch.len) heap.gpa.free(parts);
            var count: usize = 0;
            defer heap.releaseAll(parts[0..count]);
            for (qs, parts) |q, *slot| {
                slot.* = try construct(ctx, q, env, width, fw) orelse return null;
                count += 1;
            }
            if (p.* == .operation) return combine(ctx, p.operation.op, parts, width, fw);
            count = 0;
            return try heap.vec(parts);
        },
        .pack => |pack| {
            const v = try construct(ctx, pack.pattern, env, width, fw) orelse return null;
            defer heap.release(v);
            return @import("pack.zig").encode(heap, pack.name, v);
        },
        .in => {
            for (ctx.selections) |choice| if (choice.pattern == p) return heap.retain(choice.object);
            return null;
        },
        .language => |q| return @import("language.zig").language(ctx, q, env),
        .repeat, .custom => return null,
    }
}

fn declaredSet(ctx: *Context, key: []const u8, p: *const Pattern) c.Error!?Value {
    const heap = ctx.heap();
    var previous = ctx.active_set;
    while (previous) |visit| : (previous = visit.parent) {
        if (std.mem.eql(u8, visit.name, key)) {
            var traversed = ctx.active_set;
            while (traversed) |frame| : (traversed = frame.parent) {
                frame.recursive = true;
                if (frame == visit) break;
            }
            return setResult(heap.named(key));
        }
    }
    var visit: c.SetVisit = .{ .name = key, .parent = ctx.active_set };
    ctx.active_set = &visit;
    defer ctx.active_set = visit.parent;

    const candidate = attemptSet(ctx, p) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Runtime => blk: {
            heap.gpa.free(ctx.message.?);
            ctx.message = null;
            break :blk null;
        },
    };
    if (candidate) |set| {
        defer heap.release(set);
        if (!visit.recursive and heap.tag(set) == .set) {
            switch (set.header().kind) {
                .union_set => {},
                .language => {
                    const language = heap.languageView(set);
                    const exclusions = try heap.gpa.dupe(Value, language.excluded);
                    defer heap.gpa.free(exclusions);
                    for (exclusions) |object| _ = heap.retain(object);
                    return setResult(heap.language(language.kind, value.sets.retainRx(heap, language.rx), exclusions, key));
                },
                else => return heap.retain(set),
            }
        }
    }
    return setResult(heap.named(key));
}

fn attemptSet(ctx: *Context, p: *const Pattern) c.Error!?Value {
    if (p.* == .in) return build(ctx, p.in, null);
    if (try build(ctx, p, null)) |built| return setResult(ctx.heap().set(&.{built}));
    return @import("language.zig").language(ctx, p, null);
}

pub fn floatFits(heap: *value.Heap, fmt: Format, v: Value) bool {
    switch (heap.tag(v)) {
        .float => return value.fl.representable(fmt, heap.floatValue(v)),
        .vec => {
            for (heap.arrayItems(v)) |item| if (!floatFits(heap, fmt, item)) return false;
            return true;
        },
        else => return false,
    }
}

pub fn range(ctx: *Context, w: Width) c.Error!?Value {
    const heap = ctx.heap();
    if (w.bits == 0) return setResult(heap.range(.small(0), .small(0), &.{}));
    const power = try value.integer.shift(heap, .left, .small(1), if (w.signed) w.bits - 1 else w.bits);
    defer heap.release(power);
    const lo = if (w.signed) try value.integer.calculate(heap, .sub, .small(0), power) else Value.small(0);
    defer heap.release(lo);
    const hi = try value.integer.calculate(heap, .sub, power, .small(1));
    return setResult(heap.range(heap.retain(lo), hi, &.{}));
}

pub fn combine(ctx: *Context, op: syntax.Operator, parts: []const Value, width: ?Width, fw: Format) c.Error!?Value {
    if (parts.len == 0) return null;
    const heap = ctx.heap();
    // Keep the common integer fold in machine registers. A wide operand
    // or intermediate goes through the exact mixed-width implementation.
    small: {
        if (!parts[0].isSmall()) break :small;
        var acc = parts[0].smallValue();
        for (parts[1..]) |v| {
            if (!v.isSmall()) break :small;
            const n = v.smallValue();
            acc = switch (op) {
                .min => @min(acc, n),
                .max => @max(acc, n),
                .mul => std.math.mul(i64, acc, n) catch break :small,
                else => acc + n,
            };
            if (!Value.fitsSmall(acc)) break :small;
        }
        const object = Value.small(acc);
        return if (width == null or c.fits(heap, object, width)) object else null;
    }
    const tag = heap.tag(parts[0]);
    var vectors: usize = 0;
    var vector: Value = .none;
    for (parts) |v| if (heap.tag(v) == .vec) {
        vectors += 1;
        vector = v;
    };
    if (vectors != 0) {
        const length = heap.arrayItems(vector).len;
        if (op == .mul) {
            if (vectors != 1) return null;
        } else {
            if ((op != .add and op != .cat) or vectors != parts.len) return null;
            for (parts) |v| if (heap.arrayItems(v).len != length) return null;
        }
        const items = try heap.gpa.alloc(Value, length);
        defer heap.gpa.free(items);
        const column = try heap.gpa.alloc(Value, parts.len);
        defer heap.gpa.free(column);
        var built: usize = 0;
        defer heap.releaseAll(items[0..built]);
        for (items, 0..) |*item, j| {
            for (parts, column) |v, *cell| cell.* = if (heap.tag(v) == .vec) heap.arrayItems(v)[j] else v;
            item.* = try combine(ctx, op, column, width, fw) orelse return null;
            built += 1;
        }
        built = 0;
        return try heap.vec(items);
    }

    for (parts) |v| if (heap.tag(v) != tag) return null;
    switch (tag) {
        .int => {
            var acc = heap.retain(parts[0]);
            defer heap.release(acc);
            for (parts[1..]) |v| {
                const next = switch (op) {
                    .max => heap.retain(if (value.compare(heap, acc, v) == .lt) v else acc),
                    .min => heap.retain(if (value.compare(heap, acc, v) == .gt) v else acc),
                    else => try value.integer.calculate(heap, if (op == .mul) .mul else .add, acc, v),
                };
                heap.release(acc);
                acc = next;
            }
            return if (c.fits(heap, acc, width)) heap.retain(acc) else null;
        },
        .float => {
            if (op == .disj) return null;
            const start = heap.floatValue(parts[0]);
            var acc = if (op == .min or op == .max) start else value.fl.fit(fw, start);
            for (parts[1..]) |v| {
                const x = heap.floatValue(v);
                switch (op) {
                    .cat, .add => acc = value.fl.add(fw, acc, x),
                    .mul => acc = value.fl.mul(fw, acc, x),
                    .min => if (value.fl.key(x) < value.fl.key(acc)) {
                        acc = x;
                    },
                    .max => if (value.fl.key(x) > value.fl.key(acc)) {
                        acc = x;
                    },
                    .disj => unreachable,
                }
            }
            return try heap.float(acc);
        },
        else => {},
    }
    if (op != .cat and op != .disj) return null;
    switch (tag) {
        .list, .str, .bytes => {
            var length: usize = 0;
            for (parts) |v| length += c.size(heap, v).?;
            switch (tag) {
                .list => {
                    const items = try heap.gpa.alloc(Value, length);
                    var i: usize = 0;
                    for (parts) |v| for (heap.listItems(v)) |item| {
                        items[i] = heap.retain(item);
                        i += 1;
                    };
                    return try heap.listOwned(items);
                },
                .str => {
                    const items = try heap.gpa.alloc(u21, length);
                    var i: usize = 0;
                    for (parts) |v| {
                        const slice = heap.strItems(v);
                        @memcpy(items[i..][0..slice.len], slice);
                        i += slice.len;
                    }
                    return try heap.strOwned(items);
                },
                .bytes => {
                    const items = try heap.gpa.alloc(u8, length);
                    var i: usize = 0;
                    for (parts) |v| {
                        const slice = heap.bytesItems(v);
                        @memcpy(items[i..][0..slice.len], slice);
                        i += slice.len;
                    }
                    return try heap.bytesOwned(items);
                },
                else => unreachable,
            }
        },
        .set => {
            var all_listed = true;
            var total: usize = 0;
            for (parts) |v| {
                if (!c.isListed(v)) {
                    all_listed = false;
                    break;
                }
                total += heap.arrayItems(v).len;
            }
            if (all_listed) {
                const items = try heap.gpa.alloc(Value, total);
                defer heap.gpa.free(items);
                var i: usize = 0;
                for (parts) |v| for (heap.arrayItems(v)) |item| {
                    items[i] = heap.retain(item);
                    i += 1;
                };
                const result = try setResult(heap.set(items)) orelse return null;
                if (op != .disj or heap.arrayItems(result).len == total) return result;
                heap.release(result);
                return null;
            }
            var acc = heap.retain(parts[0]);
            defer heap.release(acc);
            for (parts[1..]) |v| {
                if (op == .disj) {
                    const listed, const other = if (c.isListed(v) and
                        (c.isListed(acc) or acc.header().kind == .floats))
                        .{ v, acc }
                    else if (c.isListed(acc) and v.header().kind == .floats)
                        .{ acc, v }
                    else if (acc.header().kind == .floats or v.header().kind == .floats)
                        return ctx.fail("unsupported: disjointness of two large sets", .{})
                    else
                        return null;
                    for (heap.arrayItems(listed)) |item| {
                        if (value.sets.mem(heap, other, item) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => return null,
                        }) return null;
                    }
                }
                const next = try setResult(heap.unionOf(heap.retain(acc), heap.retain(v))) orelse return null;
                heap.release(acc);
                acc = next;
            }
            return heap.retain(acc);
        },
        else => return null,
    }
}
