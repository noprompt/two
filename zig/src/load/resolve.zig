//! Resolve names and check declarations in the same phases as resolve.ml.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const ext = @import("../ext.zig");
const builtin = @import("builtins.zig");
const diagnostic = @import("diagnostic.zig");
const Allocator = std.mem.Allocator;
const Pattern = syntax.Pattern;
const Control = syntax.Control;
const Name = syntax.Name;
const Error = diagnostic.Error;
const eql = std.mem.eql;

fn Table(comptime T: type) type {
    return std.StringArrayHashMapUnmanaged(T);
}

pub const Source = struct {
    path: []const u8,
    document: syntax.Document,
    builtin: bool = false,
};

const Namespace = enum {
    word,
    kind,
    set,
    symbol,

    fn separator(self: Namespace) u8 {
        return switch (self) {
            .word => '.',
            .kind => '@',
            .set => '^',
            .symbol => ':',
        };
    }
};

pub fn isEffect(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "!");
}

const Word = struct { module: []const u8, name: []const u8, body: syntax.Body };
const Kind = struct { module: []const u8, rules: [4]?*const Control };
const Set = struct { module: []const u8, pattern: *const Pattern };

/// Owns the source documents and resolved nodes. The resolved tree borrows
/// its literals and source text from those documents.
pub const Program = struct {
    arena: std.heap.ArenaAllocator,
    heap: *value.Heap,
    registry: ?*const ext.Registry = null,
    sources: std.ArrayList(Source) = .empty,
    modules: Table([]const syntax.Declaration) = .empty,
    words: Table(Word) = .empty,
    kinds: Table(Kind) = .empty,
    sets: Table(Set) = .empty,
    builtin_sets: Table(void) = .empty,
    image_storage: ?syntax.Storage = null,
    entry: ?Name = null,
    input: ?syntax.ParsedPattern = null,

    pub fn init(allocator: Allocator, heap: *value.Heap) Program {
        return .{ .arena = .init(allocator), .heap = heap };
    }

    pub fn deinit(self: *Program) void {
        for (self.sources.items) |*source| source.document.deinit();
        if (self.input) |*input| input.deinit();
        if (self.image_storage) |*storage| storage.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Takes ownership of the document, including on allocation failure.
    pub fn addSource(self: *Program, path: []const u8, document: syntax.Document) Allocator.Error!void {
        var owned = document;
        errdefer owned.deinit();
        const copy = try self.arena.allocator().dupe(u8, path);
        try self.sources.append(self.arena.allocator(), .{ .path = copy, .document = owned });
    }

    pub fn imageNode(self: *Program, comptime T: type, item: T) Allocator.Error!*const T {
        const node = try self.arena.allocator().create(T);
        node.* = item;
        return node;
    }

    pub fn imageSlice(self: *Program, comptime T: type, items: []const T) Allocator.Error![]const T {
        return self.arena.allocator().dupe(T, items);
    }

    pub fn imageInt(self: *Program, positive: bool, limbs: []const std.math.big.Limb) Allocator.Error!value.Value {
        return self.image_storage.?.own(try self.heap.intConst(.{ .positive = positive, .limbs = limbs }));
    }

    pub fn imageBytes(self: *Program, bytes: []const u8) Allocator.Error!value.Value {
        return self.image_storage.?.own(try self.heap.bytes(bytes));
    }

    pub fn word(self: *const Program, key: []const u8) ?syntax.Body {
        return if (self.words.get(key)) |item| item.body else null;
    }

    pub fn kind(self: *const Program, key: []const u8) ?[4]?*const Control {
        return if (self.kinds.get(key)) |item| item.rules else null;
    }

    pub fn declaredSet(self: *const Program, key: []const u8) ?*const Pattern {
        return if (self.sets.get(key)) |item| item.pattern else null;
    }

    pub fn hasBuiltinSet(self: *const Program, key: []const u8) bool {
        return self.builtin_sets.contains(key);
    }
};

pub const Resolver = struct {
    program: *Program,
    allocator: Allocator,
    diag: *diagnostic.Diagnostic,

    fn arena(self: Resolver) Allocator {
        return self.program.arena.allocator();
    }

    fn fail(self: Resolver, comptime fmt: []const u8, args: anytype) Error {
        return self.diag.fail(self.allocator, "error: " ++ fmt, args);
    }

    fn key(self: Resolver, space: Namespace, path: []const u8, name: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena(), "{s}{c}{s}", .{ path, space.separator(), name });
    }

    fn sorted(self: Resolver, keys: []const []const u8) Allocator.Error![][]const u8 {
        const order = try self.arena().dupe([]const u8, keys);
        std.mem.sort([]const u8, order, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        return order;
    }

    fn collect(self: Resolver, module: []const u8, decls: []const syntax.Declaration) Error!void {
        for (decls) |decl| switch (decl) {
            .word => |w| {
                const k = try self.key(.word, module, w.name);
                const slot = try self.program.words.getOrPut(self.arena(), k);
                if (slot.found_existing) return self.fail("word {s} is defined twice", .{k});
                slot.value_ptr.* = .{ .module = module, .name = w.name, .body = w.body };
            },
            .kind => |kind| {
                const k = try self.key(.kind, module, kind.name);
                const slot = try self.program.kinds.getOrPut(self.arena(), k);
                if (slot.found_existing) return self.fail("kind {s} is defined twice", .{k});
                slot.value_ptr.* = .{ .module = module, .rules = kind.rules };
            },
            .set => |set| {
                const k = try self.key(.set, module, set.name);
                const slot = try self.program.sets.getOrPut(self.arena(), k);
                if (slot.found_existing) return self.fail("set {s} is declared twice", .{k});
                slot.value_ptr.* = .{ .module = module, .pattern = set.pattern };
            },
            .comment, .req => {},
        };
    }

    pub fn resolve(self: Resolver) Error!void {
        const program = self.program;
        for (builtin.modules) |module| {
            try program.modules.put(self.arena(), module.path, &.{});
            for (module.words) |name| {
                const k = try self.key(.word, module.path, name);
                try program.words.put(self.arena(), k, .{ .module = module.path, .name = name, .body = .{ .native = k } });
            }
            for (module.sets) |name| try program.builtin_sets.put(self.arena(), try self.key(.set, module.path, name), {});
        }
        if (program.registry) |registry| {
            for (registry.modules.items) |module| {
                try program.modules.put(self.arena(), module.path, &.{});
                for (module.words) |descriptor| {
                    const written_name = std.mem.span(descriptor.name.?);
                    const name = if (written_name[0] == '.') written_name[1..] else written_name;
                    const k = try self.key(.word, module.path, name);
                    try program.words.put(self.arena(), k, .{ .module = module.path, .name = name, .body = .{ .native = k } });
                }
            }
            var sets = registry.sets.keyIterator();
            while (sets.next()) |name| try program.builtin_sets.put(self.arena(), name.*, {});
        }
        for (program.sources.items) |source| {
            if (source.path.len == 0) {
                try self.collect("", source.document.declarations);
                continue;
            }
            if (source.builtin) continue;
            const slot = try program.modules.getOrPut(self.arena(), source.path);
            if (slot.found_existing) return self.fail("module {s} is loaded twice", .{source.path});
            slot.value_ptr.* = source.document.declarations;
        }
        for (program.sources.items) |source| {
            if (source.path.len == 0) continue;
            for (source.document.declarations) |decl| {
                if (decl == .req and !program.modules.contains(decl.req))
                    return self.fail("module {s} requires {s}, which does not exist", .{ source.path, decl.req });
            }
            try self.collect(source.path, source.document.declarations);
        }

        const words = try self.sorted(program.words.keys());
        const kinds = try self.sorted(program.kinds.keys());
        for (words) |k| {
            const w = program.words.getPtr(k).?;
            w.body = switch (w.body) {
                .block => |ctl| .{ .block = try self.control(w.module, ctl) },
                .inline_body => |ctl| .{ .inline_body = try self.control(w.module, ctl) },
                .native => w.body,
            };
        }
        for (kinds) |k| {
            const kind = program.kinds.getPtr(k).?;
            // OCaml evaluates the record's fields from right to left.
            var i = kind.rules.len;
            while (i > 0) {
                i -= 1;
                if (kind.rules[i]) |ctl| kind.rules[i] = try self.control(kind.module, ctl);
            }
        }
        try self.checkEffects(words, kinds);
        try self.resolveSets();
    }

    fn exists(self: Resolver, space: Namespace, path: []const u8, name: []const u8) Allocator.Error!bool {
        if (space == .symbol) return true;
        const k = try self.key(space, path, name);
        return switch (space) {
            .word => self.program.words.contains(k),
            .kind => self.program.kinds.contains(k),
            .set => self.program.sets.contains(k) or self.program.builtin_sets.contains(k),
            .symbol => unreachable,
        };
    }

    fn visible(self: Resolver, module: ?[]const u8, path: []const u8) bool {
        const own = module orelse return true;
        if (eql(u8, own, path)) return true;
        for (self.program.modules.get(own) orelse &.{}) |decl| {
            if (decl == .req and eql(u8, decl.req, path)) return true;
        }
        return false;
    }

    fn resolveName(self: Resolver, module: ?[]const u8, space: Namespace, ref: Name) Error!Name {
        const own = module orelse "";
        var result: Name = .{ .absolute = true, .path = ref.path, .name = ref.name };
        if (ref.path.len == 0) {
            result.path = own;
            if (try self.exists(space, own, ref.name)) return result;
            result.path = "";
            if (own.len != 0 and try self.exists(space, "", ref.name)) return result;
            if (space == .set) if (movedSet(ref.name)) |destination| {
                return self.fail("unknown set {s} in module {s}; the character sets live in modules now: {s} (with req)", .{ ref.name, own, destination });
            };
            return self.fail("unknown {s} {s} in module {s}", .{ @tagName(space), ref.name, own });
        }

        if (!self.visible(module, ref.path))
            return self.fail("module {s} uses {s} without requiring it: add req {s}", .{ own, ref.path, ref.path });
        const sep = if (space == .kind) "@" else if (isEffect(ref.name)) "" else ".";
        if (!self.program.modules.contains(ref.path))
            return self.fail("unknown module {s} (in {s}{s}{s})", .{ ref.path, ref.path, sep, ref.name });
        if (!try self.exists(space, ref.path, ref.name))
            return self.fail("unknown {s} {s}{s}{s}", .{ @tagName(space), ref.path, sep, ref.name });
        return result;
    }

    pub fn entry(self: Resolver, ref: Name) Error!Name {
        var resolved = try self.resolveName(null, .word, ref);
        // The standalone parseWord storage belongs to the caller.
        resolved.path = try self.arena().dupe(u8, resolved.path);
        resolved.name = try self.arena().dupe(u8, resolved.name);
        return resolved;
    }

    fn node(self: Resolver, comptime T: type, item: T) Allocator.Error!*const T {
        const result = try self.arena().create(T);
        result.* = item;
        return result;
    }

    fn patterns(self: Resolver, module: ?[]const u8, items: []const *const Pattern, inside: bool) Error![]const *const Pattern {
        const result = try self.arena().alloc(*const Pattern, items.len);
        for (items, result) |item, *out| out.* = try self.pattern(module, item, inside);
        return result;
    }

    pub fn pattern(self: Resolver, module: ?[]const u8, p: *const Pattern, inside: bool) Error!*const Pattern {
        const resolved: Pattern = switch (p.*) {
            .word_ref => unreachable,
            .symbol => |ref| .{ .symbol = try self.resolveName(module, .symbol, ref) },
            .set_ref => |ref| .{ .set_ref = try self.resolveName(module, .set, ref) },
            .custom => |c| blk: {
                if (inside) return self.fail("^(…) cannot contain a custom variable", .{});
                break :blk .{ .custom = .{ .kind = try self.resolveName(module, .kind, c.kind), .variable = c.variable } };
            },
            .language => |q| .{ .language = try self.pattern(module, q, true) },
            inline .list_item, .set_item, .char, .in, .byte => |q, tag| @unionInit(Pattern, @tagName(tag), try self.pattern(module, q, inside)),
            inline .entry, .sized => |ps, tag| blk: {
                const right = try self.pattern(module, ps[1], inside);
                const left = try self.pattern(module, ps[0], inside);
                break :blk @unionInit(Pattern, @tagName(tag), .{ left, right });
            },
            .vector => |ps| .{ .vector = try self.patterns(module, ps, inside) },
            .operation => |op| .{ .operation = .{ .op = op.op, .items = try self.patterns(module, op.items, inside) } },
            .repeat => |r| blk: {
                const hi = try self.pattern(module, r.hi, inside);
                const lo = try self.pattern(module, r.lo, inside);
                break :blk .{ .repeat = .{ .pattern = try self.pattern(module, r.pattern, inside), .lo = lo, .hi = hi } };
            },
            .pack => |r| .{ .pack = .{ .name = r.name, .pattern = try self.pattern(module, r.pattern, inside) } },
            .int_width => |r| .{ .int_width = .{ .width = r.width, .pattern = try self.pattern(module, r.pattern, inside) } },
            .float_width => |r| .{ .float_width = .{ .format = r.format, .pattern = try self.pattern(module, r.pattern, inside) } },
            .number, .string, .bytes, .float, .float_type, .int_type, .variable, .nil, .empty => return p,
        };
        return self.node(Pattern, resolved);
    }

    // In get, a bare many describes the members to enumerate. An explicit
    // language or in already gives many its interpretation.
    fn unpack(self: Resolver, p: *const Pattern) Allocator.Error!*const Pattern {
        const unpacked: Pattern = switch (p.*) {
            .repeat => .{ .in = try self.node(Pattern, .{ .language = p }) },
            inline .list_item, .set_item, .char, .byte => |q, tag| @unionInit(Pattern, @tagName(tag), try self.unpack(q)),
            inline .entry, .sized => |ps, tag| @unionInit(Pattern, @tagName(tag), .{ try self.unpack(ps[0]), try self.unpack(ps[1]) }),
            .vector => |ps| .{ .vector = try self.unpackItems(ps) },
            .operation => |op| .{ .operation = .{ .op = op.op, .items = try self.unpackItems(op.items) } },
            .pack => |r| .{ .pack = .{ .name = r.name, .pattern = try self.unpack(r.pattern) } },
            .int_width => |r| .{ .int_width = .{ .width = r.width, .pattern = try self.unpack(r.pattern) } },
            .float_width => |r| .{ .float_width = .{ .format = r.format, .pattern = try self.unpack(r.pattern) } },
            else => return p,
        };
        return self.node(Pattern, unpacked);
    }

    fn unpackItems(self: Resolver, items: []const *const Pattern) Allocator.Error![]const *const Pattern {
        const result = try self.arena().alloc(*const Pattern, items.len);
        for (items, result) |item, *out| out.* = try self.unpack(item);
        return result;
    }

    fn control(self: Resolver, module: []const u8, c: *const Control) Error!*const Control {
        const resolved: Control = switch (c.*) {
            .comment => return c,
            .get => |p| .{ .get = try self.unpack(try self.pattern(module, p, false)) },
            inline .set, .die, .new => |p, tag| @unionInit(Control, @tagName(tag), try self.pattern(module, p, false)),
            .exe => |ref| .{ .exe = try self.resolveName(module, .word, ref) },
            inline .group, .block, .one, .any, .all, .job => |q, tag| @unionInit(Control, @tagName(tag), try self.control(module, q)),
            inline .sequence, .alternative, .soft_cut => |items, tag| blk: {
                const result = try self.arena().alloc(*const Control, items.len);
                // The reference represents each chain with binary constructors.
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    result[i] = try self.control(module, items[i]);
                }
                break :blk @unionInit(Control, @tagName(tag), result);
            },
        };
        return self.node(Control, resolved);
    }

    fn firstEffect(self: Resolver, c: *const Control) Allocator.Error!?[]const u8 {
        switch (c.*) {
            .exe => |r| {
                if (isEffect(r.name)) return try self.key(.word, r.path, r.name);
            },
            .job => return "job (starting a job is an effect)",
            .group, .block, .one, .any, .all => |q| return self.firstEffect(q),
            .sequence, .alternative, .soft_cut => |items| {
                for (items) |item| if (try self.firstEffect(item)) |effect| return effect;
            },
            else => {},
        }
        return null;
    }

    fn checkEffects(self: Resolver, words: []const []const u8, kinds: []const []const u8) Error!void {
        for (words) |k| {
            const w = self.program.words.get(k).?;
            const ctl = switch (w.body) {
                .native => continue,
                .block, .inline_body => |ctl| ctl,
            };
            const effect = try self.firstEffect(ctl);
            if (isEffect(w.name)) {
                if (effect == null) return self.fail("the effect word {s} calls no effect word; make it a pure word (.{s})", .{ k, w.name[1..] });
            } else if (effect) |e| {
                return self.fail("the pure word {s} calls the effect word {s}; make it an effect word (!{s})", .{ k, e, w.name });
            }
        }
        for (kinds) |k| {
            for (self.program.kinds.get(k).?.rules) |rule| {
                if (rule) |ctl| {
                    if (try self.firstEffect(ctl)) |effect|
                        return self.fail("a rule of the kind {s} calls the effect word {s}; custom variables are pure", .{ k, effect });
                }
            }
        }
    }

    fn resolveSets(self: Resolver) Error!void {
        const sets = &self.program.sets;
        const keys = try self.sorted(sets.keys());
        for (keys) |k| {
            const set = sets.getPtr(k).?;
            set.pattern = try self.pattern(set.module, set.pattern, false);
        }
        for (keys) |k| {
            if (firstVariable(sets.get(k).?.pattern)) |p| {
                const name = switch (p.*) {
                    .variable => |v| try std.fmt.allocPrint(self.arena(), "?'{s}", .{v}),
                    .custom => |v| try std.fmt.allocPrint(self.arena(), "{s}@{s}'{s}", .{ v.kind.path, v.kind.name, v.variable }),
                    else => unreachable,
                };
                return self.fail("the set {s} has the variable {s}; a set's pattern has none", .{ k, name });
            }
        }
        for (keys) |k| {
            const set = sets.getPtr(k).?;
            const p = set.pattern;
            if (p.* == .language) {
                set.pattern = p.language;
            } else if (isSet(p)) {
                set.pattern = try self.node(Pattern, .{ .in = p });
            } else {
                var out: std.Io.Writer.Allocating = .init(self.allocator);
                defer out.deinit();
                var diag: syntax.Diagnostic = .{};
                defer diag.deinit(self.allocator);
                syntax.formatPattern(self.allocator, self.program.heap, p, &out.writer, &diag) catch |err| switch (err) {
                    error.InvalidSyntax => return self.diag.syntaxError(self.allocator, "", diag),
                    error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
                };
                const shown = out.written();
                if (p.* == .in)
                    return self.fail("the set {s} is declared as {s}; a declaration gives the set itself, without in( )", .{ k, shown });
                return self.fail("the set {s} is declared as {s}, which is not a set; for the set of everything that pattern builds write ^({s})", .{ k, shown, shown });
            }
        }

        var path: std.ArrayList([]const u8) = .empty;
        defer path.deinit(self.allocator);
        var checked: Table(void) = .empty;
        defer checked.deinit(self.allocator);
        for (keys) |k| try self.visitSet(&path, &checked, k);
    }

    fn visitSet(self: Resolver, path: *std.ArrayList([]const u8), checked: *Table(void), k: []const u8) Error!void {
        if (checked.contains(k)) return;
        const set = self.program.sets.get(k) orelse return;
        for (path.items) |ancestor| {
            if (eql(u8, ancestor, k)) {
                try path.append(self.allocator, k);
                const chain = try std.mem.join(self.allocator, " → ", path.items);
                defer self.allocator.free(chain);
                return self.fail("the set {s} refers to itself without consuming anything: {s}", .{ k, chain });
            }
        }
        try path.append(self.allocator, k);
        defer _ = path.pop();
        try self.visitUnguarded(path, checked, set.pattern);
        try checked.put(self.allocator, k, {});
    }

    fn visitUnguarded(self: Resolver, path: *std.ArrayList([]const u8), checked: *Table(void), p: *const Pattern) Error!void {
        switch (p.*) {
            .set_ref => |ref| try self.visitSet(path, checked, try self.key(.set, ref.path, ref.name)),
            .in, .language => |q| try self.visitUnguarded(path, checked, q),
            .int_width => |r| try self.visitUnguarded(path, checked, r.pattern),
            .float_width => |r| try self.visitUnguarded(path, checked, r.pattern),
            .repeat => |r| try self.visitUnguarded(path, checked, r.pattern),
            .operation => |op| for (op.items) |q| try self.visitUnguarded(path, checked, q),
            else => {},
        }
    }
};

fn firstVariable(p: *const Pattern) ?*const Pattern {
    return switch (p.*) {
        .variable, .custom => p,
        .list_item, .set_item, .char, .in, .language, .byte => |q| firstVariable(q),
        .int_width => |r| firstVariable(r.pattern),
        .float_width => |r| firstVariable(r.pattern),
        .pack => |r| firstVariable(r.pattern),
        .entry, .sized => |ps| firstVariable(ps[0]) orelse firstVariable(ps[1]),
        .repeat => |r| firstVariable(r.pattern) orelse firstVariable(r.lo) orelse firstVariable(r.hi),
        // The OCaml variable check does not descend into vectors.
        .operation => |op| blk: {
            for (op.items) |q| if (firstVariable(q)) |v| break :blk v;
            break :blk null;
        },
        else => null,
    };
}

fn isSet(p: *const Pattern) bool {
    return switch (p.*) {
        .empty, .set_item, .int_type, .float_type, .set_ref, .language => true,
        .operation => |op| blk: {
            if (op.op != .cat and op.op != .disj) break :blk false;
            for (op.items) |q| if (!isSet(q)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn movedSet(name: []const u8) ?[]const u8 {
    const moved = std.StaticStringMap([]const u8).initComptime(.{
        .{ "utf8", "std/unicode^char" },
        .{ "unicode", "std/unicode^char" },
        .{ "ascii", "std/ascii^char" },
        .{ "latin1", "std/latin1^char" },
        .{ "digit", "std/ascii^digit or std/unicode^digit" },
        .{ "lower", "std/ascii^lower or std/unicode^lower" },
        .{ "upper", "std/ascii^upper or std/unicode^upper" },
        .{ "alpha", "std/ascii^alpha or std/unicode^letter" },
        .{ "alnum", "std/ascii^alnum" },
        .{ "space", "std/ascii^space or std/unicode^space" },
        .{ "punct", "std/ascii^punct or std/unicode^punct" },
        .{ "control", "std/ascii^control or std/unicode^control" },
    });
    return moved.get(name);
}
