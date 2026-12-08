//! Copy effect entries between substitutions while preserving shared variables.
//! A summary can outlive the evaluation arena that produced it.
const std = @import("std");
const domain = @import("shape.zig");
const term = @import("term.zig");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Term = term.Term;
const Terms = term.Terms;
const Substitution = term.Substitution;
const Shape = domain.Shape;
const Range = domain.Range;
const Int = std.math.big.int.Const;

pub const Entry = struct {
    bindings: Substitution,
    input: Term,
    output: Term,
};

const max_depth = 6;
const max_atoms = 32;

fn copyInt(allocator: Allocator, n: Int) Error!Int {
    return .{ .limbs = try allocator.dupe(std.math.big.Limb, n.limbs), .positive = n.positive };
}

fn copyRange(allocator: Allocator, r: ?Range) Error!?Range {
    const bounds = r orelse return null;
    return .{ .lo = try copyInt(allocator, bounds.lo), .hi = try copyInt(allocator, bounds.hi) };
}

fn copyNames(allocator: Allocator, names: []const []const u8) Error![]const []const u8 {
    if (names.len == 0) return &.{};
    const owned = try allocator.alloc([]const u8, names.len);
    for (names, owned) |name, *dest| dest.* = try allocator.dupe(u8, name);
    return owned;
}

fn copyShape(allocator: Allocator, shape: Shape) Error!Shape {
    var owned = shape;
    owned.num = try copyRange(allocator, shape.num);
    owned.chars = try copyRange(allocator, shape.chars);
    owned.members = try copyNames(allocator, shape.members);
    if (shape.sym == .finite) owned.sym = .{ .finite = try copyNames(allocator, shape.sym.finite) };
    if (shape.elem) |element| owned.elem = try (try copyShape(allocator, element.*)).store(allocator);
    return owned;
}

fn repeatedSequence(current: term.Sequence, ancestors: []const ?term.Sequence) bool {
    var open = false;
    for (current.segments) |s| open = open or s == .run;
    if (!open) return false;
    for (ancestors) |ancestor| {
        const previous = ancestor orelse continue;
        if (previous.kind != current.kind or previous.segments.len != current.segments.len) continue;
        for (previous.segments, current.segments) |a, b| {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) break;
        } else return true;
    }
    return false;
}

const Copier = struct {
    scratch: Terms,
    src: Substitution,
    dest: *Terms,
    bindings: Substitution,
    truncate: bool,
    variables: std.AutoHashMapUnmanaged(term.Variable, Term) = .empty,

    fn fresh(self: *Copier, shape: Shape) Error!Term {
        return self.dest.fresh(&self.bindings, try copyShape(self.dest.allocator, shape));
    }

    fn copy(self: *Copier, original: Term, ancestors: []const ?term.Sequence) Error!Term {
        const t = try self.scratch.normalize(self.src, original);
        const alloc = self.dest.allocator;
        switch (t) {
            .variable => |id| {
                const slot = try self.variables.getOrPut(self.scratch.allocator, id);
                if (!slot.found_existing) slot.value_ptr.* = try self.fresh(try self.scratch.shapeOf(self.src, t));
                return slot.value_ptr.*;
            },
            .number => |n| return .{ .number = try copyInt(alloc, n) },
            .symbol => |s| return .{ .symbol = try alloc.dupe(u8, s) },
            else => {},
        }
        const sequence = if (t == .sequence) t.sequence else null;
        if (self.truncate) {
            if (ancestors.len > max_depth or (sequence != null and repeatedSequence(sequence.?, ancestors))) {
                return self.fresh(if (t == .operation) domain.any_num else try self.scratch.shapeOf(self.src, t));
            }
            if (t == .operation) {
                var unknowns: usize = 0;
                for (t.operation.operands) |arg| {
                    unknowns += @intFromBool(try self.scratch.normalize(self.src, arg) != .number);
                }
                if (ancestors.len > 2 or unknowns > 1) {
                    const r = (try self.scratch.interval(self.src, t)) orelse return self.fresh(domain.any_num);
                    const grown = try self.scratch.calculate(.add, r.hi, domain.integer(1));
                    var shape = try (Shape{ .num = r }).widen(.{ .num = .{ .lo = r.lo, .hi = grown } }, self.scratch.allocator);
                    shape.num = Range.intersect(shape.num, domain.full) orelse return self.fresh(domain.any_num);
                    return self.fresh(shape);
                }
            }
        }
        var path: [max_depth + 1]?term.Sequence = undefined;
        const children = if (self.truncate) blk: {
            @memcpy(path[0..ancestors.len], ancestors);
            path[ancestors.len] = sequence;
            break :blk path[0 .. ancestors.len + 1];
        } else &.{};
        return switch (t) {
            .variable, .number, .symbol => unreachable,
            .entry => |pair| blk: {
                const owned = try alloc.create([2]Term);
                owned.* = .{ try self.copy(pair[0], children), try self.copy(pair[1], children) };
                break :blk .{ .entry = owned };
            },
            .set => |items| .{ .set = try self.copyItems(items, children) },
            .vector => |items| .{ .vector = try self.copyItems(items, children) },
            .operation => |operation| blk: {
                const operands = try self.copyItems(operation.operands, children);
                break :blk self.dest.normalize(self.bindings, .{ .operation = .{
                    .op = operation.op,
                    .operands = operands,
                } });
            },
            .sequence => |s| blk: {
                const cut = self.truncate and s.segments.len > max_atoms;
                var result: std.ArrayList(term.Segment) = .empty;
                for (s.segments[0..if (cut) max_atoms else s.segments.len]) |part| switch (part) {
                    .atom => |a| try result.append(alloc, .{ .atom = try self.copy(a, children) }),
                    .run => |id| switch (try self.copy(.{ .variable = id }, children)) {
                        .variable => |v| try result.append(alloc, .{ .run = v }),
                        .sequence => |r| try result.appendSlice(alloc, r.segments),
                        else => {},
                    },
                };
                if (cut) {
                    const tail = try self.fresh(s.kind.shape());
                    try result.append(alloc, .{ .run = tail.variable });
                }
                break :blk Term.seq(s.kind, result.items);
            },
        };
    }

    fn copyItems(self: *Copier, items: []const Term, path: []const ?term.Sequence) Error![]const Term {
        const result = try self.dest.allocator.alloc(Term, items.len);
        for (items, result) |item, *slot| slot.* = try self.copy(item, path);
        return result;
    }
};

/// The destination allocator owns the result. Temporary normalization and
/// the variable map are released before returning.
pub fn copyEntry(gpa: Allocator, dest: *Terms, h: Substitution, entry: Entry, truncate: bool) Error!Entry {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var copier: Copier = .{
        .scratch = .{ .allocator = scratch.allocator() },
        .dest = dest,
        .src = entry.bindings,
        .bindings = h,
        .truncate = truncate,
    };
    const input = try copier.copy(entry.input, &.{});
    const output = try copier.copy(entry.output, &.{});
    return .{ .bindings = copier.bindings, .input = input, .output = output };
}

test "summary copies keep aliases and bound the length of sequences" {
    var dest = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer dest.deinit();
    var terms: Terms = .{ .allocator = dest.allocator() };
    const entry = blk: {
        var source = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer source.deinit();
        var src: Terms = .{ .allocator = source.allocator() };
        var h: Substitution = null;
        const x = try src.fresh(&h, domain.any_num);
        const atoms = try source.allocator().alloc(term.Segment, max_atoms + 2);
        @memset(atoms, .{ .atom = x });
        break :blk try copyEntry(std.testing.allocator, &terms, null, .{
            .bindings = h,
            .input = x,
            .output = Term.seq(.list, atoms),
        }, true);
    };
    const segments = entry.output.sequence.segments;
    try std.testing.expectEqual(max_atoms + 1, segments.len);
    try std.testing.expectEqual(entry.input.variable, segments[0].atom.variable);
    try std.testing.expect(segments[max_atoms] == .run);
    try std.testing.expect((try terms.shapeOf(entry.bindings, entry.input)).isSubset(domain.any_num));
}

fn fromValue(terms: *Terms, h: *Substitution, heap: *const value.Heap, object: value.Value) Error!Term {
    const allocator = terms.allocator;
    switch (heap.tag(object)) {
        .int => {
            var buffer: value.integer.Buffer = undefined;
            return .{ .number = try copyInt(allocator, heap.intView(object, &buffer)) };
        },
        .sym => return .{ .symbol = heap.symName(object) },
        .str => {
            const chars = heap.strItems(object);
            const segments = try allocator.alloc(term.Segment, chars.len);
            for (chars, segments) |c, *segment| {
                const limbs = try allocator.alloc(std.math.big.Limb, 1);
                limbs[0] = c;
                segment.* = .{ .atom = .{ .number = .{ .limbs = limbs, .positive = true } } };
            }
            return Term.seq(.string, segments);
        },
        .list => {
            const items = heap.listItems(object);
            const segments = try allocator.alloc(term.Segment, items.len);
            for (items, segments) |item, *segment| segment.* = .{ .atom = try fromValue(terms, h, heap, item) };
            return Term.seq(.list, segments);
        },
        .entry => {
            const pair = try allocator.create([2]Term);
            pair.* = .{
                try fromValue(terms, h, heap, heap.entryKey(object)),
                try fromValue(terms, h, heap, heap.entryVal(object)),
            };
            return .{ .entry = pair };
        },
        .set, .vec => |tag| {
            if (tag == .set and object.header().kind != .set) return terms.fresh(h, Shape.only(.set));
            const items = heap.arrayItems(object);
            const result = try allocator.alloc(Term, items.len);
            for (items, result) |item, *slot| slot.* = try fromValue(terms, h, heap, item);
            return if (tag == .set) .{ .set = result } else .{ .vector = result };
        },
        .float => return terms.fresh(h, Shape.only(.float)),
        .bytes => return terms.fresh(h, Shape.only(.bytes)),
        .handle, .job => return terms.fresh(h, Shape.only(.handle)),
    }
}

/// Check a concrete input and answer against inferred entries. Each attempt
/// gets its own substitution. The values and the source entries are borrowed.
pub fn covered(gpa: Allocator, heap: *const value.Heap, entries: []const Entry, input: value.Value, output: value.Value) Error!bool {
    if (entries.len == 0) return false;
    var objects = std.heap.ArenaAllocator.init(gpa);
    defer objects.deinit();
    var terms: Terms = .{ .allocator = objects.allocator() };
    var bindings: Substitution = null;
    const actual_in = try fromValue(&terms, &bindings, heap, input);
    const actual_out = try fromValue(&terms, &bindings, heap, output);
    for (entries) |entry| {
        var attempt = std.heap.ArenaAllocator.init(gpa);
        defer attempt.deinit();
        var local: Terms = .{ .allocator = attempt.allocator(), .next = terms.next };
        const copied = try copyEntry(gpa, &local, bindings, entry, false);
        var h = copied.bindings;
        if (try local.unify(&h, actual_in, copied.input) and try local.unify(&h, actual_out, copied.output)) return true;
    }
    return false;
}

test "coverage reuses the input binding and borrows runtime values" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    var h: Substitution = null;
    const v = try terms.fresh(&h, domain.top);
    const entries = [_]Entry{.{ .bindings = h, .input = v, .output = v }};
    const same = try heap.strUtf8("café");
    const different = try heap.strUtf8("cake");
    try std.testing.expect(try covered(gpa, &heap, &entries, same, same));
    try std.testing.expect(!(try covered(gpa, &heap, &entries, same, different)));
    heap.release(same);
    heap.release(different);
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}

fn equalTerm(a: Term, b: Term) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .variable => |v| v == b.variable,
        .number => |n| n.order(b.number) == .eq,
        .symbol => |s| std.mem.eql(u8, s, b.symbol),
        .entry => |pair| equalItems(pair, b.entry),
        .set => |items| equalItems(items, b.set),
        .vector => |items| equalItems(items, b.vector),
        .operation => |o| o.op == b.operation.op and equalItems(o.operands, b.operation.operands),
        .sequence => |s| blk: {
            if (s.kind != b.sequence.kind or s.segments.len != b.sequence.segments.len) break :blk false;
            for (s.segments, b.sequence.segments) |x, y| {
                if (std.meta.activeTag(x) != std.meta.activeTag(y)) break :blk false;
                if (switch (x) {
                    .atom => |item| !equalTerm(item, y.atom),
                    .run => |id| id != y.run,
                }) break :blk false;
            }
            break :blk true;
        },
    };
}

fn equalItems(a: []const Term, b: []const Term) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!equalTerm(x, y)) return false;
    return true;
}

const Generalizer = struct {
    scratch: Terms,
    dest: *Terms,
    left: Substitution,
    right: Substitution,
    bindings: Substitution = null,
    memo: std.ArrayList(struct { a: Term, b: Term, result: Term }) = .empty,

    fn generalize(self: *Generalizer, left: Term, right: Term) Error!Term {
        const a = try self.scratch.normalize(self.left, left);
        const b = try self.scratch.normalize(self.right, right);
        for (self.memo.items) |entry| {
            if (equalTerm(a, entry.a) and equalTerm(b, entry.b)) return entry.result;
        }
        const result = try self.generalizePair(a, b);
        try self.memo.append(self.scratch.allocator, .{ .a = a, .b = b, .result = result });
        return result;
    }

    fn generalizePair(self: *Generalizer, a: Term, b: Term) Error!Term {
        const allocator = self.dest.allocator;
        if (std.meta.activeTag(a) == std.meta.activeTag(b)) switch (a) {
            .variable => {},
            .number => |n| {
                if (n.order(b.number) == .eq) return .{ .number = try copyInt(allocator, n) };
            },
            .symbol => |s| {
                if (std.mem.eql(u8, s, b.symbol)) return .{ .symbol = try allocator.dupe(u8, s) };
            },
            .entry => |pair| {
                const result = try allocator.create([2]Term);
                result.* = .{
                    try self.generalize(pair[0], b.entry[0]),
                    try self.generalize(pair[1], b.entry[1]),
                };
                return .{ .entry = result };
            },
            .set => |xs| {
                if (xs.len == b.set.len) return .{ .set = try self.generalizeItems(xs, b.set) };
            },
            .vector => |xs| {
                if (xs.len == b.vector.len) return .{ .vector = try self.generalizeItems(xs, b.vector) };
            },
            .operation => |o| {
                const other = b.operation;
                if (o.op == other.op and o.operands.len == other.operands.len) return .{ .operation = .{
                    .op = o.op,
                    .operands = try self.generalizeItems(o.operands, other.operands),
                } };
            },
            .sequence => |s| {
                const other = b.sequence;
                const constants = try self.numericAtoms(self.left, s.segments) and try self.numericAtoms(self.right, other.segments);
                if (!constants and s.kind == other.kind and s.segments.len == other.segments.len) {
                    for (s.segments, other.segments) |x, y| {
                        if (std.meta.activeTag(x) != std.meta.activeTag(y)) break;
                    } else {
                        const segments = try allocator.alloc(term.Segment, s.segments.len);
                        for (s.segments, other.segments, segments) |x, y, *slot| {
                            slot.* = switch (x) {
                                .atom => |item| .{ .atom = try self.generalize(item, y.atom) },
                                .run => |id| blk: {
                                    const merged = try self.generalize(.{ .variable = id }, .{ .variable = y.run });
                                    if (merged == .variable) break :blk .{ .run = merged.variable };
                                    const fresh = try self.dest.fresh(&self.bindings, s.kind.shape());
                                    break :blk .{ .run = fresh.variable };
                                },
                            };
                        }
                        return Term.seq(s.kind, segments);
                    }
                }
            },
        };
        const x = try self.scratch.shapeOf(self.left, a);
        const y = try self.scratch.shapeOf(self.right, b);
        const shape = try x.widen(y, self.scratch.allocator);
        return self.dest.fresh(&self.bindings, try copyShape(allocator, shape));
    }

    fn numericAtoms(self: Generalizer, h: Substitution, segments: []const term.Segment) Error!bool {
        for (segments) |segment| {
            if (segment != .atom or try self.scratch.normalize(h, segment.atom) != .number) return false;
        }
        return true;
    }

    fn generalizeItems(self: *Generalizer, a: []const Term, b: []const Term) Error![]const Term {
        const items = try self.dest.allocator.alloc(Term, a.len);
        for (a, b, items) |x, y, *slot| slot.* = try self.generalize(x, y);
        return items;
    }
};

/// Least general generalization of two effects. The memo is shared across
/// both sides of the entry so a repeated pair of terms stays linked.
pub fn mergeEntries(gpa: Allocator, dest: *Terms, left: Entry, right: Entry) Error!Entry {
    const merged = try mergeTerms(gpa, dest, left.bindings, &.{ left.input, left.output }, right.bindings, &.{ right.input, right.output });
    return .{ .bindings = merged.bindings, .input = merged.items[0], .output = merged.items[1] };
}

pub fn mergeTerms(gpa: Allocator, dest: *Terms, left: Substitution, xs: []const Term, right: Substitution, ys: []const Term) Error!struct { bindings: Substitution, items: []const Term } {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var merge: Generalizer = .{
        .scratch = .{ .allocator = scratch.allocator() },
        .dest = dest,
        .left = left,
        .right = right,
    };
    const items = try merge.generalizeItems(xs, ys);
    return .{ .bindings = merge.bindings, .items = items };
}

test "generalizing an input and output preserves shared parts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    const a: Term = .{ .number = domain.integer(1) };
    const b: Term = .{ .number = domain.integer(2) };
    const result = try mergeEntries(gpa, &terms, .{
        .bindings = null,
        .input = a,
        .output = a,
    }, .{
        .bindings = null,
        .input = b,
        .output = b,
    });
    try std.testing.expectEqual(result.input.variable, result.output.variable);
    const shape = try terms.shapeOf(result.bindings, result.input);
    try std.testing.expect(shape.num.?.hi.orderAgainstScalar(255) == .eq);
}
/// One-way containment for the fixpoint's redundant-entry elimination.
/// A variable in the broader entry must match the same term everywhere,
/// including across the input and output.
pub fn containsEntry(gpa: Allocator, broader: Entry, narrower: Entry) Error!bool {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const matcher: Containment = .{
        .gpa = gpa,
        .terms = .{ .allocator = scratch.allocator() },
        .broader = broader.bindings,
        .narrower = narrower.bindings,
    };
    const output: Containment.Work = .{ .pair = .{ .terms = .{
        .patterns = &.{broader.output},
        .objects = &.{narrower.output},
    } } };
    return matcher.match(broader.input, narrower.input, null, &output);
}

const Containment = struct {
    gpa: Allocator,
    terms: Terms,
    broader: Substitution,
    narrower: Substitution,

    const Capture = struct {
        id: term.Variable,
        object: Term,
        next: ?*const Capture,
    };

    const Work = struct {
        pair: union(enum) {
            terms: struct { patterns: []const Term, objects: []const Term },
            segments: struct {
                kind: term.SequenceKind,
                patterns: []const term.Segment,
                objects: []const term.Segment,
            },
        },
        next: ?*const Work = null,
    };

    fn deep(self: Containment, object: Term) Error!Term {
        switch (try self.terms.normalize(self.narrower, object)) {
            .entry => |pair| {
                const copy = try self.terms.allocator.create([2]Term);
                copy.* = .{ try self.deep(pair[0]), try self.deep(pair[1]) };
                return .{ .entry = copy };
            },
            .set => |items| return .{ .set = try self.deepItems(items) },
            .vector => |items| return .{ .vector = try self.deepItems(items) },
            .operation => |op| return .{ .operation = .{ .op = op.op, .operands = try self.deepItems(op.operands) } },
            .sequence => |seq| {
                const copy = try self.terms.allocator.dupe(term.Segment, seq.segments);
                for (copy) |*segment| {
                    if (segment.* == .atom) segment.atom = try self.deep(segment.atom);
                }
                return Term.seq(seq.kind, copy);
            },
            else => |resolved| return resolved,
        }
    }

    fn deepItems(self: Containment, items: []const Term) Error![]const Term {
        const copy = try self.terms.allocator.alloc(Term, items.len);
        for (items, copy) |item, *dest| dest.* = try self.deep(item);
        return copy;
    }

    fn match(self: Containment, pattern: Term, object: Term, captures: ?*const Capture, next: ?*const Work) Error!bool {
        const p = try self.terms.normalize(self.broader, pattern);
        const o = try self.terms.normalize(self.narrower, object);
        if (p == .variable) {
            var cursor = captures;
            while (cursor) |binding| : (cursor = binding.next) {
                if (binding.id == p.variable) {
                    if (!equalTerm(binding.object, try self.deep(o))) return false;
                    return self.continueWith(captures, next);
                }
            }
            const shape = try self.terms.shapeOf(self.narrower, o);
            if (!shape.isSubset(try self.terms.shapeOf(self.broader, p))) return false;
            const binding: Capture = .{ .id = p.variable, .object = try self.deep(o), .next = captures };
            return self.continueWith(&binding, next);
        }
        if (std.meta.activeTag(p) != std.meta.activeTag(o)) return false;
        const pair: Work = .{ .next = next, .pair = switch (p) {
            .variable => unreachable,
            .number, .symbol => return equalTerm(p, o) and try self.continueWith(captures, next),
            .entry => .{ .terms = .{ .patterns = p.entry, .objects = o.entry } },
            .set => .{ .terms = .{ .patterns = p.set, .objects = o.set } },
            .vector => .{ .terms = .{ .patterns = p.vector, .objects = o.vector } },
            .operation => |op| if (op.op != o.operation.op) return false else .{ .terms = .{ .patterns = op.operands, .objects = o.operation.operands } },
            .sequence => |seq| if (seq.kind != o.sequence.kind) return false else .{ .segments = .{ .kind = seq.kind, .patterns = seq.segments, .objects = o.sequence.segments } },
        } };
        return self.continueWith(captures, &pair);
    }

    fn continueWith(self: Containment, captures: ?*const Capture, remaining: ?*const Work) Error!bool {
        const work = remaining orelse return true;
        switch (work.pair) {
            .terms => |pair| {
                if (pair.patterns.len != pair.objects.len) return false;
                if (pair.patterns.len == 0) return self.continueWith(captures, work.next);
                const tail: Work = .{ .next = work.next, .pair = .{ .terms = .{
                    .patterns = pair.patterns[1..],
                    .objects = pair.objects[1..],
                } } };
                return self.match(pair.patterns[0], pair.objects[0], captures, &tail);
            },
            .segments => |pair| {
                if (pair.patterns.len == 0) return pair.objects.len == 0 and try self.continueWith(captures, work.next);
                var tail: Work = .{ .next = work.next, .pair = .{ .segments = .{
                    .kind = pair.kind,
                    .patterns = pair.patterns[1..],
                    .objects = undefined,
                } } };
                switch (pair.patterns[0]) {
                    .atom => |pattern| {
                        if (pair.objects.len == 0 or pair.objects[0] != .atom) return false;
                        tail.pair.segments.objects = pair.objects[1..];
                        return self.match(pattern, pair.objects[0].atom, captures, &tail);
                    },
                    .run => |id| {
                        var scratch = std.heap.ArenaAllocator.init(self.gpa);
                        defer scratch.deinit();
                        var branch = self;
                        branch.terms.allocator = scratch.allocator();
                        for (0..pair.objects.len + 1) |len| {
                            defer _ = scratch.reset(.retain_capacity);
                            tail.pair.segments.objects = pair.objects[len..];
                            const piece = Term.seq(pair.kind, pair.objects[0..len]);
                            if (try branch.match(.{ .variable = id }, piece, captures, &tail)) return true;
                        }
                        return false;
                    },
                }
            },
        }
    }
};

test "entry containment backtracks over runs and checks aliases across both sides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var terms: Terms = .{ .allocator = arena.allocator() };
    var bindings: Substitution = null;
    const prefix = try terms.fresh(&bindings, Shape.only(.list));
    const suffix = try terms.fresh(&bindings, Shape.only(.list));
    const n: Term = .{ .number = domain.integer(1) };
    const m: Term = .{ .number = domain.integer(2) };
    const broader: Entry = .{
        .bindings = bindings,
        .input = Term.seq(.list, &.{ .{ .run = prefix.variable }, .{ .atom = n }, .{ .run = suffix.variable } }),
        .output = prefix,
    };
    var narrower: Entry = .{
        .bindings = null,
        .input = Term.seq(.list, &.{ .{ .atom = n }, .{ .atom = m }, .{ .atom = n } }),
        .output = Term.seq(.list, &.{ .{ .atom = n }, .{ .atom = m } }),
    };
    try std.testing.expect(try containsEntry(std.testing.allocator, broader, narrower));
    narrower.output = Term.seq(.list, &.{.{ .atom = m }});
    try std.testing.expect(!try containsEntry(std.testing.allocator, broader, narrower));
}
