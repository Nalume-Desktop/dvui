const std = @import("std");
const linux = std.os.linux;

pub const SourceId = struct { slot: u32, generation: u64 };
pub const Ready = struct { revents: i16 = 0, timer_due: bool = false };
pub const Registration = struct {
    fd: ?c_int = null,
    events: i16 = 0,
    deadline_ns: ?u64 = null,
    userdata: *anyopaque,
    callback: *const fn (*anyopaque, Ready) anyerror!void,
};

/// Thread-safe handle that interrupts a sleeping Wayland/Reactor wait via eventfd.
pub const Waker = struct {
    fd: c_int,

    pub fn wake(self: Waker) void {
        const one: u64 = 1;
        while (true) {
            const n = std.c.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            if (n >= 0) return;
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return,
                else => return,
            }
        }
    }
};

fn drainWakeFd(fd: c_int) void {
    var value: u64 = 0;
    while (true) {
        const n = std.c.read(fd, std.mem.asBytes(&value).ptr, @sizeOf(u64));
        if (n == @sizeOf(u64)) continue;
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        return;
    }
}

const Slot = struct {
    generation: u64 = 1,
    state: enum { vacant, active, pending_add, pending_remove, retired } = .vacant,
    registration: Registration = undefined,
};
const ReadyEntry = struct { id: SourceId, ready: Ready };
const Mutation = union(enum) {
    activate: SourceId,
    update: struct { id: SourceId, events: i16, deadline_ns: ?u64 },
    remove: SourceId,
};
const ns_per_ms = 1_000_000;

/// All methods run on the GUI owner thread. Registrations borrow their fds.
pub const Reactor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    wake_fd: ?c_int = null,
    woke: bool = false,
    slots: std.ArrayList(Slot) = .empty,
    pollfds: std.ArrayList(std.posix.pollfd) = .empty,
    snapshots: std.ArrayList(SourceId) = .empty,
    ready: std.ArrayList(ReadyEntry) = .empty,
    mutations: std.ArrayList(Mutation) = .empty,
    ready_cursor: usize = 0,
    dispatching: bool = false,
    /// Advances only for source callbacks, never for Wayland frame completion.
    dispatch_generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Reactor {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn setWakeFd(self: *Reactor, fd: ?c_int) void {
        self.wake_fd = fd;
    }

    pub fn takeWake(self: *Reactor) bool {
        const was_woke = self.woke;
        self.woke = false;
        return was_woke;
    }

    /// No registered descriptor is closed, including on shutdown.
    pub fn deinit(self: *Reactor) void {
        std.debug.assert(!self.dispatching);
        self.slots.deinit(self.allocator);
        self.pollfds.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.ready.deinit(self.allocator);
        self.mutations.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn add(self: *Reactor, registration: Registration) !SourceId {
        if (registration.fd) |fd| if (fd < 0) return error.InvalidFd;
        if (self.dispatching) try self.mutations.ensureUnusedCapacity(self.allocator, 1);
        var index: usize = 0;
        while (index < self.slots.items.len and self.slots.items[index].state != .vacant) : (index += 1) {}
        if (index == self.slots.items.len) {
            if (index > std.math.maxInt(u32)) return error.TooManySources;
            try self.slots.append(self.allocator, .{});
        }
        const slot = &self.slots.items[index];
        slot.registration = registration;
        slot.state = if (self.dispatching) .pending_add else .active;
        const id: SourceId = .{ .slot = @intCast(index), .generation = slot.generation };
        if (self.dispatching) self.mutations.appendAssumeCapacity(.{ .activate = id });
        return id;
    }

    /// Collected readiness remains a snapshot. This changes future waits.
    /// Deadlines are absolute CLOCK_MONOTONIC nanoseconds and are one-shot.
    pub fn update(self: *Reactor, id: SourceId, events: i16, deadline_ns: ?u64) !void {
        const slot = try self.lookup(id);
        if (self.dispatching) {
            try self.mutations.append(self.allocator, .{ .update = .{
                .id = id,
                .events = events,
                .deadline_ns = deadline_ns,
            } });
        } else {
            slot.registration.events = events;
            slot.registration.deadline_ns = deadline_ns;
        }
    }

    /// Removal suppresses remaining callbacks for this source immediately.
    pub fn remove(self: *Reactor, id: SourceId) !void {
        const slot = try self.lookup(id);
        if (self.dispatching) {
            try self.mutations.append(self.allocator, .{ .remove = id });
            slot.state = .pending_remove;
        } else self.release(id);
    }

    pub fn hasReady(self: *const Reactor) bool {
        for (self.ready.items[self.ready_cursor..]) |entry| {
            if (self.isActive(entry.id)) return true;
        }
        return false;
    }

    /// Collects readiness ONLY. The caller must readEvents/cancelRead before
    /// dispatchReady, including when only a foreign source or timer wakes up.
    /// Returns Wayland revents unchanged. Negative timeouts wait indefinitely.
    pub fn waitIncluding(self: *Reactor, wayland_fd: c_int, wayland_events: i16, timeout_ms: i32) !i16 {
        var poller: NativePoller = .{ .io = self.io };
        return self.waitWith(&poller, wayland_fd, wayland_events, timeout_ms);
    }

    /// A finite budget retains the rest for the next dispatch. Mutations are
    /// finalized even when a callback fails; that callback is not replayed.
    pub fn dispatchReady(self: *Reactor, max_callbacks: usize) !usize {
        if (self.dispatching) return error.ReentrantDispatch;
        self.dispatching = true;
        defer {
            self.applyMutations();
            self.dispatching = false;
            if (self.ready_cursor == self.ready.items.len) {
                self.ready.clearRetainingCapacity();
                self.ready_cursor = 0;
            }
        }
        var count: usize = 0;
        while (self.ready_cursor < self.ready.items.len and count < max_callbacks) {
            const entry = self.ready.items[self.ready_cursor];
            self.ready_cursor += 1;
            if (!self.isActive(entry.id)) continue;
            // Copy before calling: callbacks may grow slots and invalidate pointers.
            const registration = self.slots.items[entry.id.slot].registration;
            count += 1;
            self.dispatch_generation +%= 1;
            try registration.callback(registration.userdata, entry.ready);
        }
        return count;
    }

    fn lookup(self: *Reactor, id: SourceId) !*Slot {
        if (id.slot >= self.slots.items.len) return error.InvalidSource;
        const slot = &self.slots.items[id.slot];
        if (slot.generation != id.generation or
            (slot.state != .active and slot.state != .pending_add)) return error.InvalidSource;
        return slot;
    }

    fn isActive(self: *const Reactor, id: SourceId) bool {
        return id.slot < self.slots.items.len and
            self.slots.items[id.slot].generation == id.generation and
            self.slots.items[id.slot].state == .active;
    }

    fn release(self: *Reactor, id: SourceId) void {
        const slot = &self.slots.items[id.slot];
        std.debug.assert(slot.generation == id.generation);
        if (slot.generation == std.math.maxInt(u64)) {
            slot.state = .retired;
        } else {
            slot.generation += 1;
            slot.state = .vacant;
        }
    }

    fn applyMutations(self: *Reactor) void {
        for (self.mutations.items) |mutation| switch (mutation) {
            .activate => |id| {
                const slot = &self.slots.items[id.slot];
                if (slot.state == .pending_add) slot.state = .active;
            },
            .update => |change| {
                const slot = &self.slots.items[change.id.slot];
                slot.registration.events = change.events;
                slot.registration.deadline_ns = change.deadline_ns;
            },
            .remove => |id| self.release(id),
        };
        self.mutations.clearRetainingCapacity();
    }

    fn compactReady(self: *Reactor) void {
        var count: usize = 0;
        for (self.ready.items[self.ready_cursor..]) |entry| {
            if (!self.isActive(entry.id)) continue;
            self.ready.items[count] = entry;
            count += 1;
        }
        self.ready.items.len = count;
        self.ready_cursor = 0;
    }

    fn queueReady(self: *Reactor, id: SourceId, readiness: Ready) void {
        for (self.ready.items[self.ready_cursor..]) |*entry| {
            if (std.meta.eql(entry.id, id)) {
                entry.ready.revents |= readiness.revents;
                entry.ready.timer_due = entry.ready.timer_due or readiness.timer_due;
                return;
            }
        }
        self.ready.appendAssumeCapacity(.{ .id = id, .ready = readiness });
    }

    fn waitWith(self: *Reactor, poller: anytype, wayland_fd: c_int, wayland_events: i16, timeout_ms: i32) !i16 {
        if (self.dispatching) return error.ReentrantWait;
        self.compactReady();
        const extra_wake: usize = @intFromBool(self.wake_fd != null);
        try self.pollfds.ensureTotalCapacity(self.allocator, self.slots.items.len + 1 + extra_wake);
        try self.snapshots.ensureTotalCapacity(self.allocator, self.slots.items.len);
        // Reserve before polling, so reporting readiness cannot fail allocation.
        try self.ready.ensureTotalCapacity(self.allocator, self.ready.items.len + self.slots.items.len);
        self.pollfds.clearRetainingCapacity();
        self.snapshots.clearRetainingCapacity();
        self.pollfds.appendAssumeCapacity(.{ .fd = wayland_fd, .events = wayland_events, .revents = 0 });

        const start = try poller.nowNs();
        var deadline: ?u64 = if (timeout_ms < 0) null else start +| @as(u64, @intCast(timeout_ms)) * ns_per_ms;
        if (self.hasReady()) deadline = start;
        for (self.slots.items, 0..) |slot, index| {
            if (slot.state != .active) continue;
            if (slot.registration.deadline_ns) |end| deadline = if (deadline) |old| @min(old, end) else end;
            if (slot.registration.fd) |fd| {
                self.pollfds.appendAssumeCapacity(.{ .fd = fd, .events = slot.registration.events, .revents = 0 });
                self.snapshots.appendAssumeCapacity(.{ .slot = @intCast(index), .generation = slot.generation });
            }
        }
        const wake_index: ?usize = if (self.wake_fd) |wfd| blk: {
            const idx = self.pollfds.items.len;
            self.pollfds.appendAssumeCapacity(.{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 });
            break :blk idx;
        } else null;
        while (true) {
            for (self.pollfds.items) |*fd| fd.revents = 0;
            const timeout = try remaining(poller, deadline);
            poller.wait(self.pollfds.items, timeout) catch |err| switch (err) {
                error.Interrupted => {
                    if (try remaining(poller, deadline) == 0) {
                        for (self.pollfds.items) |*fd| fd.revents = 0;
                        break;
                    }
                    continue;
                },
                else => return err,
            };
            break;
        }
        const now = try poller.nowNs();
        if (wake_index) |idx| {
            if (self.pollfds.items[idx].revents & std.posix.POLL.IN != 0) {
                drainWakeFd(self.wake_fd.?);
                self.woke = true;
            }
        }
        for (self.snapshots.items, self.pollfds.items[1 .. 1 + self.snapshots.items.len]) |id, fd| {
            if (fd.revents != 0) self.queueReady(id, .{ .revents = fd.revents });
        }
        for (self.slots.items, 0..) |*slot, index| {
            if (slot.state != .active) continue;
            if (slot.registration.deadline_ns) |end| if (end <= now) {
                self.queueReady(.{ .slot = @intCast(index), .generation = slot.generation }, .{ .timer_due = true });
                slot.registration.deadline_ns = null;
            };
        }
        return self.pollfds.items[0].revents;
    }
};

const NativePoller = struct {
    io: std.Io,

    fn nowNs(self: *NativePoller) !u64 {
        const ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        return if (ns < 0) 0 else @intCast(ns);
    }
    fn wait(_: *NativePoller, fds: []std.posix.pollfd, timeout_ms: i32) !void {
        switch (std.posix.errno(std.c.poll(fds.ptr, @intCast(fds.len), timeout_ms))) {
            .SUCCESS => {},
            .INTR => return error.Interrupted,
            .NOMEM => return error.SystemResources,
            else => return error.PollFailed,
        }
    }
};

fn remaining(poller: anytype, deadline: ?u64) !i32 {
    const end = deadline orelse return -1;
    const ns = end -| try poller.nowNs();
    const ms = ns / ns_per_ms + @intFromBool(ns % ns_per_ms != 0);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

const Recorder = struct {
    calls: usize = 0,
    last: Ready = .{},
    fn callback(userdata: *anyopaque, ready: Ready) !void {
        const self: *Recorder = @ptrCast(@alignCast(userdata));
        self.calls += 1;
        self.last = ready;
    }
    fn registration(self: *Recorder, fd: ?c_int, events: i16, deadline: ?u64) Registration {
        return .{ .fd = fd, .events = events, .deadline_ns = deadline, .userdata = self, .callback = callback };
    }
};

const FakePoller = struct {
    const Step = struct {
        flags: []const i16 = &.{},
        elapsed_ns: u64 = 0,
        failure: ?error{ Interrupted, PollFailed } = null,
    };
    steps: []const Step,
    index: usize = 0,
    now: u64 = 0,
    timeouts: [16]i32 = @splat(0),
    fn nowNs(self: *FakePoller) !u64 {
        return self.now;
    }
    fn wait(self: *FakePoller, fds: []std.posix.pollfd, timeout: i32) !void {
        if (self.index >= self.steps.len) return error.UnexpectedWait;
        const step = self.steps[self.index];
        self.timeouts[self.index] = timeout;
        self.index += 1;
        self.now += step.elapsed_ns;
        if (step.failure) |failure| return failure;
        if (step.flags.len != 0) {
            if (step.flags.len != fds.len) return error.InvalidFixture;
            for (fds, step.flags) |*fd, flags| fd.revents = flags;
        }
    }
};

test "wait collects foreign readiness and preserves masks without callbacks" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var recorder: Recorder = .{};
    _ = try reactor.add(recorder.registration(42, std.posix.POLL.IN | std.posix.POLL.OUT, null));
    const flags = std.posix.POLL.IN | std.posix.POLL.OUT | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
    var poller: FakePoller = .{ .steps = &.{.{ .flags = &.{ std.posix.POLL.OUT, flags } }} };
    try std.testing.expectEqual(@as(i16, std.posix.POLL.OUT), try reactor.waitWith(&poller, 7, std.posix.POLL.IN, 20));
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    try std.testing.expect(reactor.hasReady());
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(i16, flags), recorder.last.revents);
    try std.testing.expect(!reactor.hasReady());
}

test "EINTR preserves overall deadline and exposes poll failure" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var poller: FakePoller = .{ .steps = &.{
        .{ .failure = error.Interrupted, .elapsed_ns = 7 * ns_per_ms },
        .{ .failure = error.Interrupted, .elapsed_ns = 13 * ns_per_ms },
    } };
    try std.testing.expectEqual(@as(i16, 0), try reactor.waitWith(&poller, -1, 0, 20));
    try std.testing.expectEqualSlices(i32, &.{ 20, 13 }, poller.timeouts[0..2]);
    poller = .{ .steps = &.{.{ .failure = error.PollFailed }} };
    try std.testing.expectError(error.PollFailed, reactor.waitWith(&poller, -1, 0, 20));
}

test "earliest absolute deadline fires one-shot timer and rounds up milliseconds" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var recorder: Recorder = .{};
    const id = try reactor.add(recorder.registration(null, 0, 1_000_001));
    var poller: FakePoller = .{ .steps = &.{
        .{ .elapsed_ns = 2 * ns_per_ms }, .{},
    } };
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(i32, 2), poller.timeouts[0]);
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    _ = try reactor.dispatchReady(8);
    try std.testing.expect(recorder.last.timer_due);
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(i32, 20), poller.timeouts[1]);
    try std.testing.expect(!reactor.hasReady());
    try reactor.update(id, 0, poller.now);
}

test "callback removals and additions are safe and stale handles are rejected" {
    const Context = struct {
        reactor: *Reactor,
        id: SourceId = undefined,
        other: SourceId = undefined,
        child: ?SourceId = null,
        recorder: *Recorder,
        fn callback(userdata: *anyopaque, _: Ready) !void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            try self.reactor.update(self.id, std.posix.POLL.OUT, null);
            try self.reactor.remove(self.id);
            try self.reactor.remove(self.other);
            self.child = try self.reactor.add(self.recorder.registration(null, 0, 0));
            try self.reactor.update(self.child.?, 0, 0);
        }
    };
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var recorder: Recorder = .{};
    var context: Context = .{ .reactor = &reactor, .recorder = &recorder };
    context.id = try reactor.add(.{ .fd = 42, .events = std.posix.POLL.IN, .userdata = &context, .callback = Context.callback });
    context.other = try reactor.add(recorder.registration(43, std.posix.POLL.IN, null));
    var poller: FakePoller = .{ .steps = &.{ .{ .flags = &.{ 0, std.posix.POLL.IN, std.posix.POLL.IN } }, .{} } };
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    try std.testing.expectError(error.InvalidSource, reactor.remove(context.id));
    try std.testing.expectError(error.InvalidSource, reactor.update(context.other, 0, null));
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(i32, 0), poller.timeouts[1]);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);
    const replacement = try reactor.add(recorder.registration(null, 0, null));
    try std.testing.expectEqual(context.id.slot, replacement.slot);
    try std.testing.expect(replacement.generation != context.id.generation);
}

test "dispatch budget preserves fair queued work and waits become nonblocking" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var recorders = [_]Recorder{ .{}, .{}, .{} };
    for (&recorders) |*recorder| _ = try reactor.add(recorder.registration(null, 0, 0));
    var poller: FakePoller = .{ .steps = &.{ .{}, .{} } };
    _ = try reactor.waitWith(&poller, -1, 0, -1);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(1));
    try std.testing.expectEqual(@as(usize, 1), recorders[0].calls);
    try std.testing.expectEqual(@as(usize, 0), recorders[1].calls);
    _ = try reactor.waitWith(&poller, -1, 0, -1);
    try std.testing.expectEqual(@as(i32, 0), poller.timeouts[1]);
    try std.testing.expectEqual(@as(usize, 2), try reactor.dispatchReady(2));
    try std.testing.expectEqual(@as(usize, 1), recorders[1].calls);
    try std.testing.expectEqual(@as(usize, 1), recorders[2].calls);
    try std.testing.expect(!reactor.hasReady());
}

test "callback failure finalizes mutations and does not replay callback" {
    const Context = struct {
        reactor: *Reactor,
        id: SourceId = undefined,
        calls: usize = 0,
        fn callback(userdata: *anyopaque, _: Ready) !void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.calls += 1;
            try self.reactor.remove(self.id);
            return error.CallbackFailed;
        }
    };
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var context: Context = .{ .reactor = &reactor };
    context.id = try reactor.add(.{ .deadline_ns = 0, .userdata = &context, .callback = Context.callback });
    var poller: FakePoller = .{ .steps = &.{.{}} };
    _ = try reactor.waitWith(&poller, -1, 0, 0);
    try std.testing.expectError(error.CallbackFailed, reactor.dispatchReady(8));
    try std.testing.expectError(error.InvalidSource, reactor.remove(context.id));
    try std.testing.expectEqual(@as(usize, 0), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(usize, 1), context.calls);
}

test "pending readiness coalesces and scratch buffers reuse capacity" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var recorder: Recorder = .{};
    _ = try reactor.add(recorder.registration(42, std.posix.POLL.IN, null));
    var poller: FakePoller = .{ .steps = &.{
        .{ .flags = &.{ 0, std.posix.POLL.IN } },
        .{ .flags = &.{ 0, std.posix.POLL.HUP } },
        .{ .flags = &.{ 0, std.posix.POLL.IN } },
    } };
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    const poll_ptr = reactor.pollfds.items.ptr;
    const snapshot_ptr = reactor.snapshots.items.ptr;
    const ready_ptr = reactor.ready.items.ptr;
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(i16, std.posix.POLL.IN | std.posix.POLL.HUP), recorder.last.revents);
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(poll_ptr, reactor.pollfds.items.ptr);
    try std.testing.expectEqual(snapshot_ptr, reactor.snapshots.items.ptr);
    try std.testing.expectEqual(ready_ptr, reactor.ready.items.ptr);
}

extern "c" fn pipe(*[2]c_int) c_int;
extern "c" fn write(c_int, [*]const u8, usize) isize;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn close(c_int) c_int;

test "native wait works and remove/deinit never close borrowed descriptors" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&fds));
    defer _ = close(fds[0]);
    defer _ = close(fds[1]);
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    var recorder: Recorder = .{};
    const id = try reactor.add(recorder.registration(fds[0], std.posix.POLL.IN, null));
    try std.testing.expectEqual(@as(isize, 1), write(fds[1], "a", 1));
    _ = try reactor.waitIncluding(-1, 0, 0);
    try std.testing.expect(reactor.hasReady());
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    try reactor.remove(id);
    try std.testing.expect(!reactor.hasReady());
    reactor.deinit();
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), read(fds[0], &buf, 1));
    try std.testing.expectEqual(@as(u8, 'a'), buf[0]);
}

test "self update rearms timer and changes next fd interest" {
    const Context = struct {
        reactor: *Reactor,
        id: SourceId = undefined,
        calls: usize = 0,
        fn callback(userdata: *anyopaque, _: Ready) !void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.calls += 1;
            if (self.calls == 1) try self.reactor.update(self.id, std.posix.POLL.OUT, 2 * ns_per_ms);
        }
    };
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var context: Context = .{ .reactor = &reactor };
    context.id = try reactor.add(.{ .fd = 42, .events = std.posix.POLL.IN, .userdata = &context, .callback = Context.callback });
    var poller: FakePoller = .{ .steps = &.{
        .{ .flags = &.{ 0, std.posix.POLL.IN } },
        .{ .elapsed_ns = 2 * ns_per_ms },
    } };
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    _ = try reactor.dispatchReady(8);
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(i16, std.posix.POLL.OUT), reactor.pollfds.items[1].events);
    try std.testing.expectEqual(@as(i32, 2), poller.timeouts[1]);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(usize, 2), context.calls);
}

test "slot reuse does not deliver old readiness to the replacement" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var old: Recorder = .{};
    var replacement: Recorder = .{};
    const old_id = try reactor.add(old.registration(42, std.posix.POLL.IN, null));
    var poller: FakePoller = .{ .steps = &.{
        .{ .flags = &.{ 0, std.posix.POLL.IN } },
        .{ .flags = &.{ 0, std.posix.POLL.OUT } },
    } };
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try reactor.remove(old_id);
    const new_id = try reactor.add(replacement.registration(43, std.posix.POLL.OUT, null));
    try std.testing.expectEqual(old_id.slot, new_id.slot);
    try std.testing.expect(!reactor.hasReady());
    try std.testing.expectEqual(@as(usize, 0), try reactor.dispatchReady(8));
    _ = try reactor.waitWith(&poller, -1, 0, 20);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(8));
    try std.testing.expectEqual(@as(usize, 0), old.calls);
    try std.testing.expectEqual(@as(i16, std.posix.POLL.OUT), replacement.last.revents);
}

test "reentrant wait and dispatch are rejected inside callbacks" {
    const Context = struct {
        reactor: *Reactor,
        fn callback(userdata: *anyopaque, _: Ready) !void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            try std.testing.expectError(error.ReentrantDispatch, self.reactor.dispatchReady(1));
            try std.testing.expectError(error.ReentrantWait, self.reactor.waitIncluding(-1, 0, 0));
        }
    };
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var context: Context = .{ .reactor = &reactor };
    _ = try reactor.add(.{ .deadline_ns = 0, .userdata = &context, .callback = Context.callback });
    var poller: FakePoller = .{ .steps = &.{.{}} };
    _ = try reactor.waitWith(&poller, -1, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(1));
}

test "empty reactor preserves infinite and nonblocking timeout contracts" {
    var reactor = Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var poller: FakePoller = .{ .steps = &.{ .{}, .{} } };
    _ = try reactor.waitWith(&poller, -1, 0, -1);
    _ = try reactor.waitWith(&poller, -1, 0, 0);
    try std.testing.expectEqualSlices(i32, &.{ -1, 0 }, poller.timeouts[0..2]);
    try std.testing.expect(!reactor.hasReady());
}

test "Waker interrupts a sleeping Reactor wait from a concurrent std.Io task" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const raw_fd = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    try std.testing.expect(linux.errno(raw_fd) == .SUCCESS);
    const wake_fd: c_int = @intCast(raw_fd);
    defer _ = std.c.close(wake_fd);

    var reactor = Reactor.init(std.testing.allocator, io);
    defer reactor.deinit();
    reactor.setWakeFd(wake_fd);
    const waker: Waker = .{ .fd = wake_fd };

    const WakerTask = struct {
        fn run(w: Waker, task_io: std.Io) void {
            std.Io.sleep(task_io, .fromMilliseconds(5), .awake) catch {};
            w.wake();
        }
    };
    const start_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    var future = try io.concurrent(WakerTask.run, .{ waker, io });
    defer future.await(io);
    _ = try reactor.waitIncluding(-1, 0, 5000);
    const elapsed_ms = std.Io.Clock.awake.now(io).toMilliseconds() - start_ms;
    try std.testing.expect(reactor.takeWake());
    try std.testing.expect(!reactor.takeWake());
    try std.testing.expect(elapsed_ms < 1000);
}
