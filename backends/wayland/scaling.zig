const std = @import("std");
const dvui = @import("dvui");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const Registry = @import("registry.zig");
const Backend = @import("../wayland.zig");
const State = @This();

size_natural: dvui.Size.Natural = .{ .w = 640, .h = 480 },
size_physical: dvui.Size.Physical = .{ .w = 640, .h = 480 },
scale: f32 = 1,
using_fractional_scale: bool = false,
fractional_scale: ?*wp.FractionalScaleV1 = null,
viewport: ?*wp.Viewport = null,
entered_outputs: std.ArrayList(*Registry.OutputInfo) = .empty,

pub fn init(width: u32, height: u32) State {
    const size: dvui.Size.Natural = .{ .w = @floatFromInt(@max(width, 1)), .h = @floatFromInt(@max(height, 1)) };
    return .{ .size_natural = size, .size_physical = .{ .w = size.w, .h = size.h } };
}

/// Seed an unmapped popup before attach/EGL allocation. Surface events remain authoritative.
pub fn inheritParent(self: *State, parent: *const State) void {
    self.scale = parent.scale;
    self.using_fractional_scale = parent.using_fractional_scale;
    self.size_physical = .{
        .w = @floatFromInt(physicalDimension(self.size_natural.w, self.scale)),
        .h = @floatFromInt(physicalDimension(self.size_natural.h, self.scale)),
    };
}

pub fn attach(self: *State, backend: *Backend) !void {
    const globals = backend.toplevel.globals;
    globals.userdata = backend;
    globals.on_output_change = outputChanged;
    // Fractional scaling needs a viewport; otherwise use integer buffer scale.
    if (globals.viewporter) |viewporter| {
        if (globals.fractional_scale_manager) |manager| {
            self.viewport = try viewporter.getViewport(backend.toplevel.wl_surface);
            self.fractional_scale = try manager.getFractionalScale(backend.toplevel.wl_surface);
            self.fractional_scale.?.setListener(*Backend, fractionalListener, backend);
        }
    }
    const fractional = self.viewport != null and self.using_fractional_scale;
    self.apply(backend, if (fractional) self.scale else @ceil(self.scale), fractional);
}

pub fn deinit(self: *State, backend: *Backend) void {
    backend.toplevel.globals.on_output_change = null;
    backend.toplevel.globals.userdata = null;
    if (self.fractional_scale) |proxy| proxy.destroy();
    if (self.viewport) |proxy| proxy.destroy();
    self.fractional_scale = null;
    self.viewport = null;
    self.entered_outputs.deinit(backend.gpa);
    self.entered_outputs = .empty;
}

pub fn setSize(self: *State, backend: *Backend, width: i32, height: i32) void {
    // Zero in configure means the client chooses that dimension.
    if (width > 0) self.size_natural.w = @floatFromInt(width);
    if (height > 0) self.size_natural.h = @floatFromInt(height);
    self.apply(backend, self.scale, self.using_fractional_scale);
}

pub fn enter(self: *State, backend: *Backend, output: *wl.Output) void {
    for (backend.toplevel.globals.outputs.items) |info| {
        if (info.available and info.output == output) {
            self.rememberOutput(backend.gpa, info) catch {
                backend.oom = true;
                return;
            };
            self.applyIntegerScale(backend);
            return;
        }
    }
}

pub fn leave(self: *State, backend: *Backend, output: *wl.Output) void {
    for (self.entered_outputs.items) |info| {
        if (info.output == output) {
            self.forgetOutput(info);
            self.applyIntegerScale(backend);
            return;
        }
    }
}

fn rememberOutput(self: *State, gpa: std.mem.Allocator, info: *Registry.OutputInfo) !void {
    if (std.mem.indexOfScalar(*Registry.OutputInfo, self.entered_outputs.items, info) == null) {
        try self.entered_outputs.append(gpa, info);
    }
}

fn forgetOutput(self: *State, info: *Registry.OutputInfo) void {
    if (std.mem.indexOfScalar(*Registry.OutputInfo, self.entered_outputs.items, info)) |index| {
        _ = self.entered_outputs.swapRemove(index);
    }
}

fn integerScale(self: *const State) i32 {
    var factor: i32 = 1;
    for (self.entered_outputs.items) |info| {
        if (info.available) factor = @max(factor, info.scale);
    }
    return factor;
}

fn applyIntegerScale(self: *State, backend: *Backend) void {
    if (!self.using_fractional_scale) self.apply(backend, @floatFromInt(self.integerScale()), false);
}

fn outputChanged(userdata: *anyopaque, info: *Registry.OutputInfo) void {
    const backend: *Backend = @ptrCast(@alignCast(userdata));
    const self = &backend.scaling;
    if (std.mem.indexOfScalar(*Registry.OutputInfo, self.entered_outputs.items, info) == null) return;
    if (!info.available) self.forgetOutput(info);
    self.applyIntegerScale(backend);
}

fn fractionalListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, backend: *Backend) void {
    switch (event) {
        .preferred_scale => |preferred| {
            if (preferred.scale > 0) backend.scaling.apply(backend, @as(f32, @floatFromInt(preferred.scale)) / 120.0, true);
        },
    }
}

fn apply(self: *State, backend: *Backend, factor: f32, fractional: bool) void {
    self.scale = factor;
    self.using_fractional_scale = fractional;
    const width = physicalDimension(self.size_natural.w, factor);
    const height = physicalDimension(self.size_natural.h, factor);
    self.size_physical = .{ .w = @floatFromInt(width), .h = @floatFromInt(height) };
    backend.resize_w = width;
    backend.resize_h = height;
    backend.resize_pending = true;
    backend.commit_pending = true;
    if (self.viewport) |viewport| {
        backend.toplevel.wl_surface.setBufferScale(1);
        viewport.setDestination(@intFromFloat(self.size_natural.w), @intFromFloat(self.size_natural.h));
    } else {
        backend.toplevel.wl_surface.setBufferScale(@max(@as(i32, @intFromFloat(factor)), 1));
    }
}

pub fn toPhysicalPoint(self: *const State, x_fixed: wl.Fixed, y_fixed: wl.Fixed) dvui.Point.Physical {
    const x: f32 = @floatCast(wl.Fixed.toDouble(x_fixed));
    const y: f32 = @floatCast(wl.Fixed.toDouble(y_fixed));
    const sx = if (self.size_natural.w > 0) self.size_physical.w / self.size_natural.w else self.scale;
    const sy = if (self.size_natural.h > 0) self.size_physical.h / self.size_natural.h else self.scale;
    return .{ .x = x * sx, .y = y * sy };
}

fn physicalDimension(logical: f32, factor: f32) i32 {
    return @intFromFloat(@min(@max(@round(@as(f64, logical) * factor), 1), std.math.maxInt(i32)));
}

test "fractional buffers round to nearest integer and remain nonzero" {
    try std.testing.expectEqual(@as(i32, 126), physicalDimension(101, 1.25));
    try std.testing.expectEqual(@as(i32, 152), physicalDimension(101, 1.5));
    try std.testing.expectEqual(@as(i32, 1), physicalDimension(0, 1));
    try std.testing.expectEqual(std.math.maxInt(i32), physicalDimension(1e20, 2));
}

test "overlapping outputs select the maximum available integer scale" {
    var high: Registry.OutputInfo = .{ .registry = undefined, .name = 1, .output = undefined, .scale = 2 };
    var low: Registry.OutputInfo = .{ .registry = undefined, .name = 2, .output = undefined, .scale = 1 };
    var state: State = .{};
    defer state.entered_outputs.deinit(std.testing.allocator);
    try state.rememberOutput(std.testing.allocator, &high);
    try state.rememberOutput(std.testing.allocator, &low);
    try state.rememberOutput(std.testing.allocator, &high);
    try std.testing.expectEqual(@as(usize, 2), state.entered_outputs.items.len);
    try std.testing.expectEqual(@as(i32, 2), state.integerScale());
    high.scale = 3;
    try std.testing.expectEqual(@as(i32, 3), state.integerScale());
}

test "leaving the latest output retains the other entered output scale" {
    var first: Registry.OutputInfo = .{ .registry = undefined, .name = 1, .output = undefined, .scale = 2 };
    var latest: Registry.OutputInfo = .{ .registry = undefined, .name = 2, .output = undefined, .scale = 2 };
    var state: State = .{};
    defer state.entered_outputs.deinit(std.testing.allocator);
    try state.rememberOutput(std.testing.allocator, &first);
    try state.rememberOutput(std.testing.allocator, &latest);
    state.forgetOutput(&latest);
    try std.testing.expectEqual(@as(i32, 2), state.integerScale());
    state.forgetOutput(&first);
    try std.testing.expectEqual(@as(i32, 1), state.integerScale());
}

test "removed globals do not contribute integer scale" {
    var removed: Registry.OutputInfo = .{ .registry = undefined, .name = 1, .output = undefined, .scale = 3 };
    var remaining: Registry.OutputInfo = .{ .registry = undefined, .name = 2, .output = undefined, .scale = 2 };
    var state: State = .{};
    defer state.entered_outputs.deinit(std.testing.allocator);
    try state.rememberOutput(std.testing.allocator, &removed);
    try state.rememberOutput(std.testing.allocator, &remaining);
    removed.available = false;
    try std.testing.expectEqual(@as(i32, 2), state.integerScale());
    state.forgetOutput(&removed);
    try std.testing.expectEqual(@as(i32, 2), state.integerScale());
}

test "unmapped popup inherits scale without sharing parent output or protocol ownership" {
    for ([_]f32{ 1, 1.25, 1.5, 1.75, 2 }) |factor| {
        var parent = State.init(1440, 36);
        parent.scale = factor;
        parent.using_fractional_scale = factor != @floor(factor);
        var popup = State.init(321, 253);
        popup.inheritParent(&parent);
        try std.testing.expectEqual(factor, popup.scale);
        try std.testing.expectEqual(parent.using_fractional_scale, popup.using_fractional_scale);
        try std.testing.expectEqual(@as(f32, @floatFromInt(physicalDimension(321, factor))), popup.size_physical.w);
        try std.testing.expectEqual(@as(f32, @floatFromInt(physicalDimension(253, factor))), popup.size_physical.h);
        try std.testing.expectEqual(@as(f32, 321), popup.size_natural.w);
        try std.testing.expectEqual(@as(f32, 253), popup.size_natural.h);
        try std.testing.expect(popup.viewport == null and popup.fractional_scale == null);
        try std.testing.expectEqual(@as(usize, 0), popup.entered_outputs.items.len);
    }
}
