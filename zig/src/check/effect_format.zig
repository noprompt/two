//! Canonical spelling of symbolic entries (effects.ml's show_entry).
//! Fixpoint convergence and deduplication use this same spelling.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const domain = @import("shape.zig");
const term = @import("term.zig");
const summary = @import("summary.zig");

const Allocator = std.mem.Allocator;
const Pattern = syntax.Pattern;
const Term = term.Term;
pub const Error = syntax.Error || std.Io.Writer.Error;

pub fn write(gpa: Allocator, heap: *value.Heap, entry: summary.Entry, out: *std.Io.Writer) Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var printer: Printer = .{ .terms = .{ .allocator = arena.allocator() }, .heap = heap, .bindings = entry.bindings };
    defer heap.releaseAll(printer.literals.items);
    try printer.visit(entry.input, false);
    try printer.visit(entry.output, false);
    const input = try printer.pattern(entry.input);
    const output = try printer.pattern(entry.output);
    var diag: syntax.Diagnostic = .{};
    defer diag.deinit(arena.allocator());
    try syntax.formatPattern(arena.allocator(), heap, &.{ .entry = .{ input, output } }, out, &diag);
}

const Printer = struct {
    terms: term.Terms,
    heap: *value.Heap,
    bindings: term.Substitution,
    literals: std.ArrayList(value.Value) = .empty,
    variables: std.AutoHashMapUnmanaged(term.Variable, Variable) = .empty,
    next: usize = 0,

    const Variable = struct { count: usize = 0, in_op: bool = false, name: ?[]const u8 = null };

    fn node(self: *Printer, p: Pattern) Error!*const Pattern {
        const result = try self.terms.allocator.create(Pattern);
        result.* = p;
        return result;
    }

    fn number(self: *Printer, n: std.math.big.int.Const) Error!*const Pattern {
        const literal = try self.heap.intConst(n);
        errdefer self.heap.release(literal);
        const result = try self.node(.{ .number = literal });
        try self.literals.append(self.terms.allocator, literal);
        return result;
    }

    fn operation(self: *Printer, op: syntax.Operator, items: []const *const Pattern) Error!*const Pattern {
        return self.node(.{ .operation = .{ .op = op, .items = try self.terms.allocator.dupe(*const Pattern, items) } });
    }

    fn cat(self: *Printer, items: []const *const Pattern) Error!*const Pattern {
        if (items.len == 1) return items[0];
        return self.operation(.cat, items);
    }

    fn count(self: *Printer, id: term.Variable, in_op: bool) Error!void {
        const slot = try self.variables.getOrPut(self.terms.allocator, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        slot.value_ptr.count += 1;
        slot.value_ptr.in_op = slot.value_ptr.in_op or in_op;
    }

    fn visit(self: *Printer, t: Term, in_op: bool) Error!void {
        switch (try self.terms.normalize(self.bindings, t)) {
            .variable => |id| try self.count(id, in_op),
            .sequence => |s| for (s.segments) |segment| switch (segment) {
                .atom => |a| try self.visit(a, false),
                .run => |id| try self.count(id, false),
            },
            .entry => |pair| for (pair) |child| try self.visit(child, false),
            .set, .vector => |items| for (items) |child| try self.visit(child, false),
            .operation => |op| for (op.operands) |child| try self.visit(child, true),
            else => {},
        }
    }

    fn reference(key: []const u8, separator: u8) syntax.Name {
        const cut = std.mem.lastIndexOfScalar(u8, key, separator) orelse return .{ .name = key };
        return .{ .path = key[0..cut], .name = key[cut + 1 ..] };
    }

    fn width(self: *Printer, r: domain.Range) Error!struct { w: syntax.Width, exact: bool } {
        const signed = r.lo.orderAgainstScalar(0) == .lt;
        const bits = if (signed)
            @max(r.lo.bitCountTwosComp(), if (r.hi.orderAgainstScalar(0) == .lt) 1 else r.hi.bitCountAbs() + 1)
        else
            @max(1, r.hi.bitCountAbs());
        const w: syntax.Width = .{ .signed = signed, .bits = @intCast(bits) };
        const bounds = try domain.Range.width(self.terms.allocator, w);
        return .{ .w = w, .exact = bits <= 128 and bounds.lo.order(r.lo) == .eq and bounds.hi.order(r.hi) == .eq };
    }

    fn only(s: domain.Shape, kind: std.meta.Tag(Pattern)) bool {
        if (s.num != null or s.sym != .none or s.kinds.count() != 1) return false;
        return switch (kind) {
            .string => s.kinds.contains(.string),
            .nil => s.kinds.contains(.list),
            .empty => s.kinds.contains(.set),
            .float => s.kinds.contains(.float),
            else => unreachable,
        };
    }

    fn numeric(s: domain.Shape) bool {
        return s.num != null and s.sym == .none and s.kinds.count() == 0;
    }

    fn symbols(self: *Printer, names: []const []const u8) Error!*const Pattern {
        const items = try self.terms.allocator.alloc(*const Pattern, names.len);
        for (names, items) |name, *item| item.* = try self.node(.{ .set_item = try self.node(.{ .symbol = reference(name, ':') }) });
        return self.cat(items);
    }

    fn narrow(self: *Printer, range: domain.Range) Error!bool {
        const delta = try self.terms.calculate(.sub, range.hi, range.lo);
        return delta.orderAgainstScalar(15) != .gt;
    }

    fn numSet(self: *Printer, range: domain.Range) Error!*const Pattern {
        if (try self.narrow(range)) {
            const delta = try self.terms.calculate(.sub, range.hi, range.lo);
            var items: std.ArrayList(*const Pattern) = .empty;
            var n = range.lo;
            for (0..(delta.toInt(u8) catch unreachable) + @as(usize, 1)) |_| {
                try items.append(self.terms.allocator, try self.node(.{ .set_item = try self.number(n) }));
                n = try self.terms.calculate(.add, n, domain.integer(1));
            }
            return self.cat(items.items);
        }
        return self.node(.{ .int_type = (try self.width(range)).w });
    }

    fn string(self: *Printer, cps: []const u21) Error!*const Pattern {
        return self.node(.{ .string = try self.terms.allocator.dupe(u21, cps) });
    }

    fn language(self: *Printer, empty: Pattern, atom: *const Pattern) Error!*const Pattern {
        const repeat = try self.node(.{ .repeat = .{
            .pattern = atom,
            .lo = try self.number(domain.integer(0)),
            .hi = try self.number(domain.full.hi),
        } });
        return self.node(.{ .language = try self.operation(.cat, &.{ try self.node(empty), repeat }) });
    }

    fn alphabet(self: *Printer, range: domain.Range) Error!*const Pattern {
        if (try self.narrow(range)) {
            const lo = range.lo.toInt(u21) catch unreachable;
            const hi = range.hi.toInt(u21) catch unreachable;
            if (hi <= 0x10ffff and (hi < 0xd800 or lo > 0xdfff)) {
                const items = try self.terms.allocator.alloc(*const Pattern, @as(usize, hi) - lo + 1);
                for (items, 0..) |*item, i| item.* = try self.node(.{ .set_item = try self.string(&.{lo + @as(u21, @intCast(i))}) });
                return self.node(.{ .in = try self.cat(items) });
            }
        }
        const set = if (range.hi.orderAgainstScalar(255) == .gt)
            try self.node(.{ .int_type = .{ .signed = false, .bits = 21 } })
        else
            try self.numSet(range);
        return self.node(.{ .char = try self.node(.{ .in = set }) });
    }

    fn elementSet(self: *Printer, s: domain.Shape) Error!?*const Pattern {
        if (numeric(s)) return try self.numSet(s.num.?);
        if (only(s, .string)) {
            const range = s.chars orelse return try self.node(.{ .set_item = try self.node(.{ .string = &.{} }) });
            return try self.language(.{ .string = &.{} }, try self.alphabet(range));
        }
        if (only(s, .nil)) {
            const elem = s.elem orelse return null;
            if (elem.isEmpty()) return try self.node(.{ .set_item = try self.node(.nil) });
            const set = try self.elementSet(elem.*) orelse return null;
            return try self.language(.nil, try self.node(.{ .list_item = try self.node(.{ .in = set }) }));
        }
        if (s.num == null and s.kinds.count() == 0 and s.sym == .finite) return try self.symbols(s.sym.finite);
        return null;
    }

    fn asLanguage(self: *Printer, id: term.Variable, s: domain.Shape) Error!?*const Pattern {
        if (self.variables.get(id).?.count != 1) return null;
        if (only(s, .string)) {
            const range = s.chars orelse return null;
            if (range.hi.orderAgainstScalar(255) == .gt and !try self.narrow(range)) return null;
        } else if (!only(s, .nil)) return null;
        const set = try self.elementSet(s) orelse return null;
        return try self.node(.{ .in = set });
    }

    fn variable(self: *Printer, id: term.Variable, as_run: bool) Error!*const Pattern {
        const v = self.variables.getPtr(id).?;
        const s = try self.terms.shapeOf(self.bindings, .{ .variable = id });
        if (!as_run and v.count == 1 and s.members.len != 0 and std.mem.indexOfScalar(u8, s.members[0], '^') != null)
            return self.node(.{ .in = try self.node(.{ .set_ref = reference(s.members[0], '^') }) });
        if (try self.asLanguage(id, s)) |p| return p;
        const first = v.name == null;
        if (first) {
            v.name = if (self.next < 26)
                try self.terms.allocator.dupe(u8, &.{@as(u8, 'a') + @as(u8, @intCast(self.next))})
            else
                try std.fmt.allocPrint(self.terms.allocator, "v{d}", .{self.next});
            self.next += 1;
        }
        const p = try self.node(.{ .variable = v.name.? });
        if (as_run or !first) return p;
        if (only(s, .string)) return self.operation(.cat, &.{ p, try self.node(.{ .string = &.{} }) });
        if (only(s, .nil)) return self.operation(.cat, &.{ p, try self.node(.nil) });
        if (only(s, .empty)) return self.operation(.cat, &.{ p, try self.node(.empty) });
        if (numeric(s)) {
            const r = s.num.?;
            const lo_is_zero = r.lo.orderAgainstScalar(0) == .eq;
            const default_hi = r.hi.order(domain.full.hi) == .eq;
            if (v.in_op and default_hi and r.lo.order(domain.full.lo) == .eq and s.members.len == 0) return p;
            if (lo_is_zero and default_hi) return self.operation(.add, &.{ p, try self.number(domain.integer(0)) });
            const w = try self.width(r);
            if (!w.exact and lo_is_zero) return self.operation(.max, &.{ p, try self.number(r.hi) });
            if (!w.exact and default_hi and r.lo.orderAgainstScalar(0) == .gt)
                return self.operation(.min, &.{ p, try self.number(r.lo) });
            return self.node(.{ .int_width = .{ .pattern = p, .width = w.w } });
        }
        if (s.num == null and s.sym == .none and s.kinds.contains(.float) and
            s.kinds.count() == 1 + @as(usize, @intFromBool(s.kinds.contains(.bytes))))
            return self.node(.{ .float_width = .{ .pattern = p, .format = "f64" } });
        if (s.num == null and s.kinds.count() == 0 and s.sym == .finite)
            return self.node(.{ .in = try self.symbols(s.sym.finite) });
        return p;
    }

    fn sequence(self: *Printer, s: term.Sequence) Error!*const Pattern {
        if (s.segments.len == 0) return self.node(if (s.kind == .list) .nil else .{ .string = &.{} });
        var items: std.ArrayList(*const Pattern) = .empty;
        var i: usize = 0;
        while (i < s.segments.len) {
            const seg = s.segments[i];
            i += 1;
            const item = switch (seg) {
                .run => |id| try self.variable(id, true),
                .atom => |atom| blk: {
                    if (s.kind == .list) break :blk try self.node(.{ .list_item = try self.pattern(atom) });
                    const t = try self.terms.normalize(self.bindings, atom);
                    if (t != .number) break :blk try self.node(.{ .char = try self.pattern(t) });
                    var cps: std.ArrayList(u21) = .empty;
                    try cps.append(self.terms.allocator, t.number.toInt(u21) catch return error.InvalidSyntax);
                    while (i < s.segments.len and s.segments[i] == .atom) : (i += 1) {
                        const next = try self.terms.normalize(self.bindings, s.segments[i].atom);
                        if (next != .number) break;
                        try cps.append(self.terms.allocator, next.number.toInt(u21) catch return error.InvalidSyntax);
                    }
                    break :blk try self.node(.{ .string = cps.items });
                },
            };
            try items.append(self.terms.allocator, item);
        }
        return self.cat(items.items);
    }

    fn patterns(self: *Printer, ts: []const Term, singleton: bool) Error![]const *const Pattern {
        const items = try self.terms.allocator.alloc(*const Pattern, ts.len);
        for (items, ts) |*item, t| {
            item.* = try self.pattern(t);
            if (singleton) item.* = try self.node(.{ .set_item = item.* });
        }
        return items;
    }

    fn pattern(self: *Printer, t: Term) Error!*const Pattern {
        return switch (try self.terms.normalize(self.bindings, t)) {
            .number => |n| self.number(n),
            .symbol => |s| self.node(.{ .symbol = reference(s, ':') }),
            .variable => |id| self.variable(id, false),
            .sequence => |s| self.sequence(s),
            .entry => |pair| blk: {
                const left = try self.pattern(pair[0]);
                break :blk self.node(.{ .entry = .{ left, try self.pattern(pair[1]) } });
            },
            .set => |ts| if (ts.len == 0) self.node(.empty) else self.cat(try self.patterns(ts, true)),
            .vector => |ts| self.node(.{ .vector = try self.patterns(ts, false) }),
            .operation => |o| self.operation(switch (o.op) {
                .add => .add,
                .mul => .mul,
                .max => .max,
                .min => .min,
            }, try self.patterns(o.operands, false)),
        };
    }
};

test "symbolic entries use the reference spelling for lists.member" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: term.Terms = .{ .allocator = arena.allocator() };
    var h: term.Substitution = null;
    const item = try terms.fresh(&h, domain.top);
    const list = try terms.fresh(&h, domain.Shape.only(.list));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(gpa, &heap, .{
        .bindings = h,
        .input = Term.seq(.list, &.{ .{ .atom = item }, .{ .atom = list } }),
        .output = item,
    }, &out.writer);
    // interp/_build/default/bin/main.exe --effects examples/lists.two
    try std.testing.expectEqualStrings("([?/a (?/b . [])] ?/a)", out.written());
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}

test "symbolic entries use the reference spelling for json.digits" {
    const gpa = std.testing.allocator;
    var heap = value.Heap.init(gpa);
    defer heap.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var terms: term.Terms = .{ .allocator = arena.allocator() };
    var h: term.Substitution = null;
    const n = try terms.fresh(&h, .{ .num = .{ .lo = domain.integer(10), .hi = domain.full.hi } });
    var digits = domain.Shape.only(.string);
    digits.chars = domain.Range.constant(48, 57);
    const s = try terms.fresh(&h, digits);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(gpa, &heap, .{ .bindings = h, .input = n, .output = s }, &out.writer);
    // interp/_build/default/bin/main.exe --effects examples/json.two
    try std.testing.expectEqualStrings(
        "(min(?/a 10) in(^(\"\" . many(in({\"0\" \"1\" \"2\" \"3\" \"4\" \"5\" \"6\" \"7\" \"8\" \"9\"})))))",
        out.written(),
    );
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}
