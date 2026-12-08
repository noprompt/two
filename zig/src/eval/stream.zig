//! Pull-based streams. A suspension gives the other arm of an interleave
//! a turn, including when a word calls itself before producing an answer.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const load = @import("../load.zig");
const ext = @import("../ext.zig");
const Key = @import("../seed.zig").Key;
const shuffle = @import("../seed.zig").shuffle;
const c = @import("common.zig");
const custom = @import("custom.zig");
const build = @import("build.zig");
const enumerate = @import("enumerate.zig");
const ranked = @import("ranked.zig");
const direct_match = @import("direct.zig");
const matcher = @import("match.zig");
const Context = c.Context;
const Control = syntax.Control;
const Value = value.Value;

pub const Answer = struct {
    object: Value,
    env: c.Env = null,

    pub fn clone(a: Answer, heap: *value.Heap) Answer {
        return .{ .object = heap.retain(a.object), .env = c.retain(a.env) };
    }

    pub fn deinit(a: Answer, heap: *value.Heap) void {
        heap.release(a.object);
        c.release(heap, a.env);
    }
};

const Code = union(enum) {
    control: *const Control,
    entry: syntax.Name,
    word: syntax.Name,
    seq: []const *const Control,
    alt: []const *const Control,
    soft: []const *const Control,
    any_arms: struct { items: []const *const Control, order: []const usize },
    block: *const Control,
    compiled_block: *const Control,
};

// Plain construction and destructuring do not observe choice keys.
// Derive the scheduler's exact key only when crossing into a search or
// suspending a tail step. Stack-local prefixes share their computed key.
const PlainKey = struct {
    key: ?Key = null,
    parent: ?*PlainKey = null,
    tag: u8 = 0,
    index: u1 = 0,

    fn child(parent: *PlainKey, tag: u8, index: u1) PlainKey {
        return .{ .parent = parent, .tag = tag, .index = index };
    }

    fn get(self: *PlainKey) Key {
        if (self.key == null)
            self.key = self.parent.?.get().child(self.tag, self.index);
        return self.key.?;
    }
};

const PlainStep = struct {
    body: *const Control,
    input: Answer,
    key: Key,
    call: bool = false,

    fn suspendStep(step: PlainStep, ctx: *Context) c.Error!*Stream {
        const code: Code = if (step.call) .{ .compiled_block = step.body } else .{ .control = step.body };
        return Stream.thunk(ctx, code, step.input, step.key);
    }
};
const SoftFallback = struct { step: PlainStep, next: ?*SoftFallback = null };

const TailCall = struct {
    step: PlainStep,
    first: ?*SoftFallback = null,
    last: ?*SoftFallback = null,

    fn append(call: *TailCall, first: ?*SoftFallback, last: ?*SoftFallback) void {
        if (first == null) return;
        if (call.last) |previous| {
            previous.next = first;
        } else {
            call.first = first;
        }
        call.last = last;
    }

    fn pop(call: *TailCall, heap: *value.Heap) bool {
        const frame = call.first orelse return false;
        call.step.input.deinit(heap);
        call.step = frame.step;
        call.first = frame.next;
        if (call.first == null) call.last = null;
        heap.gpa.destroy(frame);
        return true;
    }

    fn deinit(call: TailCall, heap: *value.Heap) void {
        call.step.input.deinit(heap);
        var next = call.first;
        while (next) |frame| {
            next = frame.next;
            frame.step.input.deinit(heap);
            heap.gpa.destroy(frame);
        }
    }
};
pub const Plain = union(enum) { deferred, failure, answer: Answer, tail_call: TailCall };
pub const CompiledWord = struct {
    run: *const fn (*Context, *const Control, Answer, Key) c.Error!Plain,
    probe: bool = true,
};

const PlainBudget = struct {
    remaining: usize = 128,
    root: *const Control,
    recursive: bool = false,
};
pub const Lowered = *const fn (*Context, *const Control, Answer) c.Error!?Answer;

const Step = union(enum) { exhausted, delayed, answer: Answer };

const DirectSuffix = struct {
    controls: []const *const Control,
    first: Lowered,

    fn run(suffix: DirectSuffix, ctx: *Context, input: Answer) c.Error!Stream.Node {
        var answer = try suffix.first(ctx, suffix.controls[0], input) orelse return .empty;
        for (suffix.controls[1..]) |ctl| {
            const previous = answer;
            defer previous.deinit(ctx.heap());
            answer = try ctx.lowered.get(ctl).?(ctx, ctl, previous) orelse return .empty;
        }
        return .{ .single = answer };
    }
};

const Action = union(enum) {
    sequence: []const *const Control,
    direct_suffix: DirectSuffix,
    write: *const custom.Plan,
    rule: struct { plan: *const custom.Plan, saved: Answer, index: usize, read: bool },
};

pub const Stream = struct {
    pub const Lowered = @import("stream.zig").Lowered;
    pub const PlainResult = Plain;
    pub const WordCode = CompiledWord;
    pub const Input = Answer;
    pub const Error = c.Error;
    pub const RunKey = Key;
    node: Node,
    destroy_next: ?*Stream = null,

    pub const Node = union(enum) {
        empty,
        single: Answer,
        thunk: struct { code: Code, input: Answer, key: Key },
        merge: [2]*Stream,
        prefer: [2]*Stream,
        first: *Stream,
        restore: struct { source: *Stream, env: c.Env },
        bind: struct { source: *Stream, action: Action, key: Key, index: i64 = 0 },
        custom: struct { plan: *custom.Plan, source: *Stream },
        matches: struct { input: Value, matches: matcher.Matches, pos: usize = 0 },
        ranked: struct { source: ranked.Source, input: Answer, current: matcher.Matches = .{}, pos: usize = 0 },
        search: struct { source: matcher.Search, input: Answer },
        elements: struct { plan: enumerate.Plan, env: c.Env },
    };

    fn create(ctx: *Context, node: Node) c.Error!*Stream {
        const result = ctx.heap().gpa.create(Stream) catch |err| {
            var temporary: Stream = .{ .node = node };
            temporary.clear(ctx);
            return err;
        };
        result.* = .{ .node = node };
        return result;
    }

    fn thunk(ctx: *Context, code: Code, input: Answer, key: Key) c.Error!*Stream {
        return create(ctx, .{ .thunk = .{ .code = code, .input = input.clone(ctx.heap()), .key = key } });
    }

    pub fn supportsDirect(p: *const syntax.Pattern, matching: bool) bool {
        return direct_match.supports(p, matching);
    }

    pub fn direct(comptime control_tag: std.meta.Tag(Control), comptime pattern_tag: std.meta.Tag(syntax.Pattern)) Stream.Lowered {
        return struct {
            fn run(ctx: *Context, ctl: *const Control, input: Answer) c.Error!?Answer {
                const heap = ctx.heap();
                const pattern = @field(ctl.*, @tagName(control_tag));
                if (control_tag == .set) {
                    var env = c.retain(input.env);
                    defer c.release(heap, env);
                    if (!try direct_match.destructure(ctx, pattern_tag, pattern, input.object, &env)) return null;
                    return .{ .object = heap.retain(input.object), .env = c.retain(env) };
                }
                const object = switch (pattern_tag) {
                    .variable => heap.retain(c.lookup(input.env, pattern.variable) orelse return null),
                    .number, .bytes => heap.retain(@field(pattern.*, @tagName(pattern_tag))),
                    else => try build.build(ctx, pattern, input.env) orelse return null,
                };
                return .{ .object = object, .env = c.retain(input.env) };
            }
        }.run;
    }

    pub fn identity(ctx: *Context, _: *const Control, input: Answer) c.Error!?Answer {
        return input.clone(ctx.heap());
    }

    /// A straight sequence emitted as a Zig inline loop over known steps.
    pub fn runLinear(ctx: *Context, ctl: *const Control, input: Answer, comptime steps: []const Stream.Lowered) c.Error!Plain {
        const items = if (ctl.* == .sequence) ctl.sequence else &.{ctl};
        const heap = ctx.heap();
        var answer = input.clone(heap);
        errdefer answer.deinit(heap);
        inline for (steps, 0..) |run, index| {
            const produced = try run(ctx, items[index], answer) orelse {
                answer.deinit(heap);
                return .failure;
            };
            answer.deinit(heap);
            answer = produced;
        }
        return .{ .answer = answer };
    }

    /// Return a scalar result when this activation can finish without a
    /// search suspension. Otherwise the scheduler takes the original input.
    pub fn runPlain(ctx: *Context, ctl: *const Control, input: Answer, key: Key) c.Error!Plain {
        const heap = ctx.heap();
        var pending: ?TailCall = null;
        defer if (pending) |call| call.deinit(heap);
        for (0..32) |_| {
            const step = if (pending) |call| call.step else PlainStep{ .body = ctl, .input = input, .key = key };
            switch (try plainActivation(ctx, step.body, step.input, step.key)) {
                .failure => {
                    if (pending) |*call| {
                        if (call.pop(heap)) continue;
                    }
                    return .failure;
                },
                .answer => |answer| return .{ .answer = answer },
                .deferred => {
                    if (pending) |*call| call.step.call = false;
                    break;
                },
                .tail_call => |call| {
                    var successor = call;
                    if (pending) |previous| {
                        previous.step.input.deinit(heap);
                        successor.append(previous.first, previous.last);
                    }
                    pending = successor;
                },
            }
        }
        if (pending) |call| {
            pending = null;
            return .{ .tail_call = call };
        }
        return .deferred;
    }

    fn plainActivation(ctx: *Context, ctl: *const Control, input: Answer, key: Key) c.Error!Plain {
        const examined = ctx.examined;
        var fuel: PlainBudget = .{ .root = ctl };
        var path: PlainKey = .{ .key = key };
        const result = plainControl(ctx, ctl, input, &path, &fuel, true) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Runtime => blk: {
                if (ctx.message) |message| ctx.heap().gpa.free(message);
                ctx.message = null;
                break :blk Plain.deferred;
            },
        };
        if (result == .deferred) {
            ctx.examined = examined;
            // A non-tail self call that ran out of native stack budget is
            // cheaper on the scheduler than repeatedly replaying its prefix.
            if (fuel.remaining == 0 and fuel.recursive) {
                if (ctx.compiled_words.getPtr(ctl)) |word| word.probe = false;
            }
        }
        return result;
    }

    fn plainCallee(ctx: *Context, name: syntax.Name) c.Error!?*const Control {
        var buffer: [128]u8 = undefined;
        const linked = name.tableKey();
        const word = linked orelse (std.fmt.bufPrint(&buffer, "{s}.{s}", .{ name.path, name.name }) catch
            try c.nameKey(ctx.heap().gpa, name, '.'));
        defer if (linked == null and word.ptr != &buffer) ctx.heap().gpa.free(word);
        const body = ctx.program.word(word) orelse return null;
        if (body != .block) return null;
        const compiled = ctx.compiled_words.get(body.block) orelse return null;
        return if (compiled.probe) body.block else null;
    }

    fn deferPlainCall(ctx: *Context, key: Key) *?u64 {
        return &ctx.plain_deferred[key.words[0] % ctx.plain_deferred.len];
    }

    fn plainControl(ctx: *Context, ctl: *const Control, input: Answer, key: *PlainKey, fuel: *PlainBudget, tail: bool) c.Error!Plain {
        if (fuel.remaining == 0) return .deferred;
        fuel.remaining -= 1;
        const heap = ctx.heap();
        switch (ctl.*) {
            .exe => |name| {
                // Only compiled single-answer blocks can be called speculatively.
                // Share the caller's fuel so recursion can always hand control
                // back to the fair scheduler without growing the native stack.
                const body = (try plainCallee(ctx, name)) orelse return .deferred;
                var call_key = key.child(5, 0);
                if (tail) return .{ .tail_call = .{ .step = .{
                    .body = body,
                    .input = .{ .object = heap.retain(input.object) },
                    .key = call_key.get(),
                    .call = true,
                } } };
                if (body == fuel.root) fuel.recursive = true;
                const result = try plainBlock(ctx, body, input, &call_key, fuel, false);
                if (result == .deferred and fuel.remaining == 0) {
                    const suspended_key = call_key.get();
                    deferPlainCall(ctx, suspended_key).* = suspended_key.words[0];
                }
                return result;
            },
            .any, .job, .new, .die => return .deferred,
            .group, .all => |child| return plainControl(ctx, child, input, key, fuel, tail),
            .block => |child| return plainBlock(ctx, child, input, key, fuel, tail),
            .sequence => |items| return plainSequence(ctx, items, input, key, fuel, tail, false),
            .alternative, .soft_cut => |items| return plainChoice(ctx, items, ctl.* == .soft_cut, input, key, fuel, tail),
            .one => {
                // Pull one scheduler step only. A delayed search must keep
                // its original position relative to competing branches.
                const stream = try control(ctx, ctl, input, key.get());
                defer stream.destroy(ctx);
                var pull: Pull = .{ .current = stream };
                defer pull.deinit(heap.gpa);
                return switch (try pull.step(ctx)) {
                    .delayed => .deferred,
                    .exhausted => .failure,
                    .answer => |answer| .{ .answer = answer },
                };
            },
            .comment, .nop => return .{ .answer = input.clone(heap) },
            .get, .set => {
                if (ctl.* == .set and ctl.set.* == .operation and ctl.set.operation.op == .add and input.object.isSmall()) {
                    switch (matcher.smallSumResult(heap, ctl.set.operation.items, input.object.smallValue(), input.env)) {
                        .unsupported => {},
                        .failure => return .failure,
                        .success => return .{ .answer = input.clone(heap) },
                        .binding => |binding| {
                            const pattern = binding.pattern;
                            const variable = if (pattern.* == .int_width) blk: {
                                if (!c.fits(heap, binding.object, pattern.int_width.width)) return .failure;
                                break :blk pattern.int_width.pattern.variable;
                            } else pattern.variable;
                            const env = try c.bind(heap, input.env, variable, binding.object);
                            return .{ .answer = .{ .object = input.object, .env = env } };
                        },
                    }
                }
                if (ctx.lowered.get(ctl)) |run| {
                    const answer = try run(ctx, ctl, input) orelse return .failure;
                    return .{ .answer = answer };
                }
                var node: Stream = .{ .node = try interpret(ctx, ctl, input, key.get()) };
                defer node.clear(ctx);
                switch (node.node) {
                    .empty => return .failure,
                    .single => |answer| {
                        node.node = .empty;
                        return .{ .answer = answer };
                    },
                    .matches => |m| {
                        if (m.matches.items.items.len == 0) return .failure;
                        if (m.matches.items.items.len != 1) return .deferred;
                        return .{ .answer = .{ .object = heap.retain(m.input), .env = c.retain(m.matches.items.items[0]) } };
                    },
                    else => return .deferred,
                }
            },
        }
    }

    fn plainBlock(ctx: *Context, body: *const Control, input: Answer, key: *PlainKey, fuel: *PlainBudget, tail: bool) c.Error!Plain {
        const result = try plainControl(ctx, body, .{ .object = input.object }, key, fuel, tail);
        if (result != .answer) return result;
        c.release(ctx.heap(), result.answer.env);
        return .{ .answer = .{ .object = result.answer.object, .env = c.retain(input.env) } };
    }

    fn plainSequence(ctx: *Context, items: []const *const Control, input: Answer, key: *PlainKey, fuel: *PlainBudget, tail: bool, skip_set: bool) c.Error!Plain {
        if (items.len == 1) return plainControl(ctx, items[0], input, key, fuel, tail);
        if (fuel.remaining == 0) return .deferred;
        fuel.remaining -= 1;
        const last = items[items.len - 1];
        const previous = items[items.len - 2];
        var right_key = key.child(2, 0);
        if (skip_set and items.len == 2)
            return plainControl(ctx, last, input, &right_key, fuel, tail);
        var left_key = key.child(1, 0);
        // In tail position, let the trampoline carry the call. Entering
        // the callee here would make a fixed-list tail call consume stack.
        if (!tail and previous.* == .get and last.* == .exe) {
            var arguments: [6]*const syntax.Pattern = undefined;
            var parameters: [6]*const syntax.Pattern = undefined;
            if (try listCallShape(ctx, previous.get, last.exe, &arguments, &parameters)) |shape| {
                var prefix_key = left_key.child(1, 0);
                const prefix = if (items.len == 2)
                    Plain{ .answer = input.clone(ctx.heap()) }
                else
                    try plainSequence(ctx, items[0 .. items.len - 2], input, &prefix_key, fuel, false, skip_set);
                if (prefix != .answer) return prefix;
                defer prefix.answer.deinit(ctx.heap());
                var call_key = right_key.child(5, 0);
                const result = try plainListCall(ctx, shape.body, arguments[0..shape.len], parameters[0..shape.len], prefix.answer.env, &call_key, fuel);
                if (result == .deferred and fuel.remaining == 0) {
                    const suspended_key = call_key.get();
                    deferPlainCall(ctx, suspended_key).* = suspended_key.words[0];
                }
                return result;
            }
        }
        const head = try plainSequence(ctx, items[0 .. items.len - 1], input, &left_key, fuel, false, skip_set);
        if (head != .answer) return head;
        defer head.answer.deinit(ctx.heap());
        return plainControl(ctx, last, head.answer, &right_key, fuel, tail);
    }

    const CallShape = struct { body: []const *const Control, len: usize };

    fn listCallShape(ctx: *Context, pattern: *const syntax.Pattern, name: syntax.Name, arguments: *[6]*const syntax.Pattern, parameters: *[6]*const syntax.Pattern) c.Error!?CallShape {
        const n = fixedList(pattern, arguments) orelse return null;
        if (!direct_match.supports(pattern, false)) return null;
        const callee = (try plainCallee(ctx, name)) orelse return null;
        if (callee.* != .sequence) return null;
        const body = callee.sequence;
        if (body.len < 2 or body[0].* != .set or body[1].* != .get) return null;
        const match_pattern = body[0].set;
        if (fixedList(match_pattern, parameters) != n or !direct_match.supports(match_pattern, true)) return null;
        return .{ .body = body, .len = n };
    }

    fn fixedList(p: *const syntax.Pattern, buffer: *[6]*const syntax.Pattern) ?usize {
        switch (p.*) {
            .nil => return 0,
            .list_item => |q| {
                buffer[0] = q;
                return 1;
            },
            .operation => |op| {
                if (op.op != .cat or op.items.len > buffer.len) return null;
                var count: usize = 0;
                for (op.items) |q| switch (q.*) {
                    .nil => {},
                    .list_item => |part| {
                        buffer[count] = part;
                        count += 1;
                    },
                    else => return null,
                };
                return count;
            },
            else => return null,
        }
    }

    // Specialize a call whose input is a constructed fixed list and whose
    // callee destructures it before its first get. Only the elements are
    // built; the callee's local bindings own any values they retain.
    fn plainListCall(ctx: *Context, items: []const *const Control, builds: []const *const syntax.Pattern, patterns: []const *const syntax.Pattern, caller: c.Env, key: *PlainKey, fuel: *PlainBudget) c.Error!Plain {
        const heap = ctx.heap();
        var values: [6]Value = undefined;
        var count: usize = 0;
        defer heap.releaseAll(values[0..count]);
        for (builds, values[0..builds.len]) |pattern, *slot| {
            slot.* = try build.build(ctx, pattern, caller) orelse return .failure;
            count += 1;
        }
        var env: c.Env = null;
        defer c.release(heap, env);
        for (patterns, values[0..count]) |pattern, object| {
            if (!try direct_match.match(ctx, pattern, object, &env)) return .failure;
        }
        const result = try plainSequence(ctx, items, .{ .object = .none, .env = env }, key, fuel, false, true);
        if (result != .answer) return result;
        c.release(heap, result.answer.env);
        return .{ .answer = .{ .object = result.answer.object, .env = c.retain(caller) } };
    }

    fn plainChoice(ctx: *Context, items: []const *const Control, soft: bool, input: Answer, key: *PlainKey, fuel: *PlainBudget, tail: bool) c.Error!Plain {
        if (items.len == 1) return plainControl(ctx, items[0], input, key, fuel, tail);
        if (fuel.remaining == 0) return .deferred;
        fuel.remaining -= 1;
        const tag: u8 = if (soft) 4 else 3;
        var left_key = key.child(tag, 0);
        const first = try plainChoice(ctx, items[0 .. items.len - 1], soft, input, &left_key, fuel, tail);
        if (first == .deferred or (soft and first == .answer)) return first;
        const heap = ctx.heap();
        errdefer discardPlain(heap, first);
        const right = items[items.len - 1];
        var right_key = key.child(tag, 1);
        if (soft and first == .tail_call) {
            // A failed tail call must still try the next soft arm, in the
            // environment that existed before trying the preferred arm.
            var call = first.tail_call;
            const fallback = try heap.gpa.create(SoftFallback);
            fallback.* = .{ .step = .{ .body = right, .input = input.clone(heap), .key = right_key.get() } };
            call.append(fallback, fallback);
            return .{ .tail_call = call };
        }
        const second = try plainControl(ctx, right, input, &right_key, fuel, tail);
        if (first == .failure) return second;
        if (second == .failure) return first;
        discardPlain(ctx.heap(), first);
        discardPlain(ctx.heap(), second);
        return .deferred;
    }

    fn discardPlain(heap: *value.Heap, result: Plain) void {
        switch (result) {
            .answer => |answer| answer.deinit(heap),
            .tail_call => |call| call.deinit(heap),
            else => {},
        }
    }

    pub fn start(ctx: *Context, name: syntax.Name, input: Value, key: Key) c.Error!*Stream {
        return thunk(ctx, .{ .entry = name }, .{ .object = input }, key);
    }

    pub fn control(ctx: *Context, ctl: *const Control, input: Answer, key: Key) c.Error!*Stream {
        return thunk(ctx, .{ .control = ctl }, input, key);
    }

    pub fn destroy(s: *Stream, ctx: *Context) void {
        var pending: ?*Stream = s;
        while (pending) |child| {
            pending = child.destroy_next;
            child.discard(ctx, &pending);
            ctx.heap().gpa.destroy(child);
        }
    }

    fn enqueue(pending: *?*Stream, child: *Stream) void {
        child.destroy_next = pending.*;
        pending.* = child;
    }

    fn clear(s: *Stream, ctx: *Context) void {
        var pending: ?*Stream = null;
        s.discard(ctx, &pending);
        if (pending) |child| child.destroy(ctx);
    }

    fn discard(s: *Stream, ctx: *Context, pending: *?*Stream) void {
        const heap = ctx.heap();
        switch (s.node) {
            .empty => {},
            .single => |a| a.deinit(heap),
            .thunk => |t| {
                t.input.deinit(heap);
                if (t.code == .any_arms) heap.gpa.free(t.code.any_arms.order);
            },
            .merge, .prefer => |pair| for (pair) |child| enqueue(pending, child),
            .first => |child| enqueue(pending, child),
            .restore => |r| {
                enqueue(pending, r.source);
                c.release(heap, r.env);
            },
            .bind => |b| {
                enqueue(pending, b.source);
                if (b.action == .rule) b.action.rule.saved.deinit(heap);
            },
            .custom => |owned| {
                // Descendants only borrow tree nodes. Discarding them
                // releases values without visiting their borrowed code.
                enqueue(pending, owned.source);
                owned.plan.destroy(heap.gpa);
            },
            .matches => |*m| {
                heap.release(m.input);
                m.matches.deinit(heap);
            },
            .ranked => |*r| {
                r.source.deinit(heap);
                r.input.deinit(heap);
                r.current.deinit(heap);
            },
            .search => |*search| {
                search.source.deinit(heap);
                search.input.deinit(heap);
            },
            .elements => |*e| {
                e.plan.deinit(heap);
                c.release(heap, e.env);
            },
        }
        s.node = .empty;
    }

    fn adopt(s: *Stream, ctx: *Context, child: *Stream) void {
        s.node = child.node;
        ctx.heap().gpa.destroy(child);
    }

    pub fn next(s: *Stream, ctx: *Context) c.Error!?Answer {
        var pull: Pull = .{ .current = s };
        defer pull.deinit(ctx.heap().gpa);
        while (true) switch (try pull.step(ctx)) {
            .exhausted => return null,
            .answer => |a| return a,
            .delayed => {},
        };
    }

    pub const Probe = union(enum) { exhausted, unknown, answer: Answer };

    pub fn probe(s: *Stream, ctx: *Context, budget: *usize) c.Error!Probe {
        var pull: Pull = .{ .current = s };
        defer pull.deinit(ctx.heap().gpa);
        while (budget.* != 0) {
            budget.* -= 1;
            switch (try pull.step(ctx)) {
                .exhausted => return .exhausted,
                .answer => |answer| return .{ .answer = answer },
                .delayed => {},
            }
        }
        return .unknown;
    }

    fn activeChild(s: *Stream) ?*Stream {
        return switch (s.node) {
            .merge, .prefer => |pair| pair[0],
            .first => |source| source,
            .restore => |r| r.source,
            .custom => |owned| owned.source,
            .bind => |b| b.source,
            else => null,
        };
    }

    const Pull = struct {
        current: *Stream,
        parents: std.ArrayList(*Stream) = .empty,
        merges: std.ArrayList(usize) = .empty,

        fn deinit(pull: *Pull, gpa: std.mem.Allocator) void {
            pull.parents.deinit(gpa);
            pull.merges.deinit(gpa);
        }

        fn step(pull: *Pull, ctx: *Context) c.Error!Step {
            const heap = ctx.heap();
            var event: ?Step = null;
            while (true) {
                if (event) |result| {
                    if (result == .delayed) {
                        // Only an interleave reacts to a delay. Keep the path
                        // to the first changed node for the next scheduler step.
                        for (pull.merges.items) |index| {
                            const pair = &pull.parents.items[index].node.merge;
                            std.mem.swap(*Stream, &pair[0], &pair[1]);
                        }
                        if (pull.merges.items.len != 0) {
                            const first = pull.merges.items[0];
                            pull.current = pull.parents.items[first];
                            pull.parents.shrinkRetainingCapacity(first);
                            pull.merges.clearRetainingCapacity();
                        }
                        return .delayed;
                    }
                    pull.current = pull.parents.pop() orelse return result;
                    if (pull.current.node == .merge) _ = pull.merges.pop();
                    event = try pull.current.accept(ctx, result);
                } else {
                    var current = pull.current;
                    // The outer scope replaces any environment the inner
                    // scope would restore, even after a suspended tail call.
                    if (current.node == .restore) {
                        if (pull.parents.getLastOrNull()) |parent| {
                            if (parent.node == .restore) {
                                _ = pull.parents.pop();
                                current = parent;
                                pull.current = parent;
                            }
                        }
                        const restore = &current.node.restore;
                        while (restore.source.node == .restore) {
                            const child = restore.source;
                            restore.source = child.node.restore.source;
                            c.release(heap, child.node.restore.env);
                            heap.gpa.destroy(child);
                        }
                    }
                    if (current.activeChild()) |source| {
                        if (current.node == .merge)
                            try pull.merges.append(heap.gpa, pull.parents.items.len);
                        try pull.parents.append(heap.gpa, current);
                        pull.current = source;
                    } else {
                        event = try current.advance(ctx);
                    }
                }
            }
        }
    };

    // Null means the node rewrote itself and should be entered again.
    fn accept(s: *Stream, ctx: *Context, result: Step) c.Error!?Step {
        const heap = ctx.heap();
        switch (s.node) {
            .merge => |pair| {
                if (result == .exhausted) {
                    pair[0].destroy(ctx);
                    s.adopt(ctx, pair[1]);
                    return null;
                }
                s.node.merge = .{ pair[1], pair[0] };
                return result;
            },
            .prefer => |pair| switch (result) {
                .delayed => return result,
                .exhausted => {
                    pair[0].destroy(ctx);
                    s.adopt(ctx, pair[1]);
                    return null;
                },
                .answer => {
                    pair[1].destroy(ctx);
                    s.adopt(ctx, pair[0]);
                    return result;
                },
            },
            .first => {
                if (result != .delayed) s.clear(ctx);
                return result;
            },
            .restore => |r| {
                if (result == .answer) {
                    c.release(heap, result.answer.env);
                    return .{ .answer = .{ .object = result.answer.object, .env = c.retain(r.env) } };
                }
                if (result == .exhausted) s.clear(ctx);
                return result;
            },
            .custom => {
                if (result == .exhausted) s.clear(ctx);
                return result;
            },
            .bind => |*b| switch (result) {
                .exhausted => {
                    s.clear(ctx);
                    return result;
                },
                .delayed => return result,
                .answer => |a| {
                    defer a.deinit(heap);
                    const left = switch (b.action) {
                        .sequence => |rest| try thunk(ctx, .{ .seq = rest }, a, b.key.child(2, b.index)),
                        .direct_suffix => |suffix| {
                            // A direct suffix adds no suspension or alternate
                            // answers. Yield it while keeping the source in place.
                            const node = try suffix.run(ctx, a);
                            if (b.source.node == .empty) s.clear(ctx);
                            if (node == .single) return .{ .answer = node.single };
                            return if (s.node == .empty) .exhausted else null;
                        },
                        .write => |plan| try create(ctx, try customRule(ctx, plan, 0, false, a, b.key.child(7, b.index))),
                        .rule => |rule| try create(ctx, try customResult(ctx, rule.plan, rule.index, rule.read, rule.saved, a, b.key.child(if (rule.read) 9 else 11, b.index))),
                    };
                    errdefer left.destroy(ctx);
                    if (b.source.node == .empty) {
                        s.clear(ctx);
                        s.adopt(ctx, left);
                        return null;
                    }
                    b.index +%= 1;
                    const right = try heap.gpa.create(Stream);
                    right.* = s.*;
                    s.node = .{ .merge = .{ left, right } };
                    return null;
                },
            },
            else => unreachable,
        }
    }

    fn advance(s: *Stream, ctx: *Context) c.Error!?Step {
        const heap = ctx.heap();
        switch (s.node) {
            .empty => return .exhausted,
            .single => |a| {
                s.node = .empty;
                return .{ .answer = a };
            },
            .thunk => |t| {
                const node = try expand(ctx, t.code, t.input, t.key);
                s.clear(ctx);
                s.node = node;
                if (t.code == .entry or (t.code == .control and t.code.control.* == .exe and !load.isEffect(t.code.control.exe.name))) return .delayed;
                return null;
            },
            .matches => |*m| {
                if (m.pos == m.matches.items.items.len) {
                    s.clear(ctx);
                    return .exhausted;
                }
                const env = m.matches.items.items[m.pos];
                m.matches.items.items[m.pos] = null;
                m.pos += 1;
                const object = heap.retain(m.input);
                if (m.pos == m.matches.items.items.len) s.clear(ctx);
                return .{ .answer = .{ .object = object, .env = env } };
            },
            .ranked => |*r| {
                if (r.pos < r.current.items.items.len) {
                    const env = r.current.items.items[r.pos];
                    r.current.items.items[r.pos] = null;
                    r.pos += 1;
                    return .{ .answer = .{ .object = heap.retain(r.input.object), .env = env } };
                }
                if (r.source.finished(heap)) {
                    s.clear(ctx);
                    return .exhausted;
                }
                const matches = try r.source.next(ctx, r.input.object, r.input.env);
                r.current.deinit(heap);
                r.current = matches;
                r.pos = 0;
                return if (matches.items.items.len == 0) .delayed else null;
            },
            .search => |*search| switch (try search.source.next(ctx, search.input.object, search.input.env)) {
                .exhausted => {
                    s.clear(ctx);
                    return .exhausted;
                },
                .rejected => return .delayed,
                .answer => |env| return .{ .answer = .{ .object = heap.retain(search.input.object), .env = env } },
            },
            .elements => |*e| {
                if (e.plan.finished(heap)) {
                    s.clear(ctx);
                    return .exhausted;
                }
                const object = try e.plan.next(ctx, e.env) orelse return .delayed;
                return .{ .answer = .{ .object = object, .env = c.retain(e.env) } };
            },
            else => unreachable,
        }
    }
};

fn matchNode(ctx: *Context, p: *const syntax.Pattern, input: Answer, key: Key) c.Error!Stream.Node {
    const heap = ctx.heap();
    if (direct_match.supports(p, true)) {
        var env = c.retain(input.env);
        defer c.release(heap, env);
        if (!try direct_match.match(ctx, p, input.object, &env)) return .empty;
        return .{ .single = .{ .object = heap.retain(input.object), .env = c.retain(env) } };
    }
    if (try ranked.Source.init(ctx, p, input.object, input.env, key)) |source|
        return .{ .ranked = .{ .source = source, .input = input.clone(heap) } };
    if (try matcher.smallMatch(ctx, p, input.object, input.env, key)) |matches| {
        shuffle(key, matches.items.items) catch unreachable;
        return .{ .matches = .{ .input = heap.retain(input.object), .matches = matches } };
    }
    return .{ .search = .{ .source = .{ .pattern = p, .key = key }, .input = input.clone(heap) } };
}

fn nativeAnswers(ctx: *Context, answers: []const Value, env: c.Env) c.Error!*Stream {
    var source = try Stream.create(ctx, .empty);
    errdefer source.destroy(ctx);
    var i = answers.len;
    while (i > 0) {
        i -= 1;
        const head = try Stream.create(ctx, .{ .single = .{
            .object = ctx.heap().retain(answers[i]),
            .env = c.retain(env),
        } });
        const next = ctx.heap().gpa.create(Stream) catch |err| {
            head.destroy(ctx);
            return err;
        };
        next.* = .{ .node = .{ .merge = .{ head, source } } };
        source = next;
    }
    return source;
}

fn expand(ctx: *Context, code: Code, input: Answer, key: Key) c.Error!Stream.Node {
    const heap = ctx.heap();
    switch (code) {
        .entry, .word => |name| {
            const linked = name.tableKey();
            const word = linked orelse try c.nameKey(heap.gpa, name, '.');
            defer if (linked == null) heap.gpa.free(word);
            if (load.isEffect(name.name)) return ctx.fail("runtime error: a pure computation reached the effect word {s}", .{word});
            const body = ctx.program.word(word) orelse return ctx.fail("runtime error: unknown word {s}", .{word});
            return switch (body) {
                .block => |body_ctl| blockWord(ctx, body_ctl, input, key.child(5, 0)),
                .inline_body => |body_ctl| expand(ctx, .{ .control = body_ctl }, input, key.child(5, 1)),
                .native => |native| blk: {
                    const registry = ctx.program.registry orelse return ctx.fail("runtime error: no registry for native word {s}", .{native});
                    const function = registry.find(native) orelse return ctx.fail("runtime error: unknown word {s}", .{native});
                    var out: ext.Out = .{ .vm = registry.vm };
                    defer out.deinit();
                    function(registry.vm, input.object.bits, &out);
                    if (out.oom) return error.OutOfMemory;
                    if (out.message) |message| return ctx.fail("{s}{s}", .{ out.error_prefix, message });
                    if (out.wait != null or out.status != null)
                        return ctx.fail("runtime error: pure native word {s} tried to perform an effect", .{native});
                    if (out.answers.items.len == 0) break :blk .empty;
                    if (out.answers.items.len == 1)
                        break :blk .{ .single = .{ .object = out.answers.pop().?, .env = c.retain(input.env) } };
                    const source = try nativeAnswers(ctx, out.answers.items, input.env);
                    defer heap.gpa.destroy(source);
                    break :blk source.node;
                },
            };
        },
        .block => |body| return .{ .restore = .{
            .source = try Stream.thunk(ctx, .{ .control = body }, .{ .object = input.object }, key),
            .env = c.retain(input.env),
        } },
        .compiled_block => |body| return blockWord(ctx, body, input, key),
        .seq => |items| {
            if (items.len == 1) return expand(ctx, .{ .control = items[0] }, input, key);
            if (ctx.lowered.get(items[items.len - 1])) |last| {
                var start = items.len - 1;
                var first = last;
                var prefix_key = key.child(1, 0);
                while (start != 0) {
                    first = ctx.lowered.get(items[start - 1]) orelse break;
                    start -= 1;
                    if (start != 0) prefix_key = prefix_key.child(1, 0);
                }
                const suffix: DirectSuffix = .{ .controls = items[start..], .first = first };
                if (start == 0) return suffix.run(ctx, input);
                return .{ .bind = .{
                    .source = try Stream.thunk(ctx, .{ .seq = items[0..start] }, input, prefix_key),
                    .action = .{ .direct_suffix = suffix },
                    .key = key,
                } };
            }
            // Parser.ml folds left, so the final control is fed from the
            // sequence of all preceding controls.
            return .{ .bind = .{
                .source = try Stream.thunk(ctx, .{ .seq = items[0 .. items.len - 1] }, input, key.child(1, 0)),
                .action = .{ .sequence = items[items.len - 1 ..] },
                .key = key,
            } };
        },
        .alt, .soft => |items| {
            if (items.len == 1) return expand(ctx, .{ .control = items[0] }, input, key);
            const tag: i64 = if (code == .alt) 3 else 4;
            const right_code: Code = .{ .control = items[items.len - 1] };
            const left_code: Code = if (code == .alt) .{ .alt = items[0 .. items.len - 1] } else .{ .soft = items[0 .. items.len - 1] };
            const left = try Stream.thunk(ctx, left_code, input, key.child(tag, 0));
            errdefer left.destroy(ctx);
            const right = try Stream.thunk(ctx, right_code, input, key.child(tag, 1));
            if (code == .soft) return .{ .prefer = .{ left, right } };
            return .{ .merge = if (key.bit()) .{ right, left } else .{ left, right } };
        },
        .any_arms => |arms| {
            const i = arms.order[0];
            if (arms.order.len == 1) return expand(ctx, .{ .control = arms.items[i] }, input, key.child(14, @intCast(i)));
            const left = try Stream.thunk(ctx, .{ .control = arms.items[i] }, input, key.child(14, @intCast(i)));
            errdefer left.destroy(ctx);
            const rest = try heap.gpa.dupe(usize, arms.order[1..]);
            const right = try Stream.thunk(ctx, .{ .any_arms = .{ .items = arms.items, .order = rest } }, input, key);
            return .{ .prefer = .{ left, right } };
        },
        .control => |ctl| {
            if (ctl.* == .set or ctl.* == .get) {
                if (ctx.lowered.get(ctl)) |run| {
                    const answer = try run(ctx, ctl, input) orelse return .empty;
                    return .{ .single = answer };
                }
            }
            return interpret(ctx, ctl, input, key);
        },
    }
}

fn blockWord(ctx: *Context, body: *const Control, input: Answer, key: Key) c.Error!Stream.Node {
    const scoped: Answer = .{ .object = input.object };
    if (ctx.compiled_words.get(body)) |word| {
        switch (result: {
            if (!word.probe) break :result Plain.deferred;
            const deferred = Stream.deferPlainCall(ctx, key);
            if (deferred.* == key.words[0]) {
                deferred.* = null;
                break :result Plain.deferred;
            }
            break :result try word.run(ctx, body, scoped, key);
        }) {
            .deferred => {},
            .failure => return .empty,
            .tail_call => |pending| {
                const heap = ctx.heap();
                defer pending.deinit(heap);
                var source = try pending.step.suspendStep(ctx);
                errdefer source.destroy(ctx);
                var next = pending.first;
                while (next) |frame| : (next = frame.next) {
                    const preferred = try heap.gpa.create(Stream);
                    errdefer heap.gpa.destroy(preferred);
                    const right = try frame.step.suspendStep(ctx);
                    preferred.* = .{ .node = .{ .prefer = .{ source, right } } };
                    source = preferred;
                }
                return .{ .restore = .{ .source = source, .env = c.retain(input.env) } };
            },
            .answer => |answer| {
                c.release(ctx.heap(), answer.env);
                return .{ .single = .{ .object = answer.object, .env = c.retain(input.env) } };
            },
        }
    }
    return expand(ctx, .{ .block = body }, input, key);
}

fn interpret(ctx: *Context, ctl: *const Control, input: Answer, key: Key) c.Error!Stream.Node {
    return switch (ctl.*) {
        inline else => |_, tag| lower(tag)(ctx, ctl, input, key),
    };
}

/// Specialize control dispatch at Zig compile time. Nested controls and
/// runtime-only patterns still use the common scheduler and matchers.
fn lower(comptime tag: std.meta.Tag(Control)) *const fn (*Context, *const Control, Answer, Key) c.Error!Stream.Node {
    return struct {
        fn run(ctx: *Context, ctl: *const Control, input: Answer, key: Key) c.Error!Stream.Node {
            const heap = ctx.heap();
            const payload = @field(ctl.*, @tagName(tag));
            switch (tag) {
                .comment, .nop => return .{ .single = input.clone(heap) },
                .get => {
                    const p = payload;
                    if (try custom.Plan.init(heap.gpa, p)) |plan| {
                        errdefer plan.destroy(heap.gpa);
                        const source = try Stream.create(ctx, try customRule(ctx, plan, 0, true, input, key));
                        return .{ .custom = .{ .plan = plan, .source = source } };
                    }
                    if (try enumerate.Plan.init(ctx, p, input.env, key)) |plan|
                        return .{ .elements = .{ .plan = plan, .env = c.retain(input.env) } };
                    const v = try build.build(ctx, p, input.env) orelse return .empty;
                    return .{ .single = .{ .object = v, .env = c.retain(input.env) } };
                },
                .set => {
                    const p = payload;
                    if (try custom.Plan.init(heap.gpa, p)) |plan| {
                        errdefer plan.destroy(heap.gpa);
                        const source = try Stream.create(ctx, try matchNode(ctx, plan.root, input, key));
                        const writer = try Stream.create(ctx, .{ .bind = .{ .source = source, .action = .{ .write = plan }, .key = key } });
                        return .{ .custom = .{ .plan = plan, .source = writer } };
                    }
                    return matchNode(ctx, p, input, key);
                },
                .die => {
                    const p = payload;
                    var buffer: std.Io.Writer.Allocating = .init(heap.gpa);
                    defer buffer.deinit();
                    if (try build.build(ctx, p, input.env)) |v| {
                        defer heap.release(v);
                        if (heap.tag(v) == .str) {
                            for (heap.strItems(v)) |cp| {
                                var bytes: [4]u8 = undefined;
                                const len = std.unicode.utf8Encode(cp, &bytes) catch unreachable;
                                buffer.writer.writeAll(bytes[0..len]) catch return error.OutOfMemory;
                            }
                        } else value.write(heap, &buffer.writer, v) catch return error.OutOfMemory;
                        return ctx.fail("die: {s}", .{buffer.written()});
                    }
                    var diag: syntax.Diagnostic = .{};
                    defer diag.deinit(heap.gpa);
                    syntax.formatPattern(heap.gpa, heap, p, &buffer.writer, &diag) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return ctx.fail("die: (the message could not be built)", .{}),
                    };
                    return ctx.fail("die: (the message {s} could not be built)", .{buffer.written()});
                },
                .exe => {
                    const name = payload;
                    if (load.isEffect(name.name)) return expand(ctx, .{ .word = name }, input, key);
                    return .{ .thunk = .{ .code = .{ .word = name }, .input = input.clone(heap), .key = key } };
                },
                .group, .all => return expand(ctx, .{ .control = payload }, input, key),
                .block => return expand(ctx, .{ .block = payload }, input, key),
                .one => return .{ .first = try Stream.thunk(ctx, .{ .control = payload }, input, key.child(12, 0)) },
                .sequence => return expand(ctx, .{ .seq = payload }, input, key),
                .alternative => return expand(ctx, .{ .alt = payload }, input, key),
                .soft_cut => return expand(ctx, .{ .soft = payload }, input, key),
                .any => {
                    const q = payload;
                    const body = if (q.* == .group) q.group else q;
                    if (body.* != .alternative) return expand(ctx, .{ .control = body }, input, key.child(14, 0));
                    const order = try heap.gpa.alloc(usize, body.alternative.len);
                    defer heap.gpa.free(order);
                    for (order, 0..) |*slot, i| slot.* = i;
                    shuffle(key.child(13, 0), order) catch unreachable;
                    return expand(ctx, .{ .any_arms = .{ .items = body.alternative, .order = order } }, input, key);
                },
                .new => return ctx.fail("runtime error: new is not implemented yet (doc/two.md §11)", .{}),
                .job => return ctx.fail("runtime error: job ( … ) starts a job, which only an effect word can do", .{}),
            }
        }
    }.run;
}

fn customRule(ctx: *Context, plan: *const custom.Plan, index: usize, read: bool, state: Answer, key: Key) c.Error!Stream.Node {
    const heap = ctx.heap();
    if (index == plan.occurrences.items.len) {
        const object = if (read) try build.build(ctx, plan.root, state.env) orelse return .empty else heap.retain(state.object);
        errdefer heap.release(object);
        return .{ .single = .{ .object = object, .env = try custom.clean(heap, state.env) } };
    }
    const occurrence = plan.occurrences.items[index];
    const previous = c.lookup(state.env, occurrence.name);
    if (read and previous == null) return .empty;
    const rule: syntax.Rule = if (read) .get else if (previous == null) .new else .set;
    const kind = ctx.program.kind(occurrence.kind) orelse return ctx.fail("runtime error: unknown kind {s}", .{occurrence.kind});
    const control = kind[@backingInt(rule)] orelse return ctx.fail("runtime error: kind {s} has no {s} rule", .{ occurrence.kind, @tagName(rule) });
    const object = switch (rule) {
        .get => heap.retain(previous.?),
        .new => heap.retain(c.lookup(state.env, occurrence.temporary).?),
        .set => try heap.list(&.{ heap.retain(c.lookup(state.env, occurrence.temporary).?), heap.retain(previous.?) }),
        .end => unreachable,
    };
    defer heap.release(object);
    return .{ .bind = .{
        .source = try Stream.thunk(ctx, .{ .block = control }, .{ .object = object }, key.child(if (read) 8 else 10, 0)),
        .action = .{ .rule = .{ .plan = plan, .saved = state.clone(heap), .index = index, .read = read } },
        .key = key,
    } };
}

fn customResult(ctx: *Context, plan: *const custom.Plan, index: usize, read: bool, saved: Answer, result: Answer, key: Key) c.Error!Stream.Node {
    const heap = ctx.heap();
    const occurrence = plan.occurrences.items[index];
    var env = c.retain(saved.env);
    defer c.release(heap, env);
    var state = result.object;
    if (read) {
        if (heap.tag(result.object) != .list) return .empty;
        const items = heap.listItems(result.object);
        if (items.len != 2) return .empty;
        const extended = try c.bind(heap, env, occurrence.temporary, items[0]);
        c.release(heap, env);
        env = extended;
        state = items[1];
    }
    const updated = try c.bind(heap, env, occurrence.name, state);
    defer c.release(heap, updated);
    return customRule(ctx, plan, index + 1, read, .{ .object = saved.object, .env = updated }, key);
}
