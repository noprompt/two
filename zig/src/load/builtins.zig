//! Loading metadata from Builtins.all and Obj.builtin_set in the reference.

pub const Module = struct {
    path: []const u8,
    words: []const []const u8 = &.{},
    sets: []const []const u8 = &.{},
};

pub const modules = [_]Module{
    .{
        .path = "std/ascii",
        .sets = &.{ "char", "digit", "lower", "upper", "alpha", "alnum", "xdigit", "space", "blank", "punct", "graph", "print", "control" },
    },
    .{
        .path = "std/bits",
        .words = &.{ "and", "or", "xor", "shl", "shr", "not", "count" },
    },
    .{
        .path = "std/bytes",
        .words = &.{ "length", "at", "slice", "list", "from-list", "hex", "from-hex" },
        .sets = &.{"byte"},
    },
    .{
        .path = "std/float",
        .words = &.{ "sub", "div", "pow", "atan2", "rem", "neg", "abs", "sqrt", "exp", "log", "sin", "cos", "tan", "asin", "acos", "atan", "lt", "le", "eq", "ne", "floor", "ceil", "trunc", "round", "pi", "e", "from-int", "is-nan", "is-finite", "parse", "show", "bits", "from-bits" },
    },
    .{
        .path = "std/fs",
        .words = &.{ "!list", "!info", "!read-file", "!write-file", "!append-file", "!read-bytes", "!write-bytes", "!mkdir", "!remove", "!rename", "!temp-dir" },
    },
    .{
        .path = "std/int",
        .words = &.{ "parse", "show", "parse-base", "show-base" },
    },
    .{
        .path = "std/io",
        .words = &.{ "!open", "!stdin", "!stdout", "!stderr", "!read", "!unread", "!write", "!read-bytes", "!flush", "!close", "!print" },
    },
    .{
        .path = "std/job",
        .words = &.{ "!self", "!send", "!take", "!wait" },
        .sets = &.{"job"},
    },
    .{
        .path = "std/latin1",
        .sets = &.{"char"},
    },
    .{
        .path = "std/net",
        .words = &.{ "!connect", "!listen", "!accept" },
    },
    .{
        .path = "std/os",
        .words = &.{ "!args", "!env", "!cwd", "!exit" },
    },
    .{
        .path = "std/path",
        .words = &.{ "join", "dir", "base", "ext", "stem" },
    },
    .{
        .path = "std/proc",
        .words = &.{"!run"},
    },
    .{
        .path = "std/text",
        .words = &.{ "length", "chars", "split", "join", "lines", "words", "trim", "trim-start", "trim-end", "find", "contains", "starts", "ends", "replace", "upper", "lower", "repeat", "reverse", "at", "slice", "pad-start", "pad-end" },
    },
    .{
        .path = "std/time",
        .words = &.{ "!now", "!sleep", "date", "from-date", "iso", "parse-iso" },
    },
    .{
        .path = "std/unicode",
        .sets = &.{ "char", "assigned", "letter", "upper", "lower", "digit", "number", "punct", "symbol", "mark", "space", "control", "id-start", "id-continue" },
    },
    .{
        .path = "std/vec",
        .words = &.{ "size", "at", "with", "dot", "cross", "matmul", "transpose", "zeros", "identity", "from", "list" },
    },
};

// The prelude kind from Prelude.source.
pub const prelude =
    \\@mut {
    \\  new { /// "the state is the value" }
    \\  set { set [?'in ?'cur]  get ?'in }
    \\  get { set ?'v  get [?'v ?'v] }
    \\}
;

// Ordinary Two, matching Prelude.result_source in the reference.
pub const result_modules = [_][]const u8{ "std/io", "std/fs", "std/net", "std/proc" };
pub const result_source =
    \\/// "Unwrap a success answer, or stop with the exception's reason."
    \\.ok
    \\{  set [:ok]
    \\   get []
    \\|  set [:ok ?'value]
    \\   get ?'value
    \\|  set [:ok ?'first ?'second] . ?'rest
    \\   get [?'first ?'second] . ?'rest
    \\|  set [:error ?'why]
    \\   die ?'why }
;
