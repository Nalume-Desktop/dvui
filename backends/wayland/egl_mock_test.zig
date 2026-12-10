//! Standalone native ABI regression. Link this test with a Wayland module; it
//! exports private EGL shims and never connects to a compositor or GPU.
const std = @import("std");
const egl = @import("egl.zig");
const wl = @import("wayland").client.wl;

const Surface = struct { interval: c_int = 1, destroyed: bool = false };
var surfaces: [4]Surface = undefined;
var contexts: [4]u8 = undefined;
var windows: [4]u8 = undefined;
var count: usize = 0;
var current_display: ?*anyopaque = null;
var current_context: ?*anyopaque = null;
var current_surface: ?*Surface = null;
var bound_api: c_uint = 0;
var interval_calls: usize = 0;
var destroy_contexts: usize = 0;
var destroy_windows: usize = 0;
var terminates: usize = 0;
var fail_interval = false;
var fail_current = false;
var fail_display = false;
var platform_calls: usize = 0;

fn reset() void {
    surfaces = @splat(.{});
    count = 0;
    current_display = null;
    current_context = null;
    current_surface = null;
    bound_api = 0;
    interval_calls = 0;
    destroy_contexts = 0;
    destroy_windows = 0;
    terminates = 0;
    fail_interval = false;
    fail_current = false;
    fail_display = false;
    platform_calls = 0;
}
fn create() !egl.EglCtx {
    return egl.eglCreateSized(std.testing.allocator, @as(*wl.Display, @ptrFromInt(0x1000)), @as(*wl.Surface, @ptrFromInt(0x2000)), 640, 480);
}

export fn eglGetDisplay(_: ?*anyopaque) ?*anyopaque {
    // Model static Wayland clients that legacy platform detection cannot identify.
    return null;
}
export fn eglGetPlatformDisplay(platform: c_uint, display: ?*anyopaque, attrib_list: ?[*]const isize) ?*anyopaque {
    platform_calls += 1;
    if (fail_display or platform != 0x31D8 or display != @as(?*anyopaque, @ptrFromInt(0x1000)) or attrib_list != null) return null;
    return @ptrFromInt(0x3000);
}
export fn eglInitialize(_: ?*anyopaque, major: ?*c_int, minor: ?*c_int) c_int {
    major.?.* = 1;
    minor.?.* = 5;
    return 1;
}
export fn eglBindAPI(api: c_uint) c_int {
    bound_api = api;
    return 1;
}
export fn eglChooseConfig(_: ?*anyopaque, _: ?[*]const c_int, configs: ?*?*anyopaque, _: c_int, num_config: ?*c_int) c_int {
    configs.?.* = @ptrFromInt(0x4000);
    num_config.?.* = 1;
    return 1;
}
export fn eglCreateContext(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?[*]const c_int) ?*anyopaque {
    return &contexts[count];
}
export fn eglCreateWindowSurface(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque, _: ?[*]const c_int) ?*anyopaque {
    const surface = &surfaces[count];
    count += 1;
    return surface;
}
export fn eglMakeCurrent(display: ?*anyopaque, draw: ?*anyopaque, read: ?*anyopaque, context: ?*anyopaque) c_int {
    if (fail_current or draw != read) return 0;
    current_display = if (context != null) display else null;
    current_context = context;
    current_surface = if (draw) |surface| @ptrCast(@alignCast(surface)) else null;
    return 1;
}
export fn eglGetCurrentDisplay() ?*anyopaque {
    return current_display;
}
export fn eglGetCurrentSurface(_: c_int) ?*anyopaque {
    return current_surface;
}
export fn eglGetCurrentContext() ?*anyopaque {
    return current_context;
}
export fn eglSwapInterval(_: ?*anyopaque, interval: c_int) c_int {
    interval_calls += 1;
    if (fail_interval) return 0;
    const surface = current_surface orelse return 0;
    if (current_context == null) return 0;
    surface.interval = interval;
    return 1;
}
export fn eglSwapBuffers(_: ?*anyopaque, surface: ?*anyopaque) c_int {
    const target: *Surface = @ptrCast(@alignCast(surface.?));
    // No compositor frame is delivered in this mock. A positive interval
    // represents the old unbounded wait; signal it instead of hanging tests.
    return @intFromBool(!target.destroyed and target.interval == 0);
}
export fn eglDestroySurface(_: ?*anyopaque, surface: ?*anyopaque) c_int {
    const target: *Surface = @ptrCast(@alignCast(surface.?));
    target.destroyed = true;
    return 1;
}
export fn eglDestroyContext(_: ?*anyopaque, _: ?*anyopaque) c_int {
    destroy_contexts += 1;
    return 1;
}
export fn eglTerminate(_: ?*anyopaque) c_int {
    terminates += 1;
    return 1;
}
export fn wl_egl_window_create(_: *anyopaque, _: c_int, _: c_int) ?*anyopaque {
    return &windows[count];
}
export fn wl_egl_window_destroy(_: ?*anyopaque) void {
    destroy_windows += 1;
}

test "every new current surface avoids hidden-frame waits and survives another window closing" {
    reset();
    const first = try create();
    const second = try create();
    try std.testing.expectEqual(@as(usize, 2), interval_calls);
    try std.testing.expectEqual(@as(c_int, 1), egl.eglSwapBuffers(second.egl_display, second.egl_surface));
    try egl.eglMakeCurrentContext(&first);
    try std.testing.expectEqual(@as(c_int, 1), egl.eglSwapBuffers(first.egl_display, first.egl_surface));
    egl.eglDestroy(&first);
    try std.testing.expect(current_context == null);
    try std.testing.expectEqual(@as(usize, 0), terminates);
    try egl.eglMakeCurrentContext(&second);
    try std.testing.expectEqual(@as(c_int, 1), egl.eglSwapBuffers(second.egl_display, second.egl_surface));
    egl.eglDestroy(&second);
    try std.testing.expectEqual(@as(usize, 2), destroy_contexts);
    try std.testing.expectEqual(@as(usize, 2), destroy_windows);
}

test "failed interval setup cleans native resources and preserves another current surface" {
    reset();
    const survivor = try create();
    fail_interval = true;
    try std.testing.expectError(error.EglSwapIntervalFailed, create());
    try std.testing.expect(surfaces[1].destroyed);
    try std.testing.expectEqual(@as(usize, 1), destroy_contexts);
    try std.testing.expectEqual(@as(usize, 1), destroy_windows);
    try std.testing.expectEqual(@as(usize, 0), terminates);
    try std.testing.expectEqual(survivor.egl_context, current_context);
    try std.testing.expectEqual(survivor.egl_surface, @as(?*anyopaque, current_surface));
    try std.testing.expectEqual(@as(c_uint, 0x30A0), bound_api);
    fail_interval = false;
    try egl.eglMakeCurrentContext(&survivor);
    try std.testing.expectEqual(@as(c_int, 1), egl.eglSwapBuffers(survivor.egl_display, survivor.egl_surface));
    egl.eglDestroy(&survivor);
}

test "failed make-current never attempts interval setup" {
    reset();
    fail_current = true;
    try std.testing.expectError(error.EglMakeCurrentFailed, create());
    try std.testing.expectEqual(@as(usize, 0), interval_calls);
    try std.testing.expect(surfaces[0].destroyed);
    try std.testing.expectEqual(@as(usize, 1), destroy_contexts);
    try std.testing.expectEqual(@as(usize, 1), destroy_windows);
}

test "Wayland uses an explicit EGL platform for creation and final termination" {
    reset();
    const ctx = try create();
    try std.testing.expectEqual(@as(usize, 1), platform_calls);
    egl.eglDestroy(&ctx);
    egl.eglTerminateDisplay(@ptrFromInt(0x1000));
    try std.testing.expectEqual(@as(usize, 2), platform_calls);
    try std.testing.expectEqual(@as(usize, 1), terminates);
}

test "failed Wayland platform display lookup releases the native window" {
    reset();
    fail_display = true;
    try std.testing.expectError(error.EglGetDisplayFailed, create());
    try std.testing.expectEqual(@as(usize, 1), platform_calls);
    try std.testing.expectEqual(@as(usize, 1), destroy_windows);
    try std.testing.expectEqual(@as(usize, 0), destroy_contexts);
    try std.testing.expectEqual(@as(usize, 0), terminates);
}
