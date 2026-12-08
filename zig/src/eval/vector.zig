//! Pure std/vec words, using the same scalar arithmetic as construction.
const std = @import("std");
const value = @import("../value.zig");
const build = @import("build.zig");
const c = @import("common.zig");
const Value = value.Value;
const Heap = value.Heap;

pub fn run(ctx: *c.Context, name: []const u8, input: Value) c.Error!?Value {
    const heap = ctx.heap();
    const tag = heap.tag(input);
    const commands = std.StaticStringMap(enum { size, at, with, dot, cross, matmul, transpose, zeros, identity, from, list }).initComptime(.{
        .{ "size", .size },           .{ "at", .at },       .{ "with", .with },         .{ "dot", .dot },   .{ "cross", .cross }, .{ "matmul", .matmul },
        .{ "transpose", .transpose }, .{ "zeros", .zeros }, .{ "identity", .identity }, .{ "from", .from }, .{ "list", .list },
    });
    const command = commands.get(name) orelse return null;
    switch (command) {
        .size => return if (tag == .vec) try c.integer(heap, heap.arrayItems(input).len) else null,
        .from => return if (tag == .list) try copy(heap, heap.listItems(input), true) else null,
        .list => return if (tag == .vec) try copy(heap, heap.arrayItems(input), false) else null,
        .zeros, .identity => {
            const n = std.math.cast(usize, c.asInt(heap, input) orelse return null) orelse return null;
            if (n > 1_000_000 or (command == .identity and n == 0)) return null;
            const items = try heap.gpa.alloc(Value, n);
            defer heap.gpa.free(items);
            @memset(items, .small(0));
            if (command == .zeros) return try heap.vec(items);
            const row = try heap.gpa.alloc(Value, n);
            defer heap.gpa.free(row);
            @memset(row, .small(0));
            var filled: usize = 0;
            defer heap.releaseAll(items[0..filled]);
            for (items, 0..) |*item, i| {
                row[i] = .small(1);
                item.* = try heap.vec(row);
                row[i] = .small(0);
                filled += 1;
            }
            filled = 0;
            return try heap.vec(items);
        },
        .transpose => {
            const rows = matrix(heap, input) orelse return null;
            return try transpose(heap, rows);
        },
        else => {},
    }
    if (tag != .list) return null;
    const args = heap.listItems(input);
    if (args.len != @as(usize, if (command == .with) 3 else 2) or heap.tag(args[0]) != .vec) return null;
    const a = heap.arrayItems(args[0]);
    if (command == .at or command == .with) {
        const i = std.math.cast(usize, c.asInt(heap, args[1]) orelse return null) orelse return null;
        if (i >= a.len) return null;
        if (command == .at) return heap.retain(a[i]);
        const items = try heap.gpa.dupe(Value, a);
        defer heap.gpa.free(items);
        items[i] = args[2];
        for (items) |v| _ = heap.retain(v);
        return try heap.vec(items);
    }
    if (heap.tag(args[1]) != .vec) return null;
    const b = heap.arrayItems(args[1]);
    switch (command) {
        .dot => return dot(ctx, a, b),
        .cross => {
            if (a.len != 3 or b.len != 3) return null;
            var output: [3]Value = undefined;
            var filled: usize = 0;
            defer heap.releaseAll(output[0..filled]);
            for (&output, 0..) |*slot, i| {
                const j = (i + 1) % 3;
                const k = (i + 2) % 3;
                const left = try scalar(ctx, .mul, a[j], b[k]) orelse return null;
                defer heap.release(left);
                const right = try scalar(ctx, .mul, a[k], b[j]) orelse return null;
                defer heap.release(right);
                if (heap.tag(left) == .float) {
                    slot.* = try heap.float(heap.floatValue(left) - heap.floatValue(right));
                } else {
                    const difference = try value.integer.calculate(heap, .sub, left, right);
                    if (!c.fits(heap, difference, null)) {
                        heap.release(difference);
                        return null;
                    }
                    slot.* = difference;
                }
                filled += 1;
            }
            filled = 0;
            return try heap.vec(&output);
        },
        .matmul => {
            const rows = matrix(heap, args[0]) orelse return null;
            if (heap.arrayItems(rows[0]).len != b.len) return null;
            const right = matrix(heap, args[1]);
            const transposed = if (right) |rs| try transpose(heap, rs) else null;
            defer if (transposed) |v| heap.release(v);
            const out = try heap.gpa.alloc(Value, rows.len);
            defer heap.gpa.free(out);
            var filled: usize = 0;
            defer heap.releaseAll(out[0..filled]);
            for (rows, out) |row, *slot| {
                const elements = heap.arrayItems(row);
                slot.* = if (transposed) |v|
                    try multiplyRow(ctx, elements, heap.arrayItems(v)) orelse return null
                else
                    try dot(ctx, elements, b) orelse return null;
                filled += 1;
            }
            filled = 0;
            return try heap.vec(out);
        },
        else => unreachable,
    }
}

fn scalar(ctx: *c.Context, op: @import("../syntax.zig").Operator, left: Value, right: Value) c.Error!?Value {
    const heap = ctx.heap();
    const tag = heap.tag(left);
    if ((tag != .int and tag != .float) or tag != heap.tag(right)) return null;
    return build.combine(ctx, op, &.{ left, right }, null, .f64);
}

fn dot(ctx: *c.Context, x: []const Value, y: []const Value) c.Error!?Value {
    if (x.len != y.len) return null;
    if (x.len == 0) return .small(0);
    const heap = ctx.heap();
    var sum = try scalar(ctx, .mul, x[0], y[0]) orelse return null;
    defer heap.release(sum);
    for (x[1..], y[1..]) |a, b| {
        const product = try scalar(ctx, .mul, a, b) orelse return null;
        defer heap.release(product);
        const next = try scalar(ctx, .add, sum, product) orelse return null;
        heap.release(sum);
        sum = next;
    }
    return heap.retain(sum);
}

fn copy(heap: *Heap, items: []const Value, as_vector: bool) c.Error!Value {
    for (items) |v| _ = heap.retain(v);
    return if (as_vector) heap.vec(items) else heap.list(items);
}

fn matrix(heap: *Heap, v: Value) ?[]const Value {
    if (heap.tag(v) != .vec) return null;
    const rows = heap.arrayItems(v);
    if (rows.len == 0 or heap.tag(rows[0]) != .vec) return null;
    const width = heap.arrayItems(rows[0]).len;
    for (rows) |row| if (heap.tag(row) != .vec or heap.arrayItems(row).len != width) return null;
    return rows;
}

fn transpose(heap: *Heap, rows: []const Value) c.Error!Value {
    const columns = try heap.gpa.alloc(Value, heap.arrayItems(rows[0]).len);
    defer heap.gpa.free(columns);
    const column = try heap.gpa.alloc(Value, rows.len);
    defer heap.gpa.free(column);
    var filled: usize = 0;
    defer heap.releaseAll(columns[0..filled]);
    for (columns, 0..) |*out, j| {
        for (rows, column) |row, *item| item.* = heap.retain(heap.arrayItems(row)[j]);
        out.* = try heap.vec(column);
        filled += 1;
    }
    filled = 0;
    return heap.vec(columns);
}

fn multiplyRow(ctx: *c.Context, row: []const Value, columns: []const Value) c.Error!?Value {
    const heap = ctx.heap();
    const output = try heap.gpa.alloc(Value, columns.len);
    defer heap.gpa.free(output);
    var filled: usize = 0;
    defer heap.releaseAll(output[0..filled]);
    for (columns, output) |column, *out| {
        out.* = try dot(ctx, row, heap.arrayItems(column)) orelse return null;
        filled += 1;
    }
    filled = 0;
    return try heap.vec(output);
}
