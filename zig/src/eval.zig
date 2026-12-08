//! Pure answer streams and committed evaluation with cooperative jobs.
pub const Context = @import("eval/common.zig").Context;
pub const Stream = @import("eval/stream.zig").Stream;
pub const build = @import("eval/build.zig").build;
pub const runEffect = @import("eval/effect.zig").run;

// Compiler analysis can probe pure runtime operations with a bounded stream.
pub const Answer = @import("eval/stream.zig").Answer;
pub const Env = @import("eval/common.zig").Env;
pub const bind = @import("eval/common.zig").bind;
pub const release = @import("eval/common.zig").release;
pub const lookup = @import("eval/common.zig").lookup;
