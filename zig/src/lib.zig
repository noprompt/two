//! Standard-library registration through include/two.h.
const ext = @import("ext.zig");
const load = @import("load/builtins.zig");
const abi = @import("lib/abi.zig");

extern fn two_std_init(registry: *ext.Registry, abi_version: c_int) c_int;

pub fn register(registry: *ext.Registry) error{OutOfMemory}!void {
    if (two_std_init(registry, 1) != 0) return error.OutOfMemory;
    inline for (load.modules) |module| {
        const words = comptime pureWords(module);
        if (words.len != 0) {
            const path: [:0]const u8 = comptime module.path ++ "";
            if (ext.two_register_module(registry, path.ptr, &words, words.len) != 0) return error.OutOfMemory;
        }
    }
}

extern fn two_std_flush() void;

pub const flush = two_std_flush;

fn pureCount(comptime module: load.Module) usize {
    var count: usize = 0;
    for (module.words) |name| {
        if (name[0] != '!') count += 1;
    }
    return count;
}

fn pureWords(comptime module: load.Module) [pureCount(module)]ext.Word {
    var words: [pureCount(module)]ext.Word = undefined;
    var count: usize = 0;
    for (module.words) |name| {
        if (name[0] == '!') continue;
        const public_name: [:0]const u8 = "." ++ name;
        const key = module.path ++ "." ++ name;
        words[count] = .{ .name = public_name.ptr, .run = pureWord(key) };
        count += 1;
    }
    return words;
}

fn pureWord(comptime name: []const u8) ext.WordFn {
    return struct {
        fn run(vm: *ext.Vm, input: u64, out: *ext.Out) callconv(.c) void {
            const values: abi.Values = .{ .vm = @ptrCast(vm) };
            const result = @import("lib/native.zig").run(&values, name, input) catch {
                ext.two_answer(out, 0);
                return;
            };
            if (result) |answer| ext.two_answer(out, answer);
        }
    }.run;
}
