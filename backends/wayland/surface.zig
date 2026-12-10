const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const zwlr = wayland.client.zwlr;
const Registry = @import("registry.zig");
const popup = @import("popup.zig");
const Backend = @import("../wayland.zig");
const Frame = @import("frame.zig").State(wl.Callback);
const Surface = @This();

pub const Margin = struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 };
pub const WindowOptions = struct {
    title: [:0]const u8 = "nalume",
    app_id: [:0]const u8 = "nalume",
    width: u32 = 640,
    height: u32 = 480,
};
pub const LayerOptions = struct {
    layer: zwlr.LayerShellV1.Layer = .top,
    namespace: [:0]const u8 = "nalume",
    output: ?*wl.Output = null,
    width: u32 = 640,
    height: u32 = 480,
    anchor: zwlr.LayerSurfaceV1.Anchor = .{ .top = true, .left = true },
    exclusive_zone: i32 = 0,
    margin: Margin = .{},
    keyboard_interactivity: zwlr.LayerSurfaceV1.KeyboardInteractivity = .on_demand,
    /// Empty input region, including pointer, touch and tablet events.
    input_transparent: bool = false,
};
pub const Options = union(enum) { window: WindowOptions, layer: LayerOptions, popup: popup.Options };

globals: *Registry,
wl_surface: *wl.Surface,
surface_role: Options,
xdg_surface: ?*xdg.Surface = null,
xdg_toplevel: ?*xdg.Toplevel = null,
activation_token: ?*xdg.ActivationTokenV1 = null,
layer_surface: ?*zwlr.LayerSurfaceV1 = null,
popup_role: ?popup.Role = null,
backend: ?*Backend = null,
frame: Frame = .{},
initial_configure_received: bool = false,
pending_toplevel_configure: ?struct { width: i32, height: i32 } = null,

pub fn init(gpa: std.mem.Allocator, display: *wl.Display, options: Options) !Surface {
    const globals = try Registry.init(gpa, display);
    errdefer globals.deinit();
    const wl_surface = try globals.compositor.?.createSurface();
    errdefer wl_surface.destroy();
    var self: Surface = .{ .globals = globals, .wl_surface = wl_surface, .surface_role = options };
    errdefer {
        if (self.popup_role) |*role| role.deinit();
        if (self.layer_surface) |proxy| proxy.destroy();
        if (self.xdg_toplevel) |proxy| proxy.destroy();
        if (self.xdg_surface) |proxy| proxy.destroy();
    }
    switch (options) {
        .window => |opts| {
            const factory = globals.wm_base orelse return error.WaylandMissingWmBase;
            self.xdg_surface = try factory.getXdgSurface(wl_surface);
            self.xdg_toplevel = try self.xdg_surface.?.getToplevel();
            self.xdg_toplevel.?.setTitle(opts.title);
            self.xdg_toplevel.?.setAppId(opts.app_id);
        },
        .layer => |opts| {
            const factory = globals.layer_shell orelse return error.WaylandMissingLayerShell;
            self.layer_surface = try factory.getLayerSurface(wl_surface, opts.output, opts.layer, opts.namespace);
            const layer = self.layer_surface.?;
            layer.setSize(opts.width, opts.height);
            layer.setAnchor(opts.anchor);
            layer.setExclusiveZone(opts.exclusive_zone);
            layer.setMargin(opts.margin.top, opts.margin.right, opts.margin.bottom, opts.margin.left);
            layer.setKeyboardInteractivity(opts.keyboard_interactivity);
            if (opts.input_transparent) {
                const region = try globals.compositor.?.createRegion();
                defer region.destroy();
                wl_surface.setInputRegion(region);
            }
        },
        .popup => |opts| self.popup_role = try popup.Role.init(&self, opts),
    }
    return self;
}

// Listener data is installed only after View has moved Surface to its stable address.
pub fn attach(self: *Surface, backend: *Backend) void {
    self.backend = backend;
    self.wl_surface.setListener(*Surface, surfaceListener, self);
    if (self.xdg_surface) |proxy| proxy.setListener(*Surface, xdgSurfaceListener, self);
    if (self.xdg_toplevel) |proxy| proxy.setListener(*Surface, xdgToplevelListener, self);
    if (self.layer_surface) |proxy| proxy.setListener(*Surface, layerSurfaceListener, self);
    if (self.popup_role) |*role| role.attach(self);
    self.wl_surface.commit();
}

pub fn frameReady(self: *const Surface) bool {
    return self.frame.ready();
}

pub fn requestFrame(self: *Surface) !void {
    try self.frame.request(self.wl_surface, frameListener, self);
}

pub fn cancelFrame(self: *Surface) void {
    self.frame.cancel();
}

fn frameListener(callback: *wl.Callback, _: wl.Callback.Event, self: *Surface) void {
    self.frame.done(callback);
}

/// Queue activation of this existing surface. A successful request does not
/// guarantee focus: the compositor decides whether the token is valid.
/// Like attach(), this requires Surface to remain at its stable address.
pub fn requestActivation(self: *Surface, origin: ?*Surface, serial: u32) !bool {
    if (serial == 0) return false;
    const activation = self.globals.activation orelse return false;
    self.cancelActivation();
    const token = try activation.getActivationToken();
    self.activation_token = token;
    token.setListener(*Surface, activationTokenListener, self);
    if (origin) |source| token.setSurface(source.wl_surface);
    if ((origin orelse self).globals.seat) |seat| token.setSerial(serial, seat);
    switch (self.surface_role) {
        .window => |options| token.setAppId(options.app_id),
        else => {},
    }
    token.commit();
    return true;
}

fn cancelActivation(self: *Surface) void {
    if (self.activation_token) |token| token.destroy();
    self.activation_token = null;
}

fn activationTokenListener(token: *xdg.ActivationTokenV1, event: xdg.ActivationTokenV1.Event, self: *Surface) void {
    std.debug.assert(self.activation_token == token);
    switch (event) {
        .done => |done| {
            self.globals.activation.?.activate(done.token, self.wl_surface);
            self.cancelActivation();
        },
    }
}

pub fn detach(self: *Surface) void {
    self.backend = null;
}

pub fn deinit(self: *Surface) void {
    self.detach();
    self.cancelFrame();
    self.cancelActivation();
    if (self.popup_role) |*role| role.deinit();
    if (self.layer_surface) |proxy| proxy.destroy();
    if (self.xdg_toplevel) |proxy| proxy.destroy();
    if (self.xdg_surface) |proxy| proxy.destroy();
    self.wl_surface.destroy();
    self.globals.deinit();
}

fn xdgSurfaceListener(surface: *xdg.Surface, event: xdg.Surface.Event, self: *Surface) void {
    switch (event) {
        .configure => |configure| {
            surface.ackConfigure(configure.serial);
            self.xdgConfigureReceived(self.backend);
        },
    }
}

fn xdgToplevelListener(_: *xdg.Toplevel, event: xdg.Toplevel.Event, self: *Surface) void {
    switch (event) {
        .configure => |configure| self.stageToplevelConfigure(configure.width, configure.height),
        .close => if (self.backend) |backend| {
            backend.close_requested = true;
        },
        else => {},
    }
}

fn layerSurfaceListener(surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, self: *Surface) void {
    switch (event) {
        .configure => |configure| {
            surface.ackConfigure(configure.serial);
            if (self.backend) |backend| {
                const width: i32 = @intCast(@min(configure.width, std.math.maxInt(i32)));
                const height: i32 = @intCast(@min(configure.height, std.math.maxInt(i32)));
                backend.scaling.setSize(backend, width, height);
                backend.commit_pending = true;
            }
            self.configureReceived();
        },
        .closed => if (self.backend) |backend| {
            backend.close_requested = true;
        },
    }
}

fn stageToplevelConfigure(self: *Surface, width: i32, height: i32) void {
    self.pending_toplevel_configure = .{ .width = width, .height = height };
}

fn xdgConfigureReceived(self: *Surface, backend: anytype) void {
    if (self.popup_role) |*role| {
        if (role.applyPendingConfigure()) |configure| {
            if (backend) |value| value.scaling.setSize(value, configure.width, configure.height);
        }
    } else if (self.pending_toplevel_configure) |configure| {
        self.pending_toplevel_configure = null;
        if (backend) |value| value.scaling.setSize(value, configure.width, configure.height);
    }
    self.configureReceived();
    if (backend) |value| value.commit_pending = true;
}

fn configureReceived(self: *Surface) void {
    self.initial_configure_received = true;
}

fn surfaceListener(_: *wl.Surface, event: wl.Surface.Event, self: *Surface) void {
    const backend = self.backend orelse return;
    switch (event) {
        .enter => |enter| if (enter.output) |output| {
            backend.scaling.enter(backend, output);
        },
        .leave => |leave| if (leave.output) |output| {
            backend.scaling.leave(backend, output);
        },
    }
}

test "initial configure requires an actual role receipt and remains received" {
    var surface: Surface = .{ .globals = undefined, .wl_surface = undefined, .surface_role = .{ .window = .{} } };
    try std.testing.expect(!surface.initial_configure_received);
    surface.configureReceived();
    try std.testing.expect(surface.initial_configure_received);
    surface.configureReceived();
    try std.testing.expect(surface.initial_configure_received);
}

const ConfigureTestBackend = struct {
    scaling: struct {
        width: i32 = 640,
        height: i32 = 480,
        calls: usize = 0,
        last_width: i32 = -1,
        last_height: i32 = -1,

        fn setSize(self: *@This(), backend: *ConfigureTestBackend, width: i32, height: i32) void {
            self.calls += 1;
            self.last_width = width;
            self.last_height = height;
            if (width > 0) self.width = width;
            if (height > 0) self.height = height;
            backend.resize_pending = true;
        }
    } = .{},
    resize_pending: bool = false,
    commit_pending: bool = false,
};

test "toplevel geometry waits for the final configure boundary and applies only once" {
    var surface: Surface = .{ .globals = undefined, .wl_surface = undefined, .surface_role = .{ .window = .{} } };
    var backend: ConfigureTestBackend = .{};
    surface.stageToplevelConfigure(800, 600);
    surface.stageToplevelConfigure(900, 700);
    try std.testing.expect(!surface.initial_configure_received);
    try std.testing.expect(!backend.resize_pending);
    try std.testing.expect(!backend.commit_pending);
    try std.testing.expectEqual(@as(i32, 640), backend.scaling.width);
    surface.xdgConfigureReceived(@as(?*ConfigureTestBackend, &backend));
    try std.testing.expect(surface.initial_configure_received);
    try std.testing.expect(backend.resize_pending);
    try std.testing.expect(backend.commit_pending);
    try std.testing.expectEqual(@as(i32, 900), backend.scaling.width);
    try std.testing.expectEqual(@as(i32, 700), backend.scaling.height);
    try std.testing.expect(surface.pending_toplevel_configure == null);
    backend.resize_pending = false;
    surface.xdgConfigureReceived(@as(?*ConfigureTestBackend, &backend));
    try std.testing.expectEqual(@as(usize, 1), backend.scaling.calls);
    try std.testing.expect(!backend.resize_pending);
}

test "popup role geometry and resize publication wait for the final configure boundary" {
    var surface: Surface = .{
        .globals = undefined,
        .wl_surface = undefined,
        .surface_role = .{ .window = .{} },
        .popup_role = .{ .popup = undefined, .parent = undefined, .kind = .menu, .grabbed = false, .width = 240, .height = 48 },
    };
    var backend: ConfigureTestBackend = .{};
    surface.popup_role.?.pending_configure = .{ .x = 10, .y = 20, .width = 240, .height = 112 };
    surface.popup_role.?.pending_configure = .{ .x = 11, .y = 22, .width = 230, .height = 160 };
    try std.testing.expectEqual(@as(i32, 48), surface.popup_role.?.height);
    try std.testing.expect(!surface.initial_configure_received);
    try std.testing.expect(!backend.resize_pending);
    try std.testing.expect(!backend.commit_pending);
    surface.xdgConfigureReceived(@as(?*ConfigureTestBackend, &backend));
    try std.testing.expect(surface.initial_configure_received);
    try std.testing.expect(backend.resize_pending);
    try std.testing.expect(backend.commit_pending);
    try std.testing.expectEqual(@as(i32, 160), surface.popup_role.?.height);
    try std.testing.expectEqual(@as(i32, 11), surface.popup_role.?.x);
    try std.testing.expectEqual(@as(i32, 22), surface.popup_role.?.y);
    try std.testing.expectEqual(@as(i32, 230), backend.scaling.width);
    try std.testing.expectEqual(@as(i32, 160), backend.scaling.height);
    backend.resize_pending = false;
    surface.xdgConfigureReceived(@as(?*ConfigureTestBackend, &backend));
    try std.testing.expectEqual(@as(usize, 1), backend.scaling.calls);
    try std.testing.expect(!backend.resize_pending);
}

test "zero-size toplevel preference is forwarded only at the configure boundary" {
    var surface: Surface = .{ .globals = undefined, .wl_surface = undefined, .surface_role = .{ .window = .{} } };
    var backend: ConfigureTestBackend = .{};
    surface.stageToplevelConfigure(0, 0);
    try std.testing.expectEqual(@as(usize, 0), backend.scaling.calls);
    surface.xdgConfigureReceived(@as(?*ConfigureTestBackend, &backend));
    try std.testing.expectEqual(@as(i32, 0), backend.scaling.last_width);
    try std.testing.expectEqual(@as(i32, 0), backend.scaling.last_height);
    try std.testing.expectEqual(@as(i32, 640), backend.scaling.width);
    try std.testing.expectEqual(@as(i32, 480), backend.scaling.height);
}
