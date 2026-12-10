const std = @import("std");
const dvui = @import("dvui");
const wl = @import("wayland").client.wl;
const zgl = @import("gl");
const Surface = @import("surface.zig");
const egl_api = @import("egl.zig");
const Input = @import("input.zig");
const Scaling = @import("scaling.zig");
const TextInput = @import("text_input.zig");
const event_loop = @import("event_loop.zig");
const initial_configure_timeout_ns = 5 * std.time.ns_per_s;

const Backend = @import("../wayland.zig");

pub fn init(gpa: std.mem.Allocator, io: std.Io, display: *wl.Display, toplevel: *Surface, egl: *const egl_api.EglCtx, background_color: ?[4]f32) !Backend {
    const width: u32, const height: u32 = switch (toplevel.surface_role) {
        .window => |options| .{ options.width, options.height },
        .layer => |options| .{ options.width, options.height },
        .popup => |options| .{ @intCast(@max(options.width, 0)), @intCast(@max(options.height, 0)) },
    };
    dvui.io = io;
    return .{
        .gpa = gpa,
        .io = io,
        .display = display,
        .toplevel = toplevel,
        .egl = egl,
        .input = try Input.init(),
        .scaling = Scaling.init(width, height),
        .arena = gpa,
        .background_color = background_color orelse .{ 0.1, 0.1, 0.12, 1.0 },
    };
}

pub fn attach(self: *Backend, view: *dvui.Window) !void {
    self.view = view;
    try attachNative(self);
}

pub fn attachNative(self: *Backend) !void {
    self.toplevel.attach(self);
    errdefer {
        self.toplevel.detach();
        self.text_input.deinit(self.gpa);
        self.input.deinit();
        self.scaling.deinit(self);
    }
    try self.scaling.attach(self);
    try self.input.attach(self);
    try self.text_input.attach(self);

    // A sync reply can precede a deferred initial configure. Do not bind EGL
    // until the actual role receipt arrives, and do not run foreign callbacks.
    const deadline = self.nanoTime() + initial_configure_timeout_ns;
    while (true) {
        if (self.display.getError() != 0) return error.Disconnected;
        if (self.toplevel.globals.failure) |err| return err;
        if (self.oom) return error.OutOfMemory;
        if (self.close_requested) return error.SurfaceClosed;
        if (self.toplevel.initial_configure_received) break;
        try event_loop.dispatch(self.io, self.display, try initialConfigureTimeoutMs(deadline, self.nanoTime()));
    }
}

pub fn deinit(self: *Backend) void {
    // Shared surface and registry listeners must stop referencing this backend first.
    self.toplevel.detach();
    self.view = null;
    self.text_input.deinit(self.gpa);
    self.input.deinit();
    self.scaling.deinit(self);
    self.* = undefined;
}

pub fn nanoTime(self: *Backend) i128 {
    return std.Io.Clock.awake.now(self.io).nanoseconds;
}

pub fn sleep(self: *Backend, ns: u64) void {
    std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromNanoseconds(ns) }, self.io) catch {};
}

pub fn begin(self: *Backend, arena: std.mem.Allocator) !void {
    self.arena = arena;
    zgl.clearColor(self.background_color[0], self.background_color[1], self.background_color[2], self.background_color[3]);
    zgl.clear(.{ .color = true });
}

pub fn end(_: *Backend) !void {}

pub fn pixelSize(self: *Backend) dvui.Size.Physical {
    return self.scaling.size_physical;
}

pub fn windowSize(self: *Backend) dvui.Size.Natural {
    return self.scaling.size_natural;
}

pub fn contentScale(_: *Backend) f32 {
    return 1;
}

pub fn clipboardText(self: *Backend) dvui.Backend.GenericError![]const u8 {
    if (self.text_input.captureClipboardPaste()) return error.BackendError;
    const clipboard = self.clipboard orelse return error.BackendError;
    return clipboard.cachedText() orelse error.BackendError;
}

pub fn clipboardTextSet(self: *Backend, text: []const u8) dvui.Backend.GenericError!void {
    const clipboard = self.clipboard orelse return error.BackendError;
    clipboard.setText(text, self.input.last_serial) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BackendError,
    };
}

pub fn openURL(_: *Backend, _: []const u8, _: bool) !void {}

pub fn preferredColorScheme(_: *Backend) ?dvui.enums.ColorScheme {
    return null;
}

pub fn prefersReducedMotion(_: *Backend) bool {
    return false;
}

pub fn refresh(_: *Backend) void {}

pub fn waitEventTimeout(_: *Backend, timeout_us: u32) void {
    _ = timeout_us;
}

pub fn textInputRect(_: *Backend, _: ?dvui.Rect.Natural) void {}

pub fn commitTextInputChanges(self: *Backend) void {
    self.text_input.commitChanges(self);
}

pub fn renderPresent(_: *Backend) void {}

pub fn setCursor(self: *Backend, cursor: dvui.enums.Cursor) void {
    self.input.cursor.requested = cursor;
    self.input.cursor.apply(self.input.pointer, self.input.cursor_device);
}

pub fn getProcAddress(name: [*:0]const u8) ?*const anyopaque {
    return egl_api.eglGetProcAddress(name);
}

fn initialConfigureTimeoutMs(deadline: i128, now: i128) !i32 {
    const remaining = deadline - now;
    if (remaining <= 0) return error.InitialConfigureTimeout;
    const ms = @divTrunc(remaining, std.time.ns_per_ms) + @intFromBool(@mod(remaining, std.time.ns_per_ms) != 0);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

test "initial configure waits have one bounded deadline and round up submillisecond waits" {
    try std.testing.expectEqual(@as(i32, 5000), try initialConfigureTimeoutMs(initial_configure_timeout_ns, 0));
    try std.testing.expectEqual(@as(i32, 4000), try initialConfigureTimeoutMs(initial_configure_timeout_ns, std.time.ns_per_s));
    try std.testing.expectEqual(@as(i32, 1), try initialConfigureTimeoutMs(1, 0));
    try std.testing.expectError(error.InitialConfigureTimeout, initialConfigureTimeoutMs(5, 5));
    try std.testing.expectError(error.InitialConfigureTimeout, initialConfigureTimeoutMs(5, 6));
}
