//! Committed evaluation and cooperative jobs. Each waiting job retains
//! its own work list so a native word can be retried with the same input.
const std = @import("std");
const syntax = @import("../syntax.zig");
const value = @import("../value.zig");
const ext = @import("../ext.zig");
const seed = @import("../seed.zig");
const c = @import("common.zig");
const stream = @import("stream.zig");

const Control = syntax.Control;
const Key = seed.Key;
const Answer = stream.Answer;
const Heap = value.Heap;

const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short = 0 };
extern "c" fn poll(fds: [*]PollFd, count: c_ulong, timeout: c_int) c_int;
const Timespec = extern struct { sec: c_long, nsec: c_long };
extern "c" fn clock_gettime(clock: c_int, ts: *Timespec) c_int;

fn now() u64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(1, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(@divTrunc(ts.nsec, 1_000_000)));
}

const Choice = struct {
    refs: usize = 1,
    marked: bool = false,

    fn retain(choice: *Choice) *Choice {
        choice.refs += 1;
        return choice;
    }

    fn release(choice: *Choice, gpa: std.mem.Allocator) void {
        choice.refs -= 1;
        if (choice.refs == 0) gpa.destroy(choice);
    }
};

const Frame = union(enum) {
    control: Control,
    restore: c.Env,
    mark_soft: *Choice,
    mark_one: *Choice,

    fn clone(frame: Frame) Frame {
        return switch (frame) {
            .control => frame,
            .restore => |env| .{ .restore = c.retain(env) },
            .mark_soft => |choice| .{ .mark_soft = choice.retain() },
            .mark_one => |choice| .{ .mark_one = choice.retain() },
        };
    }

    fn deinit(frame: Frame, heap: *Heap) void {
        switch (frame) {
            .control => {},
            .restore => |env| c.release(heap, env),
            .mark_soft, .mark_one => |choice| choice.release(heap.gpa),
        }
    }
};

// Alternative threads share the pending continuation. Pushing and popping
// transfer ownership of the top link and never copy the rest of the stack.
const FrameLink = struct {
    refs: usize = 1,
    frame: Frame,
    previous: ?*FrameLink,

    fn retain(link: ?*FrameLink) ?*FrameLink {
        if (link) |top| top.refs += 1;
        return link;
    }

    fn release(link: ?*FrameLink, heap: *Heap) void {
        var rest = link;
        while (rest) |top| {
            top.refs -= 1;
            if (top.refs != 0) break;
            rest = top.previous;
            top.frame.deinit(heap);
            heap.gpa.destroy(top);
        }
    }
};

const Thread = struct {
    answer: Answer,
    key: Key,
    frames: ?*FrameLink = null,
    owners: std.ArrayList(*Choice) = .empty,
    otherwise: ?*Choice = null,

    fn deinit(t: *Thread, heap: *Heap) void {
        t.answer.deinit(heap);
        FrameLink.release(t.frames, heap);
        for (t.owners.items) |choice| choice.release(heap.gpa);
        t.owners.deinit(heap.gpa);
        if (t.otherwise) |choice| choice.release(heap.gpa);
    }

    fn clone(t: *const Thread, heap: *Heap) c.Error!Thread {
        var copy: Thread = .{
            .answer = t.answer.clone(heap),
            .key = t.key,
            .frames = FrameLink.retain(t.frames),
        };
        errdefer copy.deinit(heap);
        try copy.owners.ensureTotalCapacity(heap.gpa, t.owners.items.len);
        for (t.owners.items) |choice| copy.owners.appendAssumeCapacity(choice.retain());
        return copy;
    }

    fn push(t: *Thread, heap: *Heap, frame: Frame) c.Error!void {
        errdefer frame.deinit(heap);
        const link = try heap.gpa.create(FrameLink);
        link.* = .{ .frame = frame, .previous = t.frames };
        t.frames = link;
    }

    fn pop(t: *Thread, heap: *Heap) ?Frame {
        const link = t.frames orelse return null;
        if (link.refs == 1) {
            const frame = link.frame;
            t.frames = link.previous;
            heap.gpa.destroy(link);
            return frame;
        }
        link.refs -= 1;
        t.frames = FrameLink.retain(link.previous);
        return link.frame.clone();
    }

    fn enter(t: *Thread, heap: *Heap, ctl: Control) c.Error!void {
        try t.push(heap, .{ .control = ctl });
    }

    fn replace(t: *Thread, heap: *Heap, answer: Answer) void {
        t.answer.deinit(heap);
        t.answer = answer;
    }

    fn skip(t: *Thread, heap: *Heap) bool {
        if (t.otherwise) |choice| {
            const marked = choice.marked;
            choice.release(heap.gpa);
            t.otherwise = null;
            if (marked) return true;
        }
        for (t.owners.items) |choice| if (choice.marked) return true;
        return false;
    }
};

const Waiting = union(enum) {
    fd: PollFd,
    time: u64,
    message: usize,
    job: u32,
};

const Job = struct {
    work: std.ArrayList(Thread) = .empty,
    mailbox: std.ArrayList(value.Value) = .empty,
    waiting: ?Waiting = null,
    result: ?value.Value = null,
    completed: ?value.Value = null,

    fn clear(job: *Job, heap: *Heap) void {
        for (job.work.items) |*t| t.deinit(heap);
        job.work.deinit(heap.gpa);
        job.work = .empty;
        for (job.mailbox.items) |message| heap.release(message);
        job.mailbox.deinit(heap.gpa);
        job.mailbox = .empty;
        if (job.result) |result| heap.release(result);
        job.result = null;
    }
};

const Machine = struct {
    ctx: *c.Context,
    registry: *const ext.Registry,
    jobs: std.ArrayList(*Job) = .empty,
    current: u32 = 0,
    other_jobs: bool = false,
    version: usize = 0,
    failed: ?Control = null,
    status: ?u8 = null,

    fn heap(m: *Machine) *Heap {
        return m.ctx.heap();
    }

    fn deinit(m: *Machine) void {
        const h = m.heap();
        for (m.jobs.items) |job| {
            job.clear(h);
            if (job.completed) |result| h.release(result);
            h.gpa.destroy(job);
        }
        m.jobs.deinit(h.gpa);
    }

    fn spawn(m: *Machine, ctl: Control, answer: Answer, key: Key) c.Error!u32 {
        const h = m.heap();
        const job = try h.gpa.create(Job);
        job.* = .{};
        errdefer {
            job.clear(h);
            h.gpa.destroy(job);
        }
        var t: Thread = .{ .answer = answer.clone(h), .key = key };
        defer t.deinit(h);
        try t.enter(h, ctl);
        try job.work.append(h.gpa, t);
        t = .{ .answer = .{ .object = value.Value.job(0) }, .key = key };
        const id: u32 = @intCast(m.jobs.items.len);
        try m.jobs.append(h.gpa, job);
        if (id > 0) m.other_jobs = true;
        return id;
    }

    fn jobWord(ptr: *anyopaque, op: ext.JobOp, input: value.Value, out: *ext.Out) c.Error!void {
        const m: *Machine = @ptrCast(@alignCast(ptr));
        const h = m.heap();
        switch (op) {
            .self => ext.two_answer(out, value.Value.job(m.current).bits),
            .send => {
                if (h.tag(input) != .list) return;
                const items = h.listItems(input);
                if (items.len != 2 or !items[0].isJob()) return;
                if (items[0].jobId() < m.jobs.items.len) {
                    const job = m.jobs.items[items[0].jobId()];
                    if (job.completed == null) {
                        try job.mailbox.append(h.gpa, items[1]);
                        _ = h.retain(items[1]);
                        m.version += 1;
                    }
                }
                ext.two_answer(out, h.retain(input).bits);
            },
            .take => {
                if (h.tag(input) != .set) return;
                const job = m.jobs.items[m.current];
                for (job.mailbox.items, 0..) |message, i| {
                    if (try @import("match.zig").setMember(m.ctx, input, message)) {
                        ext.two_answer(out, job.mailbox.orderedRemove(i).bits);
                        return;
                    }
                }
                out.wait = .message;
            },
            .wait => {
                if (!input.isJob()) return;
                const id = input.jobId();
                if (id == m.current) return;
                if (id < m.jobs.items.len) {
                    if (m.jobs.items[id].completed) |result| {
                        ext.two_answer(out, h.retain(result).bits);
                        return;
                    }
                }
                out.wait = .{ .job = id };
            },
        }
    }

    fn show(m: *Machine, ctl: *const Control) c.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(m.heap().gpa);
        defer out.deinit();
        syntax.showControl(m.heap().gpa, m.heap(), ctl, &out.writer) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return m.ctx.fail("runtime error: could not format the failed control", .{}),
        };
        return out.toOwnedSlice();
    }

    fn finish(m: *Machine, job: *Job, tag: []const u8, payload: value.Value) c.Error!void {
        const h = m.heap();
        const sym = h.sym(tag) catch |err| {
            h.release(payload);
            return err;
        };
        job.completed = try h.list(&.{ sym, payload });
        job.clear(h);
    }

    fn finishText(m: *Machine, job: *Job, tag: []const u8, text: []const u8) c.Error!void {
        const object = m.heap().strUtf8(text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => m.heap().strUtf8("") catch return error.OutOfMemory,
        };
        try m.finish(job, tag, object);
    }

    fn runThread(m: *Machine, job: *Job, t: *Thread, resumed_timer: bool) c.Error!?Waiting {
        const h = m.heap();
        var timer = resumed_timer;
        while (t.pop(h)) |frame| {
            defer frame.deinit(h);
            const ctl = switch (frame) {
                .control => |ctl| ctl,
                .restore => |env| {
                    c.release(h, t.answer.env);
                    t.answer.env = c.retain(env);
                    continue;
                },
                .mark_soft => |choice| {
                    choice.marked = true;
                    continue;
                },
                .mark_one => |choice| {
                    choice.marked = true;
                    const owner = t.owners.pop().?;
                    std.debug.assert(owner == choice);
                    owner.release(h.gpa);
                    continue;
                },
            };
            const previous_key = t.key;
            const key = previous_key.child(17, 0);
            t.key = key;
            const many = ctl == .all and !effectful(ctl.all);
            if (many or !effectful(&ctl)) {
                const part = if (many) ctl.all else &ctl;
                const s = try stream.Stream.control(m.ctx, part, t.answer, key);
                defer s.destroy(m.ctx);
                const first = try s.next(m.ctx) orelse {
                    m.failed = ctl;
                    return null;
                };
                if (many) {
                    var answers: std.ArrayList(Answer) = .empty;
                    defer {
                        for (answers.items) |answer| answer.deinit(h);
                        answers.deinit(h.gpa);
                    }
                    answers.append(h.gpa, first) catch |err| {
                        first.deinit(h);
                        return err;
                    };
                    while (try s.next(m.ctx)) |answer| answers.append(h.gpa, answer) catch |err| {
                        answer.deinit(h);
                        return err;
                    };
                    var i = answers.items.len;
                    while (i > 1) {
                        i -= 1;
                        var next = try t.clone(h);
                        errdefer next.deinit(h);
                        next.replace(h, answers.items[i].clone(h));
                        next.key = key.child(18, @intCast(i));
                        try job.work.append(h.gpa, next);
                    }
                    t.replace(h, first.clone(h));
                    t.key = key.child(18, 0);
                } else {
                    t.replace(h, first);
                    if (try s.next(m.ctx)) |extra| {
                        extra.deinit(h);
                        const text = try m.show(&ctl);
                        defer h.gpa.free(text);
                        return m.ctx.fail("runtime error: this step has several answers inside an effect word; choose with one ( … ) or all ( … ): {s}", .{text});
                    }
                }
                continue;
            }
            switch (ctl) {
                .sequence => |items| {
                    if (items.len > 1) {
                        try t.enter(h, items[items.len - 1].*);
                        try t.enter(h, sequence(items[0 .. items.len - 1]));
                    } else if (items.len == 1) try t.enter(h, items[0].*);
                },
                .group, .all => |child| try t.enter(h, child.*),
                .block => |child| {
                    if (t.frames == null or t.frames.?.frame != .restore)
                        try t.push(h, .{ .restore = c.retain(t.answer.env) });
                    c.release(h, t.answer.env);
                    t.answer.env = null;
                    try t.enter(h, child.*);
                },
                .job => |child| {
                    const id = try m.spawn(child.*, t.answer, key.child(20, 0));
                    t.replace(h, .{ .object = value.Value.job(id), .env = c.retain(t.answer.env) });
                },
                .alternative, .any => {
                    const inner = if (ctl == .any) unwrap(ctl.any) else &ctl;
                    const arms = if (inner.* == .alternative) inner.alternative else &.{inner};
                    const order = try h.gpa.dupe(*const Control, arms);
                    defer h.gpa.free(order);
                    seed.shuffle(key.child(13, 0), order) catch return m.ctx.fail("runtime error: too many alternatives", .{});
                    const choice = if (ctl == .any) try newChoice(h) else null;
                    defer if (choice) |ch| ch.release(h.gpa);
                    var i = order.len;
                    while (i > 1) {
                        i -= 1;
                        var next = try t.clone(h);
                        errdefer next.deinit(h);
                        if (choice) |ch| {
                            next.otherwise = ch.retain();
                            try next.push(h, .{ .mark_soft = ch.retain() });
                        }
                        try next.enter(h, order[i].*);
                        next.key = key.child(14, @intCast(i));
                        try job.work.append(h.gpa, next);
                    }
                    if (choice) |ch| try t.push(h, .{ .mark_soft = ch.retain() });
                    try t.enter(h, order[0].*);
                    t.key = key.child(14, 0);
                },
                .soft_cut => |items| {
                    const choice = try newChoice(h);
                    defer choice.release(h.gpa);
                    var next = try t.clone(h);
                    errdefer next.deinit(h);
                    next.otherwise = choice.retain();
                    try next.enter(h, items[items.len - 1].*);
                    next.key = key.child(4, 1);
                    try t.push(h, .{ .mark_soft = choice.retain() });
                    const left = items[0 .. items.len - 1];
                    try t.enter(h, if (left.len == 1) left[0].* else .{ .soft_cut = left });
                    t.key = key.child(4, 0);
                    try job.work.append(h.gpa, next);
                },
                .one => |child| {
                    try t.owners.ensureUnusedCapacity(h.gpa, 1);
                    const choice = try newChoice(h);
                    t.owners.appendAssumeCapacity(choice);
                    try t.push(h, .{ .mark_one = choice.retain() });
                    try t.enter(h, child.*);
                },
                .exe => |name| {
                    const linked = name.tableKey();
                    const k = linked orelse try c.nameKey(h.gpa, name, '.');
                    defer if (linked == null) h.gpa.free(k);
                    const body = m.ctx.program.word(k) orelse return m.ctx.fail("runtime error: unknown word {s}", .{k});
                    switch (body) {
                        .block => |child| try t.enter(h, .{ .block = child }),
                        .inline_body => |child| try t.enter(h, child.*),
                        .native => {
                            const word = m.registry.find(k) orelse return m.ctx.fail("runtime error: unimplemented native effect word {s}", .{k});
                            var out: ext.Out = .{
                                .vm = m.registry.vm,
                                .resumed_timer = timer,
                                .other_jobs = m.other_jobs,
                                .job_context = m,
                                .job_fn = jobWord,
                            };
                            defer out.deinit();
                            word(out.vm, t.answer.object.bits, &out);
                            timer = false;
                            if (out.oom) return error.OutOfMemory;
                            if (out.runtime_error) return error.Runtime;
                            if (out.message) |message| return m.ctx.fail("{s}{s}", .{ out.error_prefix, message });
                            if (out.status) |status| {
                                m.status = status;
                                return null;
                            }
                            if (out.wait) |waiting| {
                                t.key = previous_key;
                                try t.enter(h, ctl);
                                return switch (waiting) {
                                    .readable => |fd| .{ .fd = .{ .fd = fd, .events = 1 } },
                                    .writable => |fd| .{ .fd = .{ .fd = fd, .events = 4 } },
                                    .ms => |ms| .{ .time = now() +| ms },
                                    .message => .{ .message = m.version },
                                    .job => |id| .{ .job = id },
                                };
                            }
                            if (out.answers.items.len == 0) {
                                m.failed = ctl;
                                return null;
                            }
                            var i = out.answers.items.len;
                            while (i > 1) {
                                i -= 1;
                                var next = try t.clone(h);
                                errdefer next.deinit(h);
                                next.replace(h, .{ .object = h.retain(out.answers.items[i]), .env = c.retain(next.answer.env) });
                                next.key = key.child(18, @intCast(i));
                                try job.work.append(h.gpa, next);
                            }
                            t.replace(h, .{ .object = h.retain(out.answers.items[0]), .env = c.retain(t.answer.env) });
                            if (out.answers.items.len > 1) t.key = key.child(18, 0);
                        },
                    }
                },
                else => unreachable,
            }
        }
        if (job.result == null) job.result = h.retain(t.answer.object);
        return null;
    }

    fn advance(m: *Machine, job: *Job) c.Error!void {
        const h = m.heap();
        var timer = job.waiting != null and job.waiting.? == .time;
        job.waiting = null;
        while (job.work.pop()) |thread| {
            var t = thread;
            if (t.skip(h)) {
                t.deinit(h);
                continue;
            }
            const waiting = m.runThread(job, &t, timer) catch |err| {
                t.deinit(h);
                return err;
            };
            timer = false;
            if (waiting) |w| {
                job.waiting = w;
                job.work.append(h.gpa, t) catch |err| {
                    t.deinit(h);
                    return err;
                };
                return;
            }
            t.deinit(h);
            if (m.status != null) return;
        }
        if (job.result) |result| return m.finish(job, "std/job:ok", h.retain(result));
        const text = if (m.failed) |*ctl| try m.show(ctl) else try h.gpa.dupe(u8, "");
        defer h.gpa.free(text);
        try m.finishText(job, "std/job:failed", text);
    }

    fn schedule(m: *Machine, key: Key) c.Error!void {
        const gpa = m.heap().gpa;
        var ready: std.ArrayList(u32) = .empty;
        defer ready.deinit(gpa);
        var fds: std.ArrayList(PollFd) = .empty;
        defer fds.deinit(gpa);
        var tick: i64 = 0;
        while (m.jobs.items[0].completed == null and m.status == null) {
            ready.clearRetainingCapacity();
            fds.clearRetainingCapacity();
            const time = now();
            var deadline: ?u64 = null;
            var live: usize = 0;
            for (m.jobs.items, 0..) |job, id| {
                if (job.completed != null) continue;
                live += 1;
                const can_go = if (job.waiting) |waiting| switch (waiting) {
                    .fd => |fd| blk: {
                        var check = [_]PollFd{fd};
                        if (poll(&check, 1, 0) > 0) break :blk true;
                        try fds.append(gpa, fd);
                        break :blk false;
                    },
                    .time => |target| blk: {
                        if (time >= target) break :blk true;
                        deadline = @min(deadline orelse target, target);
                        break :blk false;
                    },
                    .message => |version| m.version > version,
                    .job => |other| other < m.jobs.items.len and m.jobs.items[other].completed != null,
                } else true;
                if (can_go) try ready.append(gpa, @intCast(id));
            }
            if (ready.items.len == 0) {
                if (fds.items.len == 0 and deadline == null)
                    return m.ctx.fail("runtime error: every job is waiting for a message or for another job, so none can go on (a deadlock)", .{});
                const timeout: c_int = if (deadline) |end| @intCast(@min(end - time, std.math.maxInt(c_int))) else -1;
                _ = poll(fds.items.ptr, @intCast(fds.items.len), timeout);
                continue;
            }
            tick += 1;
            m.other_jobs = live > 1;
            const digest = key.child(21, tick).digest();
            const selected = std.mem.readInt(u256, &digest, .little) % ready.items.len;
            m.current = ready.items[@intCast(selected)];
            const job = m.jobs.items[m.current];
            m.advance(job) catch |err| {
                if (err != error.Runtime or m.current == 0) return err;
                const message = m.ctx.message.?;
                m.ctx.message = null;
                defer gpa.free(message);
                const prefixes = [_][]const u8{ "die: ", "runtime error: ", "error: ", "unsupported: " };
                var text = message;
                for (prefixes) |prefix| if (std.mem.startsWith(u8, text, prefix)) {
                    text = text[prefix.len..];
                    break;
                };
                try m.finishText(job, "std/job:died", text);
            };
        }
    }
};

fn newChoice(h: *Heap) c.Error!*Choice {
    const choice = try h.gpa.create(Choice);
    choice.* = .{};
    return choice;
}

fn sequence(items: []const *const Control) Control {
    return if (items.len == 1) items[0].* else .{ .sequence = items };
}

fn unwrap(ctl: *const Control) *const Control {
    return if (ctl.* == .group) ctl.group else ctl;
}

fn effectful(ctl: *const Control) bool {
    return switch (ctl.*) {
        .all, .job => true,
        .exe => |name| name.name[0] == '!',
        .group, .block, .one, .any => |child| effectful(child),
        .sequence, .alternative, .soft_cut => |items| blk: {
            for (items) |item| if (effectful(item)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

pub fn run(ctx: *c.Context, input: value.Value, key: Key) c.Error!u8 {
    const registry = ctx.program.registry orelse return ctx.fail("runtime error: no native word registry", .{});
    std.debug.assert(ctx.heap() == &registry.vm.heap);
    var machine: Machine = .{ .ctx = ctx, .registry = registry };
    defer machine.deinit();
    const entry = ctx.program.entry.?;
    _ = try machine.spawn(.{ .exe = entry }, .{ .object = input }, key);
    try machine.schedule(key);
    if (machine.status) |status| return status;
    const result = ctx.heap().listItems(machine.jobs.items[0].completed.?);
    if (std.mem.eql(u8, ctx.heap().symName(result[0]), "std/job:ok")) return 0;
    const name = try c.nameKey(ctx.heap().gpa, entry, '.');
    defer ctx.heap().gpa.free(name);
    const detail = if (machine.failed) |*ctl| try machine.show(ctl) else try ctx.heap().gpa.dupe(u8, "");
    defer ctx.heap().gpa.free(detail);
    return ctx.fail("error: {s} failed; the last step that failed was:\n    {s}", .{ name, detail });
}
