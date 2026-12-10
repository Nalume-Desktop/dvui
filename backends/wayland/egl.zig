const std = @import("std");
const wl = @import("wayland").client.wl;

const EGL_PLATFORM_WAYLAND_KHR: c_uint = 0x31D8;
const EGL_NONE = 0x3038;
const EGL_TRUE = 1;
const EGL_RED_SIZE = 0x3024;
const EGL_GREEN_SIZE = 0x3023;
const EGL_BLUE_SIZE = 0x3022;
const EGL_ALPHA_SIZE = 0x3021;
const EGL_RENDERABLE_TYPE = 0x3040;
const EGL_OPENGL_ES3_BIT = 0x40;
const EGL_SURFACE_TYPE = 0x3033;
const EGL_WINDOW_BIT = 0x4;
const EGL_CONTEXT_MAJOR_VERSION = 0x3098;
const EGL_CONTEXT_MINOR_VERSION = 0x30FB;
const EGL_OPENGL_ES_API: c_uint = 0x30A0;
const EGL_DRAW: c_int = 0x3059;
const EGL_READ: c_int = 0x305A;

extern "c" fn eglGetPlatformDisplay(platform: c_uint, display: ?*anyopaque, attrib_list: ?[*]const isize) ?*anyopaque;
extern "c" fn eglInitialize(dpy: ?*anyopaque, major: ?*c_int, minor: ?*c_int) c_int;
extern "c" fn eglBindAPI(api: c_uint) c_int;
pub extern "c" fn eglGetProcAddress(procname: [*:0]const u8) ?*const anyopaque;
extern "c" fn eglChooseConfig(dpy: ?*anyopaque, attrib_list: ?[*]const c_int, configs: ?*?*anyopaque, config_size: c_int, num_config: ?*c_int) c_int;
extern "c" fn eglCreateContext(dpy: ?*anyopaque, config: ?*anyopaque, share_context: ?*anyopaque, attrib_list: ?[*]const c_int) ?*anyopaque;
extern "c" fn eglCreateWindowSurface(dpy: ?*anyopaque, config: ?*anyopaque, win: ?*anyopaque, attrib_list: ?[*]const c_int) ?*anyopaque;
extern "c" fn eglMakeCurrent(dpy: ?*anyopaque, draw: ?*anyopaque, read: ?*anyopaque, ctx: ?*anyopaque) c_int;
extern "c" fn eglGetCurrentDisplay() ?*anyopaque;
extern "c" fn eglGetCurrentSurface(readdraw: c_int) ?*anyopaque;
extern "c" fn eglGetCurrentContext() ?*anyopaque;
extern "c" fn eglDestroySurface(dpy: ?*anyopaque, surface: ?*anyopaque) c_int;
extern "c" fn eglDestroyContext(dpy: ?*anyopaque, ctx: ?*anyopaque) c_int;
pub extern "c" fn eglSwapBuffers(dpy: ?*anyopaque, surface: ?*anyopaque) c_int;
extern "c" fn eglSwapInterval(dpy: ?*anyopaque, interval: c_int) c_int;
extern "c" fn eglTerminate(dpy: ?*anyopaque) c_int;

extern "c" fn wl_egl_window_create(surface: *anyopaque, width: c_int, height: c_int) ?*anyopaque;
extern "c" fn wl_egl_window_destroy(window: *anyopaque) void;
pub extern "c" fn wl_egl_window_resize(window: *anyopaque, width: c_int, height: c_int, dx: c_int, dy: c_int) void;

pub const EglCtx = struct {
    egl_display: ?*anyopaque,
    egl_context: ?*anyopaque,
    egl_surface: ?*anyopaque,
    wl_egl_window: ?*anyopaque,
};

pub fn eglCreate(gpa: std.mem.Allocator, display: *wl.Display, wl_surface: *wl.Surface) !EglCtx {
    return eglCreateSized(gpa, display, wl_surface, 640, 480);
}

pub fn eglCreateSized(_: std.mem.Allocator, display: *wl.Display, wl_surface: *wl.Surface, initial_w: i32, initial_h: i32) !EglCtx {
    if (initial_w <= 0 or initial_h <= 0) return error.InvalidEglWindowSize;

    const wl_egl_window = wl_egl_window_create(@ptrCast(wl_surface), initial_w, initial_h) orelse return error.EglCreateWindowFailed;
    errdefer wl_egl_window_destroy(wl_egl_window);

    // Legacy platform detection can compare wl_display_interface addresses
    // from a shared Wayland client with ours from a static archive.
    const egl_display = eglGetPlatformDisplay(EGL_PLATFORM_WAYLAND_KHR, display, null) orelse return error.EglGetDisplayFailed;
    {
        var major: c_int = undefined;
        var minor: c_int = undefined;
        if (eglInitialize(egl_display, &major, &minor) != EGL_TRUE) {
            return error.EglInitializeFailed;
        }
    }
    // Initialization is display-wide: failure cleanup must not terminate other views.

    const config_attribs = [_]c_int{
        EGL_SURFACE_TYPE,    EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE,        8,
        EGL_GREEN_SIZE,      8,
        EGL_BLUE_SIZE,       8,
        EGL_ALPHA_SIZE,      8,
        EGL_NONE,
    };
    var egl_config: ?*anyopaque = undefined;
    var num_config: c_int = undefined;
    if (eglChooseConfig(egl_display, &config_attribs, &egl_config, 1, &num_config) != EGL_TRUE or num_config == 0) {
        return error.EglConfigNotFound;
    }

    if (eglBindAPI(EGL_OPENGL_ES_API) != EGL_TRUE) {
        return error.EglBindApiFailed;
    }

    const context_attribs = [_]c_int{
        EGL_CONTEXT_MAJOR_VERSION, 3,
        EGL_CONTEXT_MINOR_VERSION, 0,
        EGL_NONE,
    };
    const egl_context = eglCreateContext(egl_display, egl_config, null, &context_attribs) orelse return error.EglContextCreationFailed;
    errdefer _ = eglDestroyContext(egl_display, egl_context);

    const egl_surface = eglCreateWindowSurface(egl_display, egl_config, wl_egl_window, null) orelse return error.EglSurfaceCreationFailed;
    errdefer _ = eglDestroySurface(egl_display, egl_surface);

    const prev_display = eglGetCurrentDisplay();
    const prev_draw = eglGetCurrentSurface(EGL_DRAW);
    const prev_read = eglGetCurrentSurface(EGL_READ);
    const prev_context = eglGetCurrentContext();

    if (eglMakeCurrent(egl_display, egl_surface, egl_surface, egl_context) != EGL_TRUE) {
        return error.EglMakeCurrentFailed;
    }
    errdefer {
        if (prev_display != null and prev_context != null) {
            _ = eglMakeCurrent(prev_display, prev_draw, prev_read, prev_context);
        } else {
            _ = eglMakeCurrent(egl_display, null, null, null);
        }
    }
    // Frame pacing belongs to the default Wayland queue. The EGL default
    // interval of one can wait forever for an obscured surface and prevent
    // the shared event loop from dispatching ping, input, or other windows.
    if (eglSwapInterval(egl_display, 0) != EGL_TRUE) return error.EglSwapIntervalFailed;

    return .{
        .egl_display = egl_display,
        .egl_context = egl_context,
        .egl_surface = egl_surface,
        .wl_egl_window = wl_egl_window,
    };
}

pub fn eglDestroy(ctx: *const EglCtx) void {
    if (eglGetCurrentContext() == ctx.egl_context) {
        _ = eglMakeCurrent(ctx.egl_display, null, null, null);
    }
    if (ctx.egl_context) |c| _ = eglDestroyContext(ctx.egl_display, c);
    if (ctx.egl_surface) |s| _ = eglDestroySurface(ctx.egl_display, s);
    if (ctx.wl_egl_window) |w| wl_egl_window_destroy(w);
    // The platform display is shared by every view. Do not call
    // eglTerminate here: destroying one view would invalidate the remaining
    // views' contexts/surfaces on the same Wayland display.
}

pub fn eglMakeCurrentContext(ctx: *const EglCtx) !void {
    if (eglMakeCurrent(ctx.egl_display, ctx.egl_surface, ctx.egl_surface, ctx.egl_context) != EGL_TRUE) {
        return error.EglMakeCurrentFailed;
    }
}

pub fn eglTerminateDisplay(display: *wl.Display) void {
    if (eglGetPlatformDisplay(EGL_PLATFORM_WAYLAND_KHR, display, null)) |egl_display| _ = eglTerminate(egl_display);
}
