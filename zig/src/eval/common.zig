const std = @import("std");
const value = @import("../value.zig");
const syntax = @import("../syntax.zig");
const load = @import("../load.zig");

pub const Value = value.Value;
pub const Error = error{ OutOfMemory, Runtime };
pub const Env = ?*Binding;

const Binding = struct {
    refs: usize = 1,
    name: []const u8,
    object: Value,
    previous: Env,
};

pub const Selection = struct { pattern: *const syntax.Pattern, object: Value };

pub const SetVisit = struct {
    name: []const u8,
    parent: ?*SetVisit,
    recursive: bool = false,
};

pub const Context = struct {
    program: *const load.Program,
    active_set: ?*SetVisit = null,
    examined: usize = 0,
    use_index: bool = true,
    selections: []const Selection = &.{},
    compiled_words: std.AutoHashMapUnmanaged(*const syntax.Control, @import("stream.zig").CompiledWord) = .empty,
    lowered: std.AutoHashMapUnmanaged(*const syntax.Control, @import("stream.zig").Lowered) = .empty,
    // Budget-exhausted speculative calls can go straight to the scheduler
    // when replay reaches them. Eviction loses only this optimization.
    plain_deferred: [64]?u64 = @splat(null),
    message: ?[]const u8 = null,

    pub fn heap(ctx: *const Context) *value.Heap {
        return ctx.program.heap;
    }

    pub fn fail(ctx: *Context, comptime fmt: []const u8, args: anytype) Error {
        ctx.message = std.fmt.allocPrint(ctx.heap().gpa, fmt, args) catch return error.OutOfMemory;
        return error.Runtime;
    }
};

pub fn retain(env: Env) Env {
    if (env) |b| b.refs += 1;
    return env;
}

pub fn release(heap: *value.Heap, env: Env) void {
    var rest = env;
    while (rest) |b| {
        b.refs -= 1;
        if (b.refs != 0) break;
        rest = b.previous;
        heap.release(b.object);
        heap.gpa.free(b.name);
        heap.gpa.destroy(b);
    }
}

pub fn lookup(env: Env, name: []const u8) ?Value {
    var rest = env;
    while (rest) |b| : (rest = b.previous) {
        if (std.mem.eql(u8, b.name, name)) return b.object;
    }
    return null;
}

pub fn bind(heap: *value.Heap, env: Env, name: []const u8, object: Value) Error!Env {
    const b = try heap.gpa.create(Binding);
    errdefer heap.gpa.destroy(b);
    b.* = .{ .name = try heap.gpa.dupe(u8, name), .object = heap.retain(object), .previous = retain(env) };
    return b;
}

pub fn nameKey(gpa: std.mem.Allocator, name: syntax.Name, sep: u8) Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ name.path, sep, name.name });
}

pub fn integer(heap: *value.Heap, n: i128) Error!Value {
    if (n >= std.math.minInt(i64) and n <= std.math.maxInt(i64)) return heap.int(@intCast(n));
    var buf: [3]std.math.big.Limb = undefined;
    var v = std.math.big.int.Mutable.init(&buf, n);
    return heap.intConst(v.toConst());
}

pub fn asInt(heap: *value.Heap, v: Value) ?i128 {
    if (heap.tag(v) != .int) return null;
    var buf: value.integer.Buffer = undefined;
    return heap.intView(v, &buf).toInt(i128) catch null;
}

pub fn fits(heap: *value.Heap, v: Value, width: ?syntax.Width) bool {
    if (heap.tag(v) != .int) return false;
    var buffer: value.integer.Buffer = undefined;
    const n = heap.intView(v, &buffer);
    if (width) |w| {
        if (w.bits == 0) return n.orderAgainstScalar(0) == .eq;
        if (!w.signed) return n.positive and n.bitCountAbs() <= w.bits;
        return n.bitCountTwosCompForSignedness(.signed) <= w.bits;
    }
    return n.orderAgainstScalar(std.math.minInt(i64)) != .lt and n.orderAgainstScalar(std.math.maxInt(u64)) != .gt;
}

pub fn size(heap: *value.Heap, v: Value) ?usize {
    return switch (heap.tag(v)) {
        .str => heap.strItems(v).len,
        .list => heap.listItems(v).len,
        .bytes => heap.bytesItems(v).len,
        else => null,
    };
}

pub fn isListed(v: Value) bool {
    return v.isPointer() and v.header().kind == .set;
}

pub fn removePrefix(heap: *value.Heap, env: Env, prefix: []const u8) Error!Env {
    const binding = env orelse return null;
    const previous = try removePrefix(heap, binding.previous, prefix);
    defer release(heap, previous);
    if (std.mem.startsWith(u8, binding.name, prefix)) return retain(previous);
    if (previous == binding.previous) return retain(env);
    return bind(heap, previous, binding.name, binding.object);
}
