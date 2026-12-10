const std = @import("std");
const owned_text = @import("owned_text.zig");
const dvui = @import("dvui");
const wayland = @import("wayland");
const Backend = @import("../wayland.zig");
const Edit = @import("ime_edit.zig");
const Paste = @import("paste.zig");
const zwp = wayland.client.zwp;
const Allocator = std.mem.Allocator;
const State = @This();

pub const EntrySettings = struct {
    sensitive: bool = false,
    password: bool = false,
    multiline: bool = false,
};

const CursorRect = struct { x: i32, y: i32, w: i32, h: i32 };
const Surrounding = struct {
    text: [:0]u8,
    cursor: i32,
    anchor: i32,

    fn deinit(self: Surrounding, gpa: Allocator) void {
        owned_text.wipeFree(gpa, self.text);
    }

    fn eql(self: Surrounding, other: Surrounding) bool {
        return self.cursor == other.cursor and self.anchor == other.anchor and std.mem.eql(u8, self.text, other.text);
    }

    fn clone(self: Surrounding, gpa: Allocator) !Surrounding {
        return .{ .text = try gpa.dupeSentinel(u8, self.text, 0), .cursor = self.cursor, .anchor = self.anchor };
    }
};

const Registration = struct {
    id: dvui.Id,
    target: Edit.Target,
    surrounding: ?Surrounding,
    settings: EntrySettings,
    rect: dvui.Rect.Natural,
    seen: bool = true,
    external_change: bool = false,
};

pub const QueuedBatch = struct {
    event_num: u16,
    batch: Edit.Batch,
    commit: ?[]u8,
    preedit: ?[]u8,
    paste_token: ?Paste.Token = null,

    pub fn deinit(self: QueuedBatch, gpa: Allocator) void {
        if (self.commit) |text| owned_text.wipeFree(gpa, text);
        if (self.preedit) |text| owned_text.wipeFree(gpa, text);
    }
};

text_input: ?*zwp.TextInputV3 = null,
entered: bool = false,
enabled: bool = false,
focused_widget_id: ?dvui.Id = null,
commit_count: u32 = 0,
generation: u64 = 0,
serial_blocked: bool = false,
pending_commit_string: ?[]u8 = null,
preedit_string: ?[]u8 = null,
preedit_changed: bool = false,
commit_changed: bool = false,
pending_delete_before: u32 = 0,
pending_delete_after: u32 = 0,
pending_cursor_begin: i32 = 0,
pending_cursor_end: i32 = 0,
pending_invalid: bool = false,
registration: ?Registration = null,
queue: std.ArrayList(QueuedBatch) = .empty,
clipboard_scope: bool = false,
clipboard_requested: bool = false,
sent_rect: ?CursorRect = null,
sent_surrounding: ?Surrounding = null,
sent_settings: ?EntrySettings = null,

pub fn beginClipboardScope(self: *State) void {
    std.debug.assert(!self.clipboard_scope);
    self.clipboard_scope = true;
    self.clipboard_requested = false;
}

pub fn captureClipboardPaste(self: *State) bool {
    if (!self.clipboard_scope) return false;
    self.clipboard_requested = true;
    return true;
}

pub fn endClipboardScope(self: *State) bool {
    std.debug.assert(self.clipboard_scope);
    const requested = self.clipboard_requested;
    self.clipboard_scope = false;
    self.clipboard_requested = false;
    return requested;
}

// Only successful enqueue transfers text ownership; this is called before UI.
pub fn queuePaste(self: *State, backend: *Backend, token: Paste.Token, text: []u8) !void {
    const entry = self.registration orelse return error.StalePaste;
    if (!std.meta.eql(entry.target, token.target)) return error.StalePaste;
    const win = backend.view orelse return error.StalePaste;
    const focused = win.subwindows.focused() orelse return error.StalePaste;
    if (focused.focused_widget_id != entry.id) return error.StalePaste;
    try self.queue.ensureUnusedCapacity(backend.gpa, 1);
    _ = try win.addEventText(.{ .text = "", .target_id = entry.id });
    self.queue.appendAssumeCapacity(.{
        .event_num = win.event_num,
        .batch = .{ .target = token.target, .commit = text },
        .commit = text,
        .preedit = null,
        .paste_token = token,
    });
}

pub fn keyboardFocusLost(self: *State, backend: *Backend) void {
    const invalidate = self.entered or self.enabled or self.focused_widget_id != null or self.registration != null or self.queue.items.len != 0;
    self.entered = false;
    self.enabled = false;
    self.focused_widget_id = null;
    self.serial_blocked = false;
    if (invalidate) self.generation +%= 1;
    self.freePendingState(backend.gpa);
    self.clearQueue(backend.gpa);
    self.clearRegistration(backend.gpa);
    self.clearSent(backend.gpa);
}

pub fn attach(self: *State, backend: *Backend) !void {
    const manager = backend.toplevel.globals.text_input_manager orelse return;
    const seat = backend.toplevel.globals.seat orelse return;
    self.text_input = try manager.getTextInput(seat);
    self.text_input.?.setListener(*Backend, textInputListener, backend);
}

pub fn isActive(self: *const State) bool {
    return self.entered and self.enabled;
}

// Registration copies only committed editor state. No live widget is retained.
pub fn registerEntry(self: *State, backend: *Backend, id: dvui.Id, snapshot: Edit.Snapshot, settings: EntrySettings, rect: dvui.Rect.Natural, external_change: bool) !Edit.Target {
    const surrounding = if (settings.sensitive or settings.password) null else try makeSurrounding(backend.gpa, snapshot);
    const same = if (self.registration) |previous| previous.id == id and std.meta.eql(previous.settings, settings) and ((previous.surrounding != null) == (surrounding != null)) else false;
    if (!same) {
        self.generation +%= 1;
        self.clearRegistration(backend.gpa);
    }
    const target: Edit.Target = .{ .widget_id = @backingInt(id), .generation = self.generation };
    const previous_external = if (self.registration) |previous| previous.external_change else false;
    if (self.registration) |previous| {
        if (previous.surrounding) |text| text.deinit(backend.gpa);
    }
    self.registration = .{
        .id = id,
        .target = target,
        .surrounding = surrounding,
        .settings = settings,
        .rect = rect,
        .external_change = previous_external or external_change,
    };
    return target;
}

pub fn targetFor(self: *const State, id: dvui.Id) ?Edit.Target {
    const registration = self.registration orelse return null;
    return if (registration.id == id) registration.target else null;
}
/// Retire input based on surrounding text the application has replaced.
pub fn invalidateEntry(self: *State, gpa: Allocator, id: dvui.Id) void {
    const registration = if (self.registration) |*entry| entry else return;
    if (registration.id != id) return;
    self.generation +%= 1;
    registration.target.generation = self.generation;
    self.freePendingState(gpa);
    // Keep queued markers identifiable so the widget can consume them as stale.
}

pub fn markerTarget(self: *const State, event_num: u16) ?Edit.Target {
    for (self.queue.items) |queued| {
        if (queued.event_num == event_num) return queued.batch.target;
    }
    return null;
}

// The bridge owns the returned batch until it calls deinit, even for stale IDs.
pub fn takeMarker(self: *State, event_num: u16) ?QueuedBatch {
    for (self.queue.items, 0..) |queued, index| {
        if (queued.event_num == event_num) return self.queue.orderedRemove(index);
    }
    return null;
}

pub fn commitChanges(self: *State, backend: *Backend) void {
    defer self.clearQueue(backend.gpa);
    defer if (self.registration) |*registration| {
        registration.seen = false;
    };
    const focused: ?dvui.Id = blk: {
        const win = backend.view orelse break :blk null;
        break :blk if (win.subwindows.focused()) |sw| sw.focused_widget_id else null;
    };
    // Editor lifetime does not depend on IME capability or matching done serials.
    self.expireRegistration(backend.gpa, focused);
    const text_input = self.text_input orelse return;
    const win = backend.view orelse return;
    const requested = if (self.entered) win.textInputRequested() else null;
    // Mismatched done still delivers editor edits and allows disable(); only enabling/updates wait.
    if (requested) |fallback_rect| {
        if (self.serial_blocked) return;
        const registration = self.registration;
        const settings = if (registration) |entry| entry.settings else EntrySettings{};
        const rect = toCursorRect(if (registration) |entry| entry.rect else fallback_rect);
        const has_surrounding = if (registration) |entry| entry.surrounding != null else false;
        const reset = needsEnable(self.enabled, self.focused_widget_id, focused) or !settingsEqual(self.sent_settings, settings) or ((self.sent_surrounding != null) != has_surrounding);
        const surrounding = if (registration) |entry| entry.surrounding else null;
        const surrounding_changed = reset or !surroundingEqual(self.sent_surrounding, surrounding);
        const rect_changed = reset or !rectEqual(self.sent_rect, rect);
        const external = if (registration) |entry| entry.external_change else false;
        if (!reset and !surrounding_changed and !rect_changed and !external) return;
        const cached = if (surrounding_changed) blk: {
            if (surrounding) |text| break :blk text.clone(backend.gpa) catch {
                backend.oom = true;
                return;
            };
            break :blk null;
        } else null;
        if (reset) {
            self.freePendingState(backend.gpa);
            text_input.enable();
            text_input.setContentType(.{
                .sensitive_data = settings.sensitive or settings.password,
                .hidden_text = settings.password,
                .multiline = settings.multiline,
            }, if (settings.password) .password else .normal);
            self.enabled = true;
            self.focused_widget_id = focused;
        }
        if (surrounding_changed) {
            if (surrounding) |text| text_input.setSurroundingText(text.text, text.cursor, text.anchor);
            if (self.sent_surrounding) |text| text.deinit(backend.gpa);
            self.sent_surrounding = cached;
        }
        if (external) text_input.setTextChangeCause(.other) else if (surrounding_changed) text_input.setTextChangeCause(.input_method);
        if (rect_changed) text_input.setCursorRectangle(rect.x, rect.y, rect.w, rect.h);
        self.sent_settings = settings;
        self.sent_rect = rect;
        if (self.registration) |*entry| entry.external_change = false;
        text_input.commit();
        self.commit_count +%= 1;
        backend.commit_pending = true;
    } else if (self.enabled) {
        text_input.disable();
        text_input.commit();
        self.commit_count +%= 1;
        self.enabled = false;
        self.serial_blocked = false;
        self.focused_widget_id = null;
        self.generation +%= 1;
        self.clearRegistration(backend.gpa);
        self.clearSent(backend.gpa);
        self.freePendingState(backend.gpa);
        backend.commit_pending = true;
    }
}

pub fn deinit(self: *State, gpa: Allocator) void {
    if (self.text_input) |text_input| text_input.destroy();
    self.freePendingState(gpa);
    self.clearQueue(gpa);
    self.queue.deinit(gpa);
    self.clearRegistration(gpa);
    self.clearSent(gpa);
    self.* = .{};
}

fn expireRegistration(self: *State, gpa: Allocator, focused: ?dvui.Id) void {
    if (self.registration) |registration| {
        if (!registration.seen or registration.id != focused) {
            self.generation +%= 1;
            self.clearRegistration(gpa);
        }
    }
}

fn clearRegistration(self: *State, gpa: Allocator) void {
    if (self.registration) |entry| {
        if (entry.surrounding) |text| text.deinit(gpa);
    }
    self.registration = null;
}

fn clearSent(self: *State, gpa: Allocator) void {
    if (self.sent_surrounding) |text| text.deinit(gpa);
    self.sent_surrounding = null;
    self.sent_rect = null;
    self.sent_settings = null;
}

fn clearQueue(self: *State, gpa: Allocator) void {
    for (self.queue.items) |queued| queued.deinit(gpa);
    self.queue.clearRetainingCapacity();
}

fn freePendingState(self: *State, gpa: Allocator) void {
    if (self.pending_commit_string) |text| owned_text.wipeFree(gpa, text);
    if (self.preedit_string) |text| owned_text.wipeFree(gpa, text);
    self.pending_commit_string = null;
    self.preedit_string = null;
    self.preedit_changed = false;
    self.commit_changed = false;
    self.pending_delete_before = 0;
    self.pending_delete_after = 0;
    self.pending_cursor_begin = 0;
    self.pending_cursor_end = 0;
    self.pending_invalid = false;
}

fn replacePendingString(backend: *Backend, field: *?[]u8, maybe_text: ?[*:0]const u8) void {
    const text = if (maybe_text) |value| std.mem.span(value) else "";
    if (!std.unicode.utf8ValidateSlice(text)) {
        backend.text_input.pending_invalid = true;
        return;
    }
    const replacement = backend.gpa.dupe(u8, text) catch {
        backend.oom = true;
        backend.text_input.pending_invalid = true;
        return;
    };
    if (field.*) |old| owned_text.wipeFree(backend.gpa, old);
    field.* = replacement;
}

fn textInputListener(_: *zwp.TextInputV3, event: zwp.TextInputV3.Event, backend: *Backend) void {
    const self = &backend.text_input;
    switch (event) {
        .enter => |ev| {
            if (ev.surface == backend.toplevel.wl_surface) self.entered = true;
        },
        .leave => |ev| {
            if (ev.surface == backend.toplevel.wl_surface) self.keyboardFocusLost(backend);
        },
        .preedit_string => |ev| {
            self.preedit_changed = true;
            self.pending_cursor_begin = ev.cursor_begin;
            self.pending_cursor_end = ev.cursor_end;
            replacePendingString(backend, &self.preedit_string, ev.text);
        },
        .commit_string => |ev| {
            self.commit_changed = true;
            replacePendingString(backend, &self.pending_commit_string, ev.text);
        },
        .delete_surrounding_text => |ev| {
            self.pending_delete_before = ev.before_length;
            self.pending_delete_after = ev.after_length;
        },
        .done => |ev| {
            self.serial_blocked = !serialMatches(self.commit_count, ev.serial);
            self.applyPendingState(backend);
        },
    }
}

fn applyPendingState(self: *State, backend: *Backend) void {
    defer self.freePendingState(backend.gpa);
    if (self.pending_invalid or !self.isActive()) return;
    if (!self.commit_changed and !self.preedit_changed and self.pending_delete_before == 0 and self.pending_delete_after == 0) return;
    const win = backend.view orelse return;
    if (self.registration) |entry| {
        self.queue.ensureUnusedCapacity(backend.gpa, 1) catch {
            backend.oom = true;
            return;
        };
        _ = win.addEventText(.{ .text = "", .target_id = entry.id }) catch {
            backend.oom = true;
            return;
        };
        self.queue.appendAssumeCapacity(.{
            .event_num = win.event_num,
            .batch = .{
                .target = entry.target,
                .commit = if (self.commit_changed) self.pending_commit_string else null,
                .preedit = if (self.preedit_changed) self.preedit_string else null,
                .delete_before = self.pending_delete_before,
                .delete_after = self.pending_delete_after,
                .cursor_begin = self.pending_cursor_begin,
                .cursor_end = self.pending_cursor_end,
            },
            .commit = self.pending_commit_string,
            .preedit = self.preedit_string,
        });
        self.pending_commit_string = null;
        self.preedit_string = null;
    } else if (self.pending_commit_string) |text| {
        // Unwrapped DVUI entries retain finalized-text-only compatibility.
        _ = win.addEventText(.{ .text = text, .target_id = self.focused_widget_id }) catch {
            backend.oom = true;
        };
    }
}

fn makeSurrounding(gpa: Allocator, snapshot: Edit.Snapshot) !?Surrounding {
    if (!std.unicode.utf8ValidateSlice(snapshot.text) or snapshot.cursor > snapshot.text.len or snapshot.anchor > snapshot.text.len) return error.InvalidSelection;
    if ((snapshot.cursor < snapshot.text.len and snapshot.text[snapshot.cursor] & 0xc0 == 0x80) or (snapshot.anchor < snapshot.text.len and snapshot.text[snapshot.anchor] & 0xc0 == 0x80)) return error.InvalidSelection;
    const lo = @min(snapshot.cursor, snapshot.anchor);
    const hi = @max(snapshot.cursor, snapshot.anchor);
    if (hi - lo > 4000 or std.mem.findScalar(u8, snapshot.text, 0) != null) return null;
    var start = lo -| ((4000 - (hi - lo)) / 2);
    while (start < lo and snapshot.text[start] & 0xc0 == 0x80) start += 1;
    var end = @min(snapshot.text.len, start +| 4000);
    while (end < snapshot.text.len and end > hi and snapshot.text[end] & 0xc0 == 0x80) end -= 1;
    if (end < hi) return null;
    return .{ .text = try gpa.dupeSentinel(u8, snapshot.text[start..end], 0), .cursor = @intCast(snapshot.cursor - start), .anchor = @intCast(snapshot.anchor - start) };
}

fn toCursorRect(rect: dvui.Rect.Natural) CursorRect {
    return .{ .x = @intFromFloat(@floor(rect.x)), .y = @intFromFloat(@floor(rect.y)), .w = @intFromFloat(@ceil(rect.w)), .h = @intFromFloat(@ceil(rect.h)) };
}

fn needsEnable(enabled: bool, previous: ?dvui.Id, next: ?dvui.Id) bool {
    return !enabled or previous != next;
}

fn serialMatches(commits: u32, serial: u32) bool {
    return commits == serial;
}

fn rectEqual(previous: ?CursorRect, next: CursorRect) bool {
    const old = previous orelse return false;
    return std.meta.eql(old, next);
}

fn settingsEqual(previous: ?EntrySettings, next: EntrySettings) bool {
    const old = previous orelse return false;
    return std.meta.eql(old, next);
}

fn surroundingEqual(previous: ?Surrounding, next: ?Surrounding) bool {
    if (previous) |old| return if (next) |new| old.eql(new) else false;
    return next == null;
}

test "unchanged text field preserves IME composition" {
    const field: dvui.Id = @fromBackingInt(@intCast(1));
    try std.testing.expect(!needsEnable(true, field, field));
    try std.testing.expect(needsEnable(true, field, @fromBackingInt(@intCast(2))));
}

test "done acknowledgment mismatch and wrapping counts" {
    try std.testing.expect(!serialMatches(3, 2));
    try std.testing.expect(serialMatches(3, 3));
    try std.testing.expect(serialMatches(0, 0));
    try std.testing.expect(!serialMatches(0, std.math.maxInt(u32)));
}

test "marker queue preserves original target despite event retargeting" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    const target: Edit.Target = .{ .widget_id = 1, .generation = 4 };
    try state.queue.append(std.testing.allocator, .{ .event_num = 7, .batch = .{ .target = target }, .commit = null, .preedit = null });
    try std.testing.expectEqual(target, state.markerTarget(7).?);
    try std.testing.expect(state.takeMarker(6) == null);
    const marker = state.takeMarker(7).?;
    defer marker.deinit(std.testing.allocator);
    try std.testing.expectEqual(target, marker.batch.target);
    try std.testing.expect(state.takeMarker(7) == null);
}

test "surrounding window contains selection and respects UTF8 byte limit" {
    var text: [5000]u8 = @splat('a');
    const snapshot: Edit.Snapshot = .{ .text = &text, .cursor = 2500, .anchor = 2600 };
    const result = (try makeSurrounding(std.testing.allocator, snapshot)).?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.text.len <= 4000);
    try std.testing.expectEqual(@as(i32, 100), result.anchor - result.cursor);
    try std.testing.expect((try makeSurrounding(std.testing.allocator, .{ .text = &text, .cursor = 0, .anchor = 5000 })) == null);
}

test "surrounding window keeps complete UTF8 codepoints" {
    var text: [6000]u8 = undefined;
    for (0..2000) |index| @memcpy(text[index * 3 ..][0..3], &[_]u8{ 0xe2, 0x82, 0xac });
    const result = (try makeSurrounding(std.testing.allocator, .{ .text = &text, .cursor = 3000, .anchor = 3003 })).?;
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.text.len <= 4000);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result.text));
    try std.testing.expectEqual(@as(i32, 3), result.anchor - result.cursor);
    try std.testing.expectEqual(@as(i32, 0), @mod(result.cursor, 3));
    try std.testing.expectError(error.InvalidSelection, makeSurrounding(std.testing.allocator, .{ .text = &text, .cursor = 1, .anchor = 0 }));
}

test "surrounding publication survives allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, surroundingAllocationCase, .{});
}

fn surroundingAllocationCase(gpa: Allocator) !void {
    const result = (try makeSurrounding(gpa, .{ .text = "committed context", .cursor = 9, .anchor = 9 })).?;
    defer result.deinit(gpa);
    const copy = try result.clone(gpa);
    defer copy.deinit(gpa);
    try std.testing.expect(result.eql(copy));
}

test "clipboard intent is captured only inside one entry initialization scope" {
    var state: State = .{};
    try std.testing.expect(!state.captureClipboardPaste());
    state.beginClipboardScope();
    try std.testing.expect(state.captureClipboardPaste());
    try std.testing.expect(state.captureClipboardPaste());
    try std.testing.expect(state.endClipboardScope());
    try std.testing.expect(!state.captureClipboardPaste());
    state.beginClipboardScope();
    try std.testing.expect(!state.endClipboardScope());
}

test "owned paste marker keeps original token and frees after every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pasteMarkerAllocationCase, .{});
}

fn pasteMarkerAllocationCase(gpa: Allocator) !void {
    var state: State = .{};
    defer state.deinit(gpa);
    const token: Paste.Token = .{ .target = .{ .widget_id = 42, .generation = 3 }, .revision = 7 };
    const text = try gpa.dupe(u8, "clipboard");
    var transferred = false;
    defer if (!transferred) gpa.free(text);
    try state.queue.append(gpa, .{ .event_num = 7, .batch = .{ .target = token.target, .commit = text }, .commit = text, .preedit = null, .paste_token = token });
    transferred = true;
    try std.testing.expect(state.takeMarker(6) == null);
    const queued = state.takeMarker(7).?;
    defer queued.deinit(gpa);
    try std.testing.expect(queued.paste_token.?.matches(token));
    try std.testing.expectEqualStrings("clipboard", queued.batch.commit.?);
    try std.testing.expect(state.takeMarker(7) == null);
}

test "keyboard leave without IME clears owned focus state and invalidates reentry" {
    const gpa = std.testing.allocator;
    var backend: Backend = undefined;
    backend.gpa = gpa;
    var state: State = .{};
    defer state.deinit(gpa);
    const id: dvui.Id = @fromBackingInt(@intCast(42));
    const snapshot: Edit.Snapshot = .{ .text = "abc", .cursor = 2, .anchor = 1 };
    const target = try state.registerEntry(&backend, id, snapshot, .{ .multiline = true }, .{}, false);
    const commit = try gpa.dupe(u8, "clipboard");
    var owned: ?[]u8 = commit;
    defer if (owned) |text| gpa.free(text);
    try state.queue.append(gpa, .{ .event_num = 7, .batch = .{ .target = target, .commit = commit }, .commit = commit, .preedit = null, .paste_token = .{ .target = target, .revision = 7 } });
    owned = null;
    state.pending_commit_string = try gpa.dupe(u8, "pending");
    state.preedit_string = try gpa.dupe(u8, "marked");
    state.commit_changed = true;
    state.preedit_changed = true;
    state.serial_blocked = true;
    state.sent_surrounding = try makeSurrounding(gpa, snapshot);
    try std.testing.expect(state.text_input == null);
    state.keyboardFocusLost(&backend);
    try std.testing.expectEqual(target.generation +% 1, state.generation);
    try std.testing.expect(state.targetFor(id) == null);
    try std.testing.expect(state.markerTarget(7) == null);
    try std.testing.expect(state.pending_commit_string == null and state.preedit_string == null and state.sent_surrounding == null);
    try std.testing.expect(!state.entered and !state.enabled and !state.serial_blocked and !state.commit_changed and !state.preedit_changed);
    const generation = state.generation;
    state.keyboardFocusLost(&backend);
    try std.testing.expectEqual(generation, state.generation);
    const next = try state.registerEntry(&backend, id, snapshot, .{ .multiline = true }, .{}, false);
    try std.testing.expect(next.generation != target.generation);
}

test "unseen entry expires without IME even when the same field remains focused" {
    const gpa = std.testing.allocator;
    var backend: Backend = undefined;
    backend.gpa = gpa;
    var state: State = .{};
    defer state.deinit(gpa);
    const id: dvui.Id = @fromBackingInt(@intCast(42));
    const snapshot: Edit.Snapshot = .{ .text = "abc", .cursor = 2, .anchor = 1 };
    const target = try state.registerEntry(&backend, id, snapshot, .{}, .{}, false);
    state.expireRegistration(gpa, id);
    try std.testing.expectEqual(target, state.targetFor(id).?);
    state.registration.?.seen = false;
    state.expireRegistration(gpa, id);
    try std.testing.expect(state.targetFor(id) == null);
    try std.testing.expectEqual(target.generation +% 1, state.generation);
    const expired = state.generation;
    state.expireRegistration(gpa, id);
    try std.testing.expectEqual(expired, state.generation);
    const next = try state.registerEntry(&backend, id, snapshot, .{}, .{}, false);
    try std.testing.expect(next.generation != target.generation);
}

test "end frame without IME invalidates unfocused registration before protocol return" {
    const gpa = std.testing.allocator;
    var backend: Backend = undefined;
    backend.gpa = gpa;
    backend.view = null;
    backend.commit_pending = false;
    var state: State = .{};
    defer state.deinit(gpa);
    const id: dvui.Id = @fromBackingInt(@intCast(42));
    const snapshot: Edit.Snapshot = .{ .text = "abc", .cursor = 2, .anchor = 1 };
    const target = try state.registerEntry(&backend, id, snapshot, .{}, .{}, false);
    const commit = try gpa.dupe(u8, "clipboard");
    var owned: ?[]u8 = commit;
    defer if (owned) |text| gpa.free(text);
    try state.queue.append(gpa, .{ .event_num = 7, .batch = .{ .target = target, .commit = commit }, .commit = commit, .preedit = null, .paste_token = .{ .target = target, .revision = 7 } });
    owned = null;
    state.serial_blocked = true;
    state.commit_count = 11;
    try std.testing.expect(state.text_input == null);
    state.commitChanges(&backend);
    try std.testing.expect(state.targetFor(id) == null);
    try std.testing.expect(state.markerTarget(7) == null);
    try std.testing.expectEqual(target.generation +% 1, state.generation);
    try std.testing.expectEqual(@as(u32, 11), state.commit_count);
    try std.testing.expect(state.serial_blocked);
    try std.testing.expect(!backend.commit_pending);
    const next = try state.registerEntry(&backend, id, snapshot, .{}, .{}, false);
    try std.testing.expect(next.generation != target.generation);
}
