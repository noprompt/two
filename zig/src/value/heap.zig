//! Blocks, reference counts, and the constructors and accessors of objects
//! (doc/two.md §12).
//!
//! Objects are immutable and acyclic, so a count reaching zero is the whole
//! story: there is no cycle collector. Releasing the last reference frees a
//! block and releases what it holds, through a work list, so the stack does
//! not grow with the depth of an object.
//!
//! Ownership: a constructor takes ownership of the values it is given (the
//! caller's references move into the new object) and returns an owned
//! value. Accessors return borrowed values, valid while the object is.

const std = @import("std");
const big = std.math.big;
const Allocator = std.mem.Allocator;

const word = @import("word.zig");
const Value = word.Value;
const Tag = word.Tag;

pub const Error = error{ OutOfMemory, Conflict, BadUtf8 };

/// The kinds of block. A view shares the buffer of another block.
pub const Kind = enum(u8) { big_int, float, str, bytes, list, entry, vec, set, handle };

/// Aligned to 8, so a pointer to it has its low three bits free (word.zig).
pub const Header = struct {
    rc: u32 align(8) = 1,
    kind: Kind,
};

pub const BigInt = struct {
    h: Header,
    positive: bool,
    limbs: []big.Limb,

    pub fn toConst(b: *const BigInt) big.int.Const {
        return .{ .limbs = b.limbs, .positive = b.positive };
    }
};

pub const FloatBox = struct { h: Header, x: f64 };

/// A string (code points), bytes, or a list: items in a buffer it owns, or
/// a view into the buffer of `base`, which it keeps alive.
pub fn Seq(comptime T: type) type {
    return struct { h: Header, base: ?*Header, items: []T };
}

pub const Str = Seq(u21);
pub const Bytes = Seq(u8);
pub const List = Seq(Value);

pub const Entry = struct { h: Header, key: Value, val: Value };

/// A set (sorted, without duplicates) or a vector.
pub const Array = struct { h: Header, items: []Value };

/// A kind of handle, as an extension declares it (doc/two.md §13.2).
pub const HandleType = extern struct {
    name: [*:0]const u8,
    release: ?*const fn (data: ?*anyopaque) callconv(.c) void,
};

pub const Handle = struct { h: Header, id: u64, ty: *const HandleType, data: ?*anyopaque };

fn block(comptime T: type, h: *Header) *T {
    return @fieldParentPtr("h", h);
}

pub const Heap = struct {
    gpa: Allocator,
    /// symbol id -> full name, and back
    names: std.ArrayList([]const u8) = .empty,
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    /// blocks whose count reached zero, waiting to be freed
    pending: std.ArrayList(*Header) = .empty,
    next_handle: u64 = 0,
    /// blocks alive now: a test can check that everything was freed
    live: usize = 0,

    pub fn init(gpa: Allocator) Heap {
        return .{ .gpa = gpa };
    }

    pub fn deinit(heap: *Heap) void {
        for (heap.names.items) |n| heap.gpa.free(n);
        heap.names.deinit(heap.gpa);
        heap.ids.deinit(heap.gpa);
        heap.pending.deinit(heap.gpa);
    }

    // ---- counting ----

    pub fn retain(heap: *Heap, v: Value) Value {
        _ = heap;
        if (v.isPointer()) v.header().rc += 1;
        return v;
    }

    pub fn release(heap: *Heap, v: Value) void {
        if (!v.isPointer()) return;
        heap.drop(v.header());
        heap.drain();
    }

    /// One reference to h goes; if it was the last, h waits to be freed.
    fn drop(heap: *Heap, h: *Header) void {
        h.rc -= 1;
        if (h.rc > 0) return;
        heap.pending.append(heap.gpa, h) catch {
            // no room on the work list: free it here, by recursion
            heap.destroy(h);
        };
    }

    fn dropValue(heap: *Heap, v: Value) void {
        if (v.isPointer()) heap.drop(v.header());
    }

    fn drain(heap: *Heap) void {
        while (heap.pending.pop()) |h| heap.destroy(h);
    }

    /// Free a block whose count is zero, dropping what it holds.
    fn destroy(heap: *Heap, h: *Header) void {
        const gpa = heap.gpa;
        heap.live -= 1;
        switch (h.kind) {
            .big_int => {
                const b = block(BigInt, h);
                gpa.free(b.limbs);
                gpa.destroy(b);
            },
            .float => gpa.destroy(block(FloatBox, h)),
            .str => heap.destroySeq(u21, h),
            .bytes => heap.destroySeq(u8, h),
            .list => heap.destroySeq(Value, h),
            .entry => {
                const e = block(Entry, h);
                heap.dropValue(e.key);
                heap.dropValue(e.val);
                gpa.destroy(e);
            },
            .vec, .set => {
                const a = block(Array, h);
                for (a.items) |x| heap.dropValue(x);
                gpa.free(a.items);
                gpa.destroy(a);
            },
            .handle => {
                const hd = block(Handle, h);
                if (hd.ty.release) |f| f(hd.data);
                gpa.destroy(hd);
            },
        }
    }

    fn destroySeq(heap: *Heap, comptime T: type, h: *Header) void {
        const s = block(Seq(T), h);
        if (s.base) |b| {
            heap.drop(b);
        } else {
            if (T == Value) for (s.items) |x| heap.dropValue(x);
            heap.gpa.free(s.items);
        }
        heap.gpa.destroy(s);
    }

    fn new(heap: *Heap, comptime T: type, kind: Kind) Allocator.Error!*T {
        const p = try heap.gpa.create(T);
        p.h = .{ .kind = kind };
        heap.live += 1;
        return p;
    }

    /// Give back values the caller owns, on a path that fails.
    fn releaseAll(heap: *Heap, vs: []const Value) void {
        for (vs) |v| heap.dropValue(v);
        heap.drain();
    }

    // ---- what a value is ----

    pub fn tag(heap: *const Heap, v: Value) Tag {
        _ = heap;
        if (v.isSmall()) return .int;
        if (v.isSymbol()) return .sym;
        if (v.isJob()) return .job;
        return switch (v.header().kind) {
            .big_int => .int,
            .float => .float,
            .str => .str,
            .bytes => .bytes,
            .list => .list,
            .entry => .entry,
            .vec => .vec,
            .set => .set,
            .handle => .handle,
        };
    }

    // ---- numbers ----

    pub fn int(heap: *Heap, n: i64) Allocator.Error!Value {
        if (Value.fitsSmall(n)) return Value.small(n);
        var limbs: [big.int.calcTwosCompLimbCount(64)]big.Limb = undefined;
        return heap.intConst(big.int.Mutable.init(&limbs, n).toConst());
    }

    /// Any integer. One that fits in 63 bits is always small, so equal
    /// integers have equal words.
    pub fn intConst(heap: *Heap, c: big.int.Const) Allocator.Error!Value {
        if (c.fits(i64)) {
            const n = c.toInt(i64) catch unreachable;
            if (Value.fitsSmall(n)) return Value.small(n);
        }
        const b = try heap.new(BigInt, .big_int);
        b.limbs = heap.gpa.dupe(big.Limb, c.limbs[0..c.limbs.len]) catch |e| {
            heap.live -= 1;
            heap.gpa.destroy(b);
            return e;
        };
        b.positive = c.positive;
        return Value.fromHeader(&b.h);
    }

    /// An integer as a big.int.Const, using buf for a small one.
    pub fn intView(heap: *const Heap, v: Value, buf: *[big.int.calcTwosCompLimbCount(64)]big.Limb) big.int.Const {
        _ = heap;
        if (v.isSmall()) return big.int.Mutable.init(buf, v.smallValue()).toConst();
        return block(BigInt, v.header()).toConst();
    }

    /// A float. There is one NaN (doc/two.md §2).
    pub fn float(heap: *Heap, x: f64) Allocator.Error!Value {
        const f = try heap.new(FloatBox, .float);
        f.x = if (std.math.isNan(x)) std.math.nan(f64) else x;
        return Value.fromHeader(&f.h);
    }

    pub fn floatValue(heap: *const Heap, v: Value) f64 {
        _ = heap;
        return block(FloatBox, v.header()).x;
    }

    // ---- symbols ----

    /// The symbol with this full name (`std/io:ok`).
    pub fn sym(heap: *Heap, name: []const u8) Allocator.Error!Value {
        if (heap.ids.get(name)) |id| return Value.symbol(id);
        const owned = try heap.gpa.dupe(u8, name);
        errdefer heap.gpa.free(owned);
        const id: u32 = @intCast(heap.names.items.len);
        try heap.names.append(heap.gpa, owned);
        errdefer _ = heap.names.pop();
        try heap.ids.put(heap.gpa, owned, id);
        return Value.symbol(id);
    }

    pub fn symName(heap: *const Heap, v: Value) []const u8 {
        return heap.names.items[v.symbolId()];
    }

    // ---- strings, bytes, lists ----

    fn seq(heap: *Heap, comptime T: type, kind: Kind, items: []T) Allocator.Error!Value {
        const s = heap.new(Seq(T), kind) catch |e| {
            heap.gpa.free(items);
            return e;
        };
        s.base = null;
        s.items = items;
        return Value.fromHeader(&s.h);
    }

    /// A string from UTF-8.
    pub fn strUtf8(heap: *Heap, text: []const u8) Error!Value {
        const utf8 = std.unicode.Utf8View.init(text) catch return error.BadUtf8;
        var n: usize = 0;
        var it = utf8.iterator();
        while (it.nextCodepoint()) |_| n += 1;
        const cps = try heap.gpa.alloc(u21, n);
        it = utf8.iterator();
        var i: usize = 0;
        while (it.nextCodepoint()) |c| : (i += 1) cps[i] = c;
        return heap.seq(u21, .str, cps);
    }

    pub fn strItems(heap: *const Heap, v: Value) []const u21 {
        _ = heap;
        return block(Str, v.header()).items;
    }

    pub fn bytes(heap: *Heap, data: []const u8) Allocator.Error!Value {
        return heap.seq(u8, .bytes, try heap.gpa.dupe(u8, data));
    }

    pub fn bytesItems(heap: *const Heap, v: Value) []const u8 {
        _ = heap;
        return block(Bytes, v.header()).items;
    }

    /// A list of these values, whose references move into it.
    pub fn list(heap: *Heap, items: []const Value) Allocator.Error!Value {
        const owned = heap.gpa.dupe(Value, items) catch |e| {
            heap.releaseAll(items);
            return e;
        };
        return heap.seq(Value, .list, owned) catch |e| {
            heap.releaseAll(items);
            return e;
        };
    }

    pub fn listItems(heap: *const Heap, v: Value) []const Value {
        _ = heap;
        return block(List, v.header()).items;
    }

    /// Elements off .. off+len of a string, bytes or list, sharing its
    /// buffer. Borrows v.
    pub fn slice(heap: *Heap, v: Value, off: usize, len: usize) Allocator.Error!Value {
        const h = v.header();
        return switch (h.kind) {
            .str => heap.view(u21, h, off, len),
            .bytes => heap.view(u8, h, off, len),
            .list => heap.view(Value, h, off, len),
            else => unreachable,
        };
    }

    fn view(heap: *Heap, comptime T: type, h: *Header, off: usize, len: usize) Allocator.Error!Value {
        const src = block(Seq(T), h);
        const base = src.base orelse h;
        const s = try heap.new(Seq(T), h.kind);
        base.rc += 1;
        s.base = base;
        s.items = src.items[off..][0..len];
        return Value.fromHeader(&s.h);
    }

    // ---- entries, vectors, sets ----

    pub fn entry(heap: *Heap, key: Value, val: Value) Allocator.Error!Value {
        const e = heap.new(Entry, .entry) catch |err| {
            heap.releaseAll(&.{ key, val });
            return err;
        };
        e.key = key;
        e.val = val;
        return Value.fromHeader(&e.h);
    }

    pub fn entryKey(heap: *const Heap, v: Value) Value {
        _ = heap;
        return block(Entry, v.header()).key;
    }

    pub fn entryVal(heap: *const Heap, v: Value) Value {
        _ = heap;
        return block(Entry, v.header()).val;
    }

    pub fn vec(heap: *Heap, items: []const Value) Allocator.Error!Value {
        return heap.array(.vec, items);
    }

    fn array(heap: *Heap, kind: Kind, items: []const Value) Allocator.Error!Value {
        const owned = heap.gpa.dupe(Value, items) catch |e| {
            heap.releaseAll(items);
            return e;
        };
        const a = heap.new(Array, kind) catch |e| {
            heap.releaseAll(owned);
            heap.gpa.free(owned);
            return e;
        };
        a.items = owned;
        return Value.fromHeader(&a.h);
    }

    pub fn arrayItems(heap: *const Heap, v: Value) []const Value {
        _ = heap;
        return block(Array, v.header()).items;
    }

    /// The set of these values, whose references move into it: sorted,
    /// each once. Two entries with one key and different values are a
    /// conflict (doc/two.md §2), and then nothing is made.
    pub fn set(heap: *Heap, items: []const Value) Error!Value {
        const order = @import("order.zig");
        const xs = heap.gpa.dupe(Value, items) catch |e| {
            heap.releaseAll(items);
            return e;
        };
        std.mem.sort(Value, xs, heap, struct {
            fn lt(hp: *Heap, a: Value, b: Value) bool {
                return order.compare(hp, a, b) == .lt;
            }
        }.lt);
        // drop duplicates, which are next to each other once sorted
        var n: usize = 0;
        for (xs) |x| {
            if (n > 0 and order.compare(heap, xs[n - 1], x) == .eq) {
                heap.dropValue(x);
            } else {
                xs[n] = x;
                n += 1;
            }
        }
        heap.drain();
        // entries with one key are next to each other too
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const a = xs[i - 1];
            const b = xs[i];
            if (heap.tag(a) == .entry and heap.tag(b) == .entry and
                order.compare(heap, heap.entryKey(a), heap.entryKey(b)) == .eq)
            {
                heap.releaseAll(xs[0..n]);
                heap.gpa.free(xs);
                return error.Conflict;
            }
        }
        const kept = heap.gpa.realloc(xs, n) catch xs[0..n];
        const a = heap.new(Array, .set) catch |e| {
            heap.releaseAll(kept);
            heap.gpa.free(kept);
            return e;
        };
        a.items = kept;
        return Value.fromHeader(&a.h);
    }

    // ---- handles ----

    pub fn handle(heap: *Heap, ty: *const HandleType, data: ?*anyopaque) Allocator.Error!Value {
        const hd = heap.new(Handle, .handle) catch |e| {
            if (ty.release) |f| f(data);
            return e;
        };
        hd.id = heap.next_handle;
        heap.next_handle += 1;
        hd.ty = ty;
        hd.data = data;
        return Value.fromHeader(&hd.h);
    }

    pub fn handleBlock(heap: *const Heap, v: Value) *const Handle {
        _ = heap;
        return block(Handle, v.header());
    }

    /// The extension's data, if v is a handle of type ty.
    pub fn handleData(heap: *const Heap, v: Value, ty: *const HandleType) ?*anyopaque {
        if (!v.isPointer() or v.header().kind != .handle) return null;
        const hd = heap.handleBlock(v);
        return if (hd.ty == ty) hd.data else null;
    }
};

// ---- tests ----

const testing = std.testing;

test "everything made is freed" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const s = try heap.strUtf8("héllo");
    const l = try heap.list(&.{ try heap.int(1), s, try heap.float(1.5) });
    const e = try heap.entry(try heap.sym("a:b"), l);
    try testing.expectEqual(@as(usize, 4), heap.live);
    heap.release(e);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "a deep object is freed without recursion" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    // [[[[... 200000 deep ...]]]]
    var v = try heap.list(&.{});
    for (0..200_000) |_| v = try heap.list(&.{v});
    heap.release(v);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "a view keeps its buffer, and a view of a view shares the first buffer" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const s = try heap.strUtf8("abcdef");
    const a = try heap.slice(s, 1, 4); // "bcde"
    const b = try heap.slice(a, 1, 2); // "cd"
    heap.release(s);
    heap.release(a);
    try testing.expectEqualSlices(u21, &.{ 'c', 'd' }, heap.strItems(b));
    try testing.expectEqual(@as(usize, 2), heap.live); // b and the buffer
    heap.release(b);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "integers that fit in 63 bits are small, others are boxed" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    try testing.expect((try heap.int(Value.small_max)).isSmall());
    const b = try heap.int(std.math.maxInt(i64));
    try testing.expect(b.isPointer());
    heap.release(b);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

var released: usize = 0;
fn countRelease(data: ?*anyopaque) callconv(.c) void {
    _ = data;
    released += 1;
}

test "a handle is released once, when its last reference goes" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const ty = HandleType{ .name = "test", .release = countRelease };
    const other = HandleType{ .name = "other", .release = null };
    released = 0;
    var data: u8 = 0;
    const h = try heap.handle(&ty, &data);
    try testing.expect(heap.handleData(h, &ty) != null);
    try testing.expect(heap.handleData(h, &other) == null);
    const l = try heap.list(&.{ heap.retain(h), heap.retain(h) });
    heap.release(h);
    try testing.expectEqual(@as(usize, 0), released);
    heap.release(l);
    try testing.expectEqual(@as(usize, 1), released);
}

test "symbols are interned" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const a = try heap.sym("std/io:ok");
    const b = try heap.sym("std/io:ok");
    try testing.expectEqual(a.bits, b.bits);
    try testing.expectEqualStrings("std/io:ok", heap.symName(a));
}

test "a set is sorted and has each element once; one key with two values is a conflict" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const s = try heap.set(&.{ try heap.int(3), try heap.int(1), try heap.int(3), try heap.int(2) });
    const xs = heap.arrayItems(s);
    try testing.expectEqual(@as(usize, 3), xs.len);
    try testing.expectEqual(@as(i64, 1), xs[0].smallValue());
    try testing.expectEqual(@as(i64, 3), xs[2].smallValue());
    heap.release(s);
    const k = try heap.sym("k");
    const conflict = heap.set(&.{ try heap.entry(k, try heap.int(1)), try heap.entry(k, try heap.int(2)) });
    try testing.expectError(error.Conflict, conflict);
    const same = try heap.set(&.{ try heap.entry(k, try heap.int(1)), try heap.entry(k, try heap.int(1)) });
    try testing.expectEqual(@as(usize, 1), heap.arrayItems(same).len);
    heap.release(same);
    try testing.expectEqual(@as(usize, 0), heap.live);
}

test "a string must be UTF-8" {
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    try testing.expectError(error.BadUtf8, heap.strUtf8("\xff"));
}
