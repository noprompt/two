//! Abstract execution for effect inference. Branches share immutable
//! substitutions and environments within the current word's arena.
const std = @import("std");
const syntax = @import("../syntax.zig");
const load = @import("../load.zig");
const value = @import("../value.zig");
const term = @import("term.zig");
const domain = @import("shape.zig");
const summary = @import("summary.zig");
const fixpoint = @import("effect_fixpoint.zig");

const Pattern = syntax.Pattern;
const Control = syntax.Control;
const Term = term.Term;
const Terms = term.Terms;
const Shape = domain.Shape;
const Range = domain.Range;
const Segment = term.Segment;
const Kind = domain.Kind;
const Error = std.mem.Allocator.Error;

const Binding = struct {
    name: []const u8,
    object: Term,
    previous: ?*const Binding,
};

const State = struct {
    bindings: term.Substitution = null,
    env: ?*const Binding = null,
    input: Term = undefined,
    current: Term = undefined,

    fn lookup(self: State, name: []const u8) ?Term {
        var next = self.env;
        while (next) |binding| : (next = binding.previous) {
            if (std.mem.eql(u8, binding.name, name)) return binding.object;
        }
        return null;
    }
};

const Built = struct { object: Term, state: State };

const Transfer = struct {
    terms: *Terms,
    program: *const load.Program,
    project: ?*const fixpoint.Project = null,
    lenient: bool = false,

    fn alloc(self: Transfer) std.mem.Allocator {
        return self.terms.allocator;
    }

    fn fresh(self: Transfer, st: *State, shape: Shape) Error!Term {
        return self.terms.fresh(&st.bindings, shape);
    }

    fn bind(self: Transfer, st: State, name: []const u8, object: Term) Error!State {
        var next = st;
        const binding = try self.alloc().create(Binding);
        binding.* = .{ .name = name, .object = object, .previous = st.env };
        next.env = binding;
        return next;
    }

    fn normalize(self: Transfer, st: State, object: Term) Error!Term {
        return self.terms.normalize(st.bindings, object);
    }

    fn number(self: Transfer, object: value.Value) Error!Term {
        var buffer: value.integer.Buffer = undefined;
        const n = self.program.heap.intView(object, &buffer);
        return .{ .number = .{ .positive = n.positive, .limbs = try self.alloc().dupe(std.math.big.Limb, n.limbs) } };
    }

    fn key(self: Transfer, name: syntax.Name, separator: u8) Error![]const u8 {
        return std.fmt.allocPrint(self.alloc(), "{s}{c}{s}", .{ name.path, separator, name.name });
    }

    fn result(self: Transfer, st: State, object: Term) Error![]const Built {
        return self.alloc().dupe(Built, &.{.{ .object = object, .state = st }});
    }

    fn unknown(self: Transfer, st: State, shape: Shape) Error![]const Built {
        var next = st;
        const object = try self.fresh(&next, shape);
        return self.result(next, object);
    }

    fn single(self: Transfer, st: State) Error![]const State {
        return self.alloc().dupe(State, &.{st});
    }

    fn unify(self: Transfer, st: State, left: Term, right: Term) Error![]const State {
        var next = st;
        if (!try self.terms.unify(&next.bindings, left, right)) return &.{};
        return self.single(next);
    }

    fn refine(self: Transfer, st: State, object: Term, shape: Shape) Error![]const State {
        var next = st;
        if (!try self.terms.refine(&next.bindings, object, shape)) return &.{};
        return self.single(next);
    }

    fn pair(self: Transfer, left: Term, right: Term) Error!Term {
        const items = try self.alloc().create([2]Term);
        items.* = .{ left, right };
        return .{ .entry = items };
    }

    fn build(self: Transfer, p: *const Pattern, st: State) Error![]const Built {
        const allocator = self.alloc();
        var results: std.ArrayList(Built) = .empty;
        switch (p.*) {
            .word_ref => unreachable,
            .variable => |name| {
                if (st.lookup(name)) |object| return self.result(st, object);
                if (!self.lenient) return &.{};
                var next = st;
                const object = try self.fresh(&next, domain.top);
                return self.result(try self.bind(next, name, object), object);
            },
            .custom => return self.unknown(st, domain.top),
            .number => |n| return self.result(st, try self.number(n)),
            .symbol => |name| return self.result(st, .{ .symbol = try self.key(name, ':') }),
            .string => |chars| {
                const segments = try allocator.alloc(Segment, chars.len);
                for (chars, segments) |c, *segment| segment.* = .{ .atom = try self.code(c) };
                return self.result(st, Term.seq(.string, segments));
            },
            .nil => return self.result(st, Term.seq(.list, &.{})),
            .empty => return self.result(st, .{ .set = &.{} }),
            .float => return self.unknown(st, Shape.only(.float)),
            .bytes => return self.unknown(st, Shape.only(.bytes)),
            .int_type, .float_type, .language, .set_ref => return self.unknown(st, Shape.only(.set)),
            .repeat => return &.{},
            .float_width => |w| return self.build(w.pattern, st),
            .char, .list_item, .set_item, .byte, .pack, .int_width, .in => {
                const child = switch (p.*) {
                    .char, .list_item, .set_item, .byte, .in => |q| q,
                    .pack => |q| q.pattern,
                    .int_width => |q| q.pattern,
                    else => unreachable,
                };
                for (try self.build(child, st)) |built| {
                    var next = built.state;
                    const object = built.object;
                    const out: Term = switch (p.*) {
                        .char, .list_item => blk: {
                            if (p.* == .char and !try self.terms.refine(&next.bindings, object, domain.code_point)) continue;
                            break :blk Term.seq(if (p.* == .char) .string else .list, try allocator.dupe(Segment, &.{.{ .atom = object }}));
                        },
                        .set_item => .{ .set = try allocator.dupe(Term, &.{object}) },
                        .byte, .pack => try self.fresh(&next, Shape.only(.bytes)),
                        .int_width => blk: {
                            const range = try Range.width(allocator, p.int_width.width);
                            if (!try self.terms.refine(&next.bindings, object, .{ .num = range })) continue;
                            break :blk object;
                        },
                        .in => blk: {
                            const set = try self.normalize(next, object);
                            if (set == .set) {
                                for (set.set) |item| try results.append(allocator, .{ .object = item, .state = next });
                                continue;
                            }
                            break :blk try self.fresh(&next, domain.top);
                        },
                        else => unreachable,
                    };
                    try results.append(allocator, .{ .object = out, .state = next });
                }
            },
            .entry, .sized => |children| {
                for (try self.build(children[0], st)) |left| {
                    for (try self.build(children[1], left.state)) |right| {
                        try results.append(allocator, .{
                            .object = if (p.* == .entry) try self.pair(left.object, right.object) else right.object,
                            .state = right.state,
                        });
                    }
                }
            },
            .vector => |items| return self.buildItems(p, items, st, null),
            .operation => |op| return self.buildItems(p, op.items, st, null),
        }
        return results.items;
    }

    const BuiltItem = struct { object: Term, previous: ?*const BuiltItem };

    fn buildItems(self: Transfer, p: *const Pattern, children: []const *const Pattern, st: State, items: ?*const BuiltItem) Error![]const Built {
        const allocator = self.alloc();
        if (children.len != 0) {
            var results: std.ArrayList(Built) = .empty;
            for (try self.build(children[0], st)) |built| {
                const item: BuiltItem = .{ .object = built.object, .previous = items };
                try results.appendSlice(allocator, try self.buildItems(p, children[1..], built.state, &item));
            }
            return results.items;
        }
        const len = if (p.* == .vector) p.vector.len else p.operation.items.len;
        const operands = try allocator.alloc(Term, len);
        var it = items;
        var i = len;
        while (it) |item| : (it = item.previous) {
            i -= 1;
            operands[i] = item.object;
        }
        if (p.* == .vector) return self.result(st, .{ .vector = operands });
        return self.combine(p.operation.op, try self.patternKind(p), operands, st);
    }

    fn match(self: Transfer, p: *const Pattern, object: Term, st: State) Error![]const State {
        const allocator = self.alloc();
        switch (p.*) {
            .word_ref => unreachable,
            .variable => |name| {
                if (st.lookup(name)) |other| return self.unify(st, other, object);
                return self.single(try self.bind(st, name, object));
            },
            .custom => return self.single(st),
            .number => |n| return self.unify(st, try self.number(n), object),
            .symbol => |name| return self.unify(st, .{ .symbol = try self.key(name, ':') }, object),
            .empty => return self.unify(st, .{ .set = &.{} }, object),
            .float => return self.refine(st, object, Shape.only(.float)),
            .bytes => return self.refine(st, object, Shape.only(.bytes)),
            .int_type, .float_type, .language, .set_ref => return self.refine(st, object, Shape.only(.set)),
            .float_width => |w| return self.match(w.pattern, object, st),
            .int_width => |w| {
                var next = st;
                if (!try self.terms.refine(&next.bindings, object, .{ .num = try Range.width(allocator, w.width) })) return &.{};
                return self.match(w.pattern, object, next);
            },
            .byte, .pack => {
                var next = st;
                if (!try self.terms.refine(&next.bindings, object, Shape.only(.bytes))) return &.{};
                const decoded = try self.fresh(&next, domain.top);
                return self.match(if (p.* == .byte) p.byte else p.pack.pattern, decoded, next);
            },
            .sized => |ps| {
                var next = st;
                const count = try self.fresh(&next, .{ .num = .{ .lo = domain.integer(0), .hi = domain.full.hi } });
                return self.matchEach(ps[1], object, try self.match(ps[0], count, next));
            },
            .entry, .vector => {
                var next = st;
                var target = try self.normalize(next, object);
                const ps: []const *const Pattern = if (p.* == .entry) &p.entry else p.vector;
                const kind: Kind = if (p.* == .entry) .entry else .vector;
                if (target == .variable) {
                    if (!try self.terms.refine(&next.bindings, target, Shape.only(kind))) return &.{};
                    const parts = try allocator.alloc(Term, ps.len);
                    for (parts) |*slot| slot.* = try self.fresh(&next, domain.top);
                    const structure: Term = if (p.* == .entry) try self.pair(parts[0], parts[1]) else .{ .vector = parts };
                    if (!try self.terms.unify(&next.bindings, target, structure)) return &.{};
                    target = structure;
                }
                const parts: []const Term = if (p.* == .entry)
                    if (target == .entry) target.entry else return &.{}
                else if (target == .vector) target.vector else return &.{};
                if (ps.len != parts.len) return &.{};
                var states = try self.single(next);
                for (ps, parts) |child, part| states = try self.matchEach(child, part, states);
                return states;
            },
            .repeat => |r| {
                var next = st;
                const kinds = domain.Kinds.initMany(&.{ .string, .list, .set });
                const allowed: Shape = .{ .kinds = kinds };
                if (!try self.terms.refine(&next.bindings, object, allowed)) return &.{};
                const piece_shape = try (try self.terms.shapeOf(next.bindings, object)).meet(allowed, allocator);
                const piece = try self.fresh(&next, piece_shape);
                const count: Shape = .{ .num = .{ .lo = domain.integer(0), .hi = domain.full.hi } };
                const lo = try self.fresh(&next, count);
                const hi = try self.fresh(&next, count);
                const states = try self.match(r.pattern, piece, next);
                return self.matchEach(r.hi, hi, try self.matchEach(r.lo, lo, states));
            },
            .in => |set| {
                if (try self.charRange(set)) |range| {
                    var shape = Shape.only(.string);
                    shape.chars = range;
                    return self.refine(st, object, shape);
                }
                if (set.* == .set_ref) {
                    const name = try self.key(set.set_ref, '^');
                    if (!self.program.hasBuiltinSet(name)) {
                        var shape = domain.top;
                        shape.members = try allocator.dupe([]const u8, &.{name});
                        return self.refine(st, object, shape);
                    }
                }
                const sets = try self.build(set, st);
                if (sets.len == 0) return self.single(st);
                var states: std.ArrayList(State) = .empty;
                for (sets) |built| {
                    const target = try self.normalize(built.state, built.object);
                    if (target == .set) {
                        for (target.set) |item| try states.appendSlice(allocator, try self.unify(built.state, object, item));
                    } else try states.append(allocator, built.state);
                }
                return states.items;
            },
            .set_item => return self.matchSet(.disj, &.{p}, object, st),
            .nil, .list_item => return self.matchSequence(.list, &.{p}, object, st),
            .string, .char => return self.matchSequence(.string, &.{p}, object, st),
            .operation => |op| return self.matchOperation(p, op.op, op.items, object, st),
        }
    }

    fn matchEach(self: Transfer, p: *const Pattern, object: Term, states: []const State) Error![]const State {
        var results: std.ArrayList(State) = .empty;
        for (states) |st| try results.appendSlice(self.alloc(), try self.match(p, object, st));
        return results.items;
    }

    fn code(self: Transfer, c: u21) Error!Term {
        return .{ .number = .{ .limbs = try self.alloc().dupe(std.math.big.Limb, &.{c}), .positive = true } };
    }

    fn literalCharRange(self: Transfer, p: *const Pattern) Error!?Range {
        switch (p.*) {
            .set_item => |item| {
                if (item.* != .string or item.string.len != 1) return null;
                const c = (try self.code(item.string[0])).number;
                return .{ .lo = c, .hi = c };
            },
            .operation => |op| {
                if (op.op != .cat) return null;
                var range: ?Range = null;
                for (op.items) |q| range = Range.hull(range, (try self.literalCharRange(q)) orelse return null);
                return range;
            },
            else => return null,
        }
    }

    fn charRange(self: Transfer, p: *const Pattern) Error!?Range {
        switch (p.*) {
            .set_ref => |name| {
                const eval = @import("../eval.zig");
                const heap = self.program.heap;
                var ctx: eval.Context = .{ .program = self.program };
                defer if (ctx.message) |message| heap.gpa.free(message);
                const set = (eval.build(&ctx, &.{ .set_ref = name }, null) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Runtime => return null,
                }) orelse return null;
                defer heap.release(set);
                var lo: u21 = 0x10ffff;
                var hi: u21 = 0;
                if (!set.isPointer() or heap.tag(set) != .set) return null;
                switch (set.header().kind) {
                    .chars => {
                        const intervals = heap.charIntervals(set);
                        if (intervals.len == 0) return null;
                        lo = intervals[0].lo;
                        hi = intervals[intervals.len - 1].hi;
                    },
                    .set => {
                        const items = heap.arrayItems(set);
                        if (items.len == 0) return null;
                        for (items) |item| {
                            if (heap.tag(item) != .str) return null;
                            const chars = heap.strItems(item);
                            if (chars.len != 1) return null;
                            lo = @min(lo, chars[0]);
                            hi = @max(hi, chars[0]);
                        }
                    },
                    else => return null,
                }
                return .{ .lo = (try self.code(lo)).number, .hi = (try self.code(hi)).number };
            },
            else => return self.literalCharRange(p),
        }
    }

    const Category = enum { string, list, set, number, vector, float, bytes };

    fn patternKind(self: Transfer, p: *const Pattern) Error!?Category {
        return switch (p.*) {
            .float, .float_width => .float,
            .bytes, .byte, .pack => .bytes,
            .sized => |ps| self.patternKind(ps[1]),
            .vector => .vector,
            .in => |q| if (try self.charRange(q) != null) .string else null,
            .number, .int_width => .number,
            .string, .char => .string,
            .nil, .list_item => .list,
            .empty, .set_item, .int_type => .set,
            .operation => |op| blk: {
                if (op.op != .cat and op.op != .disj) break :blk .number;
                for (op.items) |q| if (try self.patternKind(q)) |k| break :blk k;
                break :blk null;
            },
            else => null,
        };
    }

    fn termKind(self: Transfer, st: State, t: Term) Error!?Category {
        return switch (try self.normalize(st, t)) {
            .sequence => |s| if (s.kind == .string) .string else .list,
            .number, .operation => .number,
            .set => .set,
            .vector => .vector,
            .variable => blk: {
                const shape = try self.terms.shapeOf(st.bindings, t);
                const relevant = shape.kinds.intersectWith(domain.Kinds.initMany(&.{ .string, .list, .set, .vector, .float, .bytes }));
                if (shape.num != null) break :blk if (relevant.count() == 0) .number else null;
                if (relevant.count() != 1) break :blk null;
                if (relevant.contains(.string)) break :blk .string;
                if (relevant.contains(.list)) break :blk .list;
                if (relevant.contains(.set)) break :blk .set;
                break :blk null;
            },
            else => null,
        };
    }

    fn combine(self: Transfer, op: syntax.Operator, pk: ?Category, ts: []const Term, st: State) Error![]const Built {
        const allocator = self.alloc();
        if (op == .cat or op == .disj) {
            var kind = pk;
            if (kind == null) for (ts) |t| {
                kind = try self.termKind(st, t);
                if (kind != null) break;
            };
            switch (kind orelse return self.unknown(st, domain.top)) {
                .string, .list => {
                    const k: term.SequenceKind = if (kind.? == .string) .string else .list;
                    var segments: std.ArrayList(Segment) = .empty;
                    var next = st;
                    for (ts) |t| {
                        const normalized = try self.normalize(next, t);
                        switch (normalized) {
                            .sequence => |s| {
                                if (s.kind != k) return &.{};
                                try segments.appendSlice(allocator, s.segments);
                            },
                            .variable => |id| {
                                if (!try self.terms.refine(&next.bindings, normalized, k.shape())) return &.{};
                                try segments.append(allocator, .{ .run = id });
                            },
                            else => return &.{},
                        }
                    }
                    return self.result(next, try self.normalize(next, Term.seq(k, segments.items)));
                },
                .number, .vector, .float => return self.combine(.add, null, ts, st),
                .bytes => return self.unknown(st, Shape.only(.bytes)),
                .set => {
                    var items: std.ArrayList(Term) = .empty;
                    for (ts) |t| {
                        const normalized = try self.normalize(st, t);
                        if (normalized != .set) return self.unknown(st, Shape.only(.set));
                        try items.appendSlice(allocator, normalized.set);
                    }
                    return self.result(st, .{ .set = items.items });
                },
            }
        }
        const arithmetic = numericOperator(op);
        var results: std.ArrayList(Built) = .empty;
        var numeric = st;
        for (ts) |t| {
            if (!try self.terms.refine(&numeric.bindings, t, domain.any_num)) break;
        } else {
            const n = try self.normalize(numeric, .{ .operation = .{ .op = arithmetic, .operands = ts } });
            try results.append(allocator, .{ .object = n, .state = numeric });
        }
        if (op == .add or op == .mul) {
            const normalized = try allocator.alloc(Term, ts.len);
            var vector_count: usize = 0;
            var vector: []const Term = &.{};
            var equal_lengths = true;
            var maybe_vector = false;
            for (ts, normalized) |t, *out| {
                out.* = try self.normalize(st, t);
                if (out.* == .vector) {
                    equal_lengths = equal_lengths and (vector_count == 0 or vector.len == out.vector.len);
                    vector_count += 1;
                    vector = out.vector;
                }
                maybe_vector = maybe_vector or (try self.terms.shapeOf(st.bindings, t)).kinds.contains(.vector);
            }
            if ((op == .add and vector_count != 0 and vector_count == ts.len and equal_lengths) or (op == .mul and vector_count == 1)) {
                try results.appendSlice(allocator, try self.vectorComponents(op, normalized, vector.len, 0, st, null));
            } else if (maybe_vector) try results.appendSlice(allocator, try self.unknown(st, Shape.only(.vector)));
        }
        var float_state = st;
        for (ts) |t| {
            if (!try self.terms.refine(&float_state.bindings, t, Shape.only(.float))) break;
        } else try results.appendSlice(allocator, try self.unknown(float_state, Shape.only(.float)));
        return results.items;
    }

    fn vectorComponents(self: Transfer, op: syntax.Operator, ts: []const Term, len: usize, index: usize, st: State, items: ?*const BuiltItem) Error![]const Built {
        const allocator = self.alloc();
        if (index == len) {
            const vector = try allocator.alloc(Term, len);
            var it = items;
            var i = len;
            while (it) |item| : (it = item.previous) {
                i -= 1;
                vector[i] = item.object;
            }
            return self.result(st, .{ .vector = vector });
        }
        const operands = try allocator.alloc(Term, ts.len);
        var i: usize = 0;
        for (ts) |t| {
            if (op == .mul and t == .vector) {
                operands[ts.len - 1] = t.vector[index];
            } else {
                operands[i] = if (t == .vector) t.vector[index] else t;
                i += 1;
            }
        }
        var results: std.ArrayList(Built) = .empty;
        for (try self.combine(op, null, operands, st)) |built| {
            const item: BuiltItem = .{ .object = built.object, .previous = items };
            try results.appendSlice(allocator, try self.vectorComponents(op, ts, len, index + 1, built.state, &item));
        }
        return results.items;
    }

    fn matchOperation(self: Transfer, p: *const Pattern, op: syntax.Operator, ps: []const *const Pattern, t: Term, st: State) Error![]const State {
        const kind: ?Category = if (op == .cat or op == .disj)
            (try self.patternKind(p)) orelse try self.termKind(st, t)
        else
            .number;
        const allocator = self.alloc();
        switch (kind orelse return self.matchUnknown(ps, domain.top, try self.single(st))) {
            .string => return self.matchSequence(.string, ps, t, st),
            .list => return self.matchSequence(.list, ps, t, st),
            .set => return self.matchSet(op, ps, t, st),
            .bytes => return self.matchUnknown(ps, Shape.only(.bytes), try self.refine(st, t, Shape.only(.bytes))),
            .number, .vector, .float => {
                var states: std.ArrayList(State) = .empty;
                if (kind == .number) {
                    var next = st;
                    if (try self.terms.refine(&next.bindings, t, domain.any_num)) {
                        try states.appendSlice(allocator, try self.matchNumber(numericOperator(op), ps, t, next));
                    }
                }
                if (kind == .float and !hasInt(p)) {
                    try self.matchArithmeticKind(p, t, st, .float, &states);
                }
                if (op != .max and op != .min) {
                    try self.matchArithmeticKind(p, t, st, .vector, &states);
                }
                if (kind == .number and !hasInt(p)) {
                    try self.matchArithmeticKind(p, t, st, .float, &states);
                }
                return states.items;
            },
        }
    }

    fn matchArithmeticKind(self: Transfer, p: *const Pattern, t: Term, st: State, kind: Kind, states: *std.ArrayList(State)) Error!void {
        for (try self.refine(st, t, Shape.only(kind))) |next| {
            try states.append(self.alloc(), try self.bindPattern(p, next, false, false));
        }
    }

    fn matchUnknown(self: Transfer, ps: []const *const Pattern, shape: Shape, initial: []const State) Error![]const State {
        var states = initial;
        for (ps) |p| {
            var results: std.ArrayList(State) = .empty;
            for (states) |st| {
                var next = st;
                const object = try self.fresh(&next, shape);
                try results.appendSlice(self.alloc(), try self.match(p, object, next));
            }
            states = results.items;
        }
        return states;
    }

    fn matchNumber(self: Transfer, op: term.Operator, ps: []const *const Pattern, t: Term, st: State) Error![]const State {
        const operands = try self.alloc().alloc(Term, ps.len);
        const pending = try self.alloc().alloc(bool, ps.len);
        var next = st;
        for (ps, operands, pending) |p, *operand, *wait| {
            const built = try self.build(p, next);
            wait.* = built.len != 1;
            if (wait.*) {
                const range: Range = if (p.* == .int_width)
                    try Range.width(self.alloc(), p.int_width.width)
                else
                    .{ .lo = domain.integer(0), .hi = domain.full.hi };
                operand.* = try self.fresh(&next, .{ .num = range });
            } else {
                next = built[0].state;
                operand.* = built[0].object;
            }
        }
        var states = try self.unify(next, t, .{ .operation = .{ .op = op, .operands = operands } });
        for (ps, operands, pending) |p, operand, wait| {
            if (wait) states = try self.matchEach(p, operand, states);
        }
        return states;
    }

    fn bindPattern(self: Transfer, p: *const Pattern, st: State, writes: bool, overwrite: bool) Error!State {
        switch (p.*) {
            .variable => |name| {
                if (!overwrite and st.lookup(name) != null) return st;
                var next = st;
                const t = try self.fresh(&next, domain.top);
                return self.bind(next, name, t);
            },
            .char, .list_item, .set_item, .byte => |q| return self.bindPattern(q, st, writes, overwrite),
            .in => |q| return if (writes) self.bindPattern(q, st, writes, overwrite) else st,
            .int_width => |w| return self.bindPattern(w.pattern, st, writes, overwrite),
            .float_width => |w| return self.bindPattern(w.pattern, st, writes, overwrite),
            .pack => |q| return self.bindPattern(q.pattern, st, writes, overwrite),
            .sized, .entry => |ps| return self.bindPatterns(&ps, st, writes, overwrite),
            .vector => |ps| return if (writes) st else self.bindPatterns(ps, st, writes, overwrite),
            .operation => |o| return self.bindPatterns(o.items, st, writes, overwrite),
            else => return st,
        }
    }

    fn bindPatterns(self: Transfer, ps: []const *const Pattern, st: State, writes: bool, overwrite: bool) Error!State {
        var next = st;
        for (ps) |p| next = try self.bindPattern(p, next, writes, overwrite);
        return next;
    }

    const Piece = union(enum) { literal: Term, pattern: *const Pattern, range: Range, flex: *const Pattern };

    fn sequencePieces(self: Transfer, k: term.SequenceKind, ps: []const *const Pattern, pieces: *std.ArrayList(Piece)) Error!void {
        const allocator = self.alloc();
        for (ps) |p| {
            switch (p.*) {
                .string => |chars| for (chars) |c| {
                    try pieces.append(allocator, .{ .literal = try self.code(c) });
                },
                .char, .list_item => |q| try pieces.append(allocator, .{ .pattern = q }),
                .nil => {},
                .operation => |op| if (op.op == .cat) {
                    try self.sequencePieces(k, op.items, pieces);
                } else try pieces.append(allocator, .{ .flex = p }),
                .in => |q| {
                    if (k == .string) {
                        if (try self.charRange(q)) |range| {
                            try pieces.append(allocator, .{ .range = range });
                            continue;
                        }
                    }
                    try pieces.append(allocator, .{ .flex = p });
                },
                else => try pieces.append(allocator, .{ .flex = p }),
            }
        }
    }

    fn matchSequence(self: Transfer, k: term.SequenceKind, ps: []const *const Pattern, t: Term, st: State) Error![]const State {
        var pcs: std.ArrayList(Piece) = .empty;
        try self.sequencePieces(k, ps, &pcs);
        const target = try self.normalize(st, t);
        switch (target) {
            .sequence => |s| {
                if (s.kind != k) return &.{};
                return self.sequenceEnds(k, pcs.items, s.segments, st, false);
            },
            .variable => {
                var next = st;
                if (!try self.terms.refine(&next.bindings, target, k.shape())) return &.{};
                const shape = try (try self.terms.shapeOf(next.bindings, target)).meet(k.shape(), self.alloc());
                const run = try self.fresh(&next, shape);
                const segments = [_]Segment{.{ .run = run.variable }};
                const owned = try self.alloc().dupe(Segment, &segments);
                if (!try self.terms.unify(&next.bindings, target, Term.seq(k, owned))) return &.{};
                return self.sequenceEnds(k, pcs.items, owned, next, false);
            },
            else => return &.{},
        }
    }

    fn matchAtom(self: Transfer, k: term.SequenceKind, piece: Piece, atom: Term, st: State) Error![]const State {
        var next = st;
        if (k == .string and !try self.terms.refine(&next.bindings, atom, domain.code_point)) return &.{};
        return switch (piece) {
            .literal => |t| self.unify(next, t, atom),
            .pattern => |p| self.match(p, atom, next),
            .range => |range| self.refine(next, atom, .{ .num = range }),
            .flex => unreachable,
        };
    }

    fn sequenceEnds(self: Transfer, k: term.SequenceKind, pcs: []const Piece, ss: []const Segment, st: State, reverse: bool) Error![]const State {
        if (pcs.len != 0) {
            const piece = pcs[if (reverse) pcs.len - 1 else 0];
            if (piece != .flex) {
                const rest = if (reverse) pcs[0 .. pcs.len - 1] else pcs[1..];
                return self.takeAtom(k, piece, rest, ss, st, reverse);
            }
        }
        if (!reverse) return self.sequenceEnds(k, pcs, ss, st, true);
        if (pcs.len == 0) return self.unify(st, Term.seq(k, ss), Term.seq(k, &.{}));
        if (pcs.len == 1) return self.match(pcs[0].flex, try self.normalize(st, Term.seq(k, ss)), st);

        const flat = try self.terms.flat(st.bindings, ss);
        var fixed = true;
        for (flat) |segment| fixed = fixed and segment == .atom;
        var states = try self.single(st);
        for (pcs) |piece| {
            var results: std.ArrayList(State) = .empty;
            for (states) |state| {
                var next = state;
                if (piece == .flex) {
                    const run = try self.fresh(&next, k.shape());
                    try results.appendSlice(self.alloc(), try self.match(piece.flex, run, next));
                } else if (fixed) {
                    for (flat) |segment| try results.appendSlice(self.alloc(), try self.matchAtom(k, piece, segment.atom, next));
                } else {
                    const atom = try self.fresh(&next, if (k == .string) domain.code_point else domain.top);
                    try results.appendSlice(self.alloc(), try self.matchAtom(k, piece, atom, next));
                }
            }
            states = results.items;
        }
        return states;
    }

    fn takeAtom(self: Transfer, k: term.SequenceKind, piece: Piece, pcs: []const Piece, ss: []const Segment, st: State, reverse: bool) Error![]const State {
        const flat = try self.terms.flat(st.bindings, ss);
        if (flat.len == 0) return &.{};
        const head = flat[if (reverse) flat.len - 1 else 0];
        const rest = if (reverse) flat[0 .. flat.len - 1] else flat[1..];
        const allocator = self.alloc();
        var states: std.ArrayList(State) = .empty;
        switch (head) {
            .atom => |atom| {
                for (try self.matchAtom(k, piece, atom, st)) |next| {
                    try states.appendSlice(allocator, try self.sequenceEnds(k, pcs, rest, next, reverse));
                }
            },
            .run => |id| {
                const variable: Term = .{ .variable = id };
                for (try self.unify(st, variable, Term.seq(k, &.{}))) |next| {
                    try states.appendSlice(allocator, try self.takeAtom(k, piece, pcs, rest, next, reverse));
                }
                const shape = try (try self.terms.shapeOf(st.bindings, variable)).meet(k.shape(), allocator);
                const atom_shape: Shape = switch (k) {
                    .string => .{ .num = shape.chars },
                    .list => if (shape.elem) |element| element.* else domain.top,
                };
                if (atom_shape.isEmpty()) return states.items;
                var next = st;
                const atom = try self.fresh(&next, atom_shape);
                const run = try self.fresh(&next, shape);
                const a: Segment = .{ .atom = atom };
                const r: Segment = .{ .run = run.variable };
                const parts = try allocator.dupe(Segment, if (reverse) &.{ r, a } else &.{ a, r });
                if (try self.terms.unify(&next.bindings, variable, Term.seq(k, parts))) {
                    const remaining = try std.mem.concat(allocator, Segment, if (reverse) &.{ rest, &.{r} } else &.{ &.{r}, rest });
                    for (try self.matchAtom(k, piece, atom, next)) |matched| {
                        try states.appendSlice(allocator, try self.sequenceEnds(k, pcs, remaining, matched, reverse));
                    }
                }
            },
        }
        return states.items;
    }

    fn setPieces(self: Transfer, ps: []const *const Pattern, fixed: *std.ArrayList(*const Pattern), flex: *std.ArrayList(*const Pattern)) Error!void {
        for (ps) |p| {
            switch (p.*) {
                .set_item => |q| try fixed.append(self.alloc(), q),
                .empty => {},
                .operation => |op| if (op.op == .cat or op.op == .disj) {
                    try self.setPieces(op.items, fixed, flex);
                } else try flex.append(self.alloc(), p),
                else => try flex.append(self.alloc(), p),
            }
        }
    }

    fn matchSet(self: Transfer, op: syntax.Operator, ps: []const *const Pattern, t: Term, st: State) Error![]const State {
        var fixed: std.ArrayList(*const Pattern) = .empty;
        var flex: std.ArrayList(*const Pattern) = .empty;
        try self.setPieces(ps, &fixed, &flex);
        const target = try self.normalize(st, t);
        if (target == .set) return self.pickSet(op, fixed.items, flex.items, target.set, st);
        if (target != .variable) return &.{};
        var next = st;
        const shape = Shape.only(.set);
        if (!try self.terms.refine(&next.bindings, target, shape)) return &.{};
        const items = try self.alloc().alloc(Term, fixed.items.len);
        for (items) |*item| item.* = try self.fresh(&next, domain.top);
        if (flex.items.len == 0 and !try self.terms.unify(&next.bindings, target, .{ .set = items })) return &.{};
        var states = try self.single(next);
        for (fixed.items, items) |p, item| states = try self.matchEach(p, item, states);
        return self.matchUnknown(flex.items, shape, states);
    }

    fn pickSet(self: Transfer, op: syntax.Operator, fixed: []const *const Pattern, flex: []const *const Pattern, items: []const Term, st: State) Error![]const State {
        if (fixed.len == 0) {
            if (flex.len == 0) return if (items.len == 0 or op == .cat) self.single(st) else &.{};
            return self.matchUnknown(flex[1..], Shape.only(.set), try self.match(flex[0], .{ .set = items }, st));
        }
        var states: std.ArrayList(State) = .empty;
        for (items, 0..) |item, i| {
            const rest = if (op == .cat) items else try std.mem.concat(self.alloc(), Term, &.{ items[0..i], items[i + 1 ..] });
            for (try self.match(fixed[0], item, st)) |next| {
                try states.appendSlice(self.alloc(), try self.pickSet(op, fixed[1..], flex, rest, next));
            }
        }
        return states.items;
    }

    fn execute(self: Transfer, c: *const Control, initial: []const State, stack: []const []const u8) Error![]const State {
        const states = try self.shrinkStates(initial);
        const allocator = self.alloc();
        var results: std.ArrayList(State) = .empty;
        switch (c.*) {
            .comment, .new => return states,
            .die => return &.{},
            .group, .one, .any, .all => |child| return self.execute(child, states, stack),
            .job => |child| {
                _ = try self.execute(child, states, stack);
                for (states) |st| {
                    var next = st;
                    next.current = try self.fresh(&next, Shape.only(.handle));
                    try results.append(allocator, next);
                }
            },
            .block => |child| {
                for (states) |st| {
                    var initial_block = st;
                    initial_block.env = null;
                    for (try self.execute(child, &.{initial_block}, stack)) |block_result| {
                        var next = block_result;
                        next.env = st.env;
                        try results.append(allocator, next);
                    }
                }
            },
            .sequence => |children| {
                var current = states;
                for (children) |child| current = try self.execute(child, current, stack);
                return current;
            },
            .alternative, .soft_cut => |children| {
                for (children) |child| try results.appendSlice(allocator, try self.execute(child, states, stack));
            },
            .get => |p| for (states) |st| {
                for (try self.build(p, st)) |built| {
                    var next = built.state;
                    next.current = built.object;
                    try results.append(allocator, next);
                }
            },
            .set => |p| for (states) |st| try results.appendSlice(allocator, try self.match(p, st.current, st)),
            .exe => |name| return self.call(name, states, stack),
        }
        return results.items;
    }

    fn call(self: Transfer, name: syntax.Name, states: []const State, stack: []const []const u8) Error![]const State {
        const allocator = self.alloc();
        const word = try self.key(name, '.');
        const body = self.program.word(word);
        var results: std.ArrayList(State) = .empty;
        if (body != null and body.? == .inline_body) {
            var depth: usize = 0;
            for (stack) |active| depth += @intFromBool(std.mem.eql(u8, active, word));
            if (depth < 2) return self.execute(body.?.inline_body, states, try std.mem.concat(allocator, []const u8, &.{ stack, &.{word} }));
            for (states) |st| {
                var next = st;
                next.current = try self.fresh(&next, domain.top);
                next = try self.inlineWrites(body.?.inline_body, next, &.{word});
                try results.append(allocator, next);
            }
        } else {
            const entries = if (body != null and body.? != .native)
                if (self.project) |project| project.lookup(word) else &.{}
            else
                try self.native(word);
            for (states) |st| for (entries) |entry| {
                const copy = try summary.copyEntry(self.program.heap.gpa, self.terms, st.bindings, entry, false);
                var next = st;
                next.bindings = copy.bindings;
                if (try self.terms.unify(&next.bindings, st.current, copy.input)) {
                    next.current = copy.output;
                    try results.append(allocator, next);
                }
            };
        }
        return results.items;
    }

    fn inlineWrites(self: Transfer, c: *const Control, st: State, seen: []const []const u8) Error!State {
        switch (c.*) {
            .set => |p| return self.bindPattern(p, st, true, true),
            .sequence, .alternative, .soft_cut => |children| {
                var next = st;
                for (children) |child| next = try self.inlineWrites(child, next, seen);
                return next;
            },
            .group, .one, .any, .all => |child| return self.inlineWrites(child, st, seen),
            .exe => |name| {
                const key_name = try self.key(name, '.');
                for (seen) |key_seen| if (std.mem.eql(u8, key_seen, key_name)) return st;
                if (self.program.word(key_name)) |body| {
                    if (body == .inline_body) return self.inlineWrites(body.inline_body, st, try std.mem.concat(self.alloc(), []const u8, &.{ seen, &.{key_name} }));
                }
            },
            else => {},
        }
        return st;
    }

    fn list(self: Transfer, items: []const Term) Error!Term {
        const segments = try self.alloc().alloc(Segment, items.len);
        for (items, segments) |t, *segment| segment.* = .{ .atom = t };
        return Term.seq(.list, segments);
    }

    fn native(self: Transfer, word: []const u8) Error![]const summary.Entry {
        var st: State = .{};
        const input = try self.fresh(&st, domain.top);
        const string = Shape.only(.string);
        const count: Shape = .{ .num = .{ .lo = domain.integer(0), .hi = domain.full.hi } };
        var outputs: std.ArrayList(Term) = .empty;
        const allocator = self.alloc();
        if (std.mem.startsWith(u8, word, "std/io.!")) {
            const name = word["std/io.!".len..];
            const ok: Term = .{ .symbol = "std/io:ok" };
            if (same(name, "print")) {
                try outputs.append(allocator, input);
            } else {
                if (oneOf(name, &.{ "open", "stdin", "stdout", "stderr" })) {
                    try outputs.append(allocator, try self.list(&.{ ok, try self.fresh(&st, Shape.only(.handle)) }));
                } else if (same(name, "read")) {
                    const cp = try self.fresh(&st, domain.code_point);
                    const character = Term.seq(.string, try allocator.dupe(Segment, &.{.{ .atom = cp }}));
                    try outputs.append(allocator, try self.list(&.{ ok, character }));
                    try outputs.append(allocator, try self.list(&.{.{ .symbol = "std/io:end" }}));
                } else if (oneOf(name, &.{ "unread", "write", "flush", "close" })) {
                    try outputs.append(allocator, try self.list(&.{ok}));
                } else return &.{};
                try outputs.append(allocator, try self.list(&.{ .{ .symbol = "std/io:error" }, try self.fresh(&st, string) }));
            }
        } else if (same(word, "std/os.!args")) {
            var shape = Shape.only(.list);
            shape.elem = try string.store(allocator);
            try outputs.append(allocator, try self.fresh(&st, shape));
        } else if (same(word, "std/os.!cwd")) {
            try outputs.append(allocator, try self.fresh(&st, string));
        } else if (same(word, "std/os.!env")) {
            try outputs.append(allocator, try self.list(&.{ .{ .symbol = "std/os:ok" }, try self.fresh(&st, string) }));
            try outputs.append(allocator, try self.list(&.{.{ .symbol = "std/os:none" }}));
        } else if (same(word, "std/proc.!run")) {
            const status = try self.fresh(&st, .{ .num = Range.constant(0, 255) });
            const out = try self.fresh(&st, string);
            const err = try self.fresh(&st, string);
            try outputs.append(allocator, try self.list(&.{ .{ .symbol = "std/proc:ok" }, status, out, err }));
            try outputs.append(allocator, try self.list(&.{ .{ .symbol = "std/proc:error" }, try self.fresh(&st, string) }));
        } else {
            const shape: Shape = blk: {
                if (same(word, "std/vec.size")) break :blk count;
                if (same(word, "std/vec.dot")) break :blk .{ .num = domain.full, .kinds = domain.Kinds.initOne(.float) };
                if (same(word, "std/vec.at")) break :blk domain.top;
                if (same(word, "std/vec.list")) break :blk Shape.only(.list);
                if (oneOf(word, &.{ "std/vec.with", "std/vec.cross", "std/vec.matmul", "std/vec.transpose", "std/vec.zeros", "std/vec.identity", "std/vec.from" })) break :blk Shape.only(.vector);
                for ([_][]const u8{ "std/float.", "std/text.", "std/int.", "std/fs.", "std/path.", "std/time.", "std/bytes.", "std/bits.", "std/net.", "std/job." }) |prefix| {
                    if (word.len > prefix.len and std.mem.startsWith(u8, word, prefix)) break :blk domain.top;
                }
                return &.{};
            };
            try outputs.append(allocator, try self.fresh(&st, shape));
        }
        const entries = try allocator.alloc(summary.Entry, outputs.items.len);
        for (outputs.items, entries) |output, *entry| entry.* = .{ .bindings = st.bindings, .input = input, .output = output };
        return entries;
    }

    fn shrinkStates(self: Transfer, states: []const State) Error![]const State {
        return shrink(self, states);
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn oneOf(name: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (same(name, choice)) return true;
    return false;
}

fn numericOperator(op: syntax.Operator) term.Operator {
    return switch (op) {
        .cat, .disj, .add => .add,
        .mul => .mul,
        .min => .min,
        .max => .max,
    };
}

fn hasInt(p: *const Pattern) bool {
    switch (p.*) {
        .number, .int_width => return true,
        .float_width => |w| return hasInt(w.pattern),
        .operation => |op| for (op.items) |q| {
            if (hasInt(q)) return true;
        },
        else => {},
    }
    return false;
}

pub const Runner = struct {
    program: *const load.Program,

    pub fn runWord(self: Runner, terms: *Terms, project: ?*const fixpoint.Project, body: syntax.Body) Error![]const summary.Entry {
        const transfer: Transfer = .{ .terms = terms, .program = self.program, .project = project, .lenient = body == .inline_body };
        var st: State = .{};
        st.input = try transfer.fresh(&st, domain.top);
        st.current = st.input;
        const control: Control = switch (body) {
            .block => |c| .{ .block = c },
            .inline_body => |c| c.*,
            .native => return &.{},
        };
        const states = try transfer.shrinkStates(try transfer.execute(&control, &.{st}, &.{}));
        const entries = try terms.allocator.alloc(summary.Entry, states.len);
        for (states, entries) |state, *entry| {
            entry.* = try summary.copyEntry(self.program.heap.gpa, terms, null, .{
                .bindings = state.bindings,
                .input = state.input,
                .output = state.current,
            }, true);
        }
        return entries;
    }
};

fn shrink(self: Transfer, states: []const State) Error![]const State {
    const limit = 24;
    if (states.len <= limit) return states;
    const allocator = self.alloc();
    var keys: std.ArrayList([]const u8) = .empty;
    for (states) |st| {
        var next = st.env;
        while (next) |binding| : (next = binding.previous) {
            if (!oneOf(binding.name, keys.items)) try keys.append(allocator, binding.name);
        }
    }
    std.mem.sort([]const u8, keys.items, {}, textLess);
    const Packed = struct {
        bindings: term.Substitution,
        terms: []const Term,
        skeleton: []const u8,
    };
    const packed_states = try allocator.alloc(Packed, states.len);
    const reduce = @import("effect_reduce.zig");
    for (states, packed_states) |st, *slot| {
        var next = st;
        const items = try allocator.alloc(Term, keys.items.len + 2);
        items[0] = next.input;
        items[1] = next.current;
        for (keys.items, items[2..]) |name, *item| item.* = next.lookup(name) orelse try self.fresh(&next, domain.top);
        slot.* = .{
            .bindings = next.bindings,
            .terms = items,
            .skeleton = try reduce.skeleton(self.terms.*, .{ .bindings = next.bindings, .input = items[0], .output = items[1] }),
        };
    }
    var len = packed_states.len;
    while (len > limit) {
        var i: usize = 0;
        var j: usize = 1;
        search: for (0..len) |a| {
            for (a + 1..len) |b| {
                if (same(packed_states[a].skeleton, packed_states[b].skeleton)) {
                    i = a;
                    j = b;
                    break :search;
                }
            }
        }
        const left = packed_states[i];
        const right = packed_states[j];
        const merged = try summary.mergeTerms(self.program.heap.gpa, self.terms, left.bindings, left.terms, right.bindings, right.terms);
        std.mem.copyBackwards(Packed, packed_states[1 .. i + 1], packed_states[0..i]);
        std.mem.copyForwards(Packed, packed_states[j .. len - 1], packed_states[j + 1 .. len]);
        packed_states[0] = .{
            .bindings = merged.bindings,
            .terms = merged.items,
            .skeleton = try reduce.skeleton(self.terms.*, .{ .bindings = merged.bindings, .input = merged.items[0], .output = merged.items[1] }),
        };
        len -= 1;
    }
    const result = try allocator.alloc(State, len);
    for (packed_states[0..len], result) |packed_state, *st| {
        st.* = .{ .bindings = packed_state.bindings, .input = packed_state.terms[0], .current = packed_state.terms[1] };
        for (keys.items, packed_state.terms[2..]) |name, object| st.* = try self.bind(st.*, name, object);
    }
    return result;
}

fn textLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "controls and compound patterns transfer as in OCaml" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var program = load.Program.init(gpa, &heap);
    defer {
        program.deinit();
        std.testing.expectEqual(@as(usize, 0), heap.live) catch @panic("effect transfer retained a value");
    }
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(gpa);
    const source =
        \\.get { get [("ab" :tag) <1 2> 42 1.0] }
        \\.set { set [?'x ?'x] get ?'x }
        \\.nothing { /// [] }
        \\.die { die [] }
        \\.all { all (get 1 | get 2) }
        \\.any { any (get 1 | get 2) }
        \\.one { one (get 1 | get 2) }
        \\!job { job (get 1) }
        \\.new { new [] }
        \\.sequence { set ?'x get [?'x] }
        \\.soft { get 1 ; get 2 }
        \\.local (set ?'x)
        \\.call { exe .local get ?'x }
        \\.block { exe .sequence }
        \\.width { set ?'n^u8 get ?'n + 1 }
        \\.split { set "a" . ?'rest . "b" get ?'rest }
        \\.member { set in({:a :b}) get [] }
        \\.set-split { set {?'x} \. ?'rest get [?'x ?'rest] }
        \\.entry { set (?'x ?'y) get (?'y ?'x) }
        \\.vector { set <?'x ?'y> get <?'y ?'x> + <1 2> }
        \\req std/ascii
        \\req std/io
        \\.bytes { get x"00000001" set u32be(?'n) get byte(?'n) }
        \\.chars { set in(std/ascii^digit) }
        \\.sized { get "hello" set sized(?'n ?'s) get ?'n }
        \\.repeat { set many([?'x] ?'lo ?'hi) get [?'x ?'lo ?'hi] }
        \\.language { get ^("ab" . many("c")) }
        \\.float { set ?'x^f32 get ?'x + 1.0 }
        \\.empty { set {} get [] }
        \\.vector-constant { get <1 2> + <3 4> }
        \\!native { exe std/io!print }
        \\.recursive (set ?'saved | exe .recursive)
        \\.recursive-call { exe .recursive get ?'saved }
        \\.scoped { set ?'x { set 7 get [] } get ?'x }
        \\.get-set-width { get [^i8 ^f32 char(65) 7^u8] }
        \\.comment { get 3 /// "comment"
        \\           /// [] }
        \\.crowded { (get 0 set ?'x | get 1 set ?'x | get 2 set ?'x | get 3 set ?'x | get 4 set ?'x | get 5 set ?'x | get 6 set ?'x
        \\                  | get 7 set ?'x | get 8 set ?'x | get 9 set ?'x | get 10 set ?'x | get 11 set ?'x | get 12 set ?'x | get 13 set ?'x
        \\                  | get 14 set ?'x | get 15 set ?'x | get 16 set ?'x | get 17 set ?'x | get 18 set ?'x | get 19 set ?'x | get 20 set ?'x
        \\                  | get 21 set ?'x | get 22 set ?'x | get 23 set ?'x | get 24 set ?'x | get 25 set ?'x | get 26 set ?'x | get 27 set ?'x) get [?'x] }
        \\
    ;
    try program.addSource("transfer", try syntax.parseProgram(gpa, &heap, source, &diag));
    var load_diag: load.Diagnostic = .{};
    defer load_diag.deinit(gpa);
    try (@import("../load/resolve.zig").Resolver{ .program = &program, .allocator = gpa, .diag = &load_diag }).resolve();
    var project = try fixpoint.solve(gpa, &program, Runner{ .program = &program });
    defer project.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try project.write(&out.writer);
    // Captured with the OCaml --effects command.
    const expected =
        \\transfer.!job
        \\    {(?'a ?'b)}
        \\transfer.!native
        \\    {(?'a ?'a)}
        \\transfer.all
        \\    {(?'a 1)
        \\     (?'a 2)}
        \\transfer.any
        \\    {(?'a 1)
        \\     (?'a 2)}
        \\transfer.block
        \\    {(?'a [?'a])}
        \\transfer.bytes
        \\    {(?'a ?'b)}
        \\transfer.call
        \\    {(?'a ?'a)}
        \\transfer.chars
        \\    {((?'a . "") ?'a)}
        \\transfer.comment
        \\    {(?'a 3)}
        \\transfer.crowded
        \\    {(?'a [?'b^u8])}
        \\transfer.die
        \\    {}
        \\transfer.empty
        \\    {({} [])}
        \\transfer.entry
        \\    {((?'a ?'b) (?'b ?'a))}
        \\transfer.float
        \\    {(?'a ?'b)
        \\     (?'a^f64 ?'b^f64)}
        \\transfer.get
        \\    {(?'a [("ab" transfer:tag) <1 2> 42 ?'b^f64])}
        \\transfer.get-set-width
        \\    {(?'a [(?'b . {}) (?'c . {}) "A" 7])}
        \\transfer.language
        \\    {(?'a (?'b . {}))}
        \\transfer.local
        \\    {(?'a ?'a)}
        \\transfer.member
        \\    {(transfer:a [])
        \\     (transfer:b [])}
        \\transfer.new
        \\    {(?'a ?'a)}
        \\transfer.nothing
        \\    {(?'a ?'a)}
        \\transfer.one
        \\    {(?'a 1)
        \\     (?'a 2)}
        \\transfer.recursive
        \\    {(?'a ?'b)}
        \\transfer.recursive-call
        \\    {(?'a ?'b)}
        \\transfer.repeat
        \\    {(?'a [?'b (?'c + 0) (?'d + 0)])}
        \\transfer.scoped
        \\    {(7 7)}
        \\transfer.sequence
        \\    {(?'a [?'a])}
        \\transfer.set
        \\    {([?'a ?'a] ?'a)}
        \\transfer.set-split
        \\    {((?'a . {}) [?'b (?'c . {})])}
        \\transfer.sized
        \\    {(?'a (?'b + 0))}
        \\transfer.soft
        \\    {(?'a 1)
        \\     (?'a 2)}
        \\transfer.split
        \\    {(("a" . ?'a . "b") ?'a)}
        \\transfer.vector
        \\    {(<?'a ?'b> <(?'b + 1) ?'c>)
        \\     (<?'a ?'b> <?'c (?'a + 2)>)
        \\     (<?'a ?'b> <?'c ?'d>)}
        \\transfer.vector-constant
        \\    {(?'a <4 6>)}
        \\transfer.width
        \\    {(?'a^u8 (?'a + 1))}
        \\
    ;
    try std.testing.expectEqualStrings(expected, out.written());
}
