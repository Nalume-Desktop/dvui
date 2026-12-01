const std = @import("std");
const wl = @import("wayland").client.wl;
const Reactor = @import("reactor.zig").Reactor;

const ns_per_ms = 1_000_000;
const reactor_callback_budget = 64;

/// Runs on the Wayland/EGL owner thread. Negative timeouts wait indefinitely.
pub fn dispatch(io: std.Io, display: *wl.Display, timeout_ms: i32) !void {
    var poller: NativePoller = .{ .io = io };
    try pump(display, &poller, timeout_ms);
}

/// Foreign callbacks run only after Wayland read preparation has ended.
pub fn dispatchWithReactor(io: std.Io, display: *wl.Display, reactor: *Reactor, timeout_ms: i32) !void {
    var poller: ReactorPoller = .{ .io = io, .reactor = reactor };
    try pumpWithReactor(display, &poller, timeout_ms);
}

const ReactorPoller = struct {
    io: std.Io,
    reactor: *Reactor,

    fn nowNs(self: *ReactorPoller) !u64 {
        var native: NativePoller = .{ .io = self.io };
        return native.nowNs();
    }

    fn wait(self: *ReactorPoller, fd: c_int, events: i16, timeout_ms: i32) anyerror!i16 {
        return self.reactor.waitIncluding(fd, events, timeout_ms);
    }

    pub fn hasReady(self: *ReactorPoller) bool {
        return self.reactor.hasReady();
    }

    fn dispatchReady(self: *ReactorPoller) !void {
        _ = try self.reactor.dispatchReady(reactor_callback_budget);
    }
};

fn pumpWithReactor(display: anytype, poller: anytype, timeout_ms: i32) !void {
    try pump(display, poller, timeout_ms);
    try poller.dispatchReady();
}

fn hasOtherReady(poller: anytype) bool {
    const Poller = @typeInfo(@TypeOf(poller)).pointer.child;
    if (comptime @hasDecl(Poller, "hasReady")) return poller.hasReady();
    return false;
}

const NativePoller = struct {
    io: std.Io,

    fn nowNs(self: *NativePoller) !u64 {
        const ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        return if (ns < 0) 0 else @intCast(ns);
    }

    fn wait(_: *NativePoller, fd: c_int, events: i16, timeout_ms: i32) !i16 {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        // std.posix.poll retries EINTR with its original timeout. The pump owns
        // retries so each wait uses the remaining overall deadline instead.
        switch (std.posix.errno(std.c.poll(&fds, fds.len, timeout_ms))) {
            .SUCCESS => return fds[0].revents,
            .INTR => return error.Interrupted,
            .NOMEM => return error.SystemResources,
            else => return error.PollFailed,
        }
    }
};

fn remaining(poller: anytype, deadline: ?u64) !i32 {
    const end = deadline orelse return -1;
    const now = try poller.nowNs();
    const ns = end -| now;
    const ms = ns / ns_per_ms + @intFromBool(ns % ns_per_ms != 0);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

const FlushResult = enum { done, blocked, timed_out };

fn flushPending(display: anytype, poller: anytype, deadline: ?u64) !FlushResult {
    while (true) {
        switch (display.flush()) {
            .SUCCESS => return .done,
            .AGAIN => return .blocked,
            .INTR => {
                if (hasOtherReady(poller)) return .blocked;
                if (try remaining(poller, deadline) == 0) return .timed_out;
            },
            else => return error.FlushFailed,
        }
    }
}

fn pump(display: anytype, poller: anytype, timeout_ms: i32) !void {
    const deadline: ?u64 = if (timeout_ms < 0) null else (try poller.nowNs()) +| @as(u64, @intCast(timeout_ms)) * ns_per_ms;

    if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
    while (!display.prepareRead()) {
        if (display.getError() != 0) return error.Disconnected;
        if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
        if (hasOtherReady(poller) or try remaining(poller, deadline) == 0) return;
    }

    // Every successful prepare must be consumed, including clock/poll/flush
    // failure paths. readEvents consumes the preparation even when it fails.
    var prepared = true;
    defer if (prepared) display.cancelRead();

    var flushing = try flushPending(display, poller, deadline);
    if (flushing == .timed_out) return;
    while (true) {
        const events: i16 = std.posix.POLL.IN |
            (if (flushing == .blocked) @as(i16, std.posix.POLL.OUT) else @as(i16, 0));
        const timeout = if (hasOtherReady(poller)) @as(i32, 0) else try remaining(poller, deadline);
        const ready = poller.wait(display.getFd(), events, timeout) catch |err| switch (err) {
            error.Interrupted => {
                if (try remaining(poller, deadline) == 0) return;
                continue;
            },
            else => return err,
        };
        if (ready & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL) != 0)
            return error.Disconnected;
        if (ready & std.posix.POLL.IN != 0) {
            prepared = false;
            if (display.readEvents() != .SUCCESS) return error.ReadFailed;
            if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
            // Pending callbacks may have queued new protocol requests.
            _ = try flushPending(display, poller, deadline);
            return;
        }
        if (hasOtherReady(poller)) return;
        if (ready & std.posix.POLL.OUT != 0 and flushing == .blocked) {
            flushing = try flushPending(display, poller, deadline);
            if (flushing == .timed_out) return;
        }
        if (ready == 0 or try remaining(poller, deadline) == 0) return;
    }
}

const FakeDisplay = struct {
    prepares: usize = 0,
    cancels: usize = 0,
    reads: usize = 0,
    dispatches: usize = 0,
    flushes: usize = 0,
    pending_prepares: usize = 0,
    display_error: c_int = 0,
    dispatch_error: std.posix.E = .SUCCESS,
    read_error: std.posix.E = .SUCCESS,
    flush_results: []const std.posix.E = &.{.SUCCESS},

    fn dispatchPending(self: *FakeDisplay) std.posix.E {
        self.dispatches += 1;
        return self.dispatch_error;
    }
    fn prepareRead(self: *FakeDisplay) bool {
        if (self.pending_prepares > 0) {
            self.pending_prepares -= 1;
            return false;
        }
        self.prepares += 1;
        return true;
    }
    fn getError(self: *FakeDisplay) c_int {
        return self.display_error;
    }
    fn getFd(_: *FakeDisplay) c_int {
        return 42;
    }
    fn cancelRead(self: *FakeDisplay) void {
        self.cancels += 1;
    }
    fn readEvents(self: *FakeDisplay) std.posix.E {
        self.reads += 1;
        return self.read_error;
    }
    fn flush(self: *FakeDisplay) std.posix.E {
        const result = self.flush_results[@min(self.flushes, self.flush_results.len - 1)];
        self.flushes += 1;
        return result;
    }
};

const FakePoller = struct {
    const Step = struct {
        flags: i16 = 0,
        elapsed_ms: u64 = 0,
        failure: ?error{ Interrupted, PollFailed } = null,
    };
    steps: []const Step = &.{.{}},
    index: usize = 0,
    now: u64 = 0,
    clock_error: bool = false,
    timeouts: [8]i32 = @splat(0),
    interests: [8]i16 = @splat(0),

    fn nowNs(self: *FakePoller) !u64 {
        if (self.clock_error) return error.ClockFailed;
        return self.now;
    }
    fn wait(self: *FakePoller, _: c_int, events: i16, timeout_ms: i32) !i16 {
        if (self.index >= self.steps.len) return error.UnexpectedWait;
        const step = self.steps[self.index];
        self.timeouts[self.index] = timeout_ms;
        self.interests[self.index] = events;
        self.index += 1;
        self.now += step.elapsed_ms * ns_per_ms;
        if (step.failure) |failure| return failure;
        return step.flags;
    }
};

test "timeout cancels prepared read, including zero and infinite timeouts" {
    for ([_]i32{ 0, 20, -1 }) |timeout| {
        var display: FakeDisplay = .{};
        var poller: FakePoller = .{};
        try pump(&display, &poller, timeout);
        try std.testing.expectEqual(timeout, poller.timeouts[0]);
        try std.testing.expectEqual(@as(usize, 1), display.cancels);
        try std.testing.expectEqual(@as(usize, 0), display.reads);
    }
}

test "readiness consumes read preparation and dispatches pending events" {
    var display: FakeDisplay = .{ .pending_prepares = 2 };
    var poller: FakePoller = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} };
    try pump(&display, &poller, 20);
    try std.testing.expectEqual(@as(usize, 1), display.prepares);
    try std.testing.expectEqual(@as(usize, 1), display.reads);
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
    try std.testing.expectEqual(@as(usize, 4), display.dispatches);
}

test "flush and poll failures cancel preparation" {
    var display: FakeDisplay = .{ .flush_results = &.{.PIPE} };
    var poller: FakePoller = .{};
    try std.testing.expectError(error.FlushFailed, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
    display = .{};
    poller = .{ .steps = &.{.{ .failure = error.PollFailed }} };
    try std.testing.expectError(error.PollFailed, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
}

test "read failure consumes intent without a second cancel" {
    var display: FakeDisplay = .{ .read_error = .IO };
    var poller: FakePoller = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} };
    try std.testing.expectError(error.ReadFailed, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.reads);
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
}

test "flush backpressure retries OUT and preserves deadline" {
    var display: FakeDisplay = .{ .flush_results = &.{ .AGAIN, .AGAIN, .SUCCESS } };
    var poller: FakePoller = .{ .steps = &.{
        .{ .flags = std.posix.POLL.OUT, .elapsed_ms = 3 },
        .{ .flags = std.posix.POLL.OUT, .elapsed_ms = 4 },
        .{ .flags = std.posix.POLL.IN, .elapsed_ms = 1 },
    } };
    try pump(&display, &poller, 20);
    try std.testing.expectEqualSlices(i32, &.{ 20, 17, 13 }, poller.timeouts[0..3]);
    try std.testing.expectEqualSlices(i16, &.{
        std.posix.POLL.IN | std.posix.POLL.OUT,
        std.posix.POLL.IN | std.posix.POLL.OUT,
        std.posix.POLL.IN,
    }, poller.interests[0..3]);
    try std.testing.expectEqual(@as(usize, 1), display.reads);
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
}

test "EINTR retries only remaining timeout and cancels at deadline" {
    var display: FakeDisplay = .{};
    var poller: FakePoller = .{ .steps = &.{
        .{ .failure = error.Interrupted, .elapsed_ms = 7 },
        .{ .failure = error.Interrupted, .elapsed_ms = 13 },
    } };
    try pump(&display, &poller, 20);
    try std.testing.expectEqualSlices(i32, &.{ 20, 13 }, poller.timeouts[0..2]);
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
}

test "disconnect flags cancel rather than spin" {
    for ([_]i16{ std.posix.POLL.HUP, std.posix.POLL.ERR, std.posix.POLL.NVAL }) |flag| {
        var display: FakeDisplay = .{};
        var poller: FakePoller = .{ .steps = &.{.{ .flags = flag }} };
        try std.testing.expectError(error.Disconnected, pump(&display, &poller, 20));
        try std.testing.expectEqual(@as(usize, 1), display.cancels);
        try std.testing.expectEqual(@as(usize, 1), poller.index);
    }
}

test "pending dispatch failure and disconnected prepare propagate" {
    var display: FakeDisplay = .{ .dispatch_error = .IO };
    var poller: FakePoller = .{};
    try std.testing.expectError(error.DispatchFailed, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 0), display.prepares);
    display = .{ .pending_prepares = 1, .display_error = 1 };
    try std.testing.expectError(error.Disconnected, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 0), display.prepares);
}

test "native poll and monotonic clock compile and run" {
    var poller: NativePoller = .{ .io = std.testing.io };
    try std.testing.expect(try poller.nowNs() > 0);
    try std.testing.expectEqual(@as(i16, 0), try poller.wait(-1, std.posix.POLL.IN, 0));
    // Taking an observable function pointer also analyzes the real wrapper path.
    var entry: *const fn (std.Io, *wl.Display, i32) anyerror!void = dispatch;
    std.mem.doNotOptimizeAway(&entry);
    var reactor_entry: *const fn (std.Io, *wl.Display, *Reactor, i32) anyerror!void = dispatchWithReactor;
    std.mem.doNotOptimizeAway(&reactor_entry);
}

test "clock failure after preparation cancels read" {
    const FailingClock = struct {
        calls: usize = 0,
        fn nowNs(self: *@This()) !u64 {
            self.calls += 1;
            if (self.calls > 1) return error.ClockFailed;
            return 0;
        }
        fn wait(_: *@This(), _: c_int, _: i16, _: i32) error{ Interrupted, UnexpectedWait }!i16 {
            return error.UnexpectedWait;
        }
    };
    var display: FakeDisplay = .{};
    var poller: FailingClock = .{};
    try std.testing.expectError(error.ClockFailed, pump(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
}

test "backpressure deadline cancels without restarting a wait" {
    var display: FakeDisplay = .{ .flush_results = &.{.AGAIN} };
    var poller: FakePoller = .{ .steps = &.{.{
        .flags = std.posix.POLL.OUT,
        .elapsed_ms = 20,
    }} };
    try pump(&display, &poller, 20);
    try std.testing.expectEqual(@as(usize, 1), poller.index);
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
}

const FakeReactorPoller = struct {
    display: *FakeDisplay,
    base: FakePoller = .{},
    queued: usize = 0,
    ready_after_wait: usize = 0,
    dispatches: usize = 0,
    callbacks: usize = 0,
    callback_error: bool = false,

    fn nowNs(self: *FakeReactorPoller) !u64 {
        return self.base.nowNs();
    }

    fn wait(self: *FakeReactorPoller, fd: c_int, events: i16, timeout_ms: i32) !i16 {
        const ready = try self.base.wait(fd, events, timeout_ms);
        self.queued += self.ready_after_wait;
        self.ready_after_wait = 0;
        return ready;
    }

    pub fn hasReady(self: *FakeReactorPoller) bool {
        return self.queued != 0;
    }

    fn dispatchReady(self: *FakeReactorPoller) !void {
        try std.testing.expectEqual(self.display.prepares, self.display.reads + self.display.cancels);
        if (self.display.reads != 0) try std.testing.expect(self.display.dispatches >= 2);
        self.dispatches += 1;
        const count = @min(self.queued, reactor_callback_budget);
        self.queued -= count;
        self.callbacks += count;
        if (self.callback_error) return error.CallbackFailed;
    }
};

test "foreign readiness ends write backpressure before retry and callbacks follow cancel" {
    var display: FakeDisplay = .{ .flush_results = &.{.AGAIN} };
    var poller: FakeReactorPoller = .{
        .display = &display,
        .ready_after_wait = 1,
        .base = .{ .steps = &.{.{ .flags = std.posix.POLL.OUT }} },
    };
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqual(@as(usize, 1), display.flushes);
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
    try std.testing.expectEqual(@as(usize, 1), poller.base.index);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
}

test "timer-only wake cancels preparation before foreign callbacks" {
    var display: FakeDisplay = .{};
    var poller: FakeReactorPoller = .{ .display = &display, .ready_after_wait = 1 };
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqual(@as(i32, -1), poller.base.timeouts[0]);
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
    try std.testing.expectEqual(@as(usize, 0), display.reads);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
}

test "queued callback remainder progresses next iteration without Wayland input" {
    var display: FakeDisplay = .{};
    var poller: FakeReactorPoller = .{
        .display = &display,
        .queued = reactor_callback_budget + 1,
        .base = .{ .steps = &.{ .{}, .{} } },
    };
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqual(@as(usize, 1), poller.queued);
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqualSlices(i32, &.{ 0, 0 }, poller.base.timeouts[0..2]);
    try std.testing.expectEqual(@as(usize, 0), display.reads);
    try std.testing.expectEqual(@as(usize, 2), display.cancels);
    try std.testing.expectEqual(@as(usize, reactor_callback_budget + 1), poller.callbacks);
}

test "read is consumed before callbacks and foreign readiness ends post-read flush interruption" {
    var display: FakeDisplay = .{ .flush_results = &.{ .SUCCESS, .INTR } };
    var poller: FakeReactorPoller = .{
        .display = &display,
        .ready_after_wait = 1,
        .base = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} },
    };
    try pumpWithReactor(&display, &poller, 20);
    try std.testing.expectEqual(@as(usize, 1), display.reads);
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
    try std.testing.expectEqual(@as(usize, 2), display.flushes);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
}

test "already queued readiness breaks initial flush interruption and pending prepare retry" {
    var display: FakeDisplay = .{ .flush_results = &.{.INTR} };
    var poller: FakeReactorPoller = .{ .display = &display, .queued = 1 };
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqual(@as(usize, 1), display.flushes);
    try std.testing.expectEqual(@as(i32, 0), poller.base.timeouts[0]);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
    display = .{ .pending_prepares = 2 };
    poller = .{ .display = &display, .queued = 1 };
    try pumpWithReactor(&display, &poller, -1);
    try std.testing.expectEqual(@as(usize, 0), display.prepares);
    try std.testing.expectEqual(@as(usize, 0), poller.base.index);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
}

test "fatal Wayland poll events bypass foreign callback dispatch" {
    for ([_]i16{ std.posix.POLL.ERR, std.posix.POLL.HUP, std.posix.POLL.NVAL }) |flags| {
        var display: FakeDisplay = .{};
        var poller: FakeReactorPoller = .{
            .display = &display,
            .ready_after_wait = 1,
            .base = .{ .steps = &.{.{ .flags = flags | std.posix.POLL.IN }} },
        };
        try std.testing.expectError(error.Disconnected, pumpWithReactor(&display, &poller, 20));
        try std.testing.expectEqual(@as(usize, 1), display.cancels);
        try std.testing.expectEqual(@as(usize, 0), display.reads);
        try std.testing.expectEqual(@as(usize, 0), poller.dispatches);
    }
}

test "fatal read and flush failures preserve preparation semantics without foreign callbacks" {
    var display: FakeDisplay = .{ .read_error = .IO };
    var poller: FakeReactorPoller = .{
        .display = &display,
        .ready_after_wait = 1,
        .base = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} },
    };
    try std.testing.expectError(error.ReadFailed, pumpWithReactor(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
    try std.testing.expectEqual(@as(usize, 0), poller.dispatches);
    display = .{ .flush_results = &.{ .SUCCESS, .PIPE } };
    poller = .{
        .display = &display,
        .ready_after_wait = 1,
        .base = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} },
    };
    try std.testing.expectError(error.FlushFailed, pumpWithReactor(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 0), display.cancels);
    try std.testing.expectEqual(@as(usize, 0), poller.dispatches);
    display = .{ .flush_results = &.{.PIPE} };
    poller = .{ .display = &display, .queued = 1 };
    try std.testing.expectError(error.FlushFailed, pumpWithReactor(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
    try std.testing.expectEqual(@as(usize, 0), poller.dispatches);
    display = .{ .dispatch_error = .IO };
    poller = .{ .display = &display, .queued = 1 };
    try std.testing.expectError(error.DispatchFailed, pumpWithReactor(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 0), display.prepares);
    try std.testing.expectEqual(@as(usize, 0), poller.dispatches);
}

test "foreign callback errors propagate after read cancellation" {
    var display: FakeDisplay = .{};
    var poller: FakeReactorPoller = .{ .display = &display, .ready_after_wait = 1, .callback_error = true };
    try std.testing.expectError(error.CallbackFailed, pumpWithReactor(&display, &poller, 20));
    try std.testing.expectEqual(@as(usize, 1), display.cancels);
    try std.testing.expectEqual(@as(usize, 1), poller.callbacks);
}

const HeartbeatDisplay = struct {
    base: FakeDisplay = .{},
    pending_ping: ?u32 = 41,
    queued_pong: ?u32 = null,
    sent_pong: ?u32 = null,

    fn dispatchPending(self: *HeartbeatDisplay) std.posix.E {
        if (self.pending_ping) |serial| {
            self.queued_pong = serial;
            self.pending_ping = null;
        }
        return self.base.dispatchPending();
    }
    fn prepareRead(self: *HeartbeatDisplay) bool {
        return self.base.prepareRead();
    }
    fn getError(self: *HeartbeatDisplay) c_int {
        return self.base.getError();
    }
    fn getFd(_: *HeartbeatDisplay) c_int {
        return 42;
    }
    fn cancelRead(self: *HeartbeatDisplay) void {
        self.base.cancelRead();
    }
    fn readEvents(self: *HeartbeatDisplay) std.posix.E {
        self.pending_ping = 42;
        return self.base.readEvents();
    }
    fn flush(self: *HeartbeatDisplay) std.posix.E {
        const result = self.base.flush();
        if (result == .SUCCESS) {
            if (self.queued_pong) |serial| self.sent_pong = serial;
            self.queued_pong = null;
        }
        return result;
    }
};

test "idle default queue flushes queued and newly read pongs while a hidden frame remains pending" {
    const Frame = @import("frame.zig").State(opaque {});
    // A compositor may withhold this callback indefinitely. It must not be
    // a prerequisite for preparing, reading, dispatching, or flushing pings.
    const hidden: Frame = .{ .callback = @ptrFromInt(0x1000) };
    var display: HeartbeatDisplay = .{};
    var poller: FakePoller = .{};
    try pump(&display, &poller, 250);
    try std.testing.expectEqual(@as(?u32, 41), display.sent_pong);
    try std.testing.expect(!hidden.ready());
    try std.testing.expectEqual(@as(i32, 250), poller.timeouts[0]);
    try std.testing.expectEqual(@as(usize, 1), display.base.cancels);

    poller = .{ .steps = &.{.{ .flags = std.posix.POLL.IN }} };
    try pump(&display, &poller, 250);
    try std.testing.expectEqual(@as(?u32, 42), display.sent_pong);
    try std.testing.expect(!hidden.ready());
    try std.testing.expectEqual(@as(usize, 1), display.base.reads);
    try std.testing.expectEqual(@as(usize, 1), display.base.cancels);
}
