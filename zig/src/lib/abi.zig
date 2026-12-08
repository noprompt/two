//! Zig bindings to the subset of two.h used by the pure standard library.
const std = @import("std");
pub const Vm = opaque {};
pub const Value = u64;
pub const Error = error{OutOfMemory};
pub const Kind = enum(c_int) { int, sym, str, list, entry, set, handle, vec, float, bytes, job };
pub const Numeric = enum(c_int) { add, sub, mul, and_bits, or_bits, xor_bits, shl, shr, count, to_float };

extern fn two_retain(vm: *Vm, v: Value) Value;
extern fn two_release(vm: *Vm, v: Value) void;
extern fn two_kind_of(vm: *Vm, v: Value) Kind;
extern fn two_int(vm: *Vm, n: i64) Value;
extern fn two_uint(vm: *Vm, n: u64) Value;
extern fn two_float(vm: *Vm, n: f64) Value;
extern fn two_str(vm: *Vm, bytes: [*]const u8, n: usize) Value;
extern fn two_bytes(vm: *Vm, bytes: [*]const u8, n: usize) Value;
extern fn two_list(vm: *Vm, xs: [*]const Value, n: usize) Value;
extern fn two_vec(vm: *Vm, xs: [*]const Value, n: usize) Value;
extern fn two_elements(vm: *Vm, v: Value, n: *usize) [*]const Value;
extern fn two_text_points(vm: *Vm, v: Value, n: *usize) [*]const u21;
extern fn two_get_bytes(vm: *Vm, v: Value, data: *[*]const u8, n: *usize) c_int;
extern fn two_slice(vm: *Vm, v: Value, start: usize, len: usize) Value;
extern fn two_get_int64(vm: *Vm, v: Value, n: *i64) c_int;
extern fn two_get_uint64(vm: *Vm, v: Value, n: *u64) c_int;
extern fn two_get_float(vm: *Vm, v: Value, n: *f64) c_int;
extern fn two_format(vm: *Vm, v: Value, data: ?[*]u8, n: usize) usize;
extern fn two_int_text(vm: *Vm, v: Value, base: u8) Value;
extern fn two_numeric(vm: *Vm, op: Numeric, left: Value, right: Value, shift: usize, out: *Value) c_int;
extern fn two_float_parse(vm: *Vm, bytes: [*]const u8, n: usize, out: *f64) c_int;

fn owned(v: Value) Error!Value {
    return if (v != 0) v else error.OutOfMemory;
}

pub const Values = struct {
    vm: *Vm,
    gpa: std.mem.Allocator = std.heap.c_allocator,

    pub fn retain(a: *const Values, v: Value) Value {
        return two_retain(a.vm, v);
    }

    pub fn release(a: *const Values, v: Value) void {
        two_release(a.vm, v);
    }

    pub fn releaseAll(a: *const Values, vs: []const Value) void {
        for (vs) |v| a.release(v);
    }

    pub fn tag(a: *const Values, v: Value) Kind {
        return two_kind_of(a.vm, v);
    }

    pub fn int(a: *const Values, n: i64) Error!Value {
        return owned(two_int(a.vm, n));
    }

    pub fn integer(a: *const Values, n: i128) Error!Value {
        if (n < 0) return a.int(@intCast(n));
        return owned(two_uint(a.vm, @intCast(n)));
    }

    pub fn asInt(a: *const Values, v: Value) ?i128 {
        var signed: i64 = undefined;
        if (two_get_int64(a.vm, v, &signed) != 0) return signed;
        var unsigned: u64 = undefined;
        if (two_get_uint64(a.vm, v, &unsigned) != 0) return unsigned;
        return null;
    }

    pub fn float(a: *const Values, n: f64) Error!Value {
        return owned(two_float(a.vm, n));
    }

    pub fn floatValue(a: *const Values, v: Value) f64 {
        var n: f64 = undefined;
        if (two_get_float(a.vm, v, &n) == 0) unreachable;
        return n;
    }

    pub fn strUtf8(a: *const Values, data: []const u8) Error!Value {
        return owned(two_str(a.vm, data.ptr, data.len));
    }

    pub fn bytes(a: *const Values, data: []const u8) Error!Value {
        return owned(two_bytes(a.vm, data.ptr, data.len));
    }

    pub fn list(a: *const Values, xs: []const Value) Error!Value {
        return owned(two_list(a.vm, xs.ptr, xs.len));
    }

    pub fn vec(a: *const Values, xs: []const Value) Error!Value {
        return owned(two_vec(a.vm, xs.ptr, xs.len));
    }

    pub fn arrayItems(a: *const Values, v: Value) []const Value {
        var n: usize = undefined;
        const items = two_elements(a.vm, v, &n);
        return items[0..n];
    }

    pub const listItems = arrayItems;

    pub fn strItems(a: *const Values, v: Value) []const u21 {
        var n: usize = undefined;
        const items = two_text_points(a.vm, v, &n);
        return items[0..n];
    }

    pub fn bytesItems(a: *const Values, v: Value) []const u8 {
        var n: usize = undefined;
        var items: [*]const u8 = undefined;
        if (two_get_bytes(a.vm, v, &items, &n) == 0) unreachable;
        return items[0..n];
    }

    pub fn slice(a: *const Values, v: Value, start: usize, n: usize) Error!Value {
        return owned(two_slice(a.vm, v, start, n));
    }

    pub fn string(a: *const Values, points: []const u21) Error!?Value {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a.gpa);
        for (points) |cp| {
            var buffer: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buffer) catch return null;
            try text.appendSlice(a.gpa, buffer[0..len]);
        }
        return try a.strUtf8(text.items);
    }

    pub fn format(a: *const Values, v: Value) Error![]u8 {
        const len = two_format(a.vm, v, null, 0);
        const data = try a.gpa.alloc(u8, len);
        _ = two_format(a.vm, v, data.ptr, data.len);
        return data;
    }

    pub fn intText(a: *const Values, v: Value, base: u8) Error!Value {
        return owned(two_int_text(a.vm, v, base));
    }

    pub fn numeric(a: *const Values, op: Numeric, left: Value, right: Value, shift: usize) Error!?Value {
        var result: Value = undefined;
        return switch (two_numeric(a.vm, op, left, right, shift, &result)) {
            1 => result,
            0 => null,
            else => error.OutOfMemory,
        };
    }

    pub fn parseFloat(a: *const Values, bytes_in: []const u8) Error!?f64 {
        var result: f64 = undefined;
        return switch (two_float_parse(a.vm, bytes_in.ptr, bytes_in.len, &result)) {
            1 => result,
            0 => null,
            else => error.OutOfMemory,
        };
    }
};
