//! Symbolic terms and substitutions for effect inference (effects.ml).
//! A substitution is persistent: adding a binding leaves the prior
//! substitution available to other abstract branches.
const std = @import("std");
const domain = @import("shape.zig");
const Allocator = std.mem.Allocator;
const Int = std.math.big.int.Const;
const Limb = std.math.big.Limb;
const Shape = domain.Shape;
const Range = domain.Range;

pub const SequenceKind = enum {
    string,
    list,

    pub fn shape(kind: SequenceKind) Shape {
        return switch (kind) {
            .string => Shape.only(.string),
            .list => Shape.only(.list),
        };
    }
};
pub const Operator = enum { add, mul, max, min };
pub const Variable = usize;

pub const Segment = union(enum) {
    atom: Term,
    run: Variable,
};

pub const Sequence = struct {
    kind: SequenceKind,
    segments: []const Segment,
};

pub const Term = union(enum) {
    variable: Variable,
    number: Int,
    symbol: []const u8,
    sequence: Sequence,
    entry: *const [2]Term,
    set: []const Term,
    vector: []const Term,
    operation: struct { op: Operator, operands: []const Term },

    pub fn seq(kind: SequenceKind, segments: []const Segment) Term {
        return .{ .sequence = .{ .kind = kind, .segments = segments } };
    }
};

pub const Cell = union(enum) { free: Shape, link: Term };
pub const Binding = struct {
    id: Variable,
    cell: Cell,
    previous: Substitution,
};
pub const Substitution = ?*const Binding;

const Error = Allocator.Error;

pub const Terms = struct {
    allocator: Allocator,
    next: Variable = 0,

    pub fn bind(self: Terms, h: Substitution, id: Variable, cell: Cell) Error!Substitution {
        const b = try self.allocator.create(Binding);
        b.* = .{ .id = id, .cell = cell, .previous = h };
        return b;
    }

    pub fn fresh(self: *Terms, h: *Substitution, shape: Shape) Error!Term {
        const id = self.next;
        self.next += 1;
        h.* = try self.bind(h.*, id, .{ .free = shape });
        return .{ .variable = id };
    }

    fn lookup(h: Substitution, id: Variable) ?Cell {
        var cursor = h;
        while (cursor) |b| : (cursor = b.previous) {
            if (b.id == id) return b.cell;
        }
        return null;
    }

    pub fn resolve(h: Substitution, t: Term) Term {
        var result = t;
        while (result == .variable) {
            const cell = lookup(h, result.variable) orelse break;
            if (cell != .link) break;
            result = cell.link;
        }
        return result;
    }

    fn appendFlat(self: Terms, h: Substitution, out: *std.ArrayList(Segment), segments: []const Segment) Error!void {
        for (segments) |segment| switch (segment) {
            .atom => try out.append(self.allocator, segment),
            .run => |id| switch (resolve(h, .{ .variable = id })) {
                .variable => |other| try out.append(self.allocator, .{ .run = other }),
                .sequence => |s| try self.appendFlat(h, out, s.segments),
                else => try out.append(self.allocator, segment),
            },
        };
    }

    pub fn flat(self: Terms, h: Substitution, segments: []const Segment) Error![]const Segment {
        for (segments) |segment| {
            if (segment == .run) {
                var result: std.ArrayList(Segment) = .empty;
                try self.appendFlat(h, &result, segments);
                return result.items;
            }
        }
        return segments;
    }

    pub fn calculate(self: Terms, op: enum { add, sub, mul, min, max }, a: Int, b: Int) Error!Int {
        const length = switch (op) {
            .min => return if (a.order(b) == .gt) b else a,
            .max => return if (a.order(b) == .lt) b else a,
            .add, .sub => @max(a.limbs.len, b.limbs.len) + 1,
            .mul => a.limbs.len + b.limbs.len,
        };
        const limbs = try self.allocator.alloc(Limb, length);
        var result = std.math.big.int.Mutable.init(limbs, 0);
        switch (op) {
            .add => result.add(a, b),
            .sub => result.sub(a, b),
            .mul => result.mulNoAlias(a, b, self.allocator),
            .min, .max => unreachable,
        }
        return result.toConst();
    }

    fn fold(self: Terms, op: Operator, a: Int, b: Int) Error!Int {
        return self.calculate(switch (op) {
            .add => .add,
            .mul => .mul,
            .min => .min,
            .max => .max,
        }, a, b);
    }

    pub fn normalize(self: Terms, h: Substitution, t: Term) Error!Term {
        switch (resolve(h, t)) {
            .sequence => |s| {
                const segments = try self.flat(h, s.segments);
                if (segments.len == 1 and segments[0] == .run) return .{ .variable = segments[0].run };
                return Term.seq(s.kind, segments);
            },
            .operation => |o| {
                var operands: std.ArrayList(Term) = .empty;
                for (o.operands) |operand| {
                    const n = try self.normalize(h, operand);
                    if (n == .operation and n.operation.op == o.op) {
                        try operands.appendSlice(self.allocator, n.operation.operands);
                    } else {
                        try operands.append(self.allocator, n);
                    }
                }
                var constant: ?Int = null;
                var rest: usize = 0;
                for (operands.items) |operand| {
                    if (operand == .number) {
                        constant = if (constant) |a| try self.fold(o.op, a, operand.number) else operand.number;
                    } else {
                        operands.items[rest] = operand;
                        rest += 1;
                    }
                }
                operands.shrinkRetainingCapacity(rest);
                if (constant) |n| {
                    if (rest == 0) return .{ .number = n };
                    const unit = (o.op == .add and n.orderAgainstScalar(0) == .eq) or
                        (o.op == .mul and n.orderAgainstScalar(1) == .eq);
                    if (!unit) try operands.append(self.allocator, .{ .number = n });
                }
                if (operands.items.len == 1) return operands.items[0];
                return .{ .operation = .{ .op = o.op, .operands = operands.items } };
            },
            else => |r| return r,
        }
    }

    pub fn interval(self: Terms, h: Substitution, t: Term) Error!?Range {
        switch (try self.normalize(h, t)) {
            .number => |n| return .{ .lo = n, .hi = n },
            .variable => |id| {
                const cell = lookup(h, id) orelse return null;
                return if (cell == .free) cell.free.num else null;
            },
            .operation => |o| {
                if (o.op == .mul) {
                    var result = Range.constant(1, 1);
                    for (o.operands) |operand| {
                        const r = (try self.interval(h, operand)) orelse return null;
                        const products = [_]Int{
                            try self.calculate(.mul, result.lo, r.lo),
                            try self.calculate(.mul, result.lo, r.hi),
                            try self.calculate(.mul, result.hi, r.lo),
                            try self.calculate(.mul, result.hi, r.hi),
                        };
                        var bounds: Range = .{ .lo = products[0], .hi = products[0] };
                        for (products[1..]) |p| {
                            bounds = Range.hull(bounds, .{ .lo = p, .hi = p }).?;
                        }
                        result = Range.intersect(bounds, domain.full) orelse return null;
                    }
                    return result;
                }
                var result: ?Range = null;
                for (o.operands) |operand| {
                    const r = (try self.interval(h, operand)) orelse return null;
                    result = if (result) |a| .{ .lo = try self.fold(o.op, a.lo, r.lo), .hi = try self.fold(o.op, a.hi, r.hi) } else r;
                }
                const r = result orelse Range.constant(0, 0);
                return if (o.op == .add) Range.intersect(r, domain.full) else r;
            },
            else => return null,
        }
    }

    pub fn shapeOf(self: Terms, h: Substitution, t: Term) Error!Shape {
        return switch (try self.normalize(h, t)) {
            .variable => |id| if (lookup(h, id)) |b| (if (b == .free) b.free else domain.top) else domain.top,
            .number, .operation => .{ .num = try self.interval(h, t) },
            .symbol => |s| blk: {
                const names = try self.allocator.alloc([]const u8, 1);
                names[0] = s;
                break :blk .{ .sym = .{ .finite = names } };
            },
            .sequence => |s| blk: {
                var result = s.kind.shape();
                switch (s.kind) {
                    .string => {
                        result.chars = null;
                        for (s.segments) |sg| {
                            const alphabet = switch (sg) {
                                .atom => |a| (try self.interval(h, a)) orelse domain.code_point.num,
                                .run => |id| (try self.shapeOf(h, .{ .variable = id })).chars,
                            };
                            result.chars = Range.hull(result.chars, alphabet);
                        }
                    },
                    .list => {
                        var element: Shape = .{};
                        for (s.segments) |sg| {
                            const atom = switch (sg) {
                                .atom => |a| try self.shapeOf(h, a),
                                .run => |id| ((try self.shapeOf(h, .{ .variable = id })).elem orelse break :blk result).*,
                            };
                            element = try element.join(atom, self.allocator);
                        }
                        result.elem = try element.store(self.allocator);
                        result = try result.cap(self.allocator, 0);
                    },
                }
                break :blk result;
            },
            .entry => Shape.only(.entry),
            .set => Shape.only(.set),
            .vector => Shape.only(.vector),
        };
    }

    fn occurs(self: Terms, h: Substitution, id: Variable, t: Term) Error!bool {
        switch (try self.normalize(h, t)) {
            .variable => |other| return id == other,
            .number, .symbol => return false,
            .sequence => |s| {
                for (s.segments) |segment| {
                    if (switch (segment) {
                        .atom => |a| try self.occurs(h, id, a),
                        .run => |run| run == id,
                    }) return true;
                }
                return false;
            },
            inline .entry, .set, .vector, .operation => |v| {
                const children = switch (@TypeOf(v)) {
                    *const [2]Term, []const Term => v,
                    else => v.operands,
                };
                for (children) |child| {
                    if (try self.occurs(h, id, child)) return true;
                }
                return false;
            },
        }
    }

    // Failed matches may have added bindings. Callers use a local
    // substitution and only publish it when the match succeeds.
    pub fn refine(self: Terms, h: *Substitution, t: Term, want: Shape) Error!bool {
        switch (try self.normalize(h.*, t)) {
            .variable => |id| {
                const s = try (try self.shapeOf(h.*, .{ .variable = id })).meet(want, self.allocator);
                if (s.isEmpty()) return false;
                var cell: Cell = .{ .free = s };
                if (s.kinds.count() == 0) {
                    if (s.num) |r| {
                        if (s.sym == .none and r.lo.order(r.hi) == .eq) cell = .{ .link = .{ .number = r.lo } };
                    } else if (s.sym == .finite and s.sym.finite.len == 1) {
                        cell = .{ .link = .{ .symbol = s.sym.finite[0] } };
                    }
                }
                h.* = try self.bind(h.*, id, cell);
                return true;
            },
            .operation => |o| {
                const r = want.num orelse return false;
                const actual = try self.interval(h.*, .{ .operation = o });
                if (Range.intersect(actual, r) == null) return false;
                switch (o.op) {
                    .add => {
                        var variable: ?Term = null;
                        var offset = domain.integer(0);
                        for (o.operands) |arg| {
                            if (arg == .number) {
                                offset = try self.calculate(.add, offset, arg.number);
                            } else {
                                if (variable != null) return true;
                                variable = arg;
                            }
                        }
                        if (variable) |arg| return self.refine(h, arg, .{ .num = .{
                            .lo = try self.calculate(.sub, r.lo, offset),
                            .hi = try self.calculate(.sub, r.hi, offset),
                        } });
                    },
                    .max, .min => {
                        const bound: Range = if (o.op == .max) .{ .lo = domain.full.lo, .hi = r.hi } else .{ .lo = r.lo, .hi = domain.full.hi };
                        for (o.operands) |arg| {
                            if (arg != .number and !try self.refine(h, arg, .{ .num = bound })) return false;
                        }
                    },
                    .mul => {},
                }
                return true;
            },
            .sequence => |s| {
                var shape = s.kind.shape();
                if (!shape.kinds.subsetOf(want.kinds)) return false;
                shape.chars = want.chars;
                shape.elem = want.elem;
                for (s.segments) |sg| {
                    switch (sg) {
                        .run => |id| if (!try self.refine(h, .{ .variable = id }, shape)) return false,
                        .atom => |arg| switch (s.kind) {
                            .string => {
                                const alphabet = want.chars orelse return false;
                                if (!try self.refine(h, arg, .{ .num = alphabet })) return false;
                            },
                            .list => if (want.elem) |element| {
                                if (!try self.refine(h, arg, element.*)) return false;
                            },
                        },
                    }
                }
                return true;
            },
            else => |normalized| return !(try (try self.shapeOf(h.*, normalized)).meet(want, self.allocator)).isEmpty(),
        }
    }

    fn unifyVariable(self: Terms, h: *Substitution, id: Variable, t: Term) Error!bool {
        const variable: Term = .{ .variable = id };
        if (t == .variable and id == t.variable) return true;
        if (t == .operation) {
            var rest: std.ArrayList(Term) = .empty;
            var unknowns: usize = 0;
            for (t.operation.operands) |arg| {
                unknowns += @intFromBool(arg != .number);
                if (arg != .variable or arg.variable != id) try rest.append(self.allocator, arg);
            }
            const op = t.operation.op;
            if ((op == .min or op == .max) and rest.items.len < t.operation.operands.len) {
                if (rest.items.len == 0) return true;
                const r = (try self.interval(h.*, .{ .operation = .{ .op = op, .operands = rest.items } })) orelse return false;
                return self.refine(h, variable, .{ .num = if (op == .max)
                    .{ .lo = r.lo, .hi = domain.full.hi }
                else
                    .{ .lo = domain.full.lo, .hi = r.hi } });
            }
            if (unknowns > 1) {
                const r = (try self.interval(h.*, t)) orelse return false;
                return self.refine(h, variable, .{ .num = r });
            }
        }
        if (try self.occurs(h.*, id, t)) return true;
        if (!try self.refine(h, t, try self.shapeOf(h.*, variable))) return false;
        h.* = try self.bind(h.*, id, .{ .link = t });
        return true;
    }

    pub fn unify(self: Terms, h: *Substitution, left: Term, right: Term) Error!bool {
        const a = try self.normalize(h.*, left);
        const b = try self.normalize(h.*, right);
        if (a == .variable) return self.unifyVariable(h, a.variable, b);
        if (b == .variable) return self.unifyVariable(h, b.variable, a);
        return switch (a) {
            .variable => unreachable,
            .number => |n| switch (b) {
                .number => |m| n.order(m) == .eq,
                .operation => self.refine(h, b, .{ .num = .{ .lo = n, .hi = n } }),
                else => false,
            },
            .symbol => |s| b == .symbol and std.mem.eql(u8, s, b.symbol),
            .entry => |pair| b == .entry and
                try self.unify(h, pair[0], b.entry[0]) and try self.unify(h, pair[1], b.entry[1]),
            .set => |items| b == .set and (items.len == 0) == (b.set.len == 0),
            .vector => |items| blk: {
                if (b != .vector or items.len != b.vector.len) break :blk false;
                for (items, b.vector) |x, y| {
                    if (!try self.unify(h, x, y)) break :blk false;
                }
                break :blk true;
            },
            .sequence => |s| b == .sequence and s.kind == b.sequence.kind and
                try self.unifySegments(h, s.kind, s.segments, b.sequence.segments),
            .operation => switch (b) {
                .number => |n| self.refine(h, a, .{ .num = .{ .lo = n, .hi = n } }),
                .operation => if (try self.interval(h.*, b)) |r| self.refine(h, a, .{ .num = r }) else true,
                else => false,
            },
        };
    }

    fn unifySegments(self: Terms, h: *Substitution, kind: SequenceKind, left: []const Segment, right: []const Segment) Error!bool {
        var a = left;
        var b = right;
        while (true) {
            a = try self.flat(h.*, a);
            b = try self.flat(h.*, b);
            if (a.len == 0 or b.len == 0) {
                for (if (a.len == 0) b else a) |segment| {
                    if (segment != .run or !try self.unify(h, .{ .variable = segment.run }, Term.seq(kind, &.{}))) return false;
                }
                return true;
            }
            if (a[0] == .atom and b[0] == .atom) {
                if (!try self.unify(h, a[0].atom, b[0].atom)) return false;
                a = a[1..];
                b = b[1..];
            } else if (a[a.len - 1] == .atom and b[b.len - 1] == .atom) {
                if (!try self.unify(h, a[a.len - 1].atom, b[b.len - 1].atom)) return false;
                a = a[0 .. a.len - 1];
                b = b[0 .. b.len - 1];
            } else {
                const left_run = a.len == 1 and a[0] == .run;
                const right_run = b.len == 1 and b[0] == .run;
                if (left_run or right_run) {
                    const id = if (left_run) a[0].run else b[0].run;
                    const target = Term.seq(kind, if (left_run) b else a);
                    if (!try self.occurs(h.*, id, target)) h.* = try self.bind(h.*, id, .{ .link = target });
                }
                // Multiple open runs on both sides are approximated.
                return true;
            }
        }
    }
};

test "symbolic unification preserves aliases through persistent substitutions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    var h: Substitution = null;
    const x = try terms.fresh(&h, domain.top);
    const y = try terms.fresh(&h, domain.any_num);
    const original = h;
    try std.testing.expect(try terms.unify(&h, x, y));
    const seven: Term = .{ .number = domain.integer(7) };
    const eight: Term = .{ .number = domain.integer(8) };
    try std.testing.expect(try terms.unify(&h, y, seven));
    try std.testing.expect(!(try terms.unify(&h, x, eight)));
    try std.testing.expect(Terms.resolve(original, x) == .variable);
    try std.testing.expect((try terms.interval(h, x)).?.lo.orderAgainstScalar(7) == .eq);
}

test "symbolic sums pass ranges back to their operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    var h: Substitution = null;
    const x = try terms.fresh(&h, domain.any_num);
    const operands = [_]Term{ x, .{ .number = domain.integer(48) } };
    const sum: Term = .{ .operation = .{ .op = .add, .operands = &operands } };
    try std.testing.expect(try terms.refine(&h, sum, .{ .num = Range.constant(0, 127) }));
    const narrowed = (try terms.interval(h, x)).?;
    try std.testing.expect(narrowed.lo.orderAgainstScalar(-48) == .eq);
    try std.testing.expect(narrowed.hi.orderAgainstScalar(79) == .eq);
}

test "sequence unification keeps a concrete prefix and binds the remaining run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    var h: Substitution = null;
    const tail = try terms.fresh(&h, Shape.only(.list));
    const one: Term = .{ .number = domain.integer(1) };
    const two: Term = .{ .number = domain.integer(2) };
    const pattern = [_]Segment{ .{ .atom = one }, .{ .run = tail.variable } };
    const concrete = [_]Segment{ .{ .atom = one }, .{ .atom = two } };
    try std.testing.expect(try terms.unify(&h, Term.seq(.list, &pattern), Term.seq(.list, &concrete)));
    const rest = Terms.resolve(h, tail).sequence;
    try std.testing.expectEqual(@as(usize, 1), rest.segments.len);
    try std.testing.expect(rest.segments[0].atom.number.orderAgainstScalar(2) == .eq);
}
