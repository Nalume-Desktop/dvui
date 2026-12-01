const std = @import("std");
const dvui = @import("dvui");
const wl = @import("wayland").client.wl;
const Surface = @import("wayland/surface.zig");
const egl_api = @import("wayland/egl.zig");
const adapter = @import("wayland/backend.zig");

pub const kind: dvui.enums.Backend = .custom;
pub const WaylandBackend = @This();
pub const Toplevel = Surface;
pub const CreateToplevelOptions = Surface.Options;
pub const WindowOptions = Surface.WindowOptions;
pub const LayerOptions = Surface.LayerOptions;
pub const Margin = Surface.Margin;
pub const createToplevel = Surface.init;
pub const event_loop = @import("wayland/event_loop.zig");
pub const Reactor = @import("wayland/reactor.zig").Reactor;
pub const ReactorSourceId = @import("wayland/reactor.zig").SourceId;
pub const ReactorReady = @import("wayland/reactor.zig").Ready;
pub const Waker = @import("wayland/reactor.zig").Waker;
pub const Workspaces = @import("wayland/workspaces.zig");
pub const ImeEntry = @import("wayland/ime_entry.zig");
pub const Popup = @import("wayland/popup.zig");
pub const PopupOptions = Popup.Options;
pub const Globals = @import("wayland/registry.zig");
pub const Frame = @import("wayland/frame.zig");
pub const Clipboard = @import("wayland/clipboard.zig");
pub const Paste = @import("wayland/paste.zig");
pub const ClipboardPasteHandler = *const fn (*anyopaque, *@This(), Paste.Token) anyerror!void;
pub const EglCtx = egl_api.EglCtx;
pub const eglCreate = egl_api.eglCreate;
pub const eglCreateSized = egl_api.eglCreateSized;
pub const eglDestroy = egl_api.eglDestroy;
pub const eglMakeCurrentContext = egl_api.eglMakeCurrentContext;
pub const eglTerminateDisplay = egl_api.eglTerminateDisplay;
pub const eglGetProcAddress = egl_api.eglGetProcAddress;
pub const eglSwapBuffers = egl_api.eglSwapBuffers;
pub const wl_egl_window_resize = egl_api.wl_egl_window_resize;

// DVUI requires the imported module itself to be its implementation struct.
gpa: std.mem.Allocator,
io: std.Io,
display: *wl.Display,
toplevel: *Surface,
egl: *const EglCtx,
input: @import("wayland/input.zig"),
scaling: @import("wayland/scaling.zig"),
text_input: @import("wayland/text_input.zig") = .{},
reactor: ?*Reactor = null,
clipboard: ?*Clipboard.State = null,
paste: Paste.State = .{},
paste_owner: ?*anyopaque = null,
paste_request: ?ClipboardPasteHandler = null,
arena: std.mem.Allocator,
view: ?*dvui.Window = null,
oom: bool = false,
commit_pending: bool = false,
close_requested: bool = false,
resize_pending: bool = false,
resize_w: i32 = 640,
resize_h: i32 = 480,
background_color: [4]f32 = .{ 0.1, 0.1, 0.12, 1.0 },

pub const init = adapter.init;
pub const attach = adapter.attach;
pub const attachNative = adapter.attachNative;
pub const deinit = adapter.deinit;
pub const nanoTime = adapter.nanoTime;
pub const sleep = adapter.sleep;
pub const begin = adapter.begin;
pub const end = adapter.end;
pub const pixelSize = adapter.pixelSize;
pub const windowSize = adapter.windowSize;
pub const contentScale = adapter.contentScale;
pub const clipboardText = adapter.clipboardText;

pub fn requestPaste(self: *@This(), token: Paste.Token) !void {
    const handler = self.paste_request orelse return error.Unavailable;
    const owner = self.paste_owner orelse return error.Unavailable;
    try handler(owner, self, token);
}
pub const clipboardTextSet = adapter.clipboardTextSet;
pub const openURL = adapter.openURL;
pub const preferredColorScheme = adapter.preferredColorScheme;
pub const prefersReducedMotion = adapter.prefersReducedMotion;
pub const refresh = adapter.refresh;
pub const waitEventTimeout = adapter.waitEventTimeout;
pub const textInputRect = adapter.textInputRect;
pub const commitTextInputChanges = adapter.commitTextInputChanges;
pub const renderPresent = adapter.renderPresent;
pub const setCursor = adapter.setCursor;
pub const getProcAddress = adapter.getProcAddress;

test {
    try std.testing.expect(dvui.TextEntryWidget.zushell_clipboard_empty_noop_patch);
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(ImeEntry.State);
    std.testing.refAllDecls(Workspaces.State);
    std.testing.refAllDecls(Popup.Role);
    std.testing.refAllDecls(Clipboard.State);
    std.testing.refAllDecls(Paste.State);
    _ = @import("wayland/keycodes.zig");
    _ = @import("wayland/registry.zig");
    _ = @import("wayland/scaling.zig");
}
