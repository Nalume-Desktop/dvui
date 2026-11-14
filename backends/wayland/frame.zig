const std = @import("std");

/// One outstanding default-queue frame callback per surface. No wait occurs here:
/// an obscured surface may retain its callback while the display handles pings.
pub fn State(comptime Callback: type) type {
    return struct {
        const Self = @This();
        callback: ?*Callback = null,

        pub fn ready(self: *const Self) bool {
            return self.callback == null;
        }

        pub fn request(self: *Self, surface: anytype, listener: anytype, context: anytype) !void {
            if (!self.ready()) return error.FramePending;
            const callback = try surface.frame();
            self.callback = callback;
            callback.setListener(@TypeOf(context), listener, context);
        }

        pub fn done(self: *Self, callback: *Callback) void {
            std.debug.assert(self.callback == callback);
            self.cancel();
        }

        pub fn cancel(self: *Self) void {
            if (self.callback) |callback| callback.destroy();
            self.callback = null;
        }
    };
}

/// Callback completion permits a draw; it does not request one. Keep the
/// existing idle cadence while allowing input and DVUI deadlines to draw sooner.
pub const Schedule = struct {
    idle_deadline_ns: i128 = 0,
    /// Widget-free surfaces can wait for explicit deadlines or dirty events.
    idle_redraw: bool = true,

    pub fn submitted(self: *Schedule, now_ns: i128) void {
        self.idle_deadline_ns = now_ns +| 250 * std.time.ns_per_ms;
    }

    pub fn timeoutMs(self: *const Schedule, frame_ready: bool, deadline_ns: ?i128, now_ns: i128, dirty: bool) i32 {
        if (!frame_ready) return 250;
        if (dirty) return 0;
        const due = if (self.idle_redraw)
            @min(deadline_ns orelse self.idle_deadline_ns, self.idle_deadline_ns)
        else
            deadline_ns orelse return 250;
        const remaining = due -| now_ns;
        if (remaining <= 0) return 0;
        const ms = @divTrunc(remaining, std.time.ns_per_ms) + @intFromBool(@mod(remaining, std.time.ns_per_ms) != 0);
        return @intCast(@min(ms, 250));
    }
};

test "frame completion alone does not redraw idle views but input and animation deadlines do" {
    var schedule: Schedule = .{};
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, null, 0, false));
    schedule.submitted(0);
    // A normal frame callback at 16ms permits rendering without starting an
    // otherwise idle frame->done->frame feedback loop.
    try std.testing.expectEqual(@as(i32, 234), schedule.timeoutMs(true, null, 16 * std.time.ns_per_ms, false));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, null, 16 * std.time.ns_per_ms, true));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, 0, 16 * std.time.ns_per_ms, false));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, null, 250 * std.time.ns_per_ms, false));
    // Hidden surfaces never spin even if input or an animation is overdue.
    try std.testing.expectEqual(@as(i32, 250), schedule.timeoutMs(false, 0, std.time.ns_per_s, true));
    try std.testing.expectEqual(@as(i32, 1), schedule.timeoutMs(true, 1, 0, false));
}

test "static surfaces ignore idle cadence while honoring dirty events and explicit frames" {
    var schedule: Schedule = .{ .idle_redraw = false };
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, 0, 0, false));
    schedule.submitted(0);
    const now = 10 * std.time.ns_per_s;
    try std.testing.expectEqual(@as(i32, 250), schedule.timeoutMs(true, null, now, false));
    try std.testing.expectEqual(@as(i32, 25), schedule.timeoutMs(true, now + 25 * std.time.ns_per_ms, now, false));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, 0, now, false));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs(true, null, now, true));
    try std.testing.expectEqual(@as(i32, 250), schedule.timeoutMs(false, 0, now, true));
}

const FakeCallback = struct {
    const Event = union(enum) { done: u32 };
    listener: ?*const fn (*FakeCallback, Event, *FakeOwner) void = null,
    owner: ?*FakeOwner = null,
    destroys: usize = 0,

    fn setListener(self: *FakeCallback, comptime T: type, listener: *const fn (*FakeCallback, Event, T) void, context: T) void {
        self.listener = listener;
        self.owner = context;
    }
    fn destroy(self: *FakeCallback) void {
        self.destroys += 1;
        self.listener = null;
        self.owner = null;
    }
    fn fire(self: *FakeCallback) void {
        self.listener.?(self, .{ .done = 0 }, self.owner.?);
    }
};
const FakeSurface = struct {
    callback: FakeCallback = .{},
    requests: usize = 0,
    fail: bool = false,
    fn frame(self: *FakeSurface) !*FakeCallback {
        if (self.fail) return error.OutOfMemory;
        self.requests += 1;
        return &self.callback;
    }
};
const FakeOwner = struct {
    state: State(FakeCallback) = .{},
    fn listener(callback: *FakeCallback, _: FakeCallback.Event, self: *FakeOwner) void {
        self.state.done(callback);
    }
};

test "withheld hidden frame pauses only its surface until default queue completion" {
    var hidden: FakeOwner = .{};
    var visible: FakeOwner = .{};
    var hidden_surface: FakeSurface = .{};
    var visible_surface: FakeSurface = .{};
    try hidden.state.request(&hidden_surface, FakeOwner.listener, &hidden);
    try visible.state.request(&visible_surface, FakeOwner.listener, &visible);
    for (0..4) |_| {
        visible_surface.callback.fire();
        try std.testing.expect(visible.state.ready());
        try std.testing.expect(!hidden.state.ready());
        try std.testing.expectError(error.FramePending, hidden.state.request(&hidden_surface, FakeOwner.listener, &hidden));
        try visible.state.request(&visible_surface, FakeOwner.listener, &visible);
    }
    try std.testing.expectEqual(@as(usize, 1), hidden_surface.requests);
    hidden_surface.callback.fire();
    try std.testing.expect(hidden.state.ready());
    hidden.state.cancel();
    visible.state.cancel();
    try std.testing.expectEqual(@as(usize, 1), hidden_surface.callback.destroys);
    try std.testing.expectEqual(@as(usize, 5), visible_surface.callback.destroys);
}

test "retiring or failing a swap cancels listener ownership without affecting survivors" {
    var retired: FakeOwner = .{};
    var survivor: FakeOwner = .{};
    var retired_surface: FakeSurface = .{};
    var survivor_surface: FakeSurface = .{};
    try retired.state.request(&retired_surface, FakeOwner.listener, &retired);
    try survivor.state.request(&survivor_surface, FakeOwner.listener, &survivor);
    retired.state.cancel();
    retired.state.cancel();
    try std.testing.expect(retired_surface.callback.owner == null);
    try std.testing.expectEqual(@as(usize, 1), retired_surface.callback.destroys);
    try std.testing.expect(!survivor.state.ready());
    survivor_surface.callback.fire();
    try std.testing.expect(survivor.state.ready());
    retired_surface.fail = true;
    try std.testing.expectError(error.OutOfMemory, retired.state.request(&retired_surface, FakeOwner.listener, &retired));
    try std.testing.expect(retired.state.ready());
}
