//! The C interface (include/two.h, doc/two.md §13): extensions, and the
//! standard library, reach the runtime only through these functions.

const std = @import("std");
const value = @import("value.zig");
const Heap = value.Heap;
const Value = value.Value;

/// What a two_vm* points to.
pub const Vm = struct { heap: Heap };

fn vmOf(p: ?*anyopaque) *Vm {
    return @ptrCast(@alignCast(p.?));
}

fn v(x: u64) Value {
    return .{ .bits = x };
}

fn take(items: ?[*]const u64, n: usize) []const Value {
    if (n == 0) return &.{};
    const p: [*]const Value = @ptrCast(items.?);
    return p[0..n];
}

fn orNone(r: anytype) u64 {
    const x = r catch return 0;
    return x.bits;
}

export fn two_vm_new() ?*anyopaque {
    const vm = std.heap.c_allocator.create(Vm) catch return null;
    vm.* = .{ .heap = Heap.init(std.heap.c_allocator) };
    return vm;
}

export fn two_vm_free(p: ?*anyopaque) void {
    const vm = vmOf(p);
    vm.heap.deinit();
    std.heap.c_allocator.destroy(vm);
}

export fn two_vm_live(p: ?*anyopaque) usize {
    return vmOf(p).heap.live;
}

export fn two_retain(p: ?*anyopaque, x: u64) u64 {
    return vmOf(p).heap.retain(v(x)).bits;
}

export fn two_release(p: ?*anyopaque, x: u64) void {
    vmOf(p).heap.release(v(x));
}

export fn two_kind_of(p: ?*anyopaque, x: u64) c_int {
    return @backingInt(vmOf(p).heap.tag(v(x)));
}

export fn two_int(p: ?*anyopaque, n: i64) u64 {
    return orNone(vmOf(p).heap.int(n));
}

export fn two_float(p: ?*anyopaque, x: f64) u64 {
    return orNone(vmOf(p).heap.float(x));
}

export fn two_sym(p: ?*anyopaque, name: [*:0]const u8) u64 {
    return orNone(vmOf(p).heap.sym(std.mem.span(name)));
}

export fn two_str(p: ?*anyopaque, text: [*]const u8, len: usize) u64 {
    return orNone(vmOf(p).heap.strUtf8(text[0..len]));
}

export fn two_bytes(p: ?*anyopaque, data: [*]const u8, len: usize) u64 {
    return orNone(vmOf(p).heap.bytes(data[0..len]));
}

export fn two_list(p: ?*anyopaque, items: ?[*]const u64, n: usize) u64 {
    return orNone(vmOf(p).heap.list(take(items, n)));
}

export fn two_vec(p: ?*anyopaque, items: ?[*]const u64, n: usize) u64 {
    return orNone(vmOf(p).heap.vec(take(items, n)));
}

export fn two_set(p: ?*anyopaque, items: ?[*]const u64, n: usize) u64 {
    return orNone(vmOf(p).heap.set(take(items, n)));
}

export fn two_range(p: ?*anyopaque, low: u64, high: u64, items: ?[*]const u64, n: usize) u64 {
    const heap = &vmOf(p).heap;
    const lo = v(low);
    const hi = v(high);
    const exclusions = take(items, n);
    if (!isKind(heap, lo, .int) or !isKind(heap, hi, .int)) {
        heap.releaseAll(exclusions);
        heap.releaseAll(&.{ lo, hi });
        return 0;
    }
    for (exclusions) |item| {
        if (!isKind(heap, item, .int)) {
            heap.releaseAll(exclusions);
            heap.releaseAll(&.{ lo, hi });
            return 0;
        }
    }
    return orNone(heap.range(lo, hi, exclusions));
}

fn isKind(heap: *const Heap, x: Value, tag: value.Tag) bool {
    return !x.isNone() and heap.tag(x) == tag;
}

const CInterval = extern struct { lo: u32, hi: u32 };

export fn two_chars(p: ?*anyopaque, intervals: ?[*]const CInterval, n: usize) u64 {
    const heap = &vmOf(p).heap;
    const input = if (n == 0) &.{} else intervals.?[0..n];
    const ivs = heap.gpa.alloc(value.Interval, n) catch return 0;
    defer heap.gpa.free(ivs);
    for (input, ivs) |i, *out| {
        if (i.lo > 0x10ffff or i.hi > 0x10ffff) return 0;
        out.* = .{ .lo = @intCast(i.lo), .hi = @intCast(i.hi) };
    }
    return orNone(heap.chars(ivs));
}

export fn two_named_set(p: ?*anyopaque, name: [*:0]const u8) u64 {
    return orNone(vmOf(p).heap.named(std.mem.span(name)));
}

export fn two_float_set(p: ?*anyopaque, name: [*:0]const u8) u64 {
    const fmt = value.fl.Format.find(std.mem.span(name)) orelse return 0;
    return orNone(vmOf(p).heap.floatSet(fmt));
}

export fn two_union(p: ?*anyopaque, a: u64, b: u64) u64 {
    const heap = &vmOf(p).heap;
    if (!isKind(heap, v(a), .set) or !isKind(heap, v(b), .set)) {
        heap.releaseAll(&.{ v(a), v(b) });
        return 0;
    }
    return orNone(heap.unionOf(v(a), v(b)));
}

export fn two_entry(p: ?*anyopaque, key: u64, val: u64) u64 {
    return orNone(vmOf(p).heap.entry(v(key), v(val)));
}

export fn two_get_int64(p: ?*anyopaque, x: u64, out: *i64) c_int {
    const heap = &vmOf(p).heap;
    if (heap.tag(v(x)) != .int) return 0;
    if (v(x).isSmall()) {
        out.* = v(x).smallValue();
        return 1;
    }
    var buf: [std.math.big.int.calcTwosCompLimbCount(64)]std.math.big.Limb = undefined;
    out.* = heap.intView(v(x), &buf).toInt(i64) catch return 0;
    return 1;
}

export fn two_get_float(p: ?*anyopaque, x: u64, out: *f64) c_int {
    const heap = &vmOf(p).heap;
    if (heap.tag(v(x)) != .float) return 0;
    out.* = heap.floatValue(v(x));
    return 1;
}

export fn two_get_bytes(p: ?*anyopaque, x: u64, data: *[*]const u8, len: *usize) c_int {
    const heap = &vmOf(p).heap;
    if (heap.tag(v(x)) != .bytes) return 0;
    const b = heap.bytesItems(v(x));
    data.* = b.ptr;
    len.* = b.len;
    return 1;
}

fn elements(heap: *Heap, x: Value) []const Value {
    if (!x.isPointer()) return &.{};
    return switch (x.header().kind) {
        .list => heap.listItems(x),
        .vec, .set => heap.arrayItems(x),
        else => &.{},
    };
}

export fn two_len(p: ?*anyopaque, x: u64) usize {
    return elements(&vmOf(p).heap, v(x)).len;
}

export fn two_at(p: ?*anyopaque, x: u64, i: usize) u64 {
    const xs = elements(&vmOf(p).heap, v(x));
    return if (i < xs.len) xs[i].bits else 0;
}

export fn two_key(p: ?*anyopaque, x: u64) u64 {
    const heap = &vmOf(p).heap;
    return if (heap.tag(v(x)) == .entry) heap.entryKey(v(x)).bits else 0;
}

export fn two_val(p: ?*anyopaque, x: u64) u64 {
    const heap = &vmOf(p).heap;
    return if (heap.tag(v(x)) == .entry) heap.entryVal(v(x)).bits else 0;
}

fn copyOut(text: []const u8, buf: ?[*]u8, cap: usize) usize {
    if (buf) |b| {
        const n = @min(text.len, cap);
        @memcpy(b[0..n], text[0..n]);
    }
    return text.len;
}

export fn two_format(p: ?*anyopaque, x: u64, buf: ?[*]u8, cap: usize) usize {
    const heap = &vmOf(p).heap;
    const text = value.toOwned(heap, v(x)) catch return 0;
    defer heap.gpa.free(text);
    return copyOut(text, buf, cap);
}

export fn two_str_utf8(p: ?*anyopaque, x: u64, buf: ?[*]u8, cap: usize) usize {
    const heap = &vmOf(p).heap;
    if (heap.tag(v(x)) != .str) return 0;
    var aw: std.Io.Writer.Allocating = .init(heap.gpa);
    defer aw.deinit();
    for (heap.strItems(v(x))) |c| {
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &b) catch unreachable;
        aw.writer.writeAll(b[0..n]) catch return 0;
    }
    return copyOut(aw.written(), buf, cap);
}

export fn two_handle(p: ?*anyopaque, ty: *const value.HandleType, data: ?*anyopaque) u64 {
    return orNone(vmOf(p).heap.handle(ty, data));
}

export fn two_handle_data(p: ?*anyopaque, x: u64, ty: *const value.HandleType) ?*anyopaque {
    return vmOf(p).heap.handleData(v(x), ty);
}
