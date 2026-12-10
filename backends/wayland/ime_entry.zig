const std = @import("std");
const owned_text = @import("owned_text.zig");
const dvui = @import("dvui");
const Backend = @import("../wayland.zig");
const Native = @import("text_input.zig");
const Edit = @import("ime_edit.zig");
const Paste = @import("paste.zig");
const Allocator = std.mem.Allocator;

pub const Settings = struct { sensitive: bool = false };

// Keep one State per entry. It owns bytes, never a frame-local widget pointer.
pub const State = struct {
    editor: ?Edit = null,
    external_change: bool = false,
    revision: u64 = 0,
    clipboard_requested: bool = false,

    pub fn deinit(self: *State, gpa: Allocator) void {
        if (self.editor) |*editor| editor.deinit(gpa);
        self.* = .{};
    }

    pub fn initEntry(self: *State, backend: *Backend, src: std.builtin.SourceLocation, init_opts: dvui.TextEntryWidget.InitOptions, opts: dvui.Options) *dvui.TextEntryWidget {
        const entry = dvui.widgetAlloc(dvui.TextEntryWidget);
        comptime {
            if (!@hasDecl(dvui.TextEntryWidget, "zushell_clipboard_empty_noop_patch")) @compileError("IME entry clipboard scope requires the DVUI empty-paste guard");
            if (!dvui.TextEntryWidget.zushell_clipboard_empty_noop_patch) @compileError("DVUI empty-paste guard is inactive");
        }
        var widget_opts = init_opts;
        var selection: ?Edit.Selection = null;
        if (init_opts.password_char == null and init_opts.text == .buffer) {
            // Keep display bytes separate from the caller's committed buffer.
            const committed = init_opts.text.buffer;
            const id = dvui.parentGet().extendId(src, opts.idExtra());
            const display = self.displayText(backend, id, std.mem.sliceTo(committed, 0), committed.len, &selection);
            const buffer = dvui.currentWindow().arena().alloc(u8, committed.len) catch @panic("out of memory");
            @memcpy(buffer[0..display.len], display);
            @memset(buffer[display.len..], 0);
            widget_opts.text = .{ .buffer = buffer };
        }
        backend.text_input.beginClipboardScope();
        entry.init(src, widget_opts, opts);
        self.clipboard_requested = backend.text_input.endClipboardScope();
        if (selection) |value| setWidgetSelection(entry, value);
        return entry;
    }

    /// Import the authoritative field value before exposing any display text.
    fn displayText(self: *State, backend: *Backend, id: dvui.Id, committed: []const u8, limit: usize, reset_selection: *?Edit.Selection) []const u8 {
        const editor = if (self.editor) |*value| value else return committed;
        if (editor.target.widget_id != @backingInt(id)) return committed;
        const snapshot = editor.snapshot();
        if (std.mem.eql(u8, committed, snapshot.text) and editor.text.len <= limit) return editor.text;

        self.advanceRevision();
        backend.text_input.invalidateEntry(backend.gpa, id);
        self.external_change = true;
        const selection: Edit.Selection = .{
            .cursor = Edit.floorBoundary(committed, snapshot.cursor),
            .anchor = Edit.floorBoundary(committed, snapshot.anchor),
        };
        editor.capacity = limit;
        editor.reset(backend.gpa, committed, selection, editor.target) catch |err| {
            noteError(backend, err);
            editor.deinit(backend.gpa);
            self.editor = null;
        };
        reset_selection.* = selection;
        return committed;
    }

    pub fn composing(self: *const State) bool {
        return if (self.editor) |editor| editor.composition != null else false;
    }

    pub fn drawEntry(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget, settings: Settings) void {
        self.reconcile(backend, entry) catch |err| noteError(backend, err);
        if (self.editor) |editor| {
            if (editor.cursor_hidden) {
                if (editor.composition) |span| {
                    // DVUI hides its caret for a selection; retain the logical cursor.
                    const selection = entry.textLayout.selection.*;
                    entry.textLayout.selection.start = span.start;
                    entry.textLayout.selection.end = span.end;
                    entry.draw();
                    entry.textLayout.selection.* = selection;
                } else entry.draw();
            } else entry.draw();
        } else entry.draw();
        self.publish(backend, entry, settings, false, true) catch |err| noteError(backend, err);
    }

    pub fn requestPaste(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget) !void {
        try self.prepare(backend, entry);
        const id = entry.data().id;
        if (focusedId(backend) != id) return error.StalePaste;
        const target = backend.text_input.targetFor(id) orelse return error.StalePaste;
        const editor = if (self.editor) |*value| value else return error.StalePaste;
        if (editor.composition != null) {
            try self.cancel(backend, entry);
            self.external_change = true;
        }
        // A new intent also invalidates older completions already in the event queue.
        self.advanceRevision();
        try backend.requestPaste(.{ .target = target, .revision = self.revision });
    }

    pub fn committedText(self: *const State, entry: *const dvui.TextEntryWidget) []const u8 {
        if (self.editor) |*editor| {
            if (editor.target.widget_id == @backingInt(entry.wd.id)) return editor.snapshot().text;
        }
        return entry.textGet();
    }

    pub fn processEvents(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget, settings: Settings) void {
        const clipboard_requested = self.clipboard_requested;
        self.clipboard_requested = false;
        self.prepare(backend, entry) catch |err| {
            noteError(backend, err);
            // Empty native markers must never reach DVUI textTyped, even on OOM.
            for (dvui.events()) |*event| {
                if (!entry.matchEvent(event)) continue;
                if (isEmptyText(event) or isPaste(event) or (event.evt == .text and backend.text_input.markerTarget(event.num) != null) or self.suppressEnter(entry, event)) event.handle(@src(), entry.data());
            }
            entry.processEvents();
            return;
        };
        self.publish(backend, entry, settings, false, false) catch |err| noteError(backend, err);
        if (clipboard_requested) self.requestPaste(backend, entry) catch |err| noteError(backend, err);
        const id = entry.data().id;
        for (dvui.events()) |*event| {
            const marker = if (!event.handled and event.evt == .text) backend.text_input.markerTarget(event.num) else null;
            if (marker) |_| {
                // Do not intercept another entry's marker before it gets its turn.
                if (event.target_widgetId != id) continue;
                const queued = backend.text_input.takeMarker(event.num) orelse continue;
                defer queued.deinit(backend.gpa);
                event.handle(@src(), entry.data());
                const target = backend.text_input.targetFor(id) orelse continue;
                if (focusedId(backend) != id or queued.batch.target.widget_id != @backingInt(id) or queued.batch.target.generation != target.generation) continue;
                if (queued.paste_token) |token| {
                    self.applyPaste(backend, entry, token, queued.commit orelse "") catch |err| noteError(backend, err);
                } else self.applyBatch(backend, entry, queued.batch) catch |err| noteError(backend, err);
                continue;
            }
            if (!entry.matchEvent(event)) continue;
            if (isEmptyText(event)) {
                event.handle(@src(), entry.data());
                continue;
            }
            if (isPaste(event)) {
                event.handle(@src(), entry.data());
                self.requestPaste(backend, entry) catch |err| noteError(backend, err);
                self.publish(backend, entry, settings, false, false) catch |err| noteError(backend, err);
                continue;
            }
            if (self.suppressEnter(entry, event)) {
                event.handle(@src(), entry.data());
                continue;
            }
            if (self.editor) |editor| {
                if (editor.composition != null and editsLocally(event)) {
                    self.cancel(backend, entry) catch |err| {
                        noteError(backend, err);
                        continue;
                    };
                    self.external_change = true;
                }
            }
            entry.processEvent(event);
            self.reconcile(backend, entry) catch |err| noteError(backend, err);
            self.publish(backend, entry, settings, false, false) catch |err| noteError(backend, err);
        }
        self.publish(backend, entry, settings, false, false) catch |err| noteError(backend, err);
    }

    fn suppressEnter(self: *const State, entry: *const dvui.TextEntryWidget, event: *const dvui.Event) bool {
        return !entry.init_opts.multiline and self.composing() and event.evt == .key and
            event.evt.key.code == .enter and event.evt.key.action != .up;
    }

    fn prepare(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget) !void {
        const id = entry.data().id;
        const target = backend.text_input.targetFor(id) orelse Edit.Target{ .widget_id = @backingInt(id), .generation = backend.text_input.generation };
        if (self.editor == null) {
            self.editor = try Edit.init(backend.gpa, entry.textGet(), widgetSelection(entry), target, capacity(entry));
            self.advanceRevision();
            return;
        }
        try self.reconcile(backend, entry);
        if (self.editor) |*editor| {
            if (editor.target.widget_id != @backingInt(id)) return error.EntryIdentityChanged;
            if (editor.composition != null and (focusedId(backend) != id or !backend.text_input.entered or editor.target.generation != target.generation)) {
                try self.cancel(backend, entry);
            }
            editor.target = target;
            editor.capacity = capacity(entry);
        }
    }

    fn reconcile(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget) !void {
        const editor = if (self.editor) |*value| value else return;
        const raw = entry.textGet();
        const selection = widgetSelection(entry);
        if (std.mem.eql(u8, raw, editor.text) and std.meta.eql(selection, editor.selection)) return;
        var imported = raw;
        var owned: ?[]u8 = null;
        defer if (owned) |text| owned_text.wipeFree(backend.gpa, text);
        var next_selection = selection;
        if (editor.composition) |span| {
            if (span.end <= raw.len and std.mem.eql(u8, raw[span.start..span.end], editor.text[span.start..span.end])) {
                const text = try backend.gpa.alloc(u8, raw.len - (span.end - span.start));
                @memcpy(text[0..span.start], raw[0..span.start]);
                @memcpy(text[span.start..], raw[span.end..]);
                owned = text;
                imported = text;
                next_selection = .{ .cursor = outsideComposition(selection.cursor, span), .anchor = outsideComposition(selection.anchor, span) };
            }
        }
        try editor.reset(backend.gpa, imported, next_selection, editor.target);
        self.advanceRevision();
        try writeWidget(entry, editor.text, editor.selection);
        self.external_change = true;
    }

    fn cancel(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget) !void {
        const editor = if (self.editor) |*value| value else return;
        try self.applyBatch(backend, entry, .{ .target = editor.target, .preedit = "" });
    }

    fn applyBatch(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget, batch: Edit.Batch) !void {
        const editor = if (self.editor) |*value| value else return;
        var candidate = try cloneEditor(backend.gpa, editor);
        errdefer candidate.deinit(backend.gpa);
        candidate.capacity = capacity(entry);
        const report = try candidate.apply(backend.gpa, batch);
        if (report.outcome == .stale) {
            candidate.deinit(backend.gpa);
            return;
        }
        const changed = !sameEditorState(editor, &candidate);
        try reserveWidget(entry, candidate.text.len);
        try writeWidget(entry, candidate.text, candidate.selection);
        editor.deinit(backend.gpa);
        editor.* = candidate;
        if (changed) self.advanceRevision();
    }

    fn advanceRevision(self: *State) void {
        self.revision +%= 1;
    }

    fn applyPaste(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget, token: Paste.Token, text: []const u8) !void {
        const editor = if (self.editor) |*value| value else return;
        if (!token.matches(.{ .target = editor.target, .revision = self.revision })) return;
        if (text.len == 0 or editor.composition != null) return;
        const normalized = try Paste.normalize(backend.gpa, text, entry.init_opts.multiline);
        defer owned_text.wipeFree(backend.gpa, normalized);
        if (normalized.len == 0) return;
        const selected = @max(editor.selection.cursor, editor.selection.anchor) - @min(editor.selection.cursor, editor.selection.anchor);
        const available = capacity(entry) -| (editor.text.len - selected);
        const end = Edit.floorBoundary(normalized, available);
        if (end == 0 and selected == 0) return;
        try self.applyBatch(backend, entry, .{ .target = token.target, .commit = normalized[0..end] });
        self.external_change = true;
    }

    fn publish(self: *State, backend: *Backend, entry: *dvui.TextEntryWidget, settings: Settings, external_change: bool, cursor_rect: bool) !void {
        if (focusedId(backend) != entry.data().id) return;
        const editor = if (self.editor) |*value| value else return;
        const target = try backend.text_input.registerEntry(backend, entry.data().id, editor.snapshot(), .{
            .sensitive = settings.sensitive,
            .password = entry.init_opts.password_char != null,
            .multiline = entry.init_opts.multiline,
        }, if (cursor_rect) entry.textLayout.screenRectScale(entry.textLayout.cursor_rect).r.toNatural() else entry.data().borderRectScale().r.toNatural(), external_change or self.external_change);
        if (editor.target.generation != target.generation and editor.composition != null) try self.cancel(backend, entry);
        editor.target = target;
        self.external_change = false;
    }
};

fn focusedId(backend: *Backend) ?dvui.Id {
    const win = backend.view orelse return null;
    const subwindow = win.subwindows.focused() orelse return null;
    return subwindow.focused_widget_id;
}

fn widgetSelection(entry: *dvui.TextEntryWidget) Edit.Selection {
    const selection = entry.textLayout.selectionGet(entry.len);
    const anchor = if (selection.cursor == selection.start) selection.end else selection.start;
    return .{ .cursor = selection.cursor, .anchor = anchor };
}

fn capacity(entry: *const dvui.TextEntryWidget) usize {
    return switch (entry.init_opts.text) {
        .buffer => entry.text.len,
        .buffer_dynamic => |backing| backing.limit,
        .array_list => |backing| backing.limit,
        .internal => |backing| backing.limit,
    };
}

fn reserveWidget(entry: *dvui.TextEntryWidget, needed: usize) !void {
    if (needed > capacity(entry)) return error.CapacityExceeded;
    if (entry.text.len >= needed) return;
    switch (entry.init_opts.text) {
        .buffer => return error.CapacityExceeded,
        .buffer_dynamic => |backing| {
            const old = backing.backing.*;
            const next = try backing.allocator.alloc(u8, needed);
            @memcpy(next[0..entry.len], old[0..entry.len]);
            if (old.len != 0) owned_text.wipeFree(backing.allocator, old);
            backing.backing.* = next;
            entry.text = next;
        },
        .array_list => |backing| {
            if (backing.backing.capacity < needed) {
                const next = try backing.allocator.alloc(u8, needed);
                const old = backing.backing.allocatedSlice();
                @memcpy(next[0..entry.len], old[0..entry.len]);
                if (old.len != 0) owned_text.wipeFree(backing.allocator, old);
                backing.backing.items.ptr = next.ptr;
                backing.backing.capacity = next.len;
            }
            entry.text = backing.backing.items.ptr[0..@min(backing.limit, backing.backing.capacity)];
        },
        .internal => {
            const win = dvui.currentWindow();
            const previous = try win.gpa.dupe(u8, entry.textGet());
            defer owned_text.wipeFree(win.gpa, previous);
            try win.data_store.setSliceCopies(win.gpa, dvui.data.Key.widget(entry.data().id, "_buffer"), &[_]u8{0}, needed);
            entry.text = dvui.dataGetSlice(null, entry.data().id, "_buffer", []u8) orelse return error.OutOfMemory;
            @memcpy(entry.text[0..entry.len], previous[0..entry.len]);
        },
    }
}

fn writeWidget(entry: *dvui.TextEntryWidget, text: []const u8, selection: Edit.Selection) !void {
    try reserveWidget(entry, text.len);
    if (!std.mem.eql(u8, entry.textGet(), text)) {
        // textTyped strips CR. Preserve protocol bytes via public mutation hooks.
        if (std.mem.findScalar(u8, text, '\r') != null) {
            entry.textChanged(0, entry.len, @as(i64, @intCast(text.len)) - @as(i64, @intCast(entry.len)));
            @memcpy(entry.text[0..text.len], text);
            entry.setLen(text.len);
        } else entry.textSet(text, false);
        if (!std.mem.eql(u8, entry.textGet(), text)) return error.InexactWidgetEdit;
    }
    setWidgetSelection(entry, selection);
}

fn setWidgetSelection(entry: *dvui.TextEntryWidget, selection: Edit.Selection) void {
    const widget_selection = entry.textLayout.selectionGet(entry.len);
    widget_selection.cursor = selection.cursor;
    widget_selection.start = @min(selection.cursor, selection.anchor);
    widget_selection.end = @max(selection.cursor, selection.anchor);
    entry.textLayout.scroll_to_cursor_next_frame = true;
}

fn isEmptyText(event: *const dvui.Event) bool {
    return switch (event.evt) {
        .text => |text| switch (text.action) {
            .value => |value| value.txt.len == 0,
            .selection => false,
        },
        else => false,
    };
}

fn isPaste(event: *const dvui.Event) bool {
    return switch (event.evt) {
        .key => |key| key.action != .up and key.matchBind("paste"),
        else => false,
    };
}

fn sameEditorState(left: *const Edit, right: *const Edit) bool {
    return std.mem.eql(u8, left.text, right.text) and std.mem.eql(u8, left.committed_text, right.committed_text) and
        std.meta.eql(left.selection, right.selection) and std.meta.eql(left.committed_selection, right.committed_selection) and
        std.meta.eql(left.composition, right.composition) and left.cursor_hidden == right.cursor_hidden;
}

fn cloneEditor(gpa: Allocator, editor: *const Edit) !Edit {
    var clone = try Edit.init(gpa, editor.text, editor.selection, editor.target, editor.capacity);
    errdefer clone.deinit(gpa);
    const committed = try gpa.dupe(u8, editor.committed_text);
    owned_text.wipeFree(gpa, clone.committed_text);
    clone.committed_text = committed;
    clone.committed_selection = editor.committed_selection;
    clone.composition = editor.composition;
    clone.cursor_hidden = editor.cursor_hidden;
    return clone;
}

fn outsideComposition(offset: usize, span: Edit.Span) usize {
    if (offset <= span.start) return offset;
    if (offset >= span.end) return offset - (span.end - span.start);
    return span.start;
}

fn editsLocally(event: *const dvui.Event) bool {
    return switch (event.evt) {
        .text => true,
        .mouse => |mouse| mouse.action == .press or mouse.action == .focus,
        .key => |key| blk: {
            if (key.action == .up) break :blk false;
            if (key.code == .backspace or key.code == .delete) break :blk true;
            for ([_][]const u8{ "paste", "cut", "text_start", "text_end", "line_start", "line_end", "word_left", "word_right", "char_left", "char_right", "char_up", "char_down", "next_widget", "prev_widget" }) |binding| {
                if (key.matchBind(binding)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn noteError(backend: *Backend, err: anyerror) void {
    if (err == error.OutOfMemory) backend.oom = true;
    // No text payloads, especially passwords, are logged on rejected edits.
}

test "composition offset mapping preserves positions outside the marked span" {
    const span: Edit.Span = .{ .start = 2, .end = 7 };
    try std.testing.expectEqual(@as(usize, 1), outsideComposition(1, span));
    try std.testing.expectEqual(@as(usize, 2), outsideComposition(4, span));
    try std.testing.expectEqual(@as(usize, 4), outsideComposition(9, span));
}

test "transaction clone keeps marked span and committed snapshot independent" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cloneAllocationCase, .{});
}

fn cloneAllocationCase(gpa: Allocator) !void {
    const target: Edit.Target = .{ .widget_id = 42, .generation = 3 };
    var editor = try Edit.init(gpa, "ab", .{ .cursor = 1, .anchor = 1 }, target, 32);
    defer editor.deinit(gpa);
    _ = try editor.apply(gpa, .{ .target = target, .preedit = "XYZ", .cursor_begin = 1, .cursor_end = 2 });
    var clone = try cloneEditor(gpa, &editor);
    defer clone.deinit(gpa);
    try std.testing.expectEqualStrings("aXYZb", clone.text);
    try std.testing.expectEqualStrings("ab", clone.snapshot().text);
    _ = try clone.apply(gpa, .{ .target = target, .commit = "Q" });
    try std.testing.expectEqualStrings("aQb", clone.text);
    try std.testing.expectEqualStrings("aXYZb", editor.text);
    try std.testing.expectEqualStrings("ab", editor.snapshot().text);
}

test "empty malformed and stale paste preserve a multiline selection" {
    const gpa = std.testing.allocator;
    const target: Edit.Target = .{ .widget_id = 42, .generation = 3 };
    var state: State = .{ .editor = try Edit.init(gpa, "abc", .{ .cursor = 2, .anchor = 1 }, target, 4), .revision = 7 };
    defer state.deinit(gpa);
    var backend: Backend = undefined;
    backend.gpa = gpa;
    var buffer = [_]u8{ 'a', 'b', 'c', 0 };
    var entry: dvui.TextEntryWidget = undefined;
    entry.init_opts = .{ .text = .{ .buffer = &buffer }, .multiline = true };
    entry.text = &buffer;
    const token: Paste.Token = .{ .target = target, .revision = state.revision };
    try state.applyPaste(&backend, &entry, token, "");
    try state.applyPaste(&backend, &entry, token, "\r");
    entry.init_opts.multiline = false;
    try state.applyPaste(&backend, &entry, token, "\r\n");
    try std.testing.expectError(error.InvalidUtf8, state.applyPaste(&backend, &entry, token, "\xff"));
    var stale = token;
    stale.revision += 1;
    try state.applyPaste(&backend, &entry, stale, "X");
    try std.testing.expectEqualStrings("abc", state.editor.?.text);
    try std.testing.expectEqualStrings("abc", state.editor.?.snapshot().text);
    try std.testing.expectEqual(Edit.Selection{ .cursor = 2, .anchor = 1 }, state.editor.?.selection);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 'a', 'b', 'c', 0 }, &buffer);
    try std.testing.expectEqual(@as(u64, 7), state.revision);
    try std.testing.expect(!state.external_change);
}

test "paste with no space for the first code point preserves the editor" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pasteFullAllocationCase, .{});
}

fn pasteFullAllocationCase(gpa: Allocator) !void {
    const target: Edit.Target = .{ .widget_id = 42, .generation = 3 };
    const selection: Edit.Selection = .{ .cursor = 1, .anchor = 1 };
    var state: State = .{ .editor = try Edit.init(gpa, "abc", selection, target, 4), .revision = 7 };
    defer state.deinit(gpa);
    var backend: Backend = undefined;
    backend.gpa = gpa;
    var buffer = [_]u8{ 'a', 'b', 'c', 0 };
    var entry: dvui.TextEntryWidget = undefined;
    entry.init_opts = .{ .text = .{ .buffer = &buffer }, .multiline = true };
    entry.text = &buffer;
    const token: Paste.Token = .{ .target = target, .revision = state.revision };
    try state.applyPaste(&backend, &entry, token, "世界");
    try std.testing.expectEqualStrings("abc", state.editor.?.text);
    try std.testing.expectEqual(selection, state.editor.?.selection);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 'a', 'b', 'c', 0 }, &buffer);
    try std.testing.expectEqual(@as(u64, 7), state.revision);
    try std.testing.expect(!state.external_change);
}

test "selection change away and back invalidates an earlier paste token" {
    const gpa = std.testing.allocator;
    const target: Edit.Target = .{ .widget_id = 42, .generation = 3 };
    var state: State = .{ .editor = try Edit.init(gpa, "abc", .{ .cursor = 1, .anchor = 1 }, target, 4), .revision = 7 };
    defer state.deinit(gpa);
    const token: Paste.Token = .{ .target = target, .revision = state.revision };
    var candidate = try cloneEditor(gpa, &state.editor.?);
    defer candidate.deinit(gpa);
    try std.testing.expect(sameEditorState(&state.editor.?, &candidate));
    try candidate.reset(gpa, "abc", .{ .cursor = 2, .anchor = 2 }, target);
    try std.testing.expect(!sameEditorState(&state.editor.?, &candidate));
    state.advanceRevision();
    try candidate.reset(gpa, "abc", .{ .cursor = 1, .anchor = 1 }, target);
    try std.testing.expect(sameEditorState(&state.editor.?, &candidate));
    state.advanceRevision();
    try std.testing.expect(!token.matches(.{ .target = target, .revision = state.revision }));
}

test "orphaned empty finalized text is a no-op but selection events are retained" {
    var empty: [0]u8 = .{};
    var event: dvui.Event = .{ .num = 7, .evt = .{ .text = .{ .action = .{ .value = .{ .txt = &empty, .selected = false } } } } };
    try std.testing.expect(isEmptyText(&event));
    event.evt.text.action.value.selected = true;
    try std.testing.expect(isEmptyText(&event));
    var text = [_]u8{'X'};
    event.evt.text.action.value.txt = &text;
    try std.testing.expect(!isEmptyText(&event));
    event.evt.text.action = .{ .selection = .{ .start = 0, .end = 0 } };
    try std.testing.expect(!isEmptyText(&event));
}
