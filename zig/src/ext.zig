//! The C interface (include/two.h, doc/two.md §13): extensions, and the
//! standard library, reach the runtime only through these functions.

const std = @import("std");
const value = @import("value.zig");
const Heap = value.Heap;
const Value = value.Value;

/// What a two_vm* points to.
pub const Vm = struct {
    heap: Heap,
    args: []const [:0]const u8 = &.{},
    native: std.AutoHashMapUnmanaged(*const anyopaque, NativeState) = .empty,

    const NativeState = struct {
        data: *anyopaque,
        release: *const fn (*anyopaque) callconv(.c) void,
    };

    pub fn deinit(vm: *Vm) void {
        var states = vm.native.valueIterator();
        while (states.next()) |state| state.release(state.data);
        vm.native.deinit(vm.heap.gpa);
        vm.heap.deinit();
    }
};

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
    vm.deinit();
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

pub const WordFn = *const fn (*Vm, u64, *Out) callconv(.c) void;
pub const Word = extern struct { name: ?[*:0]const u8, run: ?WordFn };
pub const Module = struct { path: []const u8, words: []const Word };
pub const Registry = struct {
    vm: *Vm,
    modules: std.ArrayList(Module) = .empty,
    sets: std.StringHashMapUnmanaged(Value) = .empty,

    // During dynamic initialization, only this extension's modules may be changed.
    extension_start: ?usize = null,
    registration_error: ?[]const u8 = null,

    fn reject(r: *Registry, message: []const u8) c_int {
        if (r.registration_error == null) r.registration_error = message;
        return -1;
    }

    pub fn deinit(r: *Registry) void {
        const heap = &r.vm.heap;
        r.modules.deinit(heap.gpa);
        var sets = r.sets.iterator();
        while (sets.next()) |entry| {
            heap.gpa.free(entry.key_ptr.*);
            heap.release(entry.value_ptr.*);
        }
        r.sets.deinit(heap.gpa);
    }

    pub fn hasModule(r: *const Registry, path: []const u8) bool {
        for (r.modules.items) |module| {
            if (std.mem.eql(u8, module.path, path)) return true;
        }
        return false;
    }

    pub fn find(r: *const Registry, key: []const u8) ?WordFn {
        const dot = std.mem.lastIndexOfScalar(u8, key, '.') orelse return null;
        for (r.modules.items) |module| {
            if (std.mem.eql(u8, module.path, key[0..dot])) {
                for (module.words) |word| {
                    const name = std.mem.span(word.name.?);
                    const bare = if (name.len > 0 and name[0] == '.') name[1..] else name;
                    if (std.mem.eql(u8, bare, key[dot + 1 ..])) return word.run;
                }
            }
        }
        return null;
    }
};

pub const Wait = union(enum) { readable: c_int, writable: c_int, ms: u64, message, job: u32 };
pub const JobOp = enum(c_int) { self, send, take, wait };
pub const Out = struct {
    vm: *Vm,
    answers: std.ArrayList(Value) = .empty,
    wait: ?Wait = null,
    message: ?[]u8 = null,
    status: ?u8 = null,
    oom: bool = false,
    resumed_timer: bool = false,
    other_jobs: bool = false,
    error_prefix: []const u8 = "die: ",
    job_context: ?*anyopaque = null,
    job_fn: ?*const fn (*anyopaque, JobOp, Value, *Out) error{ OutOfMemory, Runtime }!void = null,
    runtime_error: bool = false,

    pub fn deinit(out: *Out) void {
        const heap = &out.vm.heap;
        for (out.answers.items) |answer| heap.release(answer);
        out.answers.deinit(heap.gpa);
        if (out.message) |message| heap.gpa.free(message);
    }
};

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

pub export fn two_register_module(r: *Registry, raw_path: ?[*:0]const u8, words: ?[*]const Word, n: usize) c_int {
    const path = std.mem.span(raw_path orelse return r.reject("null module path"));
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (!validName(part)) return r.reject("invalid module path");
    }
    if (r.extension_start != null) {
        if (std.mem.eql(u8, path, "std") or std.mem.startsWith(u8, path, "std/"))
            return r.reject("module path under std/ is reserved");
        if (r.hasModule(path)) return r.reject("module path already registered");
    }
    const items: []const Word = if (n == 0) &.{} else (words orelse return r.reject("null word array"))[0..n];
    for (items, 0..) |item, i| {
        const name = std.mem.span(item.name orelse return r.reject("null word name"));
        if (item.run == null) return r.reject("null word function");
        if (name.len < 2 or (name[0] != '.' and name[0] != '!') or !validName(name[1..]))
            return r.reject("invalid word name");
        for (items[0..i]) |previous| {
            if (std.mem.eql(u8, name, std.mem.span(previous.name.?))) return r.reject("duplicate word name");
        }
        for (r.modules.items) |module| {
            if (!std.mem.eql(u8, module.path, path)) continue;
            for (module.words) |previous| {
                if (std.mem.eql(u8, name, std.mem.span(previous.name.?))) return r.reject("duplicate word name");
            }
        }
    }
    r.modules.append(r.vm.heap.gpa, .{ .path = path, .words = items }) catch return r.reject("out of memory");
    return 0;
}

pub export fn two_answer(out: *Out, bits: u64) void {
    if (bits == 0) {
        out.oom = true;
        return;
    }
    out.answers.append(out.vm.heap.gpa, v(bits)) catch {
        out.vm.heap.release(v(bits));
        out.oom = true;
    };
}

export fn two_die(out: *Out, message: [*:0]const u8) void {
    if (out.message != null) return;
    out.message = out.vm.heap.gpa.dupe(u8, std.mem.span(message)) catch {
        out.oom = true;
        return;
    };
}

export fn two_wait_readable(out: *Out, fd: c_int) void {
    out.wait = .{ .readable = fd };
}

export fn two_wait_writable(out: *Out, fd: c_int) void {
    out.wait = .{ .writable = fd };
}

export fn two_wait_ms(out: *Out, ms: u64) void {
    if (!out.resumed_timer) out.wait = .{ .ms = ms };
}

export fn two_timer_elapsed(out: *const Out) c_int {
    return @intFromBool(out.resumed_timer);
}

export fn two_program_exit(out: *Out, status: u8) void {
    out.status = status;
}

export fn two_program_args(vm: *Vm) u64 {
    const heap = &vm.heap;
    const args = heap.gpa.alloc(Value, vm.args.len) catch return 0;
    defer heap.gpa.free(args);
    for (vm.args, 0..) |arg, i| {
        args[i] = argumentText(heap, arg) catch {
            for (args[0..i]) |item| heap.release(item);
            return 0;
        };
    }
    return orNone(heap.list(args));
}

fn argumentText(heap: *Heap, bytes: []const u8) error{OutOfMemory}!Value {
    return heap.strUtf8(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadUtf8 => {
            const utf8 = try heap.gpa.alloc(u8, bytes.len * 2);
            defer heap.gpa.free(utf8);
            var n: usize = 0;
            for (bytes) |byte| {
                n += std.unicode.utf8Encode(byte, utf8[n..]) catch unreachable;
            }
            return heap.strUtf8(utf8[0..n]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            };
        },
        else => unreachable,
    };
}

export fn two_job_operation(out: *Out, op: JobOp, bits: u64) void {
    const run = out.job_fn orelse return;
    run(out.job_context.?, op, v(bits), out) catch |err| switch (err) {
        error.OutOfMemory => out.oom = true,
        error.Runtime => out.runtime_error = true,
    };
}

export fn two_registry_new(vm: *Vm) ?*Registry {
    const registry = vm.heap.gpa.create(Registry) catch return null;
    registry.* = .{ .vm = vm };
    return registry;
}

export fn two_registry_free(registry: *Registry) void {
    const gpa = registry.vm.heap.gpa;
    registry.deinit();
    gpa.destroy(registry);
}

export fn two_registry_vm(registry: *Registry) *Vm {
    return registry.vm;
}

export fn two_register_set(registry: *Registry, raw_path: ?[*:0]const u8, name: ?[*:0]const u8, bits: u64) c_int {
    const heap = &registry.vm.heap;
    const object = v(bits);
    var registered = false;
    defer if (!registered and !object.isNone()) heap.release(object);
    if (object.isNone() or heap.tag(object) != .set) return registry.reject("expected a set value");
    const path = std.mem.span(raw_path orelse return registry.reject("null set module path"));
    const bare = std.mem.span(name orelse return registry.reject("null set name"));
    if (!validName(bare)) return registry.reject("invalid set name");
    for (registry.modules.items[registry.extension_start orelse 0 ..]) |module| {
        if (std.mem.eql(u8, module.path, path)) break;
    } else return registry.reject("set module was not registered by this extension");
    const key = std.fmt.allocPrint(heap.gpa, "{s}^{s}", .{ path, bare }) catch return registry.reject("out of memory");
    defer if (!registered) heap.gpa.free(key);
    const slot = registry.sets.getOrPut(heap.gpa, key) catch return registry.reject("out of memory");
    if (slot.found_existing) return registry.reject("duplicate set name");
    slot.value_ptr.* = object;
    registered = true;
    return 0;
}

export fn two_call(registry: *Registry, path: [*:0]const u8, name: [*:0]const u8, input: u64) u64 {
    const vm = registry.vm;
    const written_name = std.mem.span(name);
    const bare = if (written_name.len != 0 and written_name[0] == '.') written_name[1..] else written_name;
    const key = std.fmt.allocPrint(vm.heap.gpa, "{s}.{s}", .{ std.mem.span(path), bare }) catch return 0;
    defer vm.heap.gpa.free(key);
    const word = registry.find(key) orelse return 0;
    var out: Out = .{ .vm = vm };
    defer out.deinit();
    word(vm, input, &out);
    if (out.answers.items.len != 1 or out.wait != null or out.message != null or out.oom or out.status != null) return 0;
    return vm.heap.retain(out.answers.items[0]).bits;
}

export fn two_native_state(
    vm: *Vm,
    key: *const anyopaque,
    create: *const fn () callconv(.c) ?*anyopaque,
    release: *const fn (*anyopaque) callconv(.c) void,
) ?*anyopaque {
    const slot = vm.native.getOrPut(vm.heap.gpa, key) catch return null;
    if (slot.found_existing) return slot.value_ptr.data;
    const data = create() orelse {
        _ = vm.native.remove(key);
        return null;
    };
    slot.value_ptr.* = .{ .data = data, .release = release };
    return data;
}

export fn two_error(out: *Out, message: [*:0]const u8) void {
    two_die(out, message);
    out.error_prefix = "error: ";
}

export fn two_has_other_jobs(out: *const Out) c_int {
    return @intFromBool(out.other_jobs);
}

export fn two_get_uint64(p: *Vm, input: u64, result: *u64) c_int {
    const heap = &p.heap;
    if (heap.tag(v(input)) != .int) return 0;
    var buf: value.integer.Buffer = undefined;
    result.* = heap.intView(v(input), &buf).toInt(u64) catch return 0;
    return 1;
}

export fn two_uint(vm: *Vm, n: u64) u64 {
    var limbs: value.integer.Buffer = undefined;
    const integer = std.math.big.int.Mutable.init(&limbs, n);
    return orNone(vm.heap.intConst(integer.toConst()));
}

export fn two_elements(vm: *Vm, input: u64, len: *usize) ?[*]const u64 {
    const items = elements(&vm.heap, v(input));
    len.* = items.len;
    return @ptrCast(items.ptr);
}

export fn two_text_points(vm: *Vm, input: u64, len: *usize) ?[*]const u32 {
    const heap = &vm.heap;
    const items = if (heap.tag(v(input)) == .str) heap.strItems(v(input)) else &.{};
    len.* = items.len;
    return @ptrCast(items.ptr);
}

export fn two_slice(vm: *Vm, input: u64, begin: usize, len: usize) u64 {
    const heap = &vm.heap;
    const object = v(input);
    const size = switch (heap.tag(object)) {
        .str => heap.strItems(object).len,
        .bytes => heap.bytesItems(object).len,
        .list => heap.listItems(object).len,
        else => return 0,
    };
    if (begin > size or len > size - begin) return 0;
    return orNone(heap.slice(object, begin, len));
}

export fn two_int_text(vm: *Vm, input: u64, base: u8) u64 {
    const heap = &vm.heap;
    if (heap.tag(v(input)) != .int or base < 2 or base > 36) return 0;
    var buf: value.integer.Buffer = undefined;
    const number = heap.intView(v(input), &buf);
    const text = number.toStringAlloc(heap.gpa, base, .lower) catch return 0;
    defer heap.gpa.free(text);
    return orNone(heap.strUtf8(text));
}

const Numeric = enum(c_int) { add, sub, mul, and_bits, or_bits, xor_bits, shl, shr, count, to_float };

fn numeric(vm: *Vm, op: Numeric, a: Value, b: Value, shift: usize) !?Value {
    const heap = &vm.heap;
    if (heap.tag(a) == .float and b.bits != 0 and heap.tag(b) == .float) {
        const x = heap.floatValue(a);
        const y = heap.floatValue(b);
        return switch (op) {
            .add => try heap.float(value.fl.add(.f64, x, y)),
            .sub => try heap.float(x - y),
            .mul => try heap.float(value.fl.mul(.f64, x, y)),
            else => null,
        };
    }
    if (heap.tag(a) != .int) return null;
    switch (op) {
        .shl, .shr => return try value.integer.shift(heap, if (op == .shl) .left else .right, a, shift),
        .count, .to_float => {
            var buf: value.integer.Buffer = undefined;
            const number = heap.intView(a, &buf);
            if (op == .count) {
                if (!number.positive) return null;
                var count: i64 = 0;
                for (number.limbs) |limb| count += @popCount(limb);
                return try heap.int(count);
            }
            const Int = std.math.big.int.Managed;
            var numerator = try Int.init(heap.gpa);
            defer numerator.deinit();
            try numerator.copy(number);
            var denominator = try Int.initSet(heap.gpa, 1);
            defer denominator.deinit();
            return try heap.float(try value.fl.round(heap.gpa, .f64, numerator, denominator));
        },
        else => {
            if (b.bits == 0 or heap.tag(b) != .int) return null;
            return switch (op) {
                .add => try value.integer.calculate(heap, .add, a, b),
                .sub => try value.integer.calculate(heap, .sub, a, b),
                .mul => try value.integer.calculate(heap, .mul, a, b),
                .and_bits => try value.integer.bitwise(heap, .and_bits, a, b),
                .or_bits => try value.integer.bitwise(heap, .or_bits, a, b),
                .xor_bits => try value.integer.bitwise(heap, .xor_bits, a, b),
                else => unreachable,
            };
        },
    }
}

export fn two_numeric(vm: *Vm, op: Numeric, a: u64, b: u64, shift: usize, result: *u64) c_int {
    const answer = numeric(vm, op, v(a), v(b), shift) catch return -1;
    result.* = (answer orelse return 0).bits;
    return 1;
}

export fn two_float_parse(vm: *Vm, bytes: [*]const u8, len: usize, result: *f64) c_int {
    const parsed = value.fl.ofLiteral(vm.heap.gpa, .f64, bytes[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return -1,
        else => return 0,
    };
    result.* = parsed orelse return 0;
    return 1;
}
