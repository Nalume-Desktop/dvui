const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const xdg = wayland.client.xdg;
const Surface = @import("surface.zig");

pub const Error = error{
    Unavailable,
    InvalidGeometry,
    InvalidParent,
    ParentClosed,
    CrossDisplay,
    InvalidGrab,
    AlreadyAssigned,
    NotAttached,
    PopupClosed,
};

pub const Kind = enum { menu, tooltip };
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };
pub const Offset = struct { x: i32 = 0, y: i32 = 0 };
pub const Grab = struct {
    seat: *wl.Seat,
    /// A real button/key/touch-down serial from this seat, never a fabricated zero.
    serial: u32,
};

pub const Geometry = struct {
    width: i32,
    height: i32,
    anchor_rect: Rect,
    anchor: xdg.Positioner.Anchor = .bottom_left,
    gravity: xdg.Positioner.Gravity = .bottom_right,
    constraint_adjustment: xdg.Positioner.ConstraintAdjustment = .{
        .slide_x = true,
        .slide_y = true,
        .flip_x = true,
        .flip_y = true,
    },
    offset: Offset = .{},
    reactive: bool = false,
};

pub const Options = struct {
    parent: *Surface,
    /// All sizes, rectangles, and offsets are logical surface-local coordinates.
    width: i32,
    height: i32,
    anchor_rect: Rect,
    anchor: xdg.Positioner.Anchor = .bottom_left,
    gravity: xdg.Positioner.Gravity = .bottom_right,
    constraint_adjustment: xdg.Positioner.ConstraintAdjustment = .{
        .slide_x = true,
        .slide_y = true,
        .flip_x = true,
        .flip_y = true,
    },
    offset: Offset = .{},
    kind: Kind = .menu,
    grab: ?Grab = null,
    reactive: bool = false,

    pub fn geometry(self: Options) Geometry {
        return .{
            .width = self.width,
            .height = self.height,
            .anchor_rect = self.anchor_rect,
            .anchor = self.anchor,
            .gravity = self.gravity,
            .constraint_adjustment = self.constraint_adjustment,
            .offset = self.offset,
            .reactive = self.reactive,
        };
    }
};

/// Pure capability/lifetime snapshot: validation never calls a native proxy.
pub const ParentState = struct {
    same_display: bool = true,
    alive: bool = true,
    kind: enum { window, layer, popup, invalid } = .window,
    popup_grabbed: bool = false,
    layer_keyboard_interactivity: wayland.client.zwlr.LayerSurfaceV1.KeyboardInteractivity = .none,
    seat_matches: bool = true,
    wm_base_version: u32 = 1,
};

pub fn validateGeometry(geometry: Geometry) Error!void {
    const rect = geometry.anchor_rect;
    if (geometry.width <= 0 or geometry.height <= 0 or rect.width <= 0 or rect.height <= 0)
        return error.InvalidGeometry;
    const right = @as(i64, rect.x) + rect.width;
    const bottom = @as(i64, rect.y) + rect.height;
    if (right > std.math.maxInt(i32) or bottom > std.math.maxInt(i32))
        return error.InvalidGeometry;
    const constraints: u32 = @bitCast(geometry.constraint_adjustment);
    if (constraints & ~@as(u32, 0x3f) != 0) return error.InvalidGeometry;
}

/// The protocol requires the anchor rectangle to stay inside parent geometry.
pub fn validateAnchorRect(geometry: Geometry, parent_width: f64, parent_height: f64) Error!void {
    try validateGeometry(geometry);
    const rect = geometry.anchor_rect;
    const right: f64 = @floatFromInt(@as(i64, rect.x) + rect.width);
    const bottom: f64 = @floatFromInt(@as(i64, rect.y) + rect.height);
    if (rect.x < 0 or rect.y < 0 or !(right <= parent_width and bottom <= parent_height))
        return error.InvalidGeometry;
}

pub fn validateVersion(version: u32, reactive: bool, reposition: bool) Error!void {
    if (version < 1) return error.Unavailable;
    if (reactive and version < xdg.Positioner.set_reactive_since_version) return error.Unavailable;
    if (reposition and version < xdg.Popup.reposition_since_version) return error.Unavailable;
}

pub fn validate(geometry: Geometry, kind: Kind, grab_serial: ?u32, parent: ParentState) Error!void {
    try validateGeometry(geometry);
    if (!parent.same_display) return error.CrossDisplay;
    if (!parent.alive) return error.ParentClosed;
    if (parent.kind == .invalid) return error.InvalidParent;
    try validateVersion(parent.wm_base_version, geometry.reactive, false);
    if (kind == .tooltip and parent.layer_keyboard_interactivity == .exclusive) return error.Unavailable;
    if (grab_serial) |serial| {
        if (kind == .tooltip or serial == 0 or !parent.seat_matches) return error.InvalidGrab;
        if (parent.kind == .popup and !parent.popup_grabbed) return error.InvalidGrab;
    }
}

/// Surface owns xdg_surface and the initial null-buffer commit/configure ack.
/// Manager must keep parent pointers live and destroy descendants topmost-first,
/// before their parent, including after popup_done or a parent close request.
/// Manager/caller also proves input serial provenance and the topmost grab chain;
/// a nonzero serial alone cannot prove it originated from a valid user action.
pub const Role = struct {
    pub const Configure = struct { x: i32, y: i32, width: i32, height: i32 };
    popup: *xdg.Popup,
    parent: *Surface,
    native: ?*Surface = null,
    kind: Kind,
    grabbed: bool,
    x: i32 = 0,
    y: i32 = 0,
    width: i32,
    height: i32,
    dismissed: bool = false,
    repositioned_token: ?u32 = null,
    // A reposition token becomes effective only at xdg_surface.configure.
    configured_reposition_token: ?u32 = null,
    pending_configure: ?Configure = null,

    pub fn init(native: *Surface, opts: Options) !Role {
        if (native == opts.parent) return error.InvalidParent;
        const factory = native.globals.wm_base orelse return error.Unavailable;
        try validate(opts.geometry(), opts.kind, if (opts.grab) |grab| grab.serial else null, .{
            .same_display = native.globals.display == opts.parent.globals.display,
            .alive = parentAlive(opts.parent),
            .kind = switch (opts.parent.surface_role) {
                .window => if (opts.parent.xdg_surface != null and opts.parent.xdg_toplevel != null) .window else .invalid,
                .layer => if (opts.parent.layer_surface != null) .layer else .invalid,
                .popup => if (opts.parent.xdg_surface != null and opts.parent.popup_role != null) .popup else .invalid,
            },
            .popup_grabbed = if (opts.parent.popup_role) |role| role.grabbed and !role.dismissed else false,
            .layer_keyboard_interactivity = layerKeyboardInteractivity(opts.parent),
            .seat_matches = if (opts.grab) |grab| opts.parent.globals.seat == grab.seat else true,
            .wm_base_version = factory.getVersion(),
        });
        const parent_size = opts.parent.backend.?.scaling.size_natural;
        try validateAnchorRect(opts.geometry(), parent_size.w, parent_size.h);
        if (native.xdg_surface != null or native.xdg_toplevel != null or native.layer_surface != null)
            return error.AlreadyAssigned;

        const positioner = try createPositioner(factory, opts.geometry());
        defer positioner.destroy();
        const xdg_surface = try factory.getXdgSurface(native.wl_surface);
        errdefer xdg_surface.destroy();
        // Layer-shell establishes the parent through get_popup before any commit.
        const parent_xdg = if (opts.parent.layer_surface != null) null else opts.parent.xdg_surface;
        const popup = try xdg_surface.getPopup(parent_xdg, positioner);
        if (opts.parent.layer_surface) |layer| layer.getPopup(popup);
        if (opts.grab) |grab| popup.grab(grab.seat, grab.serial);
        native.xdg_surface = xdg_surface;
        return .{
            .popup = popup,
            .parent = opts.parent,
            .kind = opts.kind,
            .grabbed = opts.grab != null,
            .width = opts.width,
            .height = opts.height,
        };
    }

    /// Called exactly once after Surface is moved into its stable heap allocation,
    /// before Surface commits initial state. No listener ever points at init locals.
    pub fn attach(self: *Role, native: *Surface) void {
        std.debug.assert(self.native == null);
        self.native = native;
        self.popup.setListener(*Role, listener, self);
    }

    pub fn reposition(self: *Role, geometry: Geometry, token: u32) !void {
        const native = self.native orelse return error.NotAttached;
        if (self.dismissed) return error.PopupClosed;
        if (!parentAlive(self.parent)) return error.ParentClosed;
        if (native.globals.display != self.parent.globals.display) return error.CrossDisplay;
        try validateGeometry(geometry);
        const factory = native.globals.wm_base orelse return error.Unavailable;
        try validateVersion(factory.getVersion(), geometry.reactive, true);
        try validateVersion(self.popup.getVersion(), false, true);
        const parent_size = self.parent.backend.?.scaling.size_natural;
        try validateAnchorRect(geometry, parent_size.w, parent_size.h);
        const positioner = try createPositioner(factory, geometry);
        defer positioner.destroy();
        self.popup.reposition(positioner, token);
    }

    /// Must precede destruction of Surface.xdg_surface and all parent proxies.
    pub fn deinit(self: *Role) void {
        self.native = null;
        self.popup.destroy();
    }

    fn stageConfigure(self: *Role, configure: Configure) void {
        self.pending_configure = configure;
    }

    // Only Surface calls this, after acknowledging the final xdg_surface.configure.
    pub fn applyPendingConfigure(self: *Role) ?Configure {
        const configure = self.pending_configure orelse return null;
        self.pending_configure = null;
        self.x = configure.x;
        self.y = configure.y;
        self.width = configure.width;
        self.height = configure.height;
        self.configured_reposition_token = self.repositioned_token;
        return configure;
    }

    fn listener(_: *xdg.Popup, event: xdg.Popup.Event, self: *Role) void {
        switch (event) {
            .configure => |configure| self.stageConfigure(.{
                .x = configure.x,
                .y = configure.y,
                .width = configure.width,
                .height = configure.height,
            }),
            .popup_done => {
                self.dismissed = true;
                if (self.native) |native| {
                    if (native.backend) |backend| backend.close_requested = true;
                }
            },
            .repositioned => |repositioned| self.repositioned_token = repositioned.token,
        }
    }
};

fn parentAlive(parent: *Surface) bool {
    var ancestor = parent;
    while (true) {
        const backend = ancestor.backend orelse return false;
        if (backend.close_requested) return false;
        if (ancestor.popup_role) |role| {
            if (role.dismissed) return false;
        }
        switch (ancestor.surface_role) {
            .window, .layer => return true,
            .popup => |opts| ancestor = opts.parent,
        }
    }
}

fn layerKeyboardInteractivity(parent: *Surface) wayland.client.zwlr.LayerSurfaceV1.KeyboardInteractivity {
    var ancestor = parent;
    while (true) {
        switch (ancestor.surface_role) {
            .window => return .none,
            .layer => |opts| return opts.keyboard_interactivity,
            .popup => |opts| ancestor = opts.parent,
        }
    }
}

fn createPositioner(factory: *xdg.WmBase, geometry: Geometry) !*xdg.Positioner {
    try validateGeometry(geometry);
    try validateVersion(factory.getVersion(), geometry.reactive, false);
    const positioner = try factory.createPositioner();
    errdefer positioner.destroy();
    try validateVersion(positioner.getVersion(), geometry.reactive, false);
    positioner.setSize(geometry.width, geometry.height);
    const rect = geometry.anchor_rect;
    positioner.setAnchorRect(rect.x, rect.y, rect.width, rect.height);
    positioner.setAnchor(geometry.anchor);
    positioner.setGravity(geometry.gravity);
    positioner.setConstraintAdjustment(geometry.constraint_adjustment);
    positioner.setOffset(geometry.offset.x, geometry.offset.y);
    if (geometry.reactive) positioner.setReactive();
    return positioner;
}

const test_geometry: Geometry = .{
    .width = 240,
    .height = 120,
    .anchor_rect = .{ .x = 8, .y = 12, .width = 32, .height = 20 },
};

test "popup geometry is explicit positive logical size" {
    try validateGeometry(test_geometry);
    var geometry = test_geometry;
    geometry.width = 0;
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.height = -1;
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.anchor_rect.width = 0;
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.anchor_rect.height = -1;
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.anchor_rect.x = std.math.maxInt(i32);
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.anchor_rect.y = std.math.maxInt(i32);
    try std.testing.expectError(error.InvalidGeometry, validateGeometry(geometry));
    geometry = test_geometry;
    geometry.anchor_rect.x = -20;
    geometry.offset = .{ .x = -4, .y = 6 };
    try validateGeometry(geometry);
}

test "popup reactive and reposition requests require negotiated version three" {
    try validateVersion(1, false, false);
    try validateVersion(3, true, true);
    try std.testing.expectError(error.Unavailable, validateVersion(0, false, false));
    try std.testing.expectError(error.Unavailable, validateVersion(2, true, false));
    try std.testing.expectError(error.Unavailable, validateVersion(2, false, true));
}

test "popup anchor stays inside logical parent geometry" {
    try validateAnchorRect(test_geometry, 40, 32);
    try std.testing.expectError(error.InvalidGeometry, validateAnchorRect(test_geometry, 39, 32));
    try std.testing.expectError(error.InvalidGeometry, validateAnchorRect(test_geometry, 40, 31));
    try std.testing.expectError(error.InvalidGeometry, validateAnchorRect(test_geometry, 0, 0));
    var geometry = test_geometry;
    geometry.anchor_rect.x = -1;
    try std.testing.expectError(error.InvalidGeometry, validateAnchorRect(geometry, 640, 480));
    geometry = test_geometry;
    geometry.anchor_rect.y = -1;
    try std.testing.expectError(error.InvalidGeometry, validateAnchorRect(geometry, 640, 480));
}

test "popup validates connection parent lifetime and role without native actions" {
    try validate(test_geometry, .menu, null, .{});
    try std.testing.expectError(error.CrossDisplay, validate(test_geometry, .menu, null, .{ .same_display = false }));
    try std.testing.expectError(error.ParentClosed, validate(test_geometry, .menu, null, .{ .alive = false }));
    try std.testing.expectError(error.InvalidParent, validate(test_geometry, .menu, null, .{ .kind = .invalid }));
}

test "popup menu grab requires real seat serial and grabbed popup parent" {
    try validate(test_geometry, .menu, 17, .{});
    try validate(test_geometry, .menu, 17, .{ .kind = .layer });
    try validate(test_geometry, .menu, 17, .{ .kind = .popup, .popup_grabbed = true });
    try std.testing.expectError(error.InvalidGrab, validate(test_geometry, .menu, 0, .{}));
    try std.testing.expectError(error.InvalidGrab, validate(test_geometry, .menu, 17, .{ .seat_matches = false }));
    try std.testing.expectError(error.InvalidGrab, validate(test_geometry, .menu, 17, .{ .kind = .popup }));
}

test "popup tooltips allow on-demand parents but reject grabs and exclusive layers" {
    try validate(test_geometry, .tooltip, null, .{});
    try validate(test_geometry, .tooltip, null, .{ .kind = .layer });
    try validate(test_geometry, .tooltip, null, .{ .kind = .layer, .layer_keyboard_interactivity = .on_demand });
    try std.testing.expectError(error.InvalidGrab, validate(test_geometry, .tooltip, 17, .{}));
    try std.testing.expectError(error.Unavailable, validate(test_geometry, .tooltip, null, .{ .layer_keyboard_interactivity = .exclusive }));
}

test "popup role geometry stays unchanged until the final configure boundary" {
    var role: Role = .{ .popup = undefined, .parent = undefined, .kind = .menu, .grabbed = false, .width = 240, .height = 48 };
    role.stageConfigure(.{ .x = 10, .y = 20, .width = 240, .height = 112 });
    try std.testing.expectEqual(@as(i32, 48), role.height);
    try std.testing.expectEqual(@as(i32, 0), role.x);
    try std.testing.expectEqual(@as(i32, 0), role.y);
    const applied = role.applyPendingConfigure().?;
    try std.testing.expectEqual(@as(i32, 112), applied.height);
    try std.testing.expectEqual(@as(i32, 112), role.height);
    try std.testing.expectEqual(@as(i32, 10), role.x);
    try std.testing.expectEqual(@as(i32, 20), role.y);
    try std.testing.expect(role.pending_configure == null);
    try std.testing.expect(role.applyPendingConfigure() == null);
}

test "popup configure role events coalesce without making a reposition token effective" {
    var role: Role = .{ .popup = undefined, .parent = undefined, .kind = .menu, .grabbed = false, .width = 240, .height = 48 };
    role.repositioned_token = 7;
    try std.testing.expectEqual(@as(?u32, null), role.configured_reposition_token);
    role.stageConfigure(.{ .x = 10, .y = 20, .width = 240, .height = 112 });
    role.stageConfigure(.{ .x = 11, .y = 22, .width = 230, .height = 160 });
    try std.testing.expectEqual(@as(i32, 48), role.height);
    try std.testing.expectEqual(@as(i32, 240), role.width);
    try std.testing.expectEqual(@as(?u32, null), role.configured_reposition_token);
    _ = role.applyPendingConfigure().?;
    try std.testing.expectEqual(@as(i32, 160), role.height);
    try std.testing.expectEqual(@as(i32, 230), role.width);
    try std.testing.expectEqual(@as(i32, 11), role.x);
    try std.testing.expectEqual(@as(i32, 22), role.y);
    try std.testing.expectEqual(@as(?u32, 7), role.repositioned_token);
    try std.testing.expectEqual(@as(?u32, 7), role.configured_reposition_token);
    role.repositioned_token = 8;
    try std.testing.expectEqual(@as(?u32, 7), role.configured_reposition_token);
    try std.testing.expect(role.applyPendingConfigure() == null);
    role.stageConfigure(.{ .x = 11, .y = 22, .width = 230, .height = 170 });
    _ = role.applyPendingConfigure().?;
    try std.testing.expectEqual(@as(?u32, 8), role.configured_reposition_token);
}
