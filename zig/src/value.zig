//! Objects and memory (doc/two.md §2, §12). The bottom layer: it uses
//! nothing else in src/.

pub const Value = @import("value/word.zig").Value;
pub const Tag = @import("value/word.zig").Tag;
pub const Heap = @import("value/heap.zig").Heap;
pub const HandleType = @import("value/heap.zig").HandleType;
pub const Error = @import("value/heap.zig").Error;
pub const compare = @import("value/order.zig").compare;
pub const equal = @import("value/order.zig").equal;
pub const write = @import("value/print.zig").write;
pub const toOwned = @import("value/print.zig").toOwned;

test {
    _ = @import("value/word.zig");
    _ = @import("value/heap.zig");
    _ = @import("value/order.zig");
    _ = @import("value/print.zig");
}
