//! Protocol-independent wheel frame and keyboard repeat state.
const std = @import("std");

pub const Axis = enum { vertical, horizontal };
pub const Wheel = struct {
    const Pending = struct {
        continuous: f64 = 0,
        value120: ?i64 = null,
        discrete: ?i64 = null,
    };
    pub const Motion = struct { ticks: f32, continuous: ?f32 = null };
    pending: [2]Pending = .{ .{}, .{} },

    pub fn axis(self: *Wheel, dir: Axis, value: f64) void {
        self.pending[@backingInt(dir)].continuous += value;
    }
    pub fn value120(self: *Wheel, dir: Axis, value: i32) void {
        const pending = &self.pending[@backingInt(dir)];
        pending.value120 = (pending.value120 orelse 0) + value;
    }
    pub fn discrete(self: *Wheel, dir: Axis, value: i32) void {
        const pending = &self.pending[@backingInt(dir)];
        pending.discrete = (pending.discrete orelse 0) + value;
    }
    pub fn reset(self: *Wheel) void {
        self.* = .{};
    }
    // Representations describe the same movement, regardless of callback order.
    pub fn frame(self: *Wheel) [2]?Motion {
        var result: [2]?Motion = .{ null, null };
        for (self.pending, 0..) |pending, i| {
            const ticks: f64 = if (pending.value120) |value|
                -@as(f64, @floatFromInt(value)) / 120.0
            else if (pending.discrete) |value|
                -@as(f64, @floatFromInt(value))
            else
                -pending.continuous / 10.0;
            if (ticks != 0) result[i] = .{
                .ticks = @floatCast(ticks),
                .continuous = if (pending.value120 == null and pending.discrete == null) @floatCast(pending.continuous) else null,
            };
        }
        self.reset();
        return result;
    }
};

pub const Repeat = struct {
    rate: u32 = 0,
    delay_ns: u64 = 0,
    key: ?u32 = null,
    first_ns: u64 = 0,
    next_ns: ?u64 = null,

    pub fn configure(self: *Repeat, rate: i32, delay_ms: i32) void {
        self.cancel();
        self.rate = if (rate > 0 and delay_ms >= 0) @intCast(rate) else 0;
        self.delay_ns = @as(u64, @intCast(@max(0, delay_ms))) * std.time.ns_per_ms;
    }
    pub fn press(self: *Repeat, key: u32, repeatable: bool, now_ns: u64) void {
        if (!repeatable) return; // A modifier does not replace a held repeat key.
        self.cancel();
        if (self.rate == 0) return;
        self.key = key;
        self.first_ns = now_ns +| self.delay_ns;
        self.next_ns = self.first_ns;
    }
    pub fn release(self: *Repeat, key: u32) void {
        if (self.key == key) self.cancel();
    }
    pub fn cancel(self: *Repeat) void {
        self.key = null;
        self.next_ns = null;
    }
    // Emit at most once after a delayed dispatch. Preserve compositor cadence
    // relative to the first deadline instead of accumulating dispatch latency.
    pub fn takeDue(self: *Repeat, now_ns: u64) ?u32 {
        const due = self.next_ns orelse return null;
        if (now_ns < due) return null;
        const key = self.key orelse return null;
        const elapsed: u128 = now_ns - self.first_ns;
        const tick = ((elapsed + 1) * self.rate + std.time.ns_per_s - 1) / std.time.ns_per_s;
        const next = @as(u128, self.first_ns) + tick * std.time.ns_per_s / self.rate;
        self.next_ns = @intCast(@min(next, std.math.maxInt(u64)));
        return key;
    }
};

test "wheel frame chooses high resolution once in either callback order" {
    for ([_]bool{ false, true }) |axis_first| {
        var wheel: Wheel = .{};
        if (axis_first) wheel.axis(.vertical, 10);
        wheel.value120(.vertical, 120);
        wheel.discrete(.vertical, 1);
        if (!axis_first) wheel.axis(.vertical, 10);
        const motions = wheel.frame();
        try std.testing.expectEqual(@as(f32, -1), motions[0].?.ticks);
        try std.testing.expectEqual(null, motions[0].?.continuous);
        try std.testing.expectEqual(null, motions[1]);
        try std.testing.expectEqual([2]?Wheel.Motion{ null, null }, wheel.frame());
    }
}

test "wheel preserves high resolution fractions and aggregates independent axes" {
    var wheel: Wheel = .{};
    wheel.value120(.vertical, 15);
    wheel.value120(.vertical, 15);
    wheel.axis(.vertical, 2.5);
    wheel.axis(.horizontal, -1.25);
    wheel.axis(.horizontal, -1.25);
    const motions = wheel.frame();
    try std.testing.expectEqual(@as(f32, -0.25), motions[0].?.ticks);
    try std.testing.expectEqual(@as(f32, 0.25), motions[1].?.ticks);
    try std.testing.expectEqual(@as(f32, -2.5), motions[1].?.continuous.?);
}

test "wheel discrete wins over paired axis and reset discards unfinished frame" {
    var wheel: Wheel = .{};
    wheel.axis(.vertical, -20);
    wheel.discrete(.vertical, -2);
    try std.testing.expectEqual(@as(f32, 2), wheel.frame()[0].?.ticks);
    wheel.axis(.vertical, 10);
    wheel.reset();
    try std.testing.expectEqual(null, wheel.frame()[0]);
    // Before pointer v5 each axis callback is its own immediate frame.
    wheel.axis(.vertical, 5);
    try std.testing.expectEqual(@as(f32, -0.5), wheel.frame()[0].?.ticks);
    wheel.axis(.vertical, 10);
    try std.testing.expectEqual(@as(f32, -1), wheel.frame()[0].?.ticks);
}

test "repeat uses compositor delay and rate without cadence drift or catchup flood" {
    var repeat: Repeat = .{};
    repeat.configure(30, 400);
    repeat.press(30, true, 100);
    const first = 400 * std.time.ns_per_ms + 100;
    try std.testing.expectEqual(null, repeat.takeDue(first - 1));
    try std.testing.expectEqual(@as(u32, 30), repeat.takeDue(first).?);
    try std.testing.expectEqual(first + 33_333_333, repeat.next_ns.?);
    try std.testing.expectEqual(@as(u32, 30), repeat.takeDue(first + 33_333_333).?);
    try std.testing.expectEqual(null, repeat.takeDue(first + 33_333_333));
    try std.testing.expectEqual(first + 66_666_666, repeat.next_ns.?);
    try std.testing.expectEqual(@as(u32, 30), repeat.takeDue(first + 500_000_000).?);
    try std.testing.expectEqual(first + 533_333_333, repeat.next_ns.?);
    try std.testing.expectEqual(null, repeat.takeDue(first + 500_000_000));
}

test "repeat rate zero repeatability release focus and replacement reset" {
    var repeat: Repeat = .{};
    repeat.configure(0, 400);
    repeat.press(30, true, 0);
    try std.testing.expectEqual(null, repeat.next_ns);
    repeat.configure(25, 600);
    repeat.press(42, false, 0);
    try std.testing.expectEqual(null, repeat.next_ns);
    repeat.press(30, true, 0);
    repeat.press(42, false, 1);
    repeat.release(42);
    try std.testing.expectEqual(@as(u32, 30), repeat.key.?);
    repeat.release(30);
    try std.testing.expectEqual(null, repeat.takeDue(std.time.ns_per_s));
    repeat.press(30, true, 0);
    repeat.cancel(); // Focus/capability/keymap loss all use this cancellation.
    try std.testing.expectEqual(null, repeat.takeDue(std.time.ns_per_s));
    repeat.press(30, true, 0);
    repeat.press(31, true, 100);
    try std.testing.expectEqual(@as(u32, 31), repeat.key.?);
    repeat.configure(0, 0);
    try std.testing.expectEqual(null, repeat.next_ns);
    repeat.configure(-1, 100);
    repeat.press(30, true, 0);
    try std.testing.expectEqual(null, repeat.next_ns);
}
