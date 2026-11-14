const std = @import("std");
const Cursor = @import("dvui").enums.Cursor;
const Shape = @import("wayland").client.wp.CursorShapeDeviceV1.Shape;
const State = @This();

requested: Cursor = .arrow,
enter_serial: ?u32 = null,
applied: ?Cursor = null,

pub fn enter(self: *State, serial: u32) void {
    self.enter_serial = serial;
    self.applied = null;
}

pub fn leave(self: *State) void {
    self.enter_serial = null;
    self.applied = null;
}

/// Only the pointer-enter serial authorizes cursor changes, never key/button serials.
/// Generic proxies allow testing the actual request sequence without a compositor.
pub fn apply(self: *State, maybe_pointer: anytype, maybe_device: anytype) void {
    const serial = self.enter_serial orelse return;
    const pointer = maybe_pointer orelse return;
    // Without shape support we cannot restore an image after hiding it. Leave the
    // compositor's existing cursor alone until a themed surface fallback exists.
    const device = maybe_device orelse return;
    if (self.applied == self.requested) return;
    if (shape(self.requested)) |value| {
        device.setShape(serial, value);
    } else {
        pointer.setCursor(serial, null, 0, 0);
    }
    self.applied = self.requested;
}

fn shape(cursor: Cursor) ?Shape {
    return switch (cursor) {
        .arrow => .default,
        .ibeam => .text,
        .wait => .wait,
        .wait_arrow => .progress,
        .crosshair => .crosshair,
        .arrow_nw_se => .nwse_resize,
        .arrow_ne_sw => .nesw_resize,
        .arrow_w_e => .ew_resize,
        .arrow_n_s => .ns_resize,
        .arrow_all => .move,
        .bad => .not_allowed,
        .hand => .pointer,
        .hidden => null,
    };
}

const Recorder = struct {
    count: usize = 0,
    serial: u32 = 0,
    value: ?Shape = null,

    pub fn setShape(self: *Recorder, serial: u32, value: Shape) void {
        self.count += 1;
        self.serial = serial;
        self.value = value;
    }

    pub fn setCursor(self: *Recorder, serial: u32, surface: ?*anyopaque, x: i32, y: i32) void {
        std.debug.assert(surface == null and x == 0 and y == 0);
        self.count += 1;
        self.serial = serial;
        self.value = null;
    }
};

test "cursor focus gates requests and reentry reapplies identical shapes with new serial" {
    var state: State = .{ .requested = .ibeam };
    var recorder: Recorder = .{};
    const proxy: ?*Recorder = &recorder;
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    state.enter(0); // Zero is a valid wrapped serial, not a no-focus sentinel.
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(?Shape, .text), recorder.value);
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    state.leave();
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    state.enter(42);
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
    try std.testing.expectEqual(@as(u32, 42), recorder.serial);
}

test "cursor hides via core request and restores via shape request" {
    var state: State = .{};
    var recorder: Recorder = .{};
    const proxy: ?*Recorder = &recorder;
    state.enter(7);
    state.requested = .hidden;
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(?Shape, null), recorder.value);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    state.requested = .arrow;
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(?Shape, .default), recorder.value);
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
}

test "cursor absent pointer or shape protocol does not send or cache requests" {
    var state: State = .{ .requested = .hidden };
    var recorder: Recorder = .{};
    const proxy: ?*Recorder = &recorder;
    const missing: ?*Recorder = null;
    state.enter(8);
    state.apply(proxy, missing);
    state.apply(missing, proxy);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(?Cursor, null), state.applied);
    state.requested = .arrow_w_e;
    state.apply(proxy, proxy);
    try std.testing.expectEqual(@as(?Shape, .ew_resize), recorder.value);
}
