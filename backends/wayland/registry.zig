const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;
const zwp = wayland.client.zwp;
const Registry = @This();

pub const OutputInfo = struct {
    registry: *Registry,
    name: u32,
    output: *wl.Output,
    scale: i32 = 1,
    available: bool = true,
};

// Add protocol factories here; their per-surface state belongs in a protocol module.
const bindings = .{
    .{ "compositor", wl.Compositor, 3 },
    .{ "seat", wl.Seat, 3 },
    .{ "wm_base", xdg.WmBase, 1 },
    .{ "layer_shell", zwlr.LayerShellV1, 4 },
    .{ "fractional_scale_manager", wp.FractionalScaleManagerV1, 1 },
    .{ "viewporter", wp.Viewporter, 1 },
    .{ "text_input_manager", zwp.TextInputManagerV3, 1 },
    .{ "data_device_manager", wl.DataDeviceManager, 3 },
    .{ "activation", xdg.ActivationV1, 1 },
    .{ "cursor_shape_manager", wp.CursorShapeManagerV1, 1 },
};

gpa: std.mem.Allocator,
display: *wl.Display,
registry: *wl.Registry,
compositor: ?*wl.Compositor = null,
seat: ?*wl.Seat = null,
wm_base: ?*xdg.WmBase = null,
layer_shell: ?*zwlr.LayerShellV1 = null,
fractional_scale_manager: ?*wp.FractionalScaleManagerV1 = null,
viewporter: ?*wp.Viewporter = null,
text_input_manager: ?*zwp.TextInputManagerV3 = null,
data_device_manager: ?*wl.DataDeviceManager = null,
activation: ?*xdg.ActivationV1 = null,
cursor_shape_manager: ?*wp.CursorShapeManagerV1 = null,
outputs: std.ArrayList(*OutputInfo) = .empty,
failure: ?anyerror = null,
on_output_change: ?*const fn (*anyopaque, *OutputInfo) void = null,
userdata: ?*anyopaque = null,

pub fn init(gpa: std.mem.Allocator, display: *wl.Display) !*Registry {
    const self = try gpa.create(Registry);
    errdefer gpa.destroy(self);
    const registry = try display.getRegistry();
    self.* = .{ .gpa = gpa, .display = display, .registry = registry };
    errdefer self.release();
    registry.setListener(*Registry, listener, self);
    if (display.roundtrip() != .SUCCESS) return error.WaylandRoundtripFailed;
    if (self.failure) |err| return err;
    if (self.compositor == null) return error.WaylandMissingCompositor;
    if (self.seat == null) return error.WaylandMissingSeat;
    return self;
}

pub fn deinit(self: *Registry) void {
    const gpa = self.gpa;
    self.release();
    gpa.destroy(self);
}

fn release(self: *Registry) void {
    self.on_output_change = null;
    for (self.outputs.items) |info| {
        info.output.release();
        self.gpa.destroy(info);
    }
    self.outputs.deinit(self.gpa);
    inline for (bindings) |binding| {
        if (@field(self, binding[0])) |proxy| {
            if (binding[1] == wl.Seat) {
                const base: *wl.Proxy = @ptrCast(proxy);
                if (base.getVersion() >= 5) proxy.release() else base.destroy();
            } else proxy.destroy();
        }
    }
    self.registry.destroy();
}

fn listener(registry: *wl.Registry, event: wl.Registry.Event, self: *Registry) void {
    switch (event) {
        .global => |global| self.addGlobal(registry, global) catch |err| {
            self.failure = err;
        },
        .global_remove => |removed| {
            for (self.outputs.items) |info| {
                if (info.name == removed.name) {
                    // Keep callback data alive until the owning surface is destroyed.
                    info.available = false;
                    self.notifyOutput(info);
                }
            }
        },
    }
}

fn addGlobal(self: *Registry, registry: *wl.Registry, global: @FieldType(wl.Registry.Event, "global")) !void {
    inline for (bindings) |binding| {
        const Interface = binding[1];
        if (std.mem.orderZ(u8, global.interface, Interface.interface.name) == .eq) {
            if (@field(self, binding[0]) != null) return;
            const version = supportedVersion(global.version, Interface.generated_version, binding[2]) orelse return;
            const proxy = try registry.bind(global.name, Interface, version);
            @field(self, binding[0]) = proxy;
            if (Interface == xdg.WmBase) proxy.setListener(*Registry, wmBaseListener, self);
            return;
        }
    }
    if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
        const version = supportedVersion(global.version, wl.Output.generated_version, 3) orelse return;
        const output = try registry.bind(global.name, wl.Output, version);
        errdefer output.release();
        const info = try self.gpa.create(OutputInfo);
        errdefer self.gpa.destroy(info);
        info.* = .{ .registry = self, .name = global.name, .output = output };
        try self.outputs.append(self.gpa, info);
        output.setListener(*OutputInfo, outputListener, info);
    }
}

fn wmBaseListener(wm_base: *xdg.WmBase, event: xdg.WmBase.Event, _: *Registry) void {
    switch (event) {
        .ping => |ping| wm_base.pong(ping.serial),
    }
}

fn outputListener(_: *wl.Output, event: wl.Output.Event, info: *OutputInfo) void {
    switch (event) {
        .scale => |scale| {
            info.scale = @max(scale.factor, 1);
            info.registry.notifyOutput(info);
        },
        else => {},
    }
}

fn notifyOutput(self: *Registry, info: *OutputInfo) void {
    if (self.on_output_change) |callback| callback(self.userdata.?, info);
}

pub fn supportedVersion(offered: u32, generated: u32, minimum: u32) ?u32 {
    const version = @min(offered, generated);
    return if (version >= minimum) version else null;
}

test "bind only the protocol version that both sides support" {
    try std.testing.expectEqual(@as(?u32, 3), supportedVersion(3, 6, 3));
    try std.testing.expectEqual(@as(?u32, 6), supportedVersion(12, 6, 3));
    try std.testing.expectEqual(@as(?u32, null), supportedVersion(2, 6, 3));
}

test "xdg baseline negotiates older compositors without requiring new popup features" {
    try std.testing.expectEqual(@as(?u32, 1), supportedVersion(1, xdg.WmBase.generated_version, bindings[2][2]));
    try std.testing.expectEqual(@as(?u32, 5), supportedVersion(5, xdg.WmBase.generated_version, bindings[2][2]));
    try std.testing.expectEqual(@as(?u32, 6), supportedVersion(9, xdg.WmBase.generated_version, bindings[2][2]));
}
