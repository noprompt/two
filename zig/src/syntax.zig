//! Text to syntax and back (§3, §5.5). Uses value for integer and byte
//! literals; float spelling and unresolved names remain in the syntax tree.

pub const lexer = @import("syntax/lexer.zig");
pub const Name = tree.Name;
pub const Width = tree.Width;
pub const Operator = tree.Operator;
pub const Pattern = tree.Pattern;
pub const Control = tree.Control;
pub const Body = tree.Body;
pub const Rule = tree.Rule;
pub const Declaration = tree.Declaration;
pub const Document = tree.Document;
pub const Site = tree.Site;
pub const Storage = tree.Storage;
/// On InvalidSyntax, the caller owns the diagnostic message.
pub const Diagnostic = tree.Diagnostic;
pub const Error = tree.Error;
/// Copies the borrowed source into a document that owns its tree and literals.
pub const parseProgram = parser.parseProgram;
pub const parseProgramWithSites = parser.parseProgramWithSites;
pub const ParsedPattern = parser.Parsed(*const Pattern);
pub const parsePattern = parser.parsePattern;
pub const ParsedWord = parser.Parsed(Name);
pub const parseWord = parser.parseWord;
pub const formatProgram = @import("syntax/format.zig").program;
pub const formatPattern = @import("syntax/format.zig").pattern;
pub const firstControlLine = @import("syntax/format.zig").firstControlLine;
pub const showControl = @import("syntax/format.zig").showControl;

const tree = @import("syntax/tree.zig");
const parser = @import("syntax/parser.zig");

test {
    _ = @import("syntax/tests.zig");
}
