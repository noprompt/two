//! Abstract custom occurrences into fresh variables (§5.3).
const std = @import("std");
const c = @import("common.zig");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const Pattern = syntax.Pattern;

pub const Occurrence = struct {
    kind: []const u8,
    name: []const u8,
    temporary: []const u8,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    root: *const Pattern,
    occurrences: std.ArrayList(Occurrence) = .empty,

    pub fn init(gpa: std.mem.Allocator, p: *const Pattern) c.Error!?*Plan {
        if (!hasCustom(p)) return null;
        const plan = try gpa.create(Plan);
        plan.* = .{ .arena = .init(gpa), .root = p };
        errdefer plan.destroy(gpa);
        plan.root = try transform(plan, p);
        return plan;
    }

    pub fn destroy(plan: *Plan, gpa: std.mem.Allocator) void {
        plan.arena.deinit();
        gpa.destroy(plan);
    }

    fn transform(plan: *Plan, p: *const Pattern) c.Error!*const Pattern {
        const arena = plan.arena.allocator();
        if (!hasCustom(p)) return p;
        const copy = try arena.create(Pattern);
        copy.* = switch (p.*) {
            .custom => |custom| blk: {
                const kind = try c.nameKey(arena, custom.kind, '@');
                const name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ kind, custom.variable });
                const temporary = try std.fmt.allocPrint(arena, "\x00{d}", .{plan.occurrences.items.len});
                try plan.occurrences.append(arena, .{ .kind = kind, .name = name, .temporary = temporary });
                break :blk .{ .variable = temporary };
            },
            inline .list_item, .set_item, .char, .in, .byte => |q, tag| @unionInit(Pattern, @tagName(tag), try plan.transform(q)),
            inline .entry, .sized => |qs, tag| @unionInit(Pattern, @tagName(tag), .{ try plan.transform(qs[0]), try plan.transform(qs[1]) }),
            .vector => |qs| .{ .vector = try plan.patterns(qs) },
            .operation => |op| .{ .operation = .{ .op = op.op, .items = try plan.patterns(op.items) } },
            .pack => |pack| .{ .pack = .{ .name = pack.name, .pattern = try plan.transform(pack.pattern) } },
            .int_width => |w| .{ .int_width = .{ .width = w.width, .pattern = try plan.transform(w.pattern) } },
            .float_width => |w| .{ .float_width = .{ .format = w.format, .pattern = try plan.transform(w.pattern) } },
            .repeat => |r| .{ .repeat = .{
                .pattern = try plan.transform(r.pattern),
                .lo = try plan.transform(r.lo),
                .hi = try plan.transform(r.hi),
            } },
            else => unreachable,
        };
        return copy;
    }

    fn patterns(plan: *Plan, ps: []const *const Pattern) c.Error![]const *const Pattern {
        const out = try plan.arena.allocator().alloc(*const Pattern, ps.len);
        for (ps, out) |p, *slot| slot.* = try plan.transform(p);
        return out;
    }
};

fn hasCustom(p: *const Pattern) bool {
    switch (p.*) {
        .custom => return true,
        .list_item, .set_item, .char, .in, .byte => |q| return hasCustom(q),
        .entry, .sized => |qs| return hasCustom(qs[0]) or hasCustom(qs[1]),
        .pack => |pk| return hasCustom(pk.pattern),
        .int_width => |w| return hasCustom(w.pattern),
        .float_width => |w| return hasCustom(w.pattern),
        .repeat => |r| return hasCustom(r.pattern) or hasCustom(r.lo) or hasCustom(r.hi),
        .vector, .operation => {
            const qs = if (p.* == .vector) p.vector else p.operation.items;
            for (qs) |q| if (hasCustom(q)) return true;
        },
        else => {},
    }
    return false;
}

pub fn clean(heap: *value.Heap, env: c.Env) c.Error!c.Env {
    return c.removePrefix(heap, env, "\x00");
}
