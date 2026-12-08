//! Emit the resolved execution tables. Source is still embedded for tooling
//! and for runs whose extension registry has to be resolved at startup.
const std = @import("std");
const load = @import("../load.zig");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const Writer = std.Io.Writer;

pub fn emit(out: *Writer, program: *const load.Program) Writer.Error!void {
    try out.writeAll("pub fn loadImage(program: *two.load.Program) !void {\n");
    inline for (.{ "modules", "words", "kinds", "sets", "builtin_sets" }) |field| {
        const table = @field(program, field);
        try out.print("    try program.{s}.ensureTotalCapacity(program.arena.allocator(), {d});\n", .{ field, table.count() });
        for (table.keys(), table.values()) |key, item| {
            try out.print("    program.{s}.putAssumeCapacity(\"{f}\", ", .{ field, std.zig.fmtString(key) });
            if (comptime std.mem.eql(u8, field, "modules")) {
                // Runtime input resolution uses module names, without req visibility checks.
                try out.writeAll("&.{}");
            } else {
                try write(out, program.heap, item);
            }
            try out.writeAll(");\n");
        }
    }
    try out.writeAll("}\n");
}

fn dynamic(item: anytype) bool {
    const T = @TypeOf(item);
    if (T == value.Value) return item.isPointer();
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => return dynamic(item.*),
            .slice => {
                if (p.child == u8 or p.child == u21) return false;
                for (item) |child| if (dynamic(child)) return true;
                return false;
            },
            else => unreachable,
        },
        .array => {
            for (item) |child| if (dynamic(child)) return true;
            return false;
        },
        .@"union" => switch (item) {
            inline else => |payload| return dynamic(payload),
        },
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names) |field| {
                if (dynamic(@field(item, field))) return true;
            }
            return false;
        },
        .optional => return if (item) |child| dynamic(child) else false,
        else => return false,
    }
}

fn write(out: *Writer, heap: *const value.Heap, item: anytype) Writer.Error!void {
    const T = @TypeOf(item);
    if (T == value.Value) {
        if (!item.isPointer()) return out.print(".{{ .bits = {d} }}", .{item.bits});
        switch (heap.tag(item)) {
            .int => {
                var buffer: value.integer.Buffer = undefined;
                const n = heap.intView(item, &buffer);
                try out.print("try program.imageInt({}, &.{{", .{n.positive});
                for (n.limbs) |limb| try out.print("{d},", .{limb});
                return out.writeAll("})");
            },
            .bytes => return out.print("try program.imageBytes(\"{f}\")", .{std.zig.fmtString(heap.bytesItems(item))}),
            else => unreachable,
        }
    }
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => {
                const allocated = dynamic(item.*);
                const name = if (p.child == syntax.Control) "Control" else if (p.child == syntax.Pattern) "Pattern" else unreachable;
                if (allocated) {
                    try out.print("try program.imageNode(two.syntax.{s}, ", .{name});
                } else {
                    // Equal syntax at different positions still represents distinct choices.
                    try out.print("&struct {{ var node: two.syntax.{s} = ", .{name});
                }
                try write(out, heap, item.*);
                try out.writeAll(if (allocated) ")" else "; }.node");
            },
            .slice => {
                if (p.child == u8) return out.print("\"{f}\"", .{std.zig.fmtString(item)});
                const allocated = dynamic(item);
                if (allocated) {
                    const name = if (p.child == *const syntax.Control) "Control" else if (p.child == *const syntax.Pattern) "Pattern" else unreachable;
                    try out.print("try program.imageSlice(*const two.syntax.{s}, &", .{name});
                } else try out.writeByte('&');
                try writeItems(out, heap, item);
                if (allocated) try out.writeByte(')');
            },
            else => unreachable,
        },
        .array => try writeItems(out, heap, &item),
        .@"union" => switch (item) {
            inline else => |payload, tag| if (@TypeOf(payload) == void)
                try out.print(".{s}", .{@tagName(tag)})
            else {
                try out.print(".{{ .{s} = ", .{@tagName(tag)});
                if (@TypeOf(payload) == syntax.Name and (std.mem.eql(u8, @tagName(tag), "exe") or std.mem.eql(u8, @tagName(tag), "set_ref") or std.mem.eql(u8, @tagName(tag), "symbol"))) {
                    const sep: u8 = comptime if (std.mem.eql(u8, @tagName(tag), "exe")) '.' else if (std.mem.eql(u8, @tagName(tag), "set_ref")) '^' else ':';
                    try out.print("two.syntax.Name.withKey(\"{f}{c}{f}\", {d})", .{
                        std.zig.fmtString(payload.path), sep, std.zig.fmtString(payload.name), payload.path.len,
                    });
                } else try write(out, heap, payload);
                try out.writeAll(" }");
            },
        },
        .@"struct" => {
            try out.writeAll(".{");
            inline for (@typeInfo(T).@"struct".field_names) |field| {
                try out.print(" .{s} = ", .{field});
                try write(out, heap, @field(item, field));
                try out.writeByte(',');
            }
            try out.writeAll(" }");
        },
        .optional => if (item) |child| try write(out, heap, child) else try out.writeAll("null"),
        .@"enum" => try out.print(".{s}", .{@tagName(item)}),
        .int => try out.print("{d}", .{item}),
        .bool => try out.print("{}", .{item}),
        .void => try out.writeAll("{}"),
        else => unreachable,
    }
}

fn writeItems(out: *Writer, heap: *const value.Heap, items: anytype) Writer.Error!void {
    try out.writeAll(".{ ");
    for (items) |item| {
        try write(out, heap, item);
        try out.writeAll(", ");
    }
    try out.writeByte('}');
}
