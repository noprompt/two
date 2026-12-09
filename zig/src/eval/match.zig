//! Solve pattern equations, preserving every successful derivation (§4).
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const build = @import("build.zig");
const pack = @import("pack.zig");
const c = @import("common.zig");
const Pattern = syntax.Pattern;
const Value = value.Value;
const Env = c.Env;
const seed = @import("../seed.zig");
const Key = seed.Key;
const enumerate = @import("enumerate.zig");
const Format = value.fl.Format;

const Equation = struct {
    pattern: *const Pattern,
    object: Value,
    next: ?*const Equation,
    repetition: ?Repeat = null,
    projected: ?*const Projection = null,
    float_retry: ?Format = null,
    set_retry: ?struct { state: SetPick, candidate: Value } = null,
};

const SetPick = struct {
    singles: []const *const Pattern,
    rests: []const *const Pattern,
    original: Value,
    covered: []const Value = &.{},
    disjoint: bool,
    index: i64 = 0,
    key: ?Key = null,
};

const Repeat = struct { count: usize, offset: usize, lo: ?i128, hi: ?i128 };

pub const Matches = struct {
    items: std.ArrayList(Env) = .empty,

    pub fn deinit(m: *Matches, heap: *value.Heap) void {
        for (m.items.items) |env| c.release(heap, env);
        m.items.deinit(heap.gpa);
    }
};

pub fn match(ctx: *c.Context, p: *const Pattern, object: Value, env: Env) c.Error!Matches {
    var matches: Matches = .{};
    errdefer matches.deinit(ctx.heap());
    const solver: Solver = .{ .ctx = ctx, .matches = &matches };
    solver.solve(&.{ .pattern = p, .object = object, .next = null }, env, null) catch |err| switch (err) {
        error.SearchBudget => unreachable,
        else => |e| return e,
    };
    return matches;
}

pub const SmallSum = union(enum) {
    unsupported,
    failure,
    success,
    binding: struct { pattern: *const Pattern, object: Value },
};

pub fn smallSumResult(heap: *value.Heap, operands: []const *const Pattern, target: i64, env: Env) SmallSum {
    var difference: i128 = target;
    var unknown: ?*const Pattern = null;
    for (operands) |p| {
        const operand = if (p.* == .int_width) p.int_width.pattern else p;
        const known = switch (operand.*) {
            .number => operand.number,
            .variable => c.lookup(env, operand.variable),
            else => return .unsupported,
        };
        if (known) |v| {
            if (!v.isSmall()) return .unsupported;
            if (p.* == .int_width and !c.fits(heap, v, p.int_width.width)) return .unsupported;
            difference -= v.smallValue();
        } else {
            if (unknown != null) return .unsupported;
            unknown = p;
        }
    }
    const p = unknown orelse return if (difference == 0) .success else .failure;
    if (p.* == .variable and difference < 0) return .failure;
    if (difference < Value.small_min or difference > Value.small_max) return .unsupported;
    return .{ .binding = .{ .pattern = p, .object = .small(@intCast(difference)) } };
}

// Keep the reference's shuffle for small matches. Charge candidate slots
// as well as answers so a mostly rejected search cannot block the stream.
pub fn smallMatch(ctx: *c.Context, p: *const Pattern, object: Value, env: Env, key: Key) c.Error!?Matches {
    var matches: Matches = .{};
    var budget: usize = 2000;
    const solver: Solver = .{ .ctx = ctx, .matches = &matches, .budget = &budget, .key = key };
    solver.solve(&.{ .pattern = p, .object = object, .next = null }, env, null) catch |err| {
        matches.deinit(ctx.heap());
        return switch (err) {
            error.SearchBudget => null,
            else => |e| e,
        };
    };
    return matches;
}

// A suspended branch stores only its choice indices. Replaying the prefix
// reconstructs the equations and their borrowed temporaries without retaining
// an arena or a stack frame across pulls.
const Branch = struct {
    path: []const u128,
    diagonal: u128,

    fn order(_: void, a: Branch, b: Branch) std.math.Order {
        const by_diagonal = std.math.order(a.diagonal, b.diagonal);
        if (by_diagonal != .eq) return by_diagonal;
        return std.mem.order(u128, a.path, b.path);
    }
};

pub const Search = struct {
    pattern: *const Pattern,
    key: Key,
    waiting: std.PriorityQueue(Branch, void, Branch.order) = .empty,
    started: bool = false,

    pub fn deinit(search: *Search, heap: *value.Heap) void {
        while (search.waiting.pop()) |branch| heap.gpa.free(branch.path);
        search.waiting.deinit(heap.gpa);
    }

    pub const Step = union(enum) { exhausted, rejected, answer: Env };

    pub fn next(search: *Search, ctx: *c.Context, object: Value, env: Env) c.Error!Step {
        const heap = ctx.heap();
        const branch = if (!search.started)
            Branch{ .path = &.{}, .diagonal = 0 }
        else
            search.waiting.pop() orelse return .exhausted;
        search.started = true;
        defer heap.gpa.free(branch.path);
        var cursor: Cursor = .{ .search = search, .branch = branch };
        defer cursor.path.deinit(heap.gpa);
        errdefer if (cursor.output == .answer) c.release(heap, cursor.output.answer);
        const solver: Solver = .{ .ctx = ctx, .cursor = &cursor, .key = search.key };
        solver.solve(&.{ .pattern = search.pattern, .object = object, .next = null }, env, null) catch |err| switch (err) {
            error.SearchBudget => unreachable,
            else => |e| return e,
        };
        return cursor.output;
    }
};

const Cursor = struct {
    search: *Search,
    branch: Branch,
    path: std.ArrayList(u128) = .empty,
    diagonal: u128 = 0,
    output: Search.Step = .rejected,

    fn choose(cursor: *Cursor, heap: *value.Heap, count: u128, weight: u128) c.Error!u128 {
        const depth = cursor.path.items.len;
        const index = if (depth < cursor.branch.path.len) cursor.branch.path[depth] else 0;
        cursor.diagonal +|= index *| weight;
        try cursor.path.append(heap.gpa, index);
        if (depth + 1 >= cursor.branch.path.len and index + 1 < count) {
            const sibling = try heap.gpa.dupe(u128, cursor.path.items);
            errdefer heap.gpa.free(sibling);
            sibling[depth] += 1;
            try cursor.search.waiting.push(heap.gpa, .{ .path = sibling, .diagonal = cursor.diagonal +| weight });
        }
        return index;
    }
    fn chooseValue(cursor: *Cursor, heap: *value.Heap, count: Value, weight: u128) c.Error!Value {
        var buf: value.integer.Buffer = undefined;
        const n = heap.intView(count, &buf);
        if (n.toInt(u127)) |small| {
            if (small <= 1) return .small(0);
            return c.integer(heap, @intCast(try cursor.choose(heap, small, weight)));
        } else |_| {}
        // Split into a low digit and a high digit. A final partial block
        // chooses only from the ranks that exist in it.
        const radix = try c.integer(heap, 1 << 64);
        defer heap.release(radix);
        const q, const r = value.integer.divide(heap, .euclidean, count, radix) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        defer heap.releaseAll(&.{ q, r });
        const partial = !value.equal(heap, r, .small(0));
        const blocks = if (partial) try value.integer.calculate(heap, .add, q, .small(1)) else heap.retain(q);
        defer heap.release(blocks);
        const block = try cursor.chooseValue(heap, blocks, weight *| (1 << 64));
        defer heap.release(block);
        const digit = try cursor.chooseValue(heap, if (partial and value.equal(heap, block, q)) r else radix, weight);
        defer heap.release(digit);
        const start = try value.integer.calculate(heap, .mul, block, radix);
        defer heap.release(start);
        return value.integer.calculate(heap, .add, start, digit);
    }
};

const Projection = struct {
    arena: std.mem.Allocator,
    prefix: []const u8,
    length: usize,
    env: Env,
    bound: usize = 0,
    names: std.StringArrayHashMapUnmanaged([][]const u8) = .empty,

    fn node(self: *Projection, p: Pattern) c.Error!*const Pattern {
        const out = try self.arena.create(Pattern);
        out.* = p;
        return out;
    }
};

const SolveError = c.Error || error{SearchBudget};

const Solver = struct {
    ctx: *c.Context,
    matches: ?*Matches = null,
    cursor: ?*Cursor = null,
    budget: ?*usize = null,
    key: ?Key = null,

    const Span = struct { lo: i128, hi: i128 };

    fn span(self: Solver, lo: i128, hi: i128) SolveError!Span {
        if (lo >= hi) return .{ .lo = lo, .hi = hi };
        if (self.cursor) |cursor| {
            const count: u128 = @intCast(@as(i256, hi) - lo + 1);
            const index = try cursor.choose(self.ctx.heap(), count, 1);
            const selected: i128 = @intCast(@as(i256, lo) + index);
            return .{ .lo = selected, .hi = selected };
        }
        if (self.budget) |budget| {
            const count = @as(i256, hi) - lo + 1;
            if (count > budget.*) return error.SearchBudget;
            budget.* -= @intCast(count);
        }
        return .{ .lo = lo, .hi = hi };
    }

    fn solve(self: Solver, equations: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const eq = equations orelse {
            var checks = pending;
            while (checks) |test_eq| : (checks = test_eq.next) {
                const set = try build.build(self.ctx, test_eq.pattern, env) orelse
                    return self.ctx.fail("error: in(…) was used before its set was known: bind it earlier in the program or the pattern", .{});
                defer heap.release(set);
                if (!try self.member(set, test_eq.object)) return;
            }
            if (self.cursor) |cursor| {
                std.debug.assert(cursor.output == .rejected);
                cursor.output = .{ .answer = c.retain(env) };
            } else {
                try self.matches.?.items.append(heap.gpa, env);
                _ = c.retain(env);
            }
            return;
        };
        if (eq.set_retry) |pick| return self.acceptPick(pick.state, eq.object, pick.candidate, eq.next, env, pending);
        const p = eq.pattern;
        const w = eq.object;
        const tag = heap.tag(w);
        if (eq.projected) |plan| return self.finishVector(plan, eq.next, env, pending);
        if (eq.float_retry) |fmt| return self.splitFloat(p.operation, fmt, heap.floatValue(w), eq.next, env, pending);
        if (eq.repetition) |r| return self.repeatSequence(p, w, r, eq.next, env, pending);
        switch (p.*) {
            .variable => |name| {
                if (c.lookup(env, name)) |bound| {
                    if (value.equal(heap, w, bound)) try self.solve(eq.next, env, pending);
                } else {
                    const extended = try c.bind(heap, env, name, w);
                    defer c.release(heap, extended);
                    try self.solve(eq.next, extended, pending);
                }
            },
            .number, .bytes => |v| {
                if (value.equal(heap, w, v)) try self.solve(eq.next, env, pending);
            },
            .list_item => |q| {
                if (tag == .list and heap.listItems(w).len == 1)
                    try self.solve(&.{ .pattern = q, .object = heap.listItems(w)[0], .next = eq.next }, env, pending);
            },
            .empty => {
                if (tag == .set and try self.isEmpty(w)) try self.solve(eq.next, env, pending);
            },
            .set_item => |q| {
                if (c.isListed(w) and heap.arrayItems(w).len == 1)
                    try self.solve(&.{ .pattern = q, .object = heap.arrayItems(w)[0], .next = eq.next }, env, pending)
                else if (tag == .set and w.header().kind == .floats) {
                    const f = heap.floatView(w);
                    if (value.sets.floatSize(f.format, f.excluded.len) == 1) {
                        const item = try value.sets.floatUnrank(heap, f, 0);
                        defer heap.release(item);
                        try self.solve(&.{ .pattern = q, .object = item, .next = eq.next }, env, pending);
                    }
                }
            },
            .char, .byte => |q| {
                const n = if (p.* == .char) value.sets.codeOf(heap, w) orelse return else blk: {
                    if (tag != .bytes or heap.bytesItems(w).len != 1) return;
                    break :blk heap.bytesItems(w)[0];
                };
                try self.solve(&.{ .pattern = q, .object = .small(n), .next = eq.next }, env, pending);
            },
            .entry => |qs| {
                if (tag == .entry) try self.solve(&.{
                    .pattern = qs[0],
                    .object = heap.entryKey(w),
                    .next = &.{ .pattern = qs[1], .object = heap.entryVal(w), .next = eq.next },
                }, env, pending);
            },
            .vector => |qs| {
                if (tag != .vec or qs.len != heap.arrayItems(w).len) return;
                try self.parts(qs, heap.arrayItems(w), eq.next, env, pending);
            },
            .sized => |qs| {
                const n = c.size(heap, w) orelse return;
                const length = try c.integer(heap, n);
                defer heap.release(length);
                try self.solve(&.{
                    .pattern = qs[0],
                    .object = length,
                    .next = &.{ .pattern = qs[1], .object = w, .next = eq.next },
                }, env, pending);
            },
            .pack => |encoding| {
                if (tag != .bytes) return;
                const decoded = try pack.decode(heap, encoding.name, heap.bytesItems(w)) orelse return;
                defer heap.release(decoded);
                try self.solve(&.{ .pattern = encoding.pattern, .object = decoded, .next = eq.next }, env, pending);
            },
            .in => |q| {
                if (try build.build(self.ctx, q, env)) |set| {
                    defer heap.release(set);
                    if (try self.member(set, w)) try self.solve(eq.next, env, pending);
                } else try self.solve(eq.next, env, &.{ .pattern = q, .object = w, .next = pending });
            },
            .int_width => |width| {
                if (c.fits(heap, w, width.width))
                    try self.solve(&.{ .pattern = width.pattern, .object = w, .next = eq.next }, env, pending);
            },
            .float_width => |width| {
                const fmt = Format.find(width.format).?;
                if (!build.floatFits(heap, fmt, w)) return;
                if (try build.construct(self.ctx, p, env, null, fmt)) |v| {
                    defer heap.release(v);
                    if (value.equal(heap, v, w)) try self.solve(eq.next, env, pending);
                } else if (width.pattern.* == .operation) {
                    const op = width.pattern.operation;
                    if (op.op == .add or op.op == .cat or op.op == .mul) {
                        if (tag == .float) try self.splitFloat(op, fmt, heap.floatValue(w), eq.next, env, pending);
                        if (tag == .vec) try self.splitVector(width.pattern, w, width.format, eq.next, env, pending);
                    } else try self.solve(&.{ .pattern = width.pattern, .object = w, .next = eq.next }, env, pending);
                } else try self.solve(&.{ .pattern = width.pattern, .object = w, .next = eq.next }, env, pending);
            },
            .repeat => |r| {
                if (tag == .set and !c.isListed(w))
                    return self.ctx.fail("unsupported: many(…) against a large set would look at every element", .{});
                if (tag == .set and r.pattern.* != .set_item)
                    return self.ctx.fail("unsupported: many(…) on a set takes one element at a time: write many({{p}})", .{});
                const lower = try self.countBound(r.lo, env);
                const upper = try self.countBound(r.hi, env);
                if (lower == .bad or upper == .bad) return;
                const lo = if (lower == .known) lower.known else null;
                const hi = if (upper == .known) upper.known else null;
                if (c.size(heap, w) != null) {
                    if (lo != null and hi != null and tag != .bytes) {
                        const set = @import("language.zig").language(self.ctx, p, env) catch |err| switch (err) {
                            error.Runtime => blk: {
                                heap.gpa.free(self.ctx.message.?);
                                self.ctx.message = null;
                                break :blk null;
                            },
                            else => return err,
                        };
                        if (set) |v| {
                            defer heap.release(v);
                            if (try self.member(v, w)) try self.solve(eq.next, env, pending);
                            return;
                        }
                    }
                    return self.repeatSequence(p, w, .{ .count = 0, .offset = 0, .lo = lo, .hi = hi }, eq.next, env, pending);
                }
                if (tag != .set) return;
                const items = heap.arrayItems(w);
                if (items.len < (lo orelse 0) or items.len > (hi orelse std.math.maxInt(u64))) return;
                const count = try c.integer(heap, items.len);
                defer heap.release(count);
                const upper_eq: Equation = .{ .pattern = r.hi, .object = count, .next = eq.next };
                const lower_eq: Equation = .{ .pattern = r.lo, .object = count, .next = if (hi == null) &upper_eq else eq.next };
                const tail = if (lo == null) &lower_eq else if (hi == null) &upper_eq else eq.next;
                const ps = try heap.gpa.alloc(*const Pattern, items.len);
                defer heap.gpa.free(ps);
                @memset(ps, r.pattern.set_item);
                try self.parts(ps, items, tail, env, pending);
            },
            .operation => |op| {
                if (op.op == .cat or op.op == .disj) {
                    if (c.size(heap, w) != null) return self.splitSequence(op.items, w, 0, eq.next, env, pending);
                    if (tag == .set) return self.matchSet(op.items, w, op.op == .disj, eq.next, env, pending);
                }
                if (tag == .int) return self.splitNumber(op.op, op.items, w, eq.next, env, pending);
                if (op.op == .add or op.op == .cat or op.op == .mul) {
                    if (tag == .float) return self.splitFloat(op, .f64, heap.floatValue(w), eq.next, env, pending);
                    if (tag == .vec) return self.splitVector(p, w, null, eq.next, env, pending);
                }
                if (tag == .float and (op.op == .max or op.op == .min)) {
                    const v = try build.build(self.ctx, p, env) orelse
                        return self.ctx.fail("unsupported: matching max( or min( of floats with an unknown operand is not supported yet", .{});
                    defer heap.release(v);
                    if (value.equal(heap, v, w)) try self.solve(eq.next, env, pending);
                    return;
                }
                try self.constant(eq, env, pending);
            },
            else => try self.constant(eq, env, pending),
        }
    }

    const Count = union(enum) { known: i128, free, bad };

    fn countBound(self: Solver, p: *const Pattern, env: Env) SolveError!Count {
        const heap = self.ctx.heap();
        const v = try build.build(self.ctx, p, env) orelse return .free;
        defer heap.release(v);
        return if (c.asInt(heap, v)) |n| .{ .known = n } else .bad;
    }

    fn repeatSequence(self: Solver, p: *const Pattern, w: Value, r: Repeat, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const len = c.size(heap, w).?;
        if (r.offset == len) {
            if (r.count < (r.lo orelse 0) or r.count > (r.hi orelse std.math.maxInt(u64))) return;
            const count = try c.integer(heap, r.count);
            defer heap.release(count);
            const upper: Equation = .{ .pattern = p.repeat.hi, .object = count, .next = next };
            const lower: Equation = .{ .pattern = p.repeat.lo, .object = count, .next = if (r.hi == null) &upper else next };
            return self.solve(if (r.lo == null) &lower else if (r.hi == null) &upper else next, env, pending);
        }
        if (r.count >= (r.hi orelse std.math.maxInt(u64))) return;
        const fixed = try self.fixedLength(p.repeat.pattern, env);
        const lo = @max(1, fixed orelse 1);
        const hi = @min(len - r.offset, fixed orelse len);
        if (lo > hi) return;
        const choices = try self.span(lo, hi);
        var n: usize = @intCast(choices.lo);
        while (n <= choices.hi) : (n += 1) {
            const piece = try heap.slice(w, r.offset, n);
            defer heap.release(piece);
            try self.solve(&.{
                .pattern = p.repeat.pattern,
                .object = piece,
                .next = &.{
                    .pattern = p,
                    .object = w,
                    .next = next,
                    .repetition = .{ .count = r.count + 1, .offset = r.offset + n, .lo = r.lo, .hi = r.hi },
                },
            }, env, pending);
        }
    }

    const Filter = struct {
        shape: enum { entry, list, str },
        key: Value,

        fn compare(f: Filter, heap: *value.Heap, object: Value) std.math.Order {
            const tag: value.Tag = switch (f.shape) {
                .entry => .entry,
                .list => .list,
                .str => .str,
            };
            const actual = heap.tag(object);
            if (actual != tag) return std.math.order(@backingInt(actual), @backingInt(tag));
            return switch (f.shape) {
                .entry => value.compare(heap, heap.entryKey(object), f.key),
                .list => if (heap.listItems(object).len == 0) .lt else value.compare(heap, heap.listItems(object)[0], f.key),
                .str => blk: {
                    const pattern = heap.strItems(f.key);
                    const text = heap.strItems(object);
                    const length = @min(pattern.len, text.len);
                    for (text[0..length], pattern[0..length]) |a, b| {
                        if (a != b) break :blk std.math.order(a, b);
                    }
                    break :blk if (text.len < pattern.len) .lt else .eq;
                },
            };
        }
    };

    fn candidateFilter(self: Solver, item: *const Pattern, env: Env) SolveError!?Filter {
        if (item.* == .entry) {
            const key = try build.build(self.ctx, item.entry[0], env) orelse return null;
            return .{ .shape = .entry, .key = key };
        }
        const head = if (item.* == .operation and (item.operation.op == .cat or item.operation.op == .disj)) item.operation.items[0] else item;
        if (head.* == .list_item) {
            const key = try build.build(self.ctx, head.list_item, env) orelse return null;
            return .{ .shape = .list, .key = key };
        }
        if (head.* == .string) {
            const key = try build.build(self.ctx, head, env) orelse return null;
            return .{ .shape = .str, .key = key };
        }
        return null;
    }

    fn candidateRange(heap: *value.Heap, items: []const Value, filter: Filter) []const Value {
        var bound: [2]usize = undefined;
        for (&bound, 0..) |*position, edge| {
            var lo: usize = 0;
            var hi = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const order = filter.compare(heap, items[mid]);
                if (order == .lt or (edge == 1 and order == .eq)) lo = mid + 1 else hi = mid;
            }
            position.* = lo;
        }
        return items[bound[0]..bound[1]];
    }

    // Pick singleton operands before partitioning. Only the remaining
    // operands share elements of the input set.
    fn matchSet(self: Solver, ps: []const *const Pattern, set: Value, disjoint: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const patterns = try heap.gpa.alloc(*const Pattern, ps.len);
        defer heap.gpa.free(patterns);
        var singles: usize = 0;
        var rests = ps.len;
        for (ps) |p| switch (p.*) {
            .set_item => {
                patterns[singles] = p.set_item;
                singles += 1;
            },
            .empty => {},
            else => {
                rests -= 1;
                patterns[rests] = p;
            },
        };
        std.mem.reverse(*const Pattern, patterns[rests..]);
        if (rests == ps.len and set.header().kind == .floats) {
            const f = heap.floatView(set);
            if (value.sets.floatSize(f.format, f.excluded.len) > singles) return;
        }
        return self.pickSet(.{
            .singles = patterns[0..singles],
            .rests = patterns[rests..],
            .original = set,
            .disjoint = disjoint,
        }, set, next, env, pending);
    }

    fn pickSet(self: Solver, state: SetPick, remaining: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        if (state.singles.len == 0) {
            switch (state.rests.len) {
                0 => {
                    if (state.disjoint) {
                        if (try self.isEmpty(remaining)) try self.solve(next, env, pending);
                        return;
                    }
                    const count = try enumerate.cardinal(self.ctx, remaining);
                    defer heap.release(count);
                    const needed = try c.integer(heap, state.covered.len);
                    defer heap.release(needed);
                    if (value.equal(heap, count, needed)) try self.solve(next, env, pending);
                },
                1 => {
                    if (state.disjoint)
                        return self.solve(&.{ .pattern = state.rests[0], .object = remaining, .next = next }, env, pending);
                    var selected = try std.ArrayList(Value).initCapacity(heap.gpa, state.covered.len);
                    defer selected.deinit(heap.gpa);
                    return self.coveredSet(state.rests[0], state.covered, &selected, remaining, next, env, pending);
                },
                else => return self.splitSet(state.rests, if (state.disjoint) remaining else state.original, state.covered, state.disjoint, next, env, pending),
            }
            return;
        }
        const item = state.singles[0];
        const set = if (state.disjoint) remaining else state.original;
        // The oracle has no candidate source for a union, even for a ground pick.
        if (set.header().kind == .union_set) return;
        if (try build.build(self.ctx, item, env)) |known| {
            defer heap.release(known);
            self.ctx.examined += 1;
            if (try self.member(set, known)) try self.matchPick(state, remaining, known, next, env, pending);
            return;
        }
        if (c.isListed(set)) {
            const items = heap.arrayItems(set);
            const filter = try self.candidateFilter(item, env);
            defer if (filter) |f| heap.release(f.key);
            const range = if (self.ctx.use_index and filter != null) candidateRange(heap, items, filter.?) else items;
            const choices = try self.span(0, @as(i128, @intCast(range.len)) - 1);
            var i = choices.lo;
            while (i <= choices.hi) : (i += 1) {
                const candidate = range[@intCast(i)];
                self.ctx.examined += 1;
                if (filter) |f| if (f.compare(heap, candidate) != .eq) continue;
                try self.matchPick(state, remaining, candidate, next, env, pending);
            }
            return;
        }
        const count = try enumerate.cardinal(self.ctx, set);
        defer heap.release(count);
        if (value.equal(heap, count, .small(0))) return;
        if (self.budget) |budget| {
            const n = c.asInt(heap, count) orelse return error.SearchBudget;
            if (n > budget.*) return error.SearchBudget;
            budget.* -= @intCast(n);
        }
        const key = state.key orelse self.key orelse Key.ofSeed("0");
        const format = if (set.header().kind == .floats) heap.floatFormat(set) else null;
        var perm = if (format == .f8 or format == .f8e5m2) null else try seed.Permutation.init(heap, key.child(0, state.index), heap.retain(count));
        defer if (perm) |*p| p.deinit(heap);
        var index: Value = if (self.cursor) |cursor| try cursor.chooseValue(heap, count, 1) else .small(0);
        defer heap.release(index);
        while (value.compare(heap, index, count) == .lt) {
            const rank = if (perm) |*p| try p.at(heap, index) else heap.retain(index);
            defer heap.release(rank);
            const candidate = try enumerate.unrank(self.ctx, set, rank);
            defer heap.release(candidate);
            self.ctx.examined += 1;
            try self.matchPick(state, remaining, candidate, next, env, pending);
            if (self.cursor != null) break;
            const successor = try value.integer.calculate(heap, .add, index, .small(1));
            heap.release(index);
            index = successor;
        }
    }

    fn matchPick(self: Solver, state: SetPick, remaining: Value, candidate: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const pattern = state.singles[0];
        return self.solve(&.{
            .pattern = pattern,
            .object = candidate,
            .next = &.{
                .pattern = pattern,
                .object = remaining,
                .set_retry = .{ .state = state, .candidate = candidate },
                .next = next,
            },
        }, env, pending);
    }

    fn acceptPick(self: Solver, state: SetPick, remaining: Value, item: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        var successor = state;
        successor.singles = state.singles[1..];
        successor.index += 1;
        if (state.original.header().kind == .floats) {
            const fmt = heap.floatFormat(state.original);
            if (fmt != .f8 and fmt != .f8e5m2) {
                const key = state.key orelse self.key orelse Key.ofSeed("0");
                successor.key = key.child(1, @bitCast(heap.floatValue(item)));
            }
        }
        const fresh = state.disjoint or !self.memberCovered(state.covered, item);
        const remainder = if (fresh and (state.disjoint or state.rests.len == 1))
            try remove(self.ctx, remaining, item)
        else
            heap.retain(remaining);
        defer heap.release(remainder);
        const covered = if (!state.disjoint and fresh)
            try std.mem.concat(heap.gpa, Value, &.{ state.covered, &.{item} })
        else
            null;
        defer if (covered) |items| heap.gpa.free(items);
        if (covered) |items| successor.covered = items;
        return self.pickSet(successor, remainder, next, env, pending);
    }

    fn memberCovered(self: Solver, items: []const Value, item: Value) bool {
        for (items) |existing| if (value.equal(self.ctx.heap(), existing, item)) return true;
        return false;
    }

    fn coveredSet(self: Solver, p: *const Pattern, covered: []const Value, selected: *std.ArrayList(Value), remaining: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        if (covered.len == 0) {
            // Union the whole subset at once, as adding individual elements
            // can produce a different description of the remainder.
            for (selected.items) |item| _ = heap.retain(item);
            const extra = heap.set(selected.items) catch |err| return setError(err);
            const rest = value.sets.unionOf(heap, heap.retain(remaining), extra) catch |err| return setError(err);
            defer heap.release(rest);
            return self.solve(&.{ .pattern = p, .object = rest, .next = next }, env, pending);
        }
        const choices = try self.span(0, 1);
        var i = choices.lo;
        while (i <= choices.hi) : (i += 1) {
            if (i != 0) selected.appendAssumeCapacity(covered[0]);
            defer if (i != 0) {
                _ = selected.pop();
            };
            try self.coveredSet(p, covered[1..], selected, remaining, next, env, pending);
        }
    }

    fn pickOne(self: Solver, item: *const Pattern, rest: *const Pattern, candidate: Value, set: Value, disjoint: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const remaining = try remove(self.ctx, set, candidate);
        defer heap.release(remaining);
        const choices = try self.span(0, if (disjoint) 0 else 1);
        var i = choices.lo;
        while (i <= choices.hi) : (i += 1) try self.solve(&.{
            .pattern = item,
            .object = candidate,
            .next = &.{ .pattern = rest, .object = if (i == 0) remaining else set, .next = next },
        }, env, pending);
    }

    fn constant(self: Solver, eq: *const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const v = try build.build(self.ctx, eq.pattern, env) orelse return;
        defer heap.release(v);
        if (value.equal(heap, v, eq.object)) try self.solve(eq.next, env, pending);
    }

    fn isEmpty(self: Solver, set: Value) SolveError!bool {
        const heap = self.ctx.heap();
        if (set.header().kind == .language) return rxEmpty(heap, heap.languageView(set).rx);
        const count = try enumerate.cardinal(self.ctx, set);
        defer heap.release(count);
        return value.equal(heap, count, .small(0));
    }

    fn member(self: Solver, set: Value, w: Value) SolveError!bool {
        const heap = self.ctx.heap();
        if (heap.tag(set) != .set) return false;
        switch (set.header().kind) {
            .named => if (self.ctx.program.declaredSet(heap.namedName(set))) |p| {
                if (p.* == .operation) {
                    if (try build.build(self.ctx, p, null)) |built| {
                        defer heap.release(built);
                        if (heap.tag(built) == .set) return self.member(built, w);
                    }
                }
                const inner = if (p.* == .language) p.language else p;
                var search: Search = .{ .pattern = inner, .key = Key.ofSeed("two: membership") };
                defer search.deinit(heap);
                while (true) switch (try search.next(self.ctx, w, null)) {
                    .exhausted => return false,
                    .rejected => {},
                    .answer => |bound| {
                        c.release(heap, bound);
                        return true;
                    },
                };
            },
            .union_set => {
                for (heap.arrayItems(set)) |part| if (try self.member(part, w)) return true;
                return false;
            },
            .language => {
                const lang = heap.languageView(set);
                for (lang.excluded) |cut| if (value.equal(heap, cut, w)) return false;
                if (lang.kind == .list and heap.tag(w) != .list) return false;
                if (lang.kind == .str and heap.tag(w) != .str) return false;
                const points = if (lang.kind == .str) heap.strItems(w) else &.{};
                const symbols = try heap.gpa.alloc(Value, points.len);
                defer heap.gpa.free(symbols);
                for (points, symbols) |cp, *symbol| symbol.* = .small(cp);
                const input = if (lang.kind == .list) heap.listItems(w) else symbols;
                return self.rxMatches(lang.rx, input, lang.kind == .str);
            },
            else => {},
        }
        return value.sets.mem(heap, set, w) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
    }

    fn rxMatches(self: Solver, rx: value.Rx, input: []const Value, chars: bool) SolveError!bool {
        const heap = self.ctx.heap();
        switch (rx.data().node) {
            .none => return false,
            .eps => return input.len == 0,
            .atom => |set| {
                if (input.len != 1) return false;
                if (chars and set.header().kind == .chars) return value.sets.charMem(heap.charIntervals(set), @intCast(input[0].smallValue()));
                return self.member(set, input[0]);
            },
            .in => |inner| return self.rxMatches(inner.rx, input, chars),
            .cat => |rs| {
                for (0..input.len + 1) |split| {
                    if (try self.rxMatches(rs[0], input[0..split], chars) and try self.rxMatches(rs[1], input[split..], chars)) return true;
                }
                return false;
            },
            .alt => |rs| return try self.rxMatches(rs[0], input, chars) or try self.rxMatches(rs[1], input, chars),
            .rep => |r| {
                var lo = c.asInt(heap, r.lo) orelse return false;
                const hi = c.asInt(heap, r.hi) orelse std.math.maxInt(i128);
                if (try self.rxMatches(r.rx, &.{}, chars)) lo = 0;
                if (lo > input.len) return false;
                const result = try heap.gpa.alloc(bool, input.len + 1);
                defer heap.gpa.free(result);
                const scratch = try heap.gpa.alloc(bool, input.len + 1);
                defer heap.gpa.free(scratch);
                @memset(result, false);
                result[0] = true;
                var count: usize = 0;
                while (true) : (count += 1) {
                    if (count >= lo and result[input.len]) return true;
                    if (count >= hi or count == input.len) return false;
                    @memset(scratch, false);
                    for (result[0..input.len], 0..) |reachable, start| {
                        if (!reachable) continue;
                        for (start + 1..input.len + 1) |end| {
                            if (!scratch[end] and try self.rxMatches(r.rx, input[start..end], chars)) scratch[end] = true;
                        }
                    }
                    @memcpy(result, scratch);
                }
            },
        }
    }

    fn parts(self: Solver, ps: []const *const Pattern, vs: []const Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const equations = try heap.gpa.alloc(Equation, ps.len);
        defer heap.gpa.free(equations);
        var head = next;
        var i = ps.len;
        while (i != 0) {
            i -= 1;
            equations[i] = .{ .pattern = ps[i], .object = vs[i], .next = head };
            head = &equations[i];
        }
        try self.solve(head, env, pending);
    }

    fn fixedLength(self: Solver, p: *const Pattern, env: Env) SolveError!?usize {
        const heap = self.ctx.heap();
        return switch (p.*) {
            .nil => 0,
            .list_item, .char, .byte => 1,
            .string => |s| s.len,
            .bytes => |b| heap.bytesItems(b).len,
            .pack => |encoding| pack.size(encoding.name),
            .sized => |qs| blk: {
                const count = try build.build(self.ctx, qs[0], env) orelse break :blk null;
                defer heap.release(count);
                break :blk std.math.cast(usize, c.asInt(heap, count) orelse break :blk null);
            },
            .variable => |name| if (c.lookup(env, name)) |v| c.size(heap, v) else null,
            else => null,
        };
    }

    fn splitSequence(self: Solver, ps: []const *const Pattern, target: Value, pos: usize, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const length = c.size(heap, target).?;
        const pieces = try heap.gpa.alloc(Value, ps.len);
        defer heap.gpa.free(pieces);
        try self.sequencePieces(ps, 0, pieces, target, pos, length, next, env, pending);
    }

    fn sequencePieces(self: Solver, ps: []const *const Pattern, i: usize, pieces: []Value, target: Value, pos: usize, length: usize, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        if (i == ps.len) {
            if (pos == length) try self.parts(ps, pieces, next, env, pending);
            return;
        }
        const left = length - pos;
        const fixed = try self.fixedLength(ps[i], env);
        const lo = fixed orelse if (i + 1 == ps.len) left else 0;
        const hi = @min(fixed orelse left, left);
        if (lo > hi) return;
        const heap = self.ctx.heap();
        const choices = try self.span(lo, hi);
        var n: usize = @intCast(choices.lo);
        while (n <= choices.hi) : (n += 1) {
            const part = try heap.slice(target, pos, n);
            defer heap.release(part);
            pieces[i] = part;
            try self.sequencePieces(ps, i + 1, pieces, target, pos + n, length, next, env, pending);
        }
    }

    fn splitSet(self: Solver, ps: []const *const Pattern, target: Value, covered: []const Value, disjoint: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        switch (target.header().kind) {
            .set => {},
            .range => return self.ctx.fail("unsupported: listing every element of a large range", .{}),
            .chars => return self.ctx.fail("unsupported: listing every element of a large set of characters", .{}),
            .floats => {
                const f = heap.floatView(target);
                if (f.format != .f8 and f.format != .f8e5m2)
                    return self.ctx.fail("unsupported: listing every value of ^{s} is not supported yet", .{@tagName(f.format)});
                var items: [256]Value = undefined;
                var len: usize = 0;
                defer heap.releaseAll(items[0..len]);
                while (len < value.sets.floatSize(f.format, f.excluded.len)) : (len += 1)
                    items[len] = try value.sets.floatUnrank(heap, f, len);
                const assigned = try heap.gpa.alloc(bool, std.math.mul(usize, len, ps.len) catch return error.OutOfMemory);
                defer heap.gpa.free(assigned);
                return self.assignSet(ps, items[0..len], covered, assigned, 0, disjoint, next, env, pending);
            },
            else => {
                const count = try enumerate.cardinal(self.ctx, target);
                heap.release(count);
                unreachable;
            },
        }
        const items = heap.arrayItems(target);
        const selected = try heap.gpa.alloc(bool, std.math.mul(usize, items.len, ps.len) catch return error.OutOfMemory);
        defer heap.gpa.free(selected);
        try self.assignSet(ps, items, covered, selected, 0, disjoint, next, env, pending);
    }

    fn assignSet(self: Solver, ps: []const *const Pattern, items: []const Value, covered: []const Value, assigned: []bool, i: usize, disjoint: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        if (i < items.len) {
            const row = assigned[i * ps.len ..][0..ps.len];
            // The empty subset is valid when a singleton already covers this element.
            if (!disjoint)
                return self.assignSubset(ps, items, covered, assigned, i, row, row.len, self.memberCovered(covered, items[i]), next, env, pending);
            const choices = try self.span(0, @as(i128, @intCast(ps.len)) - 1);
            var col = choices.lo;
            while (col <= choices.hi) : (col += 1) {
                @memset(row, false);
                row[@intCast(col)] = true;
                try self.assignSet(ps, items, covered, assigned, i + 1, disjoint, next, env, pending);
            }
            return;
        }
        const vs = try heap.gpa.alloc(Value, ps.len);
        defer heap.gpa.free(vs);
        var len: usize = 0;
        defer heap.releaseAll(vs[0..len]);
        var selected: std.ArrayList(Value) = .empty;
        defer selected.deinit(heap.gpa);
        for (vs, 0..) |*v, j| {
            selected.clearRetainingCapacity();
            for (items, 0..) |item, row| {
                if (assigned[row * ps.len + j])
                    try selected.append(heap.gpa, item);
            }
            for (selected.items) |item| _ = heap.retain(item);
            v.* = heap.set(selected.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            len += 1;
        }
        try self.parts(ps, vs, next, env, pending);
    }

    fn assignSubset(self: Solver, ps: []const *const Pattern, items: []const Value, covered: []const Value, assigned: []bool, i: usize, row: []bool, columns: usize, nonempty: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        if (columns == 0) return self.assignSet(ps, items, covered, assigned, i + 1, false, next, env, pending);
        const choices = try self.span(if (columns == 1 and !nonempty) 1 else 0, 1);
        var bit = choices.lo;
        while (bit <= choices.hi) : (bit += 1) {
            row[columns - 1] = bit != 0;
            try self.assignSubset(ps, items, covered, assigned, i, row, columns - 1, nonempty or bit != 0, next, env, pending);
        }
    }

    fn splitVector(self: Solver, p: *const Pattern, object: Value, format: ?[]const u8, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const elements = heap.arrayItems(object);
        var arena: std.heap.ArenaAllocator = .init(heap.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        var plan: Projection = .{
            .arena = allocator,
            .prefix = try std.fmt.allocPrint(allocator, "\x01{d}/", .{@intFromPtr(&arena)}),
            .length = elements.len,
            .env = c.retain(env),
        };
        defer c.release(heap, plan.env);
        const ps = try allocator.alloc(*const Pattern, elements.len);
        for (ps, 0..) |*out, j| {
            const component = try self.project(&plan, p, j) orelse return;
            out.* = if (format) |f| try plan.node(.{ .float_width = .{ .pattern = component, .format = f } }) else component;
        }
        const finish: Equation = .{ .pattern = p, .object = object, .next = next, .projected = &plan };
        return self.parts(ps, elements, &finish, plan.env, pending);
    }

    fn project(self: Solver, plan: *Projection, p: *const Pattern, j: usize) SolveError!?*const Pattern {
        const heap = self.ctx.heap();
        switch (p.*) {
            .vector => |ps| return if (ps.len == plan.length) ps[j] else null,
            .variable => |name| {
                if (c.lookup(plan.env, name)) |v| {
                    if (heap.tag(v) != .vec or heap.arrayItems(v).len != plan.length) return null;
                    const temporary = try std.fmt.allocPrint(plan.arena, "{s}bound/{d}", .{ plan.prefix, plan.bound });
                    plan.bound += 1;
                    const extended = try c.bind(heap, plan.env, temporary, heap.arrayItems(v)[j]);
                    c.release(heap, plan.env);
                    plan.env = extended;
                    return try plan.node(.{ .variable = temporary });
                }
                const slot = try plan.names.getOrPut(plan.arena, name);
                if (!slot.found_existing) {
                    slot.value_ptr.* = try plan.arena.alloc([]const u8, plan.length);
                    for (slot.value_ptr.*, 0..) |*temp, i| temp.* = try std.fmt.allocPrint(plan.arena, "{s}{d}/{s}", .{ plan.prefix, i, name });
                }
                return try plan.node(.{ .variable = slot.value_ptr.*[j] });
            },
            .int_width => |w| {
                const q = try self.project(plan, w.pattern, j) orelse return null;
                return try plan.node(.{ .int_width = .{ .width = w.width, .pattern = q } });
            },
            .float_width => |w| {
                const q = try self.project(plan, w.pattern, j) orelse return null;
                return try plan.node(.{ .float_width = .{ .format = w.format, .pattern = q } });
            },
            .operation => |op| {
                var vector_index: ?usize = null;
                if (op.op == .mul) {
                    var unknown: ?usize = null;
                    var unknown_count: usize = 0;
                    for (op.items, 0..) |q, i| {
                        if (q.* == .vector) {
                            if (vector_index != null) return null;
                            vector_index = i;
                        } else if (try build.build(self.ctx, q, plan.env)) |v| {
                            defer heap.release(v);
                            if (heap.tag(v) == .vec) {
                                if (vector_index != null) return null;
                                vector_index = i;
                            } else if (heap.tag(v) != .int and heap.tag(v) != .float) return null;
                        } else {
                            unknown = i;
                            unknown_count += 1;
                        }
                    }
                    if (vector_index == null and unknown_count == 1) vector_index = unknown;
                    if (vector_index == null) return null;
                } else if (op.op != .add and op.op != .cat) return null;
                const qs = try plan.arena.alloc(*const Pattern, op.items.len);
                for (op.items, qs, 0..) |q, *out, i| {
                    out.* = if (vector_index == null or vector_index.? == i) try self.project(plan, q, j) orelse return null else q;
                }
                return try plan.node(.{ .operation = .{ .op = op.op, .items = qs } });
            },
            else => return null,
        }
    }

    fn finishVector(self: Solver, plan: *const Projection, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        var extended = try c.removePrefix(heap, env, plan.prefix);
        defer c.release(heap, extended);
        const objects = try heap.gpa.alloc(Value, plan.length);
        defer heap.gpa.free(objects);
        for (plan.names.keys(), plan.names.values()) |name, temps| {
            for (temps, objects) |temp, *slot| slot.* = c.lookup(env, temp) orelse return;
            for (objects) |v| _ = heap.retain(v);
            const vector = try heap.vec(objects);
            defer heap.release(vector);
            const bound = try c.bind(heap, extended, name, vector);
            c.release(heap, extended);
            extended = bound;
        }
        return self.solve(next, extended, pending);
    }

    const FloatFold = struct {
        op: syntax.Operator,
        format: Format,
        parts: []const ?f64,

        fn run(fold: FloatFold, unknown: f64) f64 {
            var acc = value.fl.fit(fold.format, fold.parts[0] orelse unknown);
            for (fold.parts[1..]) |part| {
                const term = part orelse unknown;
                acc = if (fold.op == .mul) value.fl.mul(fold.format, acc, term) else value.fl.add(fold.format, acc, term);
            }
            return acc;
        }
    };

    fn splitFloat(self: Solver, op: anytype, fmt: Format, target: f64, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const parts_values = try heap.gpa.alloc(?f64, op.items.len);
        defer heap.gpa.free(parts_values);
        var unknown: ?*const Pattern = null;
        var multiple = false;
        var finite = true;
        for (op.items, parts_values) |q, *part| {
            if (try build.construct(self.ctx, q, env, null, fmt)) |v| {
                defer heap.release(v);
                if (heap.tag(v) != .float) return;
                part.* = heap.floatValue(v);
                finite = finite and std.math.isFinite(part.*.?);
            } else {
                multiple = multiple or unknown != null;
                if (unknown == null) unknown = q;
                part.* = null;
            }
        }
        if (multiple) {
            const first = unknown.?;
            const small = if (first.* == .float_width) Format.find(first.float_width.format).? else fmt;
            if (small != .f8 and small != .f8e5m2)
                return self.ctx.fail("unsupported: matching float arithmetic with two unknown operands needs a small format for them, such as ?'a^f8 + ?'b^f8", .{});
            const object = try heap.float(target);
            defer heap.release(object);
            const retry: Equation = .{ .pattern = &.{ .operation = op }, .object = object, .float_retry = fmt, .next = next };
            const top = value.fl.top(small);
            const inf = std.math.inf(f64);
            const specials: []const f64 = if (small.hasInf()) &.{ -inf, inf, value.fl.nan } else &.{value.fl.nan};
            const choices = try self.span(-1 - top, @as(i128, top) + specials.len);
            var i = choices.lo;
            while (i <= choices.hi) : (i += 1) {
                const x = if (i <= top) value.fl.atIndex(small, @intCast(i)) else specials[@intCast(i - top - 1)];
                try self.floatOperand(first, fmt, x, &retry, env, pending);
            }
            return;
        }
        const fold: FloatFold = .{ .op = op.op, .format = fmt, .parts = parts_values };
        const q = unknown orelse {
            if (value.fl.key(fold.run(0)) == value.fl.key(target)) try self.solve(next, env, pending);
            return;
        };
        if (!finite and fmt != .f8 and fmt != .f8e5m2)
            return self.ctx.fail("unsupported: matching float arithmetic whose known operands include inf or nan is not supported yet", .{});
        const top = value.fl.top(fmt);
        const interval = if (finite) value.fl.solve(fmt, fold, FloatFold.run, target) else .{ -1 - top, top };
        const inf = std.math.inf(f64);
        const specials: []const f64 = if (fmt.hasInf()) &.{ -inf, inf, value.fl.nan } else &.{value.fl.nan};
        const count: i128 = if (interval) |bounds_| @as(i128, bounds_[1]) - bounds_[0] + 1 else 0;
        const choices = try self.span(0, count + specials.len - 1);
        var permutation: ?seed.Permutation = if (self.cursor != null and finite and count > 1)
            try seed.Permutation.init(heap, self.key.?, try c.integer(heap, count))
        else
            null;
        defer if (permutation) |*perm| perm.deinit(heap);
        var i = choices.lo;
        while (i <= choices.hi) : (i += 1) {
            const x = if (i < count) blk: {
                const offset = if (permutation) |*perm| offset: {
                    const index = try c.integer(heap, i);
                    defer heap.release(index);
                    const rank = try perm.at(heap, index);
                    defer heap.release(rank);
                    break :offset c.asInt(heap, rank).?;
                } else i;
                break :blk value.fl.atIndex(fmt, @intCast(@as(i128, interval.?[0]) + offset));
            } else specials[@intCast(i - count)];
            if ((finite and i < count) or value.fl.key(fold.run(x)) == value.fl.key(target))
                try self.floatOperand(q, fmt, x, next, env, pending);
        }
    }

    fn floatOperand(self: Solver, q: *const Pattern, fmt: Format, x: f64, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const v = try heap.float(x);
        defer heap.release(v);
        const wrapped: Pattern = .{ .float_width = .{ .pattern = q, .format = @tagName(fmt) } };
        try self.solve(&.{ .pattern = &wrapped, .object = v, .next = next }, env, pending);
    }

    const Bounds = struct { lo: Value, hi: Value, known: bool = false };

    fn bounds(self: Solver, p: *const Pattern, env: Env) SolveError!?Bounds {
        const heap = self.ctx.heap();
        if (try build.build(self.ctx, p, env)) |v| {
            if (heap.tag(v) == .int) return .{ .lo = v, .hi = heap.retain(v), .known = true };
            heap.release(v);
            return null;
        }
        if (p.* == .int_width) {
            const w = p.int_width.width;
            if (w.bits == 0) return .{ .lo = .small(0), .hi = .small(0) };
            const limit = try value.integer.shift(heap, .left, .small(1), @intCast(w.bits - @intFromBool(w.signed)));
            defer heap.release(limit);
            const hi = try value.integer.calculate(heap, .sub, limit, .small(1));
            errdefer heap.release(hi);
            return .{
                .lo = if (w.signed) try value.integer.calculate(heap, .sub, .small(0), limit) else .small(0),
                .hi = hi,
            };
        }
        return switch (p.*) {
            .variable, .operation, .in => .{ .lo = .small(0), .hi = try c.integer(heap, std.math.maxInt(u64)) },
            else => null,
        };
    }

    const NumberCursor = struct {
        current: Value,
        upper: Value,
        done: bool,

        fn deinit(iterator: NumberCursor, heap: *value.Heap) void {
            heap.release(iterator.current);
        }

        fn next(iterator: *NumberCursor, heap: *value.Heap) SolveError!?Value {
            if (iterator.done) return null;
            const result = iterator.current;
            if (value.equal(heap, result, iterator.upper)) {
                iterator.current = .small(0);
                iterator.done = true;
            } else {
                iterator.current = try value.integer.calculate(heap, .add, result, .small(1));
            }
            return result;
        }
    };

    fn numbers(self: Solver, lo: Value, hi: Value) SolveError!NumberCursor {
        const heap = self.ctx.heap();
        switch (value.compare(heap, lo, hi)) {
            .gt => return .{ .current = .small(0), .upper = hi, .done = true },
            .eq => return .{ .current = heap.retain(lo), .upper = hi, .done = false },
            .lt => {},
        }
        if (self.cursor != null or self.budget != null) {
            const distance = try value.integer.calculate(heap, .sub, hi, lo);
            defer heap.release(distance);
            const count = try value.integer.calculate(heap, .add, distance, .small(1));
            defer heap.release(count);
            if (self.cursor) |cursor| {
                const i = try cursor.chooseValue(heap, count, 1);
                defer heap.release(i);
                const selected = try value.integer.calculate(heap, .add, lo, i);
                return .{ .current = selected, .upper = selected, .done = false };
            }
            if (self.budget) |budget| {
                const n = c.asInt(heap, count) orelse return error.SearchBudget;
                if (n > budget.*) return error.SearchBudget;
                budget.* -= @intCast(n);
            }
        }
        return .{ .current = heap.retain(lo), .upper = hi, .done = false };
    }

    fn splitNumber(self: Solver, op: syntax.Operator, ps: []const *const Pattern, target: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        if (op == .add and target.isSmall() and try self.smallSum(ps, target.smallValue(), next, env, pending)) return;
        const heap = self.ctx.heap();
        const bs = try heap.gpa.alloc(Bounds, ps.len);
        defer heap.gpa.free(bs);
        var initialized: usize = 0;
        defer for (bs[0..initialized]) |b| heap.releaseAll(&.{ b.lo, b.hi });
        for (ps, bs) |p, *b| {
            b.* = try self.bounds(p, env) orelse return;
            initialized += 1;
        }
        const vs = try heap.gpa.alloc(Value, ps.len);
        defer heap.gpa.free(vs);
        switch (op) {
            .cat, .add, .disj => {
                if (try self.linearSum(ps, bs, target, next, env, pending)) return;
                try self.sumPieces(ps, bs, vs, 0, target, next, env, pending);
            },
            .max, .min => try self.extreme(op, ps, bs, vs, target, next, env, pending),
            .mul => try self.product(ps, bs, vs, target, next, env, pending),
        }
    }

    // Subtract the known operands when at most one variable needs binding.
    // Wider results and patterns with several unknowns use the full solver.
    fn smallSum(self: Solver, ps: []const *const Pattern, target: i64, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!bool {
        switch (smallSumResult(self.ctx.heap(), ps, target, env)) {
            .unsupported => return false,
            .failure => {},
            .success => try self.solve(next, env, pending),
            .binding => |binding| try self.solve(&.{ .pattern = binding.pattern, .object = binding.object, .next = next }, env, pending),
        }
        return true;
    }

    const Term = struct {
        name: []const u8,
        coefficient: u62 = 1,
        top: u64 = std.math.maxInt(u64),

        fn smaller(_: void, a: Term, b: Term) bool {
            return a.top < b.top;
        }
    };

    fn variableTerm(p: *const Pattern, env: Env) ?Term {
        return switch (p.*) {
            .variable => |name| if (c.lookup(env, name) == null) .{ .name = name } else null,
            .int_width => |w| blk: {
                if (w.width.signed) break :blk null;
                var term = variableTerm(w.pattern, env) orelse break :blk null;
                if (w.width.bits < 64)
                    term.top = @min(term.top, (@as(u64, 1) << @intCast(w.width.bits)) - 1);
                break :blk term;
            },
            else => null,
        };
    }

    fn linearTerm(self: Solver, p: *const Pattern, env: Env) SolveError!?Term {
        if (p.* != .operation or p.operation.op != .mul) return variableTerm(p, env);
        const heap = self.ctx.heap();
        var unknown: ?Term = null;
        var coefficient: i128 = 1;
        for (p.operation.items) |q| {
            if (try build.build(self.ctx, q, env)) |known| {
                defer heap.release(known);
                const n = c.asInt(heap, known) orelse return null;
                coefficient = std.math.mul(i128, coefficient, n) catch return null;
            } else {
                if (unknown != null) return null;
                unknown = variableTerm(q, env) orelse return null;
            }
        }
        var term = unknown orelse return null;
        if (coefficient <= 0) return null;
        term.coefficient = std.math.cast(u62, coefficient) orelse return null;
        return term;
    }

    // Enumerate the smaller domains and divide exactly for the largest
    // one, just as in Matcher.m_linear. This also handles repeated names.
    fn linearSum(self: Solver, ps: []const *const Pattern, bs: []const Bounds, target: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!bool {
        const heap = self.ctx.heap();
        const terms = try heap.gpa.alloc(Term, ps.len);
        defer heap.gpa.free(terms);
        var len: usize = 0;
        var remainder = heap.retain(target);
        defer heap.release(remainder);
        for (ps, bs) |p, b| {
            if (b.known) {
                const reduced = try value.integer.calculate(heap, .sub, remainder, b.lo);
                heap.release(remainder);
                remainder = reduced;
                continue;
            }
            const term = try self.linearTerm(p, env) orelse return false;
            for (terms[0..len]) |*existing| {
                if (!std.mem.eql(u8, term.name, existing.name)) continue;
                existing.coefficient = std.math.add(u62, existing.coefficient, term.coefficient) catch return false;
                existing.top = @min(term.top, existing.top);
                break;
            } else {
                terms[len] = term;
                len += 1;
            }
        }
        for (terms[0..len]) |term| {
            if (term.coefficient > 1) break;
        } else return false;
        if (value.compare(heap, remainder, .small(0)) == .lt) return true;
        std.mem.reverse(Term, terms[0..len]);
        std.mem.sort(Term, terms[0..len], {}, Term.smaller);
        try self.linearPieces(terms[0..len], remainder, next, env, pending);
        return true;
    }

    fn linearPieces(self: Solver, terms: []const Term, remainder: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        const term = terms[0];
        const coefficient = try c.integer(heap, term.coefficient);
        defer heap.release(coefficient);
        const bound = try c.integer(heap, term.top);
        defer heap.release(bound);
        const quotient, const residue = try divide(heap, remainder, coefficient);
        defer heap.releaseAll(&.{ quotient, residue });
        if (terms.len == 1) {
            if (!value.equal(heap, residue, .small(0)) or value.compare(heap, quotient, bound) == .gt) return;
            const extended = try c.bind(heap, env, term.name, quotient);
            defer c.release(heap, extended);
            return self.solve(next, extended, pending);
        }
        var choices = try self.numbers(.small(0), min(heap, quotient, bound));
        defer choices.deinit(heap);
        while (try choices.next(heap)) |v| {
            defer heap.release(v);
            const contribution = try value.integer.calculate(heap, .mul, coefficient, v);
            defer heap.release(contribution);
            const rest = try value.integer.calculate(heap, .sub, remainder, contribution);
            defer heap.release(rest);
            const extended = try c.bind(heap, env, term.name, v);
            defer c.release(heap, extended);
            try self.linearPieces(terms[1..], rest, next, extended, pending);
        }
    }

    fn min(heap: *value.Heap, a: Value, b: Value) Value {
        return if (value.compare(heap, a, b) == .gt) b else a;
    }

    fn max(heap: *value.Heap, a: Value, b: Value) Value {
        return if (value.compare(heap, a, b) == .lt) b else a;
    }

    fn within(heap: *value.Heap, n: Value, b: Bounds) bool {
        return value.compare(heap, n, b.lo) != .lt and value.compare(heap, n, b.hi) != .gt;
    }

    fn divide(heap: *value.Heap, n: Value, d: Value) SolveError![2]Value {
        return value.integer.divide(heap, .euclidean, n, d) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    fn extreme(self: Solver, op: syntax.Operator, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, target: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        var reached = false;
        for (bs, vs) |b, *v| {
            if (!b.known) continue;
            const order = value.compare(heap, b.lo, target);
            if (order == (if (op == .max) std.math.Order.gt else .lt)) return;
            reached = reached or order == .eq;
            v.* = b.lo;
        }
        if (reached) return self.extremePieces(op, ps, bs, vs, 0, target, null, target, next, env, pending);

        // Partition answers by which free operand first attains the target.
        // This avoids searching a huge interval just to reach an endpoint.
        const eligible = try heap.gpa.alloc(usize, ps.len);
        defer heap.gpa.free(eligible);
        var count: usize = 0;
        for (bs, 0..) |b, i| {
            if (b.known or !within(heap, target, b)) continue;
            eligible[count] = i;
            count += 1;
        }
        const strict = try value.integer.calculate(heap, if (op == .max) .sub else .add, target, .small(1));
        defer heap.release(strict);
        const choices = try self.span(0, @as(i128, @intCast(count)) - 1);
        var index = choices.lo;
        while (index <= choices.hi) : (index += 1) {
            try self.extremePieces(op, ps, bs, vs, 0, target, eligible[@intCast(index)], strict, next, env, pending);
        }
    }

    fn extremePieces(self: Solver, op: syntax.Operator, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, i: usize, target: Value, anchor: ?usize, strict: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        if (i == ps.len) return self.parts(ps, vs, next, env, pending);
        const b = bs[i];
        if (b.known or anchor == i) {
            if (!b.known) vs[i] = target;
            return self.extremePieces(op, ps, bs, vs, i + 1, target, anchor, strict, next, env, pending);
        }
        const heap = self.ctx.heap();
        const fence = if (anchor != null and i < anchor.?) strict else target;
        const lo = if (op == .max) b.lo else max(heap, b.lo, fence);
        const hi = if (op == .min) b.hi else min(heap, b.hi, fence);
        var choices = try self.numbers(lo, hi);
        defer choices.deinit(heap);
        while (try choices.next(heap)) |v| {
            defer heap.release(v);
            vs[i] = v;
            try self.extremePieces(op, ps, bs, vs, i + 1, target, anchor, strict, next, env, pending);
        }
    }

    fn product(self: Solver, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, target: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        var fixed: Value = .small(1);
        defer heap.release(fixed);
        var free: usize = 0;
        for (bs, vs) |b, *v| {
            if (!b.known) {
                free += 1;
                continue;
            }
            v.* = b.lo;
            const factor = try value.integer.calculate(heap, .mul, fixed, b.lo);
            heap.release(fixed);
            fixed = factor;
        }
        if (value.equal(heap, fixed, .small(0))) {
            if (value.equal(heap, target, .small(0))) try self.zeroPieces(ps, bs, vs, 0, true, next, env, pending);
            return;
        }
        const quotient, const residue = try divide(heap, target, fixed);
        defer heap.releaseAll(&.{ quotient, residue });
        if (!value.equal(heap, residue, .small(0))) return;
        return self.productPieces(ps, bs, vs, 0, free, quotient, next, env, pending);
    }

    fn productPieces(self: Solver, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, i: usize, free: usize, remaining: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        if (i == ps.len) {
            if (value.equal(heap, remaining, .small(1))) try self.parts(ps, vs, next, env, pending);
            return;
        }
        const b = bs[i];
        if (b.known) return self.productPieces(ps, bs, vs, i + 1, free, remaining, next, env, pending);
        if (value.equal(heap, remaining, .small(0))) return self.zeroPieces(ps, bs, vs, i, false, next, env, pending);
        if (free == 1) {
            if (!within(heap, remaining, b)) return;
            vs[i] = remaining;
            return self.productPieces(ps, bs, vs, i + 1, 0, .small(1), next, env, pending);
        }
        if (value.compare(heap, remaining, .small(0)) == .lt) return;
        var n = try std.math.big.int.Managed.init(heap.gpa);
        defer n.deinit();
        var buffer: value.integer.Buffer = undefined;
        try n.copy(heap.intView(remaining, &buffer));
        n.sqrt(&n) catch |err| switch (err) {
            error.SqrtOfNegativeNumber => unreachable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const root = try heap.intConst(n.toConst());
        defer heap.release(root);
        var choices = try self.numbers(.small(1), root);
        defer choices.deinit(heap);
        while (try choices.next(heap)) |divisor| {
            defer heap.release(divisor);
            const partner, const residue = try divide(heap, remaining, divisor);
            defer heap.releaseAll(&.{ partner, residue });
            if (!value.equal(heap, residue, .small(0))) continue;
            const alternatives = try self.span(0, if (value.equal(heap, divisor, partner)) 0 else 1);
            var slot = alternatives.lo;
            while (slot <= alternatives.hi) : (slot += 1) {
                const factor = if (slot == 0) divisor else partner;
                if (!within(heap, factor, b)) continue;
                vs[i] = factor;
                try self.productPieces(ps, bs, vs, i + 1, free - 1, if (slot == 0) partner else divisor, next, env, pending);
            }
        }
    }

    fn zeroPieces(self: Solver, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, i: usize, reached: bool, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        if (i == ps.len) {
            if (reached) try self.parts(ps, vs, next, env, pending);
            return;
        }
        const heap = self.ctx.heap();
        const b = bs[i];
        if (b.known) return self.zeroPieces(ps, bs, vs, i + 1, reached, next, env, pending);
        var last_free = true;
        for (bs[i + 1 ..]) |later| last_free = last_free and later.known;
        const lo = max(heap, b.lo, .small(0));
        const hi = if (!reached and last_free) min(heap, b.hi, .small(0)) else b.hi;
        var choices = try self.numbers(lo, hi);
        defer choices.deinit(heap);
        while (try choices.next(heap)) |v| {
            defer heap.release(v);
            vs[i] = v;
            try self.zeroPieces(ps, bs, vs, i + 1, reached or value.equal(heap, v, .small(0)), next, env, pending);
        }
    }

    fn sumPieces(self: Solver, ps: []const *const Pattern, bs: []const Bounds, vs: []Value, i: usize, rest: Value, next: ?*const Equation, env: Env, pending: ?*const Equation) SolveError!void {
        const heap = self.ctx.heap();
        if (i == ps.len) {
            if (value.equal(heap, rest, .small(0))) try self.parts(ps, vs, next, env, pending);
            return;
        }
        var rest_lo = heap.retain(rest);
        defer heap.release(rest_lo);
        var rest_hi = heap.retain(rest);
        defer heap.release(rest_hi);
        for (bs[i + 1 ..]) |b| {
            const lower = try value.integer.calculate(heap, .sub, rest_lo, b.hi);
            heap.release(rest_lo);
            rest_lo = lower;
            const upper = try value.integer.calculate(heap, .sub, rest_hi, b.lo);
            heap.release(rest_hi);
            rest_hi = upper;
        }
        var choices = try self.numbers(max(heap, bs[i].lo, rest_lo), min(heap, bs[i].hi, rest_hi));
        defer choices.deinit(heap);
        while (try choices.next(heap)) |v| {
            defer heap.release(v);
            vs[i] = v;
            const remainder = try value.integer.calculate(heap, .sub, rest, v);
            defer heap.release(remainder);
            try self.sumPieces(ps, bs, vs, i + 1, remainder, next, env, pending);
        }
    }
};

fn rxEmpty(heap: *value.Heap, rx: value.Rx) bool {
    return switch (rx.data().node) {
        .none => true,
        .eps => false,
        .atom => |set| c.isListed(set) and heap.arrayItems(set).len == 0,
        .cat => |r| rxEmpty(heap, r[0]) or rxEmpty(heap, r[1]),
        .alt => |r| rxEmpty(heap, r[0]) and rxEmpty(heap, r[1]),
        .rep => |r| !value.equal(heap, r.lo, .small(0)) and rxEmpty(heap, r.rx),
        .in => |r| rxEmpty(heap, r.rx),
    };
}

pub fn setMember(ctx: *c.Context, set: Value, object: Value) c.Error!bool {
    const solver: Solver = .{ .ctx = ctx };
    return solver.member(set, object) catch |err| switch (err) {
        error.SearchBudget => unreachable,
        else => |e| e,
    };
}

pub fn setIsEmpty(ctx: *c.Context, object: Value) c.Error!bool {
    if (ctx.heap().tag(object) != .set) return false;
    const solver: Solver = .{ .ctx = ctx };
    return solver.isEmpty(object) catch |err| switch (err) {
        error.SearchBudget => unreachable,
        else => |e| e,
    };
}

pub fn matchPicked(ctx: *c.Context, item: *const Pattern, rest: *const Pattern, element: Value, set: Value, env: Env) c.Error!Matches {
    var matches: Matches = .{};
    errdefer matches.deinit(ctx.heap());
    const solver: Solver = .{ .ctx = ctx, .matches = &matches };
    solver.pickOne(item, rest, element, set, true, null, env, null) catch |err| switch (err) {
        error.SearchBudget => unreachable,
        else => |e| return e,
    };
    return matches;
}

pub fn remove(ctx: *c.Context, set: Value, item: Value) c.Error!Value {
    const heap = ctx.heap();
    var remaining: std.ArrayList(Value) = .empty;
    defer remaining.deinit(heap.gpa);
    switch (set.header().kind) {
        .set => {
            if (value.sets.smallFloatFormat(heap, heap.arrayItems(set))) |format| {
                if (heap.tag(item) != .float or !value.fl.representable(format, heap.floatValue(item)))
                    return heap.retain(set);
                return value.sets.floatRemainder(heap, format, &.{heap.retain(item)}) catch |err| return setError(err);
            }
            for (heap.arrayItems(set)) |existing| {
                if (!value.equal(heap, existing, item)) try remaining.append(heap.gpa, existing);
            }
            for (remaining.items) |existing| _ = heap.retain(existing);
            return heap.set(remaining.items) catch |err| return setError(err);
        },
        .floats => {
            const f = heap.floatView(set);
            if (value.sets.floatRank(heap, f, item) == null) return heap.retain(set);
            try remaining.appendSlice(heap.gpa, f.excluded);
            try remaining.append(heap.gpa, item);
            for (remaining.items) |existing| _ = heap.retain(existing);
            return value.sets.floatRemainder(heap, f.format, remaining.items) catch |err| return setError(err);
        },
        .range => {
            const r = heap.rangeView(set);
            try remaining.appendSlice(heap.gpa, r.excluded);
            try remaining.append(heap.gpa, item);
            for (remaining.items) |existing| _ = heap.retain(existing);
            return heap.range(heap.retain(r.lo), heap.retain(r.hi), remaining.items) catch |err| return setError(err);
        },
        .chars => {
            var intervals: std.ArrayList(value.Interval) = .empty;
            defer intervals.deinit(heap.gpa);
            const cp = value.sets.codeOf(heap, item).?;
            for (heap.charIntervals(set)) |iv| {
                if (cp < iv.lo or cp > iv.hi) {
                    try intervals.append(heap.gpa, iv);
                } else {
                    if (iv.lo < cp) try intervals.append(heap.gpa, .{ .lo = iv.lo, .hi = cp - 1 });
                    if (cp < iv.hi) try intervals.append(heap.gpa, .{ .lo = cp + 1, .hi = iv.hi });
                }
            }
            return heap.chars(intervals.items) catch |err| return setError(err);
        },
        .language => {
            const l = heap.languageView(set);
            try remaining.appendSlice(heap.gpa, l.excluded);
            try remaining.append(heap.gpa, item);
            for (remaining.items) |existing| _ = heap.retain(existing);
            return heap.language(l.kind, value.sets.retainRx(heap, l.rx), remaining.items, if (l.name) |n| heap.symName(n) else null) catch |err| return setError(err);
        },
        .named => return ctx.fail("unsupported: taking a member out of {s}, which is described, not listed", .{heap.namedName(set)}),
        else => return heap.retain(set),
    }
}

fn setError(err: value.Error) c.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

pub fn matchParts(ctx: *c.Context, ps: []const *const Pattern, objects: []const Value, env: Env) c.Error!Matches {
    var matches: Matches = .{};
    errdefer matches.deinit(ctx.heap());
    const solver: Solver = .{ .ctx = ctx, .matches = &matches };
    solver.parts(ps, objects, null, env, null) catch |err| switch (err) {
        error.SearchBudget => unreachable,
        else => |e| return e,
    };
    return matches;
}
