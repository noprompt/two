//! Recursive descent over the complete token stream, as in parser.ml.
const std = @import("std");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");
const value = @import("../value.zig");
const Pattern = tree.Pattern;
const Control = tree.Control;
const Declaration = tree.Declaration;
const Operator = tree.Operator;
const Error = tree.Error;
const Allocator = std.mem.Allocator;
const Tag = std.meta.Tag(lexer.Kind);
const eql = std.mem.eql;

pub fn parseProgram(allocator: Allocator, heap: *value.Heap, source: []const u8, diag: *tree.Diagnostic) Error!tree.Document {
    return parseDocument(allocator, heap, source, diag, false);
}

pub fn parseProgramWithSites(allocator: Allocator, heap: *value.Heap, source: []const u8, diag: *tree.Diagnostic) Error!tree.Document {
    return parseDocument(allocator, heap, source, diag, true);
}

fn parseDocument(allocator: Allocator, heap: *value.Heap, source: []const u8, diag: *tree.Diagnostic, with_sites: bool) Error!tree.Document {
    var storage = tree.Storage.init(allocator, heap);
    errdefer storage.deinit();
    const text = try storage.allocator().dupe(u8, source);
    var parser = try Parser.initOwned(&storage, allocator, text, diag);
    var declarations: std.ArrayList(Declaration) = .empty;
    parser.source = text;
    parser.with_sites = with_sites;
    var pending: std.ArrayList(*const Pattern) = .empty;
    while (parser.tag() != .eof) {
        const token = parser.peek();
        const decl = try parser.declaration();
        try declarations.append(parser.arena, decl);
        if (!with_sites) continue;
        switch (decl) {
            .comment => |p| {
                try pending.append(parser.arena, p);
                continue;
            },
            .req => try parser.site(token, .req, 3, pending.items),
            .word => |word| try parser.site(token, .word, word.name.len + @intFromBool(token.kind == .dot_name), pending.items),
            .set => |set| try parser.site(token, .set, set.name.len + 1, pending.items),
            .kind => |kind| try parser.site(token, .kind, kind.name.len + 1, pending.items),
        }
        pending.clearRetainingCapacity();
    }
    return .{ .storage = storage, .declarations = declarations.items, .sites = parser.sites.items, .text = text };
}

pub fn Parsed(comptime T: type) type {
    return struct {
        storage: tree.Storage,
        root: T,

        pub fn deinit(self: *@This()) void {
            self.storage.deinit();
        }
    };
}

pub fn parsePattern(allocator: Allocator, heap: *value.Heap, source: []const u8, diag: *tree.Diagnostic) Error!Parsed(*const Pattern) {
    var storage = tree.Storage.init(allocator, heap);
    errdefer storage.deinit();
    var parser = try Parser.init(&storage, allocator, source, diag);
    const root = try parser.pattern();
    if (parser.tag() != .eof) return parser.fail("trailing input after pattern", .{});
    return .{ .storage = storage, .root = root };
}

pub fn parseWord(allocator: Allocator, heap: *value.Heap, source: []const u8, diag: *tree.Diagnostic) Error!Parsed(tree.Name) {
    var storage = tree.Storage.init(allocator, heap);
    errdefer storage.deinit();
    var parser = try Parser.init(&storage, allocator, source, diag);
    if (parser.tokens.len == 2) {
        if (parser.wordRef()) |root| return .{ .storage = storage, .root = root };
    }
    return diag.fail(allocator, 1, "expected a word such as app.main, or .main for a word of the file named: {s}", .{source});
}

const Keyword = enum { get, set, die, exe, new, all, any, one, job, max, min, char, in };

const Parser = struct {
    storage: *tree.Storage,
    arena: Allocator,
    diag_allocator: Allocator,
    diag: *tree.Diagnostic,
    tokens: []const lexer.Token,
    pos: usize = 0,
    in_comment: bool = false,
    source: []const u8 = "",
    with_sites: bool = false,
    sites: std.ArrayList(tree.Site) = .empty,

    fn site(self: *Parser, token: lexer.Token, kind: @FieldType(tree.Site, "kind"), len: usize, docs: []const *const Pattern) Error!void {
        if (!self.with_sites) return;
        try self.sites.append(self.arena, .{
            .label = self.source[token.offset..][0..len],
            .line = token.line,
            .offset = token.offset,
            .kind = kind,
            .docs = try self.arena.dupe(*const Pattern, docs),
        });
    }

    fn init(storage: *tree.Storage, allocator: Allocator, source: []const u8, diag: *tree.Diagnostic) Error!Parser {
        const arena = storage.allocator();
        return initOwned(storage, allocator, try arena.dupe(u8, source), diag);
    }

    fn initOwned(storage: *tree.Storage, allocator: Allocator, source: []const u8, diag: *tree.Diagnostic) Error!Parser {
        const arena = storage.allocator();
        return .{
            .storage = storage,
            .arena = arena,
            .diag_allocator = allocator,
            .diag = diag,
            .tokens = try lexer.tokenize(arena, source, allocator, diag),
        };
    }

    fn peek(self: *const Parser) lexer.Token {
        return self.tokens[self.pos];
    }

    fn tag(self: *const Parser) Tag {
        return self.peek().kind;
    }

    fn take(self: *Parser) lexer.Kind {
        const kind = self.peek().kind;
        self.pos += 1;
        return kind;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return self.diag.fail(self.diag_allocator, self.peek().line, fmt, args);
    }

    fn expect(self: *Parser, expected: Tag, what: []const u8) Error!void {
        if (self.tag() != expected) return self.fail("expected {s}", .{what});
        _ = self.take();
    }

    fn node(self: *Parser, comptime T: type, item: T) Error!*const T {
        const result = try self.arena.create(T);
        result.* = item;
        return result;
    }

    fn number(self: *Parser, digits: []const u8) Error!value.Value {
        const literal = value.integer.parse(self.storage.heap, digits, 10) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // The lexer supplied decimal digits.
        };
        return self.storage.own(literal);
    }

    // OCaml checks the byte structure here and checks scalar validity only when
    // quoting. In particular it decodes overlong sequences.
    fn string(self: *Parser, text: []const u8) Error![]const u21 {
        var cps: std.ArrayList(u21) = .empty;
        var rest = text;
        while (rest.len != 0) {
            const lead = rest[0];
            const len: usize = switch (lead) {
                0...0x7f => 1,
                0xc0...0xdf => 2,
                0xe0...0xef => 3,
                0xf0...0xf7 => 4,
                else => return self.fail("a string literal is not valid UTF-8", .{}),
            };
            if (rest.len < len) return self.fail("a string literal is not valid UTF-8", .{});
            const mask: u8 = switch (len) {
                1 => 0x7f,
                2 => 0x1f,
                3 => 0xf,
                else => 7,
            };
            var cp: u21 = lead & mask;
            for (rest[1..len]) |c| {
                if (c & 0xc0 != 0x80) return self.fail("a string literal is not valid UTF-8", .{});
                cp = (cp << 6) | (c & 0x3f);
            }
            try cps.append(self.arena, cp);
            rest = rest[len..];
        }
        return cps.items;
    }

    fn appendOperand(self: *Parser, op: Operator, operands: *std.ArrayList(*const Pattern), operand: *const Pattern) Error!void {
        if (operand.* == .operation and operand.operation.op == op) {
            try operands.appendSlice(self.arena, operand.operation.items);
        } else try operands.append(self.arena, operand);
    }

    fn operation(self: *Parser, op: Operator, items: []const *const Pattern) Error!*const Pattern {
        var flat: std.ArrayList(*const Pattern) = .empty;
        for (items) |item| try self.appendOperand(op, &flat, item);
        return self.finishOperation(op, flat.items);
    }

    fn finishOperation(self: *Parser, op: Operator, items: []const *const Pattern) Error!*const Pattern {
        if (items.len == 1) return items[0];
        return self.node(Pattern, .{ .operation = .{ .op = op, .items = items } });
    }

    fn pattern(self: *Parser) Error!*const Pattern {
        const first = try self.term();
        const op = infix(self.tag()) orelse return first;
        var operands: std.ArrayList(*const Pattern) = .empty;
        try self.appendOperand(op, &operands, first);
        while (infix(self.tag())) |next| {
            if (next != op) return self.fail("mixing ., \\. and + needs parentheses", .{});
            _ = self.take();
            try self.appendOperand(op, &operands, try self.term());
        }
        return self.finishOperation(op, operands.items);
    }

    fn infix(token: Tag) ?Operator {
        return switch (token) {
            .cat => .cat,
            .disj => .disj,
            .plus => .add,
            else => null,
        };
    }

    fn term(self: *Parser) Error!*const Pattern {
        const first = try self.primary();
        if (self.tag() != .star) return first;
        var operands: std.ArrayList(*const Pattern) = .empty;
        try self.appendOperand(.mul, &operands, first);
        while (self.tag() == .star) {
            _ = self.take();
            try self.appendOperand(.mul, &operands, try self.primary());
        }
        return self.finishOperation(.mul, operands.items);
    }

    fn primary(self: *Parser) Error!*const Pattern {
        const base_node = try self.base();
        if (!self.peek().ws) switch (self.peek().kind) {
            .int_type => |width| {
                _ = self.take();
                return self.node(Pattern, .{ .int_width = .{ .pattern = base_node, .width = width } });
            },
            .float_type => |format| {
                _ = self.take();
                return self.node(Pattern, .{ .float_width = .{ .pattern = base_node, .format = format } });
            },
            else => {},
        };
        return base_node;
    }

    fn delimitedItems(self: *Parser, close: Tag) Error![]*const Pattern {
        _ = self.take();
        var result: std.ArrayList(*const Pattern) = .empty;
        while (self.tag() != close) {
            if (self.tag() == .eof) return self.fail("unexpected end of input", .{});
            try result.append(self.arena, try self.pattern());
        }
        _ = self.take();
        return result.items;
    }

    fn base(self: *Parser) Error!*const Pattern {
        if (self.removedControl()) return self.fail(removed.message, .{});
        if (self.in_comment) {
            if (self.wordRef()) |ref| return self.node(Pattern, .{ .word_ref = ref });
        }
        const token = self.peek().kind;
        switch (token) {
            .lbrack, .lbrace => {
                const list = token == .lbrack;
                const ps = try self.delimitedItems(if (list) .rbrack else .rbrace);
                if (ps.len == 0) return self.node(Pattern, if (list) .nil else .empty);
                for (ps) |*p| p.* = try self.node(Pattern, if (list) .{ .list_item = p.* } else .{ .set_item = p.* });
                return self.finishOperation(.cat, ps);
            },
            .langle => return self.node(Pattern, .{ .vector = try self.delimitedItems(.rangle) }),
            .lparen => {
                const ps = try self.delimitedItems(.rparen);
                return switch (ps.len) {
                    0 => self.fail("() is empty: write (p) to group, or (key value) for an entry", .{}),
                    1 => ps[0],
                    2 => self.node(Pattern, .{ .entry = ps[0..2].* }),
                    else => self.fail("( ) holds one pattern (grouping) or two (an entry, (key value)); use <…> for a vector or […] for a list", .{}),
                };
            },
            .func => |name| return self.function(name),
            .slash3 => return self.fail("/// can't go inside a pattern", .{}),
            .ident => |name| if (!eql(u8, name, "inf") and !eql(u8, name, "nan")) return self.fail("expected a pattern", .{}),
            .number, .string, .bytes, .qvar, .cvar, .symbol, .int_type, .set_ref, .float_type, .float => {},
            else => return self.fail("expected a pattern", .{}),
        }
        _ = self.take();
        return self.node(Pattern, switch (token) {
            .number => |digits| .{ .number = try self.number(digits) },
            .string => |text| .{ .string = try self.string(text) },
            .bytes => |bytes| .{ .bytes = try self.storage.own(try self.storage.heap.bytes(bytes)) },
            .qvar => |name| .{ .variable = name },
            .cvar => |ref| .{ .custom = .{ .kind = ref.kind, .variable = ref.variable } },
            .symbol => |name| .{ .symbol = name },
            .int_type => |width| .{ .int_type = width },
            .set_ref => |name| .{ .set_ref = name },
            .float_type => |name| .{ .float_type = name },
            .float, .ident => |text| .{ .float = text },
            else => unreachable,
        });
    }

    const Function = enum { max, min, byte, sized, char, in, language, many, pack };

    fn function(self: *Parser, name: []const u8) Error!*const Pattern {
        const fun: Function = if (eql(u8, name, "^")) .language else if (isPack(name)) .pack else std.meta.stringToEnum(Function, name) orelse return self.fail("unknown pattern function {s}(", .{name});
        // Internal tags are not recognized surface functions.
        if ((fun == .language and !eql(u8, name, "^")) or (fun == .pack and !isPack(name))) {
            return self.fail("unknown pattern function {s}(", .{name});
        }
        const ps = try self.delimitedItems(.rparen);
        switch (fun) {
            .max, .min => {
                if (ps.len == 0) return self.fail("{s}( needs at least one pattern", .{name});
                return self.operation(if (fun == .max) .max else .min, ps);
            },
            .byte, .char, .in, .pack => {
                if (ps.len != 1) return self.fail("{s}( takes exactly one pattern", .{name});
                return self.node(Pattern, switch (fun) {
                    .byte => .{ .byte = ps[0] },
                    .char => .{ .char = ps[0] },
                    .in => .{ .in = ps[0] },
                    .pack => .{ .pack = .{ .name = name, .pattern = ps[0] } },
                    else => unreachable,
                });
            },
            .sized => {
                if (ps.len != 2) return self.fail("sized( takes a count and a pattern: sized(n p)", .{});
                return self.node(Pattern, .{ .sized = ps[0..2].* });
            },
            .language => {
                if (ps.len == 0) return self.fail("^( needs a pattern", .{});
                const inner = if (ps.len == 1) ps[0] else try self.operation(.cat, ps);
                return self.node(Pattern, .{ .language = inner });
            },
            .many => return self.repeat(ps),
        }
    }

    fn isPack(name: []const u8) bool {
        const names = .{
            "u8",      "i8",      "u16le", "u16be", "i16le", "i16be", "u32le", "u32be", "i32le", "i32be",
            "u64le",   "u64be",   "i64le", "i64be", "f32le", "f32be", "f64le", "f64be", "utf8",  "latin1",
            "utf16le", "utf16be",
        };
        inline for (names) |n| if (eql(u8, n, name)) return true;
        return false;
    }

    fn repeat(self: *Parser, ps: []*const Pattern) Error!*const Pattern {
        if (ps.len == 0 or ps.len > 3) return self.fail("many( takes a pattern and up to two counts: many(p n m)", .{});
        const heap = self.storage.heap;
        const zero = try heap.int(0);
        const max = try self.number(tree.rep_max);
        const lo = if (ps.len >= 2) ps[1] else try self.node(Pattern, .{ .number = zero });
        const hi = if (ps.len == 3) ps[2] else try self.node(Pattern, .{ .number = max });
        if (lo.* == .number) {
            const negative = value.compare(heap, lo.number, zero) == .lt;
            if (hi.* == .number and (negative or value.compare(heap, lo.number, hi.number) == .gt or
                value.compare(heap, hi.number, max) == .gt)) return self.fail("many(p n m) needs 0 ≤ n ≤ m ≤ the top of u64", .{});
            if (negative) return self.fail("many(p n m) needs 0 ≤ n", .{});
        }
        return self.node(Pattern, .{ .repeat = .{ .pattern = ps[0], .lo = lo, .hi = hi } });
    }

    fn keyword(self: *const Parser) ?Keyword {
        return switch (self.peek().kind) {
            .ident => |name| std.meta.stringToEnum(Keyword, name),
            else => null,
        };
    }

    fn wordRef(self: *Parser) ?tree.Name {
        const ref: tree.Name = switch (self.peek().kind) {
            .dot_name, .bang_name => |name| .{ .name = name },
            .word_ref => |name| name,
            else => return null,
        };
        _ = self.take();
        return ref;
    }

    const removed = .{ .spelling = "nop", .message = "nop is gone: write /// p" };

    fn removedControl(self: *const Parser) bool {
        return switch (self.peek().kind) {
            .ident, .func => |name| eql(u8, name, removed.spelling),
            else => false,
        };
    }

    fn commentPattern(self: *Parser) Error!*const Pattern {
        _ = self.take();
        self.in_comment = true;
        defer self.in_comment = false;
        return self.pattern();
    }

    fn startsAtom(self: *const Parser) bool {
        if (self.removedControl()) return true;
        return switch (self.tag()) {
            .lparen, .lbrace, .slash3 => true,
            else => if (self.keyword()) |kw| switch (kw) {
                .max, .min, .char, .in => false,
                else => true,
            } else false,
        };
    }

    fn control(self: *Parser) Error!*const Control {
        const first = try self.sequence();
        const op = self.tag();
        if (op != .bar and op != .semi) return first;
        var arms: std.ArrayList(*const Control) = .empty;
        try arms.append(self.arena, first);
        while (self.tag() == .bar or self.tag() == .semi) {
            if (self.tag() != op) return self.fail("mixing | and ; needs parentheses", .{});
            _ = self.take();
            try arms.append(self.arena, try self.sequence());
        }
        return self.node(Control, if (op == .bar) .{ .alternative = arms.items } else .{ .soft_cut = arms.items });
    }

    fn sequence(self: *Parser) Error!*const Control {
        const first = try self.atom();
        if (!self.startsAtom()) return first;
        var controls: std.ArrayList(*const Control) = .empty;
        try controls.append(self.arena, first);
        while (self.startsAtom()) try controls.append(self.arena, try self.atom());
        return self.node(Control, .{ .sequence = controls.items });
    }

    fn atom(self: *Parser) Error!*const Control {
        if (self.removedControl()) return self.fail(removed.message, .{});
        switch (self.peek().kind) {
            .slash3 => return self.node(Control, .{ .comment = try self.commentPattern() }),
            .lparen, .lbrace => {
                const group = self.take() == .lparen;
                const inner = try self.control();
                try self.expect(if (group) .rparen else .rbrace, if (group) ")" else "}");
                return self.node(Control, if (group) .{ .group = inner } else .{ .block = inner });
            },
            else => {},
        }
        if (self.keyword()) |kw| {
            switch (kw) {
                .get, .set, .die, .new => {
                    _ = self.take();
                    const p = try self.pattern();
                    return self.node(Control, switch (kw) {
                        .get => .{ .get = p },
                        .set => .{ .set = p },
                        .die => .{ .die = p },
                        .new => .{ .new = p },
                        else => unreachable,
                    });
                },
                .all, .any, .one, .job => {
                    _ = self.take();
                    const c = try self.atom();
                    return self.node(Control, switch (kw) {
                        .all => .{ .all = c },
                        .any => .{ .any = c },
                        .one => .{ .one = c },
                        .job => .{ .job = c },
                        else => unreachable,
                    });
                },
                .exe => {
                    _ = self.take();
                    return self.node(Control, .{ .exe = self.wordRef() orelse return self.fail("expected a word after exe", .{}) });
                },
                else => {},
            }
        }
        return self.fail("expected get, set, ///, exe, all, any, one, ( or {{", .{});
    }

    fn declaration(self: *Parser) Error!Declaration {
        if (self.removedControl()) return self.fail(removed.message, .{});
        switch (self.peek().kind) {
            .slash3 => return .{ .comment = try self.commentPattern() },
            .set_ref => |ref| {
                if (ref.path.len != 0) return self.fail("a set is declared with a plain ^name in its own file", .{});
                _ = self.take();
                return .{ .set = .{ .name = ref.name, .pattern = try self.pattern() } };
            },
            .ident => |name| {
                if (eql(u8, name, "req")) {
                    _ = self.take();
                    if (self.tag() != .ident) return self.fail("expected a module path after req, such as req json or req std/io", .{});
                    return .{ .req = self.take().ident };
                }
                if (self.keyword() == null) return self.fail("a file is a module, so its declarations go at the top level: remove the wrapper {s} {{ … }}", .{name});
            },
            .dot_name, .bang_name => |name| {
                _ = self.take();
                const block = self.tag() == .lbrace;
                if (!block and self.tag() != .lparen) return self.fail("expected {{ or ( after a word name", .{});
                _ = self.take();
                const body = try self.control();
                try self.expect(if (block) .rbrace else .rparen, if (block) "}" else ")");
                return .{ .word = .{ .name = name, .body = if (block) .{ .block = body } else .{ .inline_body = body } } };
            },
            .kind => |name| {
                _ = self.take();
                try self.expect(.lbrace, "{ after a kind name");
                var rules: [4]?*const Control = @splat(null);
                var docs: [4]std.ArrayList(*const Pattern) = @splat(.empty);
                var pending: std.ArrayList(*const Pattern) = .empty;
                while (self.tag() != .rbrace) {
                    if (self.tag() == .slash3) {
                        try pending.append(self.arena, try self.commentPattern());
                        continue;
                    }
                    if (self.removedControl()) return self.fail(removed.message, .{});
                    const token = self.peek();
                    const rule = switch (token.kind) {
                        .ident => |text| std.meta.stringToEnum(tree.Rule, text),
                        else => null,
                    } orelse return self.fail("expected new, set, get or end", .{});
                    _ = self.take();
                    try self.expect(.lbrace, "{");
                    const index = @backingInt(rule);
                    try docs[index].appendSlice(self.arena, pending.items);
                    try self.site(token, .rule, @tagName(rule).len, pending.items);
                    pending.clearRetainingCapacity();
                    rules[index] = try self.control();
                    try self.expect(.rbrace, "}");
                }
                _ = self.take();
                return .{ .kind = .{
                    .name = name,
                    .rules = rules,
                    .rule_docs = .{ docs[0].items, docs[1].items, docs[2].items, docs[3].items },
                    .trailing_docs = pending.items,
                } };
            },
            else => {},
        }
        return self.fail("expected req, a .word, a !word, an @kind or a ^set declaration", .{});
    }
};
