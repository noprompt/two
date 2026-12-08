//! Pure std/vec words, using the same scalar arithmetic as construction.
const std = @import("std");
const abi = @import("abi.zig");
const Value = abi.Value;
const Heap = abi.Values;

pub fn run(heap: *const abi.Values, name: []const u8, input: Value) abi.Error!?Value {
    const tag = heap.tag(input);
    const commands = std.StaticStringMap(enum { size, at, with, dot, cross, matmul, transpose, zeros, identity, from, list }).initComptime(.{
        .{ "size", .size },           .{ "at", .at },       .{ "with", .with },         .{ "dot", .dot },   .{ "cross", .cross }, .{ "matmul", .matmul },
        .{ "transpose", .transpose }, .{ "zeros", .zeros }, .{ "identity", .identity }, .{ "from", .from }, .{ "list", .list },
    });
    const command = commands.get(name) orelse return null;
    switch (command) {
        .size => return if (tag == .vec) try heap.integer(heap.arrayItems(input).len) else null,
        .from => return if (tag == .list) try copy(heap, heap.listItems(input), true) else null,
        .list => return if (tag == .vec) try copy(heap, heap.arrayItems(input), false) else null,
        .zeros, .identity => {
            const n = std.math.cast(usize, heap.asInt(input) orelse return null) orelse return null;
            if (n > 1_000_000 or (command == .identity and n == 0)) return null;
            const items = try heap.gpa.alloc(Value, n);
            defer heap.gpa.free(items);
            const zero = try heap.int(0);
            defer heap.release(zero);
            if (command == .zeros) {
                for (items) |*item| item.* = heap.retain(zero);
                return try heap.vec(items);
            }
            const row = try heap.gpa.alloc(Value, n);
            defer heap.gpa.free(row);
            const one = try heap.int(1);
            defer heap.release(one);
            var filled: usize = 0;
            defer heap.releaseAll(items[0..filled]);
            for (items, 0..) |*item, i| {
                for (row, 0..) |*cell, j| cell.* = heap.retain(if (i == j) one else zero);
                item.* = try heap.vec(row);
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
        const i = std.math.cast(usize, heap.asInt(args[1]) orelse return null) orelse return null;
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
        .dot => return dot(heap, a, b),
        .cross => {
            if (a.len != 3 or b.len != 3) return null;
            var output: [3]Value = undefined;
            var filled: usize = 0;
            defer heap.releaseAll(output[0..filled]);
            for (&output, 0..) |*slot, i| {
                const j = (i + 1) % 3;
                const k = (i + 2) % 3;
                const left = try scalar(heap, .mul, a[j], b[k]) orelse return null;
                defer heap.release(left);
                const right = try scalar(heap, .mul, a[k], b[j]) orelse return null;
                defer heap.release(right);
                slot.* = try scalar(heap, .sub, left, right) orelse return null;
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
                    try multiplyRow(heap, elements, heap.arrayItems(v)) orelse return null
                else
                    try dot(heap, elements, b) orelse return null;
                filled += 1;
            }
            filled = 0;
            return try heap.vec(out);
        },
        else => unreachable,
    }
}

fn scalar(heap: *const abi.Values, op: abi.Numeric, left: Value, right: Value) abi.Error!?Value {
    if (heap.tag(left) != heap.tag(right)) return null;
    const result = try heap.numeric(op, left, right, 0) orelse return null;
    if (heap.tag(result) != .int or heap.asInt(result) != null) return result;
    heap.release(result);
    return null;
}

fn dot(heap: *const abi.Values, x: []const Value, y: []const Value) abi.Error!?Value {
    if (x.len != y.len) return null;
    if (x.len == 0) return try heap.int(0);
    var sum = try scalar(heap, .mul, x[0], y[0]) orelse return null;
    defer heap.release(sum);
    for (x[1..], y[1..]) |a, b| {
        const product = try scalar(heap, .mul, a, b) orelse return null;
        defer heap.release(product);
        const next = try scalar(heap, .add, sum, product) orelse return null;
        heap.release(sum);
        sum = next;
    }
    return heap.retain(sum);
}

fn copy(heap: *const Heap, items: []const Value, as_vector: bool) abi.Error!Value {
    for (items) |v| _ = heap.retain(v);
    return if (as_vector) heap.vec(items) else heap.list(items);
}

fn matrix(heap: *const Heap, v: Value) ?[]const Value {
    if (heap.tag(v) != .vec) return null;
    const rows = heap.arrayItems(v);
    if (rows.len == 0 or heap.tag(rows[0]) != .vec) return null;
    const width = heap.arrayItems(rows[0]).len;
    for (rows) |row| if (heap.tag(row) != .vec or heap.arrayItems(row).len != width) return null;
    return rows;
}

fn transpose(heap: *const Heap, rows: []const Value) abi.Error!Value {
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

fn multiplyRow(heap: *const abi.Values, row: []const Value, columns: []const Value) abi.Error!?Value {
    const output = try heap.gpa.alloc(Value, columns.len);
    defer heap.gpa.free(output);
    var filled: usize = 0;
    defer heap.releaseAll(output[0..filled]);
    for (columns, output) |column, *out| {
        out.* = try dot(heap, row, heap.arrayItems(column)) orelse return null;
        filled += 1;
    }
    filled = 0;
    return try heap.vec(output);
}
