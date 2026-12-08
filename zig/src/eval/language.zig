//! Compile string and list descriptions to the value layer's regular
//! expressions. Small finite languages are returned as listed sets.
const std = @import("std");
const value = @import("../value.zig");
const syntax = @import("../syntax.zig");
const c = @import("common.zig");
const build = @import("build.zig");
const Value = value.Value;
const Pattern = syntax.Pattern;
const Rx = value.Rx;
const Heap = value.Heap;

const Description = struct { kind: ?value.LanguageKind = null, rx: Rx };

fn oom(err: value.Error) c.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

pub fn language(ctx: *c.Context, p: *const Pattern, env: c.Env) c.Error!?Value {
    const heap = ctx.heap();
    const desc = try compilePattern(ctx, p, env) orelse return null;
    defer heap.release(desc.rx.value);
    const kind = desc.kind orelse return ctx.fail("unsupported: ^(…) must show whether it describes strings or lists: begin it with \"\" . or [] .", .{});
    if (try finite(ctx, desc.rx, kind)) |words| {
        defer heap.gpa.free(words);
        return heap.set(words) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    return heap.language(kind, value.sets.retainRx(heap, desc.rx), &.{}, null) catch |err| return oom(err);
}

fn agree(ctx: *c.Context, left: ?value.LanguageKind, right: ?value.LanguageKind) c.Error!?value.LanguageKind {
    if (left == null) return right;
    if (right == null or left == right) return left;
    return ctx.fail("unsupported: ^(…) mixes strings and lists", .{});
}

fn atom(heap: *Heap, object: Value) c.Error!Rx {
    const set = heap.set(&.{heap.retain(object)}) catch |err| return oom(err);
    return heap.regex(.{ .atom = set }) catch |err| return oom(err);
}

fn eps(heap: *Heap) c.Error!Rx {
    return heap.regex(.eps) catch |err| return oom(err);
}

fn append(heap: *Heap, left: *Rx, right: Rx) c.Error!void {
    const joined = value.sets.cat(heap, value.sets.retainRx(heap, left.*), right) catch |err| return oom(err);
    heap.release(left.value);
    left.* = joined;
}

fn literal(ctx: *c.Context, object: Value) c.Error!Description {
    const heap = ctx.heap();
    var rx = try eps(heap);
    errdefer heap.release(rx.value);
    switch (heap.tag(object)) {
        .str => {
            for (heap.strItems(object)) |cp| try append(heap, &rx, try atom(heap, .small(cp)));
            return .{ .kind = .str, .rx = rx };
        },
        .list => {
            for (heap.listItems(object)) |item| try append(heap, &rx, try atom(heap, item));
            return .{ .kind = .list, .rx = rx };
        },
        else => {
            const formatted = value.toOwned(heap, object) catch return error.OutOfMemory;
            defer heap.gpa.free(formatted);
            return ctx.fail("unsupported: ^(…) describes strings or lists, so it cannot contain {s}", .{formatted});
        },
    }
}

fn fromSet(ctx: *c.Context, set: Value) c.Error!Description {
    const heap = ctx.heap();
    if (heap.tag(set) != .set) return ctx.fail("unsupported: in(…) needs a set", .{});
    var kind: ?value.LanguageKind = null;
    const rx = switch (set.header().kind) {
        .chars => blk: {
            kind = .str;
            break :blk heap.regex(.{ .atom = heap.retain(set) }) catch |err| return oom(err);
        },
        .set => blk: {
            const items = heap.arrayItems(set);
            var all_chars = items.len != 0;
            for (items) |item| if (value.sets.codeOf(heap, item) == null) {
                all_chars = false;
                break;
            };
            if (all_chars) {
                const codes = try heap.gpa.alloc(Value, items.len);
                defer heap.gpa.free(codes);
                for (codes, items) |*code, item| code.* = .small(value.sets.codeOf(heap, item).?);
                const alphabet = heap.set(codes) catch |err| return oom(err);
                kind = .str;
                break :blk heap.regex(.{ .atom = alphabet }) catch |err| return oom(err);
            }
            var acc = heap.regex(.none) catch |err| return oom(err);
            errdefer heap.release(acc.value);
            for (items) |item| {
                const word = try literal(ctx, item);
                defer heap.release(word.rx.value);
                kind = try agree(ctx, kind, word.kind);
                const next = value.sets.alt(heap, value.sets.retainRx(heap, acc), value.sets.retainRx(heap, word.rx)) catch |err| return oom(err);
                heap.release(acc.value);
                acc = next;
            }
            break :blk acc;
        },
        .language => blk: {
            const l = heap.languageView(set);
            if (l.excluded.len != 0) return ctx.fail("unsupported: in(…) inside ^(…) cannot use a set with members removed", .{});
            kind = l.kind;
            break :blk value.sets.retainRx(heap, l.rx);
        },
        .range => return ctx.fail("unsupported: in(…) inside ^(…) needs a set of strings or lists (char(in(^u21)) for characters)", .{}),
        else => return ctx.fail("unsupported: in(…) needs a set", .{}),
    };
    return .{ .kind = kind, .rx = heap.regex(.{ .in = .{ .set = heap.retain(set), .rx = rx } }) catch |err| return oom(err) };
}

fn compilePattern(ctx: *c.Context, p: *const Pattern, env: c.Env) c.Error!?Description {
    const heap = ctx.heap();
    switch (p.*) {
        .nil => return .{ .kind = .list, .rx = try eps(heap) },
        .char, .list_item => |q| {
            const kind: value.LanguageKind = if (p.* == .char) .str else .list;
            if (q.* == .in) {
                const set = try build.build(ctx, q.in, env) orelse return null;
                if (heap.tag(set) != .set) {
                    heap.release(set);
                    return null;
                }
                return .{ .kind = kind, .rx = heap.regex(.{ .atom = set }) catch |err| return oom(err) };
            }
            const item = try build.build(ctx, q, env) orelse return null;
            defer heap.release(item);
            return .{ .kind = kind, .rx = try atom(heap, item) };
        },
        .in => |q| {
            const set = try build.build(ctx, q, env) orelse return null;
            defer heap.release(set);
            return try fromSet(ctx, set);
        },
        .operation => |op| if (op.op == .cat) {
            var desc: Description = .{ .rx = try eps(heap) };
            var moved = false;
            defer if (!moved) heap.release(desc.rx.value);
            for (op.items) |piece| {
                const right = try compilePattern(ctx, piece, env) orelse return null;
                defer heap.release(right.rx.value);
                desc.kind = try agree(ctx, desc.kind, right.kind);
                try append(heap, &desc.rx, value.sets.retainRx(heap, right.rx));
            }
            moved = true;
            return desc;
        },
        .repeat => |r| {
            const desc = try compilePattern(ctx, r.pattern, env) orelse return null;
            defer heap.release(desc.rx.value);
            const lo = try build.build(ctx, r.lo, env) orelse return null;
            defer heap.release(lo);
            const hi = try build.build(ctx, r.hi, env) orelse return null;
            defer heap.release(hi);
            if (heap.tag(lo) != .int or heap.tag(hi) != .int) return null;
            if (value.compare(heap, lo, .small(0)) == .lt or value.compare(heap, lo, hi) == .gt)
                return .{ .kind = desc.kind, .rx = heap.regex(.none) catch |err| return oom(err) };
            return .{ .kind = desc.kind, .rx = value.sets.rep(heap, value.sets.retainRx(heap, desc.rx), heap.retain(lo), heap.retain(hi)) catch |err| return oom(err) };
        },
        else => {},
    }
    const o = try build.build(ctx, p, env) orelse return null;
    defer heap.release(o);
    if (heap.tag(o) == .set) return try fromSet(ctx, o);
    return try literal(ctx, o);
}

const limit = 4096;

fn singleton(heap: *Heap, v: Value) c.Error![]Value {
    const items = heap.gpa.alloc(Value, 1) catch |err| {
        heap.release(v);
        return err;
    };
    items[0] = v;
    return items;
}

fn drop(heap: *Heap, words: []const Value) void {
    heap.releaseAll(words);
    heap.gpa.free(words);
}

fn emptyWord(heap: *Heap, kind: value.LanguageKind) c.Error!Value {
    return if (kind == .list) heap.list(&.{}) else (try build.string(heap, &.{})).?;
}

fn product(ctx: *c.Context, a: []const Value, b: []const Value) c.Error!?[]Value {
    if (a.len * b.len > limit) return null;
    const heap = ctx.heap();
    const out = try heap.gpa.alloc(Value, a.len * b.len);
    var n: usize = 0;
    errdefer {
        heap.releaseAll(out[0..n]);
        heap.gpa.free(out);
    }
    for (a) |left| for (b) |right| {
        out[n] = (try build.combine(ctx, .cat, &.{ left, right }, null, .f64)).?;
        n += 1;
    };
    return out;
}

fn finite(ctx: *c.Context, rx: Rx, kind: value.LanguageKind) c.Error!?[]Value {
    const heap = ctx.heap();
    switch (rx.data().node) {
        .none => return try heap.gpa.alloc(Value, 0),
        .eps => return try singleton(heap, try emptyWord(heap, kind)),
        .in => |r| return finite(ctx, r.rx, kind),
        .atom => |set| {
            if (!c.isListed(set)) return null;
            var words: std.ArrayList(Value) = .empty;
            defer words.deinit(heap.gpa);
            errdefer heap.releaseAll(words.items);
            for (heap.arrayItems(set)) |item| {
                const word = if (kind == .list) try heap.list(&.{heap.retain(item)}) else blk: {
                    const cp = std.math.cast(u21, c.asInt(heap, item) orelse continue) orelse continue;
                    break :blk try build.string(heap, &.{cp}) orelse continue;
                };
                words.append(heap.gpa, word) catch |err| {
                    heap.release(word);
                    return err;
                };
            }
            return try words.toOwnedSlice(heap.gpa);
        },
        .cat, .alt => |rs| {
            const a = try finite(ctx, rs[0], kind) orelse return null;
            defer drop(heap, a);
            const b = try finite(ctx, rs[1], kind) orelse return null;
            defer drop(heap, b);
            if (rx.data().node == .cat) return product(ctx, a, b);
            if (a.len + b.len > limit) return null;
            const result = try heap.gpa.alloc(Value, a.len + b.len);
            for (a, result[0..a.len]) |v, *slot| slot.* = heap.retain(v);
            for (b, result[a.len..]) |v, *slot| slot.* = heap.retain(v);
            return result;
        },
        .rep => |r| {
            const items = try finite(ctx, r.rx, kind) orelse return null;
            defer drop(heap, items);
            if (items.len == 0) return if (c.asInt(heap, r.lo) == 0) try singleton(heap, try emptyWord(heap, kind)) else try heap.gpa.alloc(Value, 0);
            const hi = c.asInt(heap, r.hi) orelse return null;
            if (hi > 64) return null;
            const lo = c.asInt(heap, r.lo).?;
            var current = try singleton(heap, try emptyWord(heap, kind));
            defer drop(heap, current);
            var out: std.ArrayList(Value) = .empty;
            defer out.deinit(heap.gpa);
            defer heap.releaseAll(out.items);
            for (0..@as(usize, @intCast(hi + 1))) |n| {
                if (n >= lo) {
                    if (out.items.len + current.len > limit) return null;
                    try out.ensureUnusedCapacity(heap.gpa, current.len);
                    for (current) |v| out.appendAssumeCapacity(heap.retain(v));
                }
                if (n == hi) break;
                const next = try product(ctx, current, items) orelse return null;
                drop(heap, current);
                current = next;
            }
            return try out.toOwnedSlice(heap.gpa);
        },
    }
}
