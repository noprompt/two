//! The lexer records whether whitespace preceded each token for width suffixes.
const std = @import("std");
const tree = @import("tree.zig");
const value = @import("../value.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Kind = union(enum) {
    lbrack,
    rbrack,
    lbrace,
    rbrace,
    lparen,
    rparen,
    langle,
    rangle,
    bar,
    semi,
    cat,
    disj,
    star,
    plus,
    qvar: []const u8,
    cvar: struct { kind: tree.Name, variable: []const u8 },
    kind: []const u8,
    int_type: tree.Width,
    set_ref: tree.Name,
    float_type: []const u8,
    float: []const u8,
    bytes: []const u8,
    number: []const u8,
    string: []const u8,
    symbol: tree.Name,
    dot_name: []const u8,
    bang_name: []const u8,
    word_ref: tree.Name,
    ident: []const u8,
    func: []const u8,
    slash3,
    eof,
};

pub const Token = struct { kind: Kind, ws: bool, line: usize, offset: usize };

/// Tokens and their payloads borrow from the source or the caller's arena.
pub fn tokenize(arena: Allocator, source: []const u8, diag_allocator: Allocator, diag: *tree.Diagnostic) tree.Error![]const Token {
    var lex: Lexer = .{ .arena = arena, .source = source, .diag_allocator = diag_allocator, .diag = diag };
    var tokens: std.ArrayList(Token) = .empty;
    var ws = true;
    while (lex.pos < source.len) {
        switch (lex.peek(0)) {
            '\n', ' ', '\t', '\r' => |c| {
                lex.line += @intFromBool(c == '\n');
                lex.pos += 1;
                ws = true;
            },
            else => {
                const offset = lex.pos;
                const kind = try lex.next();
                try tokens.append(arena, .{ .kind = kind, .ws = ws, .line = lex.line, .offset = offset });
                ws = false;
            },
        }
    }
    try tokens.append(arena, .{ .kind = .eof, .ws = ws, .line = lex.line, .offset = lex.pos });
    return tokens.items;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isRun(c: u8) bool {
    return isIdent(c) or std.mem.indexOfScalar(u8, "/:.!^", c) != null;
}

fn isDigit(c: u8) bool {
    return std.ascii.isDigit(c);
}

pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0c");
}

const Lexer = struct {
    arena: Allocator,
    source: []const u8,
    diag_allocator: Allocator,
    diag: *tree.Diagnostic,
    pos: usize = 0,
    line: usize = 1,

    fn peek(self: *const Lexer, offset: usize) u8 {
        return if (self.pos + offset < self.source.len) self.source[self.pos + offset] else 0;
    }

    fn atSlash3(self: *const Lexer) bool {
        return self.peek(0) == '/' and self.peek(1) == '/' and self.peek(2) == '/';
    }

    fn read(self: *Lexer, comptime predicate: fn (u8) bool) []const u8 {
        const start = self.pos;
        while (self.pos < self.source.len and predicate(self.peek(0))) self.pos += 1;
        return self.source[start..self.pos];
    }

    fn fail(self: *Lexer, comptime fmt: []const u8, args: anytype) tree.Error {
        return self.diag.fail(self.diag_allocator, self.line, fmt, args);
    }

    fn name(self: *Lexer, after: []const u8) tree.Error![]const u8 {
        const text = self.read(isIdent);
        if (text.len == 0) return self.fail("expected a name after {s}", .{after});
        return text;
    }

    fn variable(self: *Lexer, kind: []const u8) tree.Error![]const u8 {
        const sep = self.peek(0);
        self.pos += 1;
        const text = self.read(isIdent);
        if (sep == '/') return self.fail("write {s}'{s}, not {s}/{s}", .{ kind, text, kind, text });
        if (text.len == 0) return self.fail("expected a name after {s}'", .{kind});
        return text;
    }

    fn custom(self: *Lexer, path: []const u8) tree.Error!Kind {
        const start = self.pos - path.len;
        self.pos += 1;
        const kind_start = self.pos;
        if (self.peek(0) == '!') self.pos += 1;
        _ = try self.name("@");
        const kind = self.source[kind_start..self.pos];
        const spelling = self.source[start..self.pos];
        return switch (self.peek(0)) {
            '\'', '/' => .{ .cvar = .{
                .kind = .{ .path = path, .name = kind },
                .variable = try self.variable(spelling),
            } },
            else => if (path.len == 0) .{ .kind = kind } else self.fail("expected an apostrophe after {s}", .{spelling}),
        };
    }

    fn number(self: *Lexer, negative: bool) tree.Error!Kind {
        const start = self.pos;
        if (negative) self.pos += 1;
        const digits = self.read(isDigit);
        const fraction = self.peek(0) == '.' and isDigit(self.peek(1));
        if (fraction) {
            self.pos += 1;
            _ = self.read(isDigit);
        }
        const exponent = (self.peek(0) == 'e' or self.peek(0) == 'E') and
            (isDigit(self.peek(1)) or ((self.peek(1) == '-' or self.peek(1) == '+') and isDigit(self.peek(2))));
        const mantissa = self.source[start..self.pos];
        const normalized = if (exponent) blk: {
            self.pos += 1;
            if (self.peek(0) == '+') self.pos += 1;
            const exp_start = self.pos;
            if (self.peek(0) == '-') self.pos += 1;
            _ = self.read(isDigit);
            break :blk try std.fmt.allocPrint(self.arena, "{s}e{s}", .{ mantissa, self.source[exp_start..self.pos] });
        } else mantissa;
        if (isIdent(self.peek(0))) {
            _ = self.read(isIdent);
            return self.fail("malformed number {s}", .{self.source[start..self.pos]});
        }
        if (fraction or exponent) return .{ .float = normalized };

        const significant = std.mem.trimStart(u8, digits, "0");
        if (significant.len == 0) return .{ .number = "0" };
        if (!negative) return .{ .number = significant };
        return .{ .number = if (digits.len == significant.len) mantissa else try std.fmt.allocPrint(self.arena, "-{s}", .{significant}) };
    }

    fn run(self: *Lexer) tree.Error!Kind {
        const start = self.pos;
        while (isRun(self.peek(0)) and !self.atSlash3()) self.pos += 1;
        const text = self.source[start..self.pos];
        if (text[0] == '/') return self.fail("paths start at the project root, so there is no leading /: {s}", .{text});
        if (self.peek(0) == '@' and std.mem.indexOfAny(u8, text, ":^!.") == null)
            return self.custom(text);
        for (":^!.", 0..) |sep, priority| {
            const at = if (sep == ':') std.mem.indexOfScalar(u8, text, sep) else std.mem.lastIndexOfScalar(u8, text, sep);
            if (at) |i| {
                if (i + 1 == text.len) return self.fail("malformed name {s}", .{text});
                const ref: tree.Name = .{ .path = text[0..i], .name = text[if (sep == '!') i else i + 1..] };
                return switch (priority) {
                    0 => .{ .symbol = ref },
                    1 => .{ .set_ref = ref },
                    else => .{ .word_ref = ref },
                };
            }
        }
        if (self.peek(0) == '(') {
            self.pos += 1;
            return .{ .func = text };
        }
        return .{ .ident = text };
    }

    fn hex(c: u8) ?u8 {
        return std.fmt.charToDigit(c, 16) catch null;
    }

    fn quotedChar(c: u8, buf: *[8]u8) []const u8 {
        return switch (c) {
            '\n' => "'\\n'",
            '\r' => "'\\r'",
            '\t' => "'\\t'",
            8 => "'\\b'",
            '\\' => "'\\\\'",
            '\'' => "'\\''",
            32...38, 40...91, 93...126 => std.fmt.bufPrint(buf, "'{c}'", .{c}) catch unreachable,
            else => std.fmt.bufPrint(buf, "'\\{d:0>3}'", .{c}) catch unreachable,
        };
    }

    fn hexBytes(self: *Lexer) tree.Error!Kind {
        self.pos += 2;
        var bytes: std.ArrayList(u8) = .empty;
        var half: ?u8 = null;
        while (self.pos < self.source.len) : (self.pos += 1) {
            const c = self.peek(0);
            switch (c) {
                '"' => {
                    self.pos += 1;
                    if (half != null) return self.fail("x\"…\" needs two hex digits for every byte", .{});
                    return .{ .bytes = bytes.items };
                },
                ' ' => {},
                else => {
                    var buf: [8]u8 = undefined;
                    const digit = hex(c) orelse return self.fail("x\"…\" holds hex digits, not {s}", .{quotedChar(c, &buf)});
                    if (half) |h| {
                        try bytes.append(self.arena, h * 16 + digit);
                        half = null;
                    } else half = digit;
                },
            }
        }
        return self.fail("unterminated bytes", .{});
    }

    fn quoted(self: *Lexer, bytes: bool) tree.Error!Kind {
        self.pos += if (bytes) @as(usize, 2) else 1;
        var text: std.ArrayList(u8) = .empty;
        while (self.pos < self.source.len) {
            const c = self.peek(0);
            self.pos += 1;
            if (c == '"') return if (bytes) .{ .bytes = text.items } else .{ .string = text.items };
            if (c == '\\' and self.pos < self.source.len) {
                const escape = self.peek(0);
                self.pos += 1;
                const decoded: u8 = switch (escape) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '0' => if (bytes) 0 else escape,
                    'x' => blk: {
                        if (bytes) {
                            if (hex(self.peek(0))) |hi| {
                                if (hex(self.peek(1))) |lo| {
                                    self.pos += 2;
                                    break :blk hi * 16 + lo;
                                }
                            }
                        }
                        break :blk escape;
                    },
                    else => escape,
                };
                try text.append(self.arena, decoded);
            } else {
                if (bytes and c > 127) return self.fail("b\"…\" holds ASCII; write other bytes as \\xHH, or use utf8(\"…\")", .{});
                self.line += @intFromBool(c == '\n');
                try text.append(self.arena, c);
            }
        }
        return self.fail("unterminated {s}", .{if (bytes) "bytes" else "string"});
    }

    fn next(self: *Lexer) tree.Error!Kind {
        const c = self.peek(0);
        const following = self.peek(1);
        const punctuation: ?Kind = switch (c) {
            '[' => .lbrack,
            ']' => .rbrack,
            '{' => .lbrace,
            '}' => .rbrace,
            '(' => .lparen,
            ')' => .rparen,
            '<' => .langle,
            '>' => .rangle,
            '|' => .bar,
            ';' => .semi,
            '*' => .star,
            '+' => .plus,
            '.' => if (!isIdent(following)) .cat else null,
            else => null,
        };
        if (punctuation) |kind| {
            self.pos += 1;
            return kind;
        }
        switch (c) {
            '\\' => if (following == '.') {
                self.pos += 2;
                return .disj;
            },
            '/' => if (self.atSlash3()) {
                self.pos += 3;
                return .slash3;
            },
            '.', '!' => if (isIdent(following)) {
                const start = self.pos;
                self.pos += 1;
                const text = self.read(isIdent);
                return if (c == '.') .{ .dot_name = text } else .{ .bang_name = self.source[start..self.pos] };
            },
            '-' => {
                if (isDigit(following)) return self.number(true);
                if (std.mem.startsWith(u8, self.source[self.pos..], "-inf") and !isIdent(self.peek(4))) {
                    self.pos += 4;
                    return .{ .float = "-inf" };
                }
            },
            '?' => if (following == '\'' or following == '/') {
                self.pos += 1;
                return .{ .qvar = try self.variable("?") };
            },
            '@' => return self.custom(""),
            '^' => {
                if (following == '(') {
                    self.pos += 2;
                    return .{ .func = "^" };
                }
                if ((following == 'u' or following == 'i') and isDigit(self.peek(2))) {
                    self.pos += 2;
                    const digits = self.read(isDigit);
                    // A width's bounds are exact integers of that many bits,
                    // so the widest is 2^24: each bound then fits in 2 MiB.
                    const max_width = 1 << 24;
                    const parsed = std.fmt.parseInt(u62, digits, 10) catch max_width + 1;
                    if (parsed > max_width) {
                        const w: []const u8 = if (following == 'i') "^i" else "^u";
                        return self.fail("width too large: {s}{s} (at most {s}{d})", .{ w, digits, w, max_width });
                    }
                    const bits = parsed;
                    return .{ .int_type = .{ .signed = following == 'i', .bits = bits } };
                }
                if (std.ascii.isLower(following)) {
                    self.pos += 1;
                    const text = self.read(isIdent);
                    return if (value.fl.Format.find(text) != null) .{ .float_type = text } else .{ .set_ref = .{ .name = text } };
                }
            },
            'x' => if (following == '"') return self.hexBytes(),
            'b' => if (following == '"') return self.quoted(true),
            '"' => return self.quoted(false),
            ':' => {
                self.pos += 1;
                return .{ .symbol = .{ .name = try self.name(":") } };
            },
            '0'...'9' => return self.number(false),
            else => {},
        }
        if (isIdent(c) or c == '/') return self.run();
        var buf: [8]u8 = undefined;
        return self.fail("unexpected character {s}", .{quotedChar(c, &buf)});
    }
};
