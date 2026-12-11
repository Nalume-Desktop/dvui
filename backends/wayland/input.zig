const std = @import("std");
const dvui = @import("dvui");
const wl = @import("wayland").client.wl;
const xkb = @import("xkb");
const Backend = @import("../wayland.zig");
const Surface = @import("surface.zig");
const keycodes = @import("keycodes.zig");
const input_state = @import("input_state.zig");
const Reactor = @import("reactor.zig");
const State = @This();

pointer: ?*wl.Pointer = null,
cursor_device: ?*@import("wayland").client.wp.CursorShapeDeviceV1 = null,
cursor: @import("cursor.zig") = .{},
keyboard: ?*wl.Keyboard = null,
pointer_focused: bool = false,
keyboard_focused: bool = false,
seat_caps: wl.Seat.Capability = .{},
xkb_context: ?*xkb.Context = null,
xkb_keymap: ?*xkb.Keymap = null,
xkb_state: ?*xkb.State = null,
mod: dvui.enums.Mod = .none,
last_serial: u32 = 0,
last_event_time: u32 = 0,
wheel: input_state.Wheel = .{},
repeat: input_state.Repeat = .{},
repeat_reactor: ?*Reactor.Reactor = null,
repeat_source: ?Reactor.SourceId = null,

pub fn init() !State {
    return .{
        .xkb_context = xkb.Context.new(.no_flags) orelse return error.XkbContextCreateFailed,
    };
}

pub fn attach(self: *State, backend: *Backend) !void {
    const seat = backend.toplevel.globals.seat orelse return;
    seat.setListener(*Surface, seatListener, backend.toplevel);
    try self.updateCapabilities(seat, backend);
}

pub fn deinit(self: *State) void {
    if (self.repeat_source) |source| self.repeat_reactor.?.remove(source) catch unreachable;
    if (self.cursor_device) |device| device.destroy();
    if (self.pointer) |pointer| releasePointer(pointer);
    if (self.keyboard) |keyboard| releaseKeyboard(keyboard);
    if (self.xkb_state) |state| state.unref();
    if (self.xkb_keymap) |keymap| keymap.unref();
    if (self.xkb_context) |context| context.unref();
    self.* = .{};
}

fn updateCapabilities(self: *State, seat: *wl.Seat, backend: *Backend) !void {
    if (self.seat_caps.pointer and self.pointer == null) {
        self.pointer = try seat.getPointer();
        self.pointer.?.setListener(*Backend, pointerListener, backend);
        if (backend.toplevel.globals.cursor_shape_manager) |manager| self.cursor_device = try manager.getPointer(self.pointer.?);
    } else if (!self.seat_caps.pointer) {
        if (self.cursor_device) |device| device.destroy();
        self.cursor_device = null;
        self.cursor.leave();
        if (self.pointer) |pointer| releasePointer(pointer);
        self.pointer = null;
        self.wheel.reset();
        if (self.pointer_focused) pointerFocusLost(backend);
    }

    if (self.seat_caps.keyboard and self.keyboard == null) {
        self.keyboard = try seat.getKeyboard();
        // repeat_info is unavailable before keyboard v4.
        self.repeat.configure(if (self.keyboard.?.getVersion() < 4) 25 else 0, 600);
        self.keyboard.?.setListener(*Backend, keyboardListener, backend);
    } else if (!self.seat_caps.keyboard) {
        if (self.keyboard) |keyboard| releaseKeyboard(keyboard);
        self.keyboard = null;
        keyboardCapabilityLost(backend);
    }
}

fn seatListener(seat: *wl.Seat, event: wl.Seat.Event, toplevel: *Surface) void {
    const backend = toplevel.backend orelse return;
    switch (event) {
        .capabilities => |ev| {
            backend.input.seat_caps = ev.capabilities;
            backend.input.updateCapabilities(seat, backend) catch {
                backend.oom = true;
            };
        },
        .name => {},
    }
}

fn pointerListener(pointer: *wl.Pointer, event: wl.Pointer.Event, backend: *Backend) void {
    handlePointerEvent(pointer.getVersion(), event, backend);
}

fn wheelAxis(axis: wl.Pointer.Axis) ?input_state.Axis {
    return switch (axis) {
        .vertical_scroll => .vertical,
        .horizontal_scroll => .horizontal,
        else => null,
    };
}

fn handlePointerEvent(version: u32, event: wl.Pointer.Event, backend: anytype) void {
    switch (event) {
        .enter => |ev| {
            backend.input.wheel.reset();
            backend.input.cursor.leave();
            backend.input.pointer_focused = ev.surface == backend.toplevel.wl_surface;
            if (!backend.input.pointer_focused) return;
            backend.input.cursor.enter(ev.serial);
            backend.input.cursor.apply(backend.input.pointer, backend.input.cursor_device);
            const win = backend.view orelse return;
            _ = win.addEventMouseMotion(.{ .pt = backend.scaling.toPhysicalPoint(ev.surface_x, ev.surface_y) }) catch {
                backend.oom = true;
            };
        },
        .leave => |ev| pointerLeave(backend, ev.surface),
        .motion => |ev| {
            if (!backend.input.pointer_focused) return;
            const win = backend.view orelse return;
            _ = win.addEventMouseMotion(.{ .pt = backend.scaling.toPhysicalPoint(ev.surface_x, ev.surface_y) }) catch {
                backend.oom = true;
            };
        },
        .button => |ev| {
            if (!backend.input.pointer_focused) return;
            backend.input.last_event_time = ev.time;
            if (ev.state == .pressed) backend.input.last_serial = ev.serial;
            const win = backend.view orelse return;
            const button = keycodes.waylandButtonToDvui(ev.button) orelse return;
            const action: dvui.Event.Mouse.Action = if (ev.state == .pressed) .press else .release;
            _ = win.addEventMouseButton(button, action) catch {
                backend.oom = true;
            };
        },
        .axis => |ev| {
            if (!backend.input.pointer_focused) return;
            const dir = wheelAxis(ev.axis) orelse return;
            backend.input.wheel.axis(dir, wl.Fixed.toDouble(ev.value));
            // v1-v4 have no frame event: dispatch the sole representation now.
            if (version < wl.Pointer.Event.frame_since_version) flushWheel(backend);
        },
        .axis_value120 => |ev| {
            if (!backend.input.pointer_focused) return;
            backend.input.wheel.value120(wheelAxis(ev.axis) orelse return, ev.value120);
        },
        .axis_discrete => |ev| {
            if (!backend.input.pointer_focused) return;
            backend.input.wheel.discrete(wheelAxis(ev.axis) orelse return, ev.discrete);
        },
        .frame => flushWheel(backend),
        else => {},
    }
}

fn flushWheel(backend: anytype) void {
    const motions = backend.input.wheel.frame();
    if (!backend.input.pointer_focused) return;
    const win = backend.view orelse return;
    for (motions, 0..) |maybe_motion, i| {
        const motion = maybe_motion orelse continue;
        const dir: dvui.enums.Direction = if (i == 0) .vertical else .horizontal;
        const mouse_type: dvui.enums.MouseType = if (motion.continuous) |raw|
            dvui.Window.mouseTypeGLFW(win.mouseWheelBatch(dir, raw))
        else
            .mouse;
        _ = win.addEventMouseWheel(motion.ticks * dvui.scroll_speed, dir, mouse_type) catch {
            backend.oom = true;
        };
    }
}

fn releasePointer(pointer: *wl.Pointer) void {
    if (pointer.getVersion() >= wl.Pointer.release_since_version) pointer.release() else pointer.destroy();
}

fn releaseKeyboard(keyboard: *wl.Keyboard) void {
    if (keyboard.getVersion() >= wl.Keyboard.release_since_version) keyboard.release() else keyboard.destroy();
}

fn pointerFocusLost(backend: anytype) void {
    backend.input.pointer_focused = false;
    backend.input.cursor.leave();
    backend.input.wheel.reset();
    const win = backend.view orelse return;
    // Update immediately: a queued Window.leave would reset a newer enter at end().
    _ = win.addEventMouseMotion(.{ .pt = .{ .x = -1, .y = -1 } }) catch {
        backend.oom = true;
    };
}

fn pointerLeave(backend: anytype, surface: ?*wl.Surface) void {
    if (surface != backend.toplevel.wl_surface) return;
    pointerFocusLost(backend);
}

fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, backend: *Backend) void {
    handleKeyboardEvent(event, backend);
}

fn keyboardCapabilityLost(backend: anytype) void {
    backend.input.repeat.configure(0, 0);
    keyboardFocusLost(backend);
}

fn syncWindowModifiers(backend: anytype) void {
    const win = backend.view orelse return;
    if (@hasField(@TypeOf(win.*), "modifiers")) {
        win.modifiers = backend.input.mod;
    }
}

fn keyboardFocusLost(backend: anytype) void {
    backend.input.keyboard_focused = false;
    backend.input.cancelRepeat();
    backend.input.mod = .none;
    syncWindowModifiers(backend);
    backend.text_input.keyboardFocusLost(backend);
}

fn handleKeyboardEvent(event: wl.Keyboard.Event, backend: anytype) void {
    switch (event) {
        .keymap => |ev| backend.input.handleKeymap(ev),
        .repeat_info => |ev| {
            backend.input.repeat.configure(ev.rate, ev.delay);
            backend.input.syncRepeat(backend) catch {
                backend.input.cancelRepeat();
                backend.oom = true;
            };
        },
        .enter => |ev| {
            backend.input.cancelRepeat();
            backend.input.keyboard_focused = ev.surface == backend.toplevel.wl_surface;
        },
        .leave => |ev| {
            if (ev.surface == backend.toplevel.wl_surface) keyboardFocusLost(backend);
        },
        .key => |ev| {
            if (!backend.input.keyboard_focused) return;
            const pressed = ev.state == .pressed;
            if (ev.state != .pressed and ev.state != .released) return;
            backend.input.last_event_time = ev.time;
            if (pressed) backend.input.last_serial = ev.serial;
            deliverKey(backend, ev.key, if (pressed) .down else .up);
            if (pressed) {
                const repeatable = if (backend.input.xkb_keymap) |keymap| keymap.keyRepeats(ev.key + 8) != 0 else false;
                backend.input.repeat.press(ev.key, repeatable, repeatNow(backend.io));
            } else backend.input.repeat.release(ev.key);
            backend.input.syncRepeat(backend) catch {
                backend.input.cancelRepeat();
                backend.oom = true;
            };
        },
        .modifiers => |ev| {
            if (!backend.input.keyboard_focused) return;
            if (backend.input.xkb_state) |state| {
                _ = state.updateMask(ev.mods_depressed, ev.mods_latched, ev.mods_locked, 0, 0, ev.group);
                backend.input.updateModifiers();
                syncWindowModifiers(backend);
            }
        },
    }
}

fn deliverKey(backend: anytype, key: u32, action: @FieldType(dvui.Event.Key, "action")) void {
    const win = backend.view orelse return;
    const sym: ?xkb.Keysym = if (backend.input.xkb_state) |state| state.keyGetOneSym(key + 8) else null;
    _ = win.addEventKey(.{ .code = keycodes.keyToDvui(key, sym), .action = action, .mod = backend.input.mod }) catch {
        backend.oom = true;
    };
    // Enabling text-input is not a keyboard grab. Keys delivered through
    // wl_keyboard were not consumed by the input method and still need XKB
    // text, including repeats. IME commits arrive separately as text batches.
    if (action == .up) return;
    if (backend.input.xkb_state) |state| {
        var buf: [64]u8 = undefined;
        const len = state.keyGetUtf8(key + 8, &buf);
        if (len > 0 and len < buf.len and keycodes.isTextInput(buf[0..len])) {
            _ = win.addEventText(.{ .text = buf[0..len] }) catch {
                backend.oom = true;
            };
        }
    }
}

fn repeatNow(io: std.Io) u64 {
    const ns = std.Io.Clock.awake.now(io).nanoseconds;
    return if (ns < 0) 0 else @intCast(ns);
}

fn cancelRepeat(self: *State) void {
    self.repeat.cancel();
    // A collected timer may still fire once; takeDue observes the cancellation.
    // If a deferred reactor mutation cannot allocate, cancellation still holds.
    if (self.repeat_source) |source| self.repeat_reactor.?.update(source, 0, null) catch {};
}

fn syncRepeat(self: *State, backend: anytype) !void {
    if (self.repeat_source) |source| {
        try self.repeat_reactor.?.update(source, 0, self.repeat.next_ns);
    } else if (self.repeat.next_ns != null) {
        const reactor = backend.reactor orelse return;
        self.repeat_source = try reactor.add(.{
            .deadline_ns = self.repeat.next_ns,
            .userdata = backend,
            .callback = repeatCallback(@TypeOf(backend)),
        });
        self.repeat_reactor = reactor;
    }
}

fn repeatCallback(comptime BackendPointer: type) *const fn (*anyopaque, Reactor.Ready) anyerror!void {
    return struct {
        fn ready(userdata: *anyopaque, event: Reactor.Ready) !void {
            const backend: BackendPointer = @ptrCast(@alignCast(userdata));
            try processRepeat(backend, event, repeatNow(backend.io));
        }
    }.ready;
}

fn processRepeat(backend: anytype, ready: Reactor.Ready, now_ns: u64) !void {
    if (!ready.timer_due) return;
    if (!backend.input.keyboard_focused or backend.view == null) {
        backend.input.cancelRepeat();
        return;
    }
    if (backend.input.repeat.takeDue(now_ns)) |key| deliverKey(backend, key, .repeat);
    backend.input.syncRepeat(backend) catch |err| {
        backend.input.cancelRepeat();
        if (err == error.OutOfMemory) backend.oom = true;
        return err;
    };
}

fn handleKeymap(self: *State, ev: @FieldType(wl.Keyboard.Event, "keymap")) void {
    self.cancelRepeat();
    defer std.Io.Threaded.closeFd(ev.fd);
    if (ev.format != .xkb_v1 or ev.size == 0) return;

    const map = std.posix.mmap(null, ev.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, ev.fd, 0) catch return;
    defer std.posix.munmap(map);

    const context = self.xkb_context orelse return;
    const keymap = xkb.Keymap.newFromBuffer(context, map.ptr, map.len, .text_v1, .no_flags) orelse return;
    const state = xkb.State.new(keymap) orelse {
        keymap.unref();
        return;
    };

    if (self.xkb_state) |old| old.unref();
    if (self.xkb_keymap) |old| old.unref();
    self.xkb_keymap = keymap;
    self.xkb_state = state;
    self.updateModifiers();
}

fn updateModifiers(self: *State) void {
    const state = self.xkb_state orelse return;
    const effective: xkb.State.Component = @fromBackingInt(@intCast(xkb.State.Component.mods_effective));
    var mods: dvui.enums.Mod = .none;
    if (state.modNameIsActive(xkb.names.mod.shift, effective) != 0) mods.combine(.lshift);
    if (state.modNameIsActive(xkb.names.mod.ctrl, effective) != 0) mods.combine(.lcontrol);
    if (state.modNameIsActive(xkb.names.mod.alt, effective) != 0) mods.combine(.lalt);
    if (state.modNameIsActive(xkb.names.mod.logo, effective) != 0) mods.combine(.lcommand);
    self.mod = mods;
}

const PointerTestWindow = struct {
    mouse_pt: dvui.Point.Physical = .{ .x = -1, .y = -1 },
    motions: usize = 0,
    fail: bool = false,

    fn addEventMouseMotion(self: *PointerTestWindow, opts: dvui.Window.AddEventMouseMotionOptions) std.mem.Allocator.Error!bool {
        if (self.fail) return error.OutOfMemory;
        self.mouse_pt = opts.pt;
        self.motions += 1;
        return false;
    }
};

const PointerTestBackend = struct {
    input: State = .{},
    view: ?*PointerTestWindow = null,
    toplevel: struct { wl_surface: *wl.Surface } = .{ .wl_surface = @ptrFromInt(0x1000) },
    oom: bool = false,
};

test "matching pointer leave clears native focus and immediately moves offscreen" {
    var window: PointerTestWindow = .{};
    var backend: PointerTestBackend = .{ .view = &window };
    backend.input.pointer_focused = true;
    _ = try window.addEventMouseMotion(.{ .pt = .{ .x = 20, .y = 10 } });
    pointerLeave(&backend, backend.toplevel.wl_surface);
    try std.testing.expect(!backend.input.pointer_focused);
    try std.testing.expectEqual(@as(f32, -1), window.mouse_pt.x);
    try std.testing.expectEqual(@as(f32, -1), window.mouse_pt.y);
    try std.testing.expectEqual(@as(usize, 2), window.motions);
    try std.testing.expect(!backend.oom);
}

test "pointer leave followed by reenter preserves the newer mouse position" {
    var window: PointerTestWindow = .{};
    var backend: PointerTestBackend = .{ .view = &window };
    backend.input.pointer_focused = true;
    _ = try window.addEventMouseMotion(.{ .pt = .{ .x = 20, .y = 10 } });
    pointerLeave(&backend, backend.toplevel.wl_surface);
    backend.input.pointer_focused = true;
    _ = try window.addEventMouseMotion(.{ .pt = .{ .x = 30, .y = 15 } });
    try std.testing.expect(backend.input.pointer_focused);
    try std.testing.expectEqual(@as(f32, 30), window.mouse_pt.x);
    try std.testing.expectEqual(@as(f32, 15), window.mouse_pt.y);
    try std.testing.expectEqual(@as(usize, 3), window.motions);
}

test "foreign surface leave preserves focus and emits no offscreen notification" {
    var window: PointerTestWindow = .{ .mouse_pt = .{ .x = 20, .y = 10 } };
    var backend: PointerTestBackend = .{ .view = &window };
    backend.input.pointer_focused = true;
    pointerLeave(&backend, @ptrFromInt(0x2000));
    pointerLeave(&backend, null);
    try std.testing.expect(backend.input.pointer_focused);
    try std.testing.expectEqual(@as(f32, 20), window.mouse_pt.x);
    try std.testing.expectEqual(@as(f32, 10), window.mouse_pt.y);
    try std.testing.expectEqual(@as(usize, 0), window.motions);
}

test "pointer capability focus loss works without a view and records enqueue OOM" {
    var backend: PointerTestBackend = .{};
    backend.input.pointer_focused = true;
    pointerFocusLost(&backend);
    try std.testing.expect(!backend.input.pointer_focused);
    try std.testing.expect(!backend.oom);
    var window: PointerTestWindow = .{ .fail = true };
    backend.view = &window;
    backend.input.pointer_focused = true;
    pointerFocusLost(&backend);
    try std.testing.expect(!backend.input.pointer_focused);
    try std.testing.expect(backend.oom);
}

test "focused pointer capability loss emits an offscreen motion notification" {
    var window: PointerTestWindow = .{ .mouse_pt = .{ .x = 20, .y = 10 } };
    var backend: PointerTestBackend = .{ .view = &window };
    backend.input.pointer_focused = true;
    pointerFocusLost(&backend);
    try std.testing.expect(!backend.input.pointer_focused);
    try std.testing.expectEqual(@as(f32, -1), window.mouse_pt.x);
    try std.testing.expectEqual(@as(f32, -1), window.mouse_pt.y);
    try std.testing.expectEqual(@as(usize, 1), window.motions);
    try std.testing.expect(!backend.oom);
}

const InputTestWindow = struct {
    keys: usize = 0,
    repeats: usize = 0,
    texts: usize = 0,
    wheels: usize = 0,
    wheel_total: f32 = 0,
    last_mod: dvui.enums.Mod = .none,
    fn addEventKey(self: *@This(), event: dvui.Event.Key) std.mem.Allocator.Error!bool {
        self.keys += 1;
        if (event.action == .repeat) self.repeats += 1;
        self.last_mod = event.mod;
        return false;
    }
    fn addEventText(self: *@This(), opts: dvui.Window.AddEventTextOptions) !bool {
        try std.testing.expectEqualStrings("a", opts.text);
        self.texts += 1;
        return false;
    }
    fn addEventMouseMotion(_: *@This(), _: dvui.Window.AddEventMouseMotionOptions) std.mem.Allocator.Error!bool {
        return false;
    }
    fn addEventMouseButton(_: *@This(), _: dvui.enums.Button, _: dvui.Event.Mouse.Action) std.mem.Allocator.Error!bool {
        return false;
    }
    fn mouseWheelBatch(_: *@This(), _: dvui.enums.Direction, raw: f32) f32 {
        return @abs(raw);
    }
    fn addEventMouseWheel(self: *@This(), value: f32, _: dvui.enums.Direction, _: dvui.enums.MouseType) std.mem.Allocator.Error!bool {
        self.wheels += 1;
        self.wheel_total += value;
        return false;
    }
};
const InputTestBackend = struct {
    io: std.Io = std.testing.io,
    input: State = .{},
    view: ?*InputTestWindow = null,
    reactor: ?*Reactor.Reactor = null,
    toplevel: struct { wl_surface: *wl.Surface } = .{ .wl_surface = @ptrFromInt(0x1000) },
    scaling: @import("scaling.zig") = .{},
    oom: bool = false,
    text_input: struct {
        active: bool = false,
        lost: usize = 0,
        fn isActive(self: *const @This()) bool {
            return self.active;
        }
        fn keyboardFocusLost(self: *@This(), _: anytype) void {
            self.lost += 1;
        }
    } = .{},
};

test "pointer cursor serial survives button input and is invalidated on foreign enter and leave" {
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window };
    const enter_event: wl.Pointer.Event = .{ .enter = .{ .serial = 41, .surface = backend.toplevel.wl_surface, .surface_x = wl.Fixed.fromInt(10), .surface_y = wl.Fixed.fromInt(10) } };
    handlePointerEvent(8, enter_event, &backend);
    try std.testing.expectEqual(@as(?u32, 41), backend.input.cursor.enter_serial);
    handlePointerEvent(8, .{ .button = .{ .serial = 99, .time = 0, .button = 0x110, .state = .pressed } }, &backend);
    try std.testing.expectEqual(@as(u32, 99), backend.input.last_serial);
    try std.testing.expectEqual(@as(?u32, 41), backend.input.cursor.enter_serial);
    handlePointerEvent(8, .{ .enter = .{ .serial = 42, .surface = @ptrFromInt(0x2000), .surface_x = wl.Fixed.fromInt(0), .surface_y = wl.Fixed.fromInt(0) } }, &backend);
    try std.testing.expectEqual(@as(?u32, null), backend.input.cursor.enter_serial);
    handlePointerEvent(8, enter_event, &backend);
    pointerLeave(&backend, backend.toplevel.wl_surface);
    try std.testing.expectEqual(@as(?u32, null), backend.input.cursor.enter_serial);
}

fn testKeyboard() !State {
    var input = try State.init();
    errdefer input.deinit();
    const keymap_text = "xkb_keymap { xkb_keycodes \"test\" { minimum=8; maximum=255; <AC01>=38; <LFSH>=50; }; xkb_types \"test\" { type \"ONE_LEVEL\" { modifiers=None; map[None]=Level1; }; }; xkb_compatibility \"test\" {}; xkb_symbols \"test\" { key <AC01> { type=\"ONE_LEVEL\", repeat=Yes, [ a ] }; key <LFSH> { type=\"ONE_LEVEL\", repeat=No, [ Shift_L ] }; }; };";
    input.xkb_keymap = xkb.Keymap.newFromString(input.xkb_context.?, keymap_text, .text_v1, .no_flags) orelse return error.TestKeymapFailed;
    input.xkb_state = xkb.State.new(input.xkb_keymap.?) orelse return error.TestStateFailed;
    input.keyboard_focused = true;
    return input;
}

fn testKey(backend: anytype, key: u32, pressed: bool) void {
    handleKeyboardEvent(.{ .key = .{ .serial = 7, .time = 11, .key = key, .state = if (pressed) .pressed else .released } }, backend);
}

test "pointer callbacks aggregate paired wheel protocols and flush legacy versions" {
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window };
    backend.input.pointer_focused = true;
    handlePointerEvent(8, .{ .axis_value120 = .{ .axis = .vertical_scroll, .value120 = 30 } }, &backend);
    handlePointerEvent(8, .{ .axis = .{ .time = 0, .axis = .vertical_scroll, .value = wl.Fixed.fromInt(10) } }, &backend);
    try std.testing.expectEqual(@as(usize, 0), window.wheels);
    handlePointerEvent(8, .frame, &backend);
    try std.testing.expectEqual(@as(usize, 1), window.wheels);
    try std.testing.expectEqual(-0.25 * dvui.scroll_speed, window.wheel_total);
    handlePointerEvent(5, .{ .axis = .{ .time = 0, .axis = .vertical_scroll, .value = wl.Fixed.fromInt(10) } }, &backend);
    handlePointerEvent(5, .{ .axis_discrete = .{ .axis = .vertical_scroll, .discrete = 1 } }, &backend);
    handlePointerEvent(5, .frame, &backend);
    try std.testing.expectEqual(@as(usize, 2), window.wheels);
    try std.testing.expectEqual(-1.25 * dvui.scroll_speed, window.wheel_total);
    handlePointerEvent(4, .{ .axis = .{ .time = 0, .axis = .vertical_scroll, .value = wl.Fixed.fromInt(10) } }, &backend);
    try std.testing.expectEqual(@as(usize, 3), window.wheels);
    handlePointerEvent(8, .{ .axis_value120 = .{ .axis = .vertical_scroll, .value120 = 120 } }, &backend);
    pointerLeave(&backend, backend.toplevel.wl_surface);
    backend.input.pointer_focused = true;
    handlePointerEvent(8, .frame, &backend);
    try std.testing.expectEqual(@as(usize, 3), window.wheels);
}

test "keyboard callbacks honor compositor repeatability keyup focus and keymap reset" {
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window, .input = try testKeyboard() };
    defer backend.input.deinit();
    handleKeyboardEvent(.{ .repeat_info = .{ .rate = 20, .delay = 300 } }, &backend);
    testKey(&backend, 42, true); // xkb says Shift is not repeatable.
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
    testKey(&backend, 30, true);
    const due = backend.input.repeat.next_ns.?;
    try processRepeat(&backend, .{ .timer_due = true }, due - 1);
    try std.testing.expectEqual(@as(usize, 0), window.repeats);
    backend.input.mod = .lcontrol;
    try processRepeat(&backend, .{ .timer_due = true }, due);
    try std.testing.expectEqual(@as(usize, 1), window.repeats);
    try std.testing.expectEqual(dvui.enums.Mod.lcontrol, window.last_mod);
    try std.testing.expectEqual(due + 50 * std.time.ns_per_ms, backend.input.repeat.next_ns.?);
    testKey(&backend, 30, false);
    try processRepeat(&backend, .{ .timer_due = true }, due + std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), window.repeats);
    testKey(&backend, 30, true);
    handleKeyboardEvent(.{ .leave = .{ .serial = 8, .surface = backend.toplevel.wl_surface } }, &backend);
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
    try std.testing.expectEqual(@as(usize, 1), backend.text_input.lost);
    backend.input.keyboard_focused = true;
    testKey(&backend, 30, true);
    // Unsupported replacement maps still revoke the old key's timer.
    const fd = std.os.linux.eventfd(0, 0);
    try std.testing.expect(std.os.linux.errno(fd) == .SUCCESS);
    handleKeyboardEvent(.{ .keymap = .{ .format = .no_keymap, .fd = @intCast(fd), .size = 0 } }, &backend);
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
    handleKeyboardEvent(.{ .repeat_info = .{ .rate = 0, .delay = 300 } }, &backend);
    testKey(&backend, 30, true);
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
}

test "reactor repeats forwarded keyboard text with text input enabled and cancels cleanup" {
    var reactor = Reactor.Reactor.init(std.testing.allocator, std.testing.io);
    defer reactor.deinit();
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window, .reactor = &reactor, .input = try testKeyboard() };
    handleKeyboardEvent(.{ .repeat_info = .{ .rate = 25, .delay = 0 } }, &backend);
    testKey(&backend, 30, true);
    try std.testing.expect(backend.input.repeat_source != null);
    try std.testing.expectEqual(@as(usize, 1), window.texts);
    backend.text_input.active = true;
    _ = try reactor.waitIncluding(-1, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), try reactor.dispatchReady(10));
    try std.testing.expectEqual(@as(usize, 1), window.repeats);
    try std.testing.expectEqual(@as(usize, 2), window.texts);
    backend.text_input.active = false;
    try processRepeat(&backend, .{ .timer_due = true }, backend.input.repeat.next_ns.?);
    try std.testing.expectEqual(@as(usize, 3), window.texts);
    // A readiness snapshot collected before keyup must not resurrect the key.
    const due = backend.input.repeat.next_ns.?;
    testKey(&backend, 30, false);
    try processRepeat(&backend, .{ .timer_due = true }, due);
    try std.testing.expectEqual(@as(usize, 2), window.repeats);
    const source = backend.input.repeat_source.?;
    backend.input.deinit();
    try std.testing.expectError(error.InvalidSource, reactor.update(source, 0, null));
}

test "keyboard capability loss cancels repeat and timer creation OOM leaves no held key" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var reactor = Reactor.Reactor.init(failing.allocator(), std.testing.io);
    defer reactor.deinit();
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window, .reactor = &reactor, .input = try testKeyboard() };
    defer backend.input.deinit();
    handleKeyboardEvent(.{ .repeat_info = .{ .rate = 25, .delay = 100 } }, &backend);
    testKey(&backend, 30, true);
    try std.testing.expect(backend.oom);
    try std.testing.expectEqual(null, backend.input.repeat_source);
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
    backend.input.repeat.press(30, true, 0);
    keyboardCapabilityLost(&backend);
    try std.testing.expect(!backend.input.keyboard_focused);
    try std.testing.expectEqual(@as(u32, 0), backend.input.repeat.rate);
    try std.testing.expectEqual(null, backend.input.repeat.next_ns);
    try std.testing.expectEqual(@as(usize, 1), backend.text_input.lost);
}

test "text input enable without IME keyboard consumption preserves plain typing" {
    var window: InputTestWindow = .{};
    var backend: InputTestBackend = .{ .view = &window, .input = try testKeyboard() };
    defer backend.input.deinit();
    backend.text_input.active = true;
    testKey(&backend, 30, true);
    try std.testing.expectEqual(@as(usize, 1), window.texts);
    testKey(&backend, 30, false);
    try std.testing.expectEqual(@as(usize, 1), window.texts);
}
