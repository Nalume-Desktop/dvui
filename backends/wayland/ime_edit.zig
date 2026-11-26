const std = @import("std");
const owned_text = @import("owned_text.zig");
const Allocator = std.mem.Allocator;
const State = @This();

pub const Target = struct {
    widget_id: u64,
    generation: u64,

    fn eql(self: Target, other: Target) bool {
        return self.widget_id == other.widget_id and self.generation == other.generation;
    }
};

pub const Selection = struct {
    cursor: usize,
    anchor: usize,
};

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const Batch = struct {
    target: Target,
    // Null means no event; an empty string is an explicit replacement/cancel.
    commit: ?[]const u8 = null,
    preedit: ?[]const u8 = null,
    delete_before: u32 = 0,
    delete_after: u32 = 0,
    cursor_begin: i32 = 0,
    cursor_end: i32 = 0,
};

pub const Report = struct {
    outcome: enum { applied, stale },
    deletion_clamped: bool = false,
    cursor_clamped: bool = false,
};

pub const Snapshot = struct {
    text: []const u8,
    cursor: usize,
    anchor: usize,
};

pub const Error = Allocator.Error || error{
    InvalidUtf8,
    InvalidSelection,
    InvalidComposition,
    CapacityExceeded,
};

// Owned display storage includes preedit; committed_text never includes it.
// Do not mutate these buffers directly. reset() imports external editor changes.
text: []u8,
committed_text: []u8,
selection: Selection,
committed_selection: Selection,
composition: ?Span = null,
cursor_hidden: bool = false,
target: Target,
capacity: usize,

pub fn init(gpa: Allocator, text: []const u8, selection: Selection, target: Target, capacity: usize) Error!State {
    try validateText(text);
    try validateSelection(text, selection);
    if (text.len > capacity) return error.CapacityExceeded;
    const display = try gpa.dupe(u8, text);
    errdefer owned_text.wipeFree(gpa, display);
    const committed = try gpa.dupe(u8, text);
    return .{
        .text = display,
        .committed_text = committed,
        .selection = selection,
        .committed_selection = selection,
        .target = target,
        .capacity = capacity,
    };
}

pub fn deinit(self: *State, gpa: Allocator) void {
    owned_text.wipeFree(gpa, self.text);
    owned_text.wipeFree(gpa, self.committed_text);
    self.* = undefined;
}

pub fn reset(self: *State, gpa: Allocator, text: []const u8, selection: Selection, target: Target) Error!void {
    const replacement = try init(gpa, text, selection, target, self.capacity);
    self.deinit(gpa);
    self.* = replacement;
}

// The returned slice is borrowed until the next successful apply/reset/deinit.
pub fn snapshot(self: *const State) Snapshot {
    return .{
        .text = self.committed_text,
        .cursor = self.committed_selection.cursor,
        .anchor = self.committed_selection.anchor,
    };
}

// The caller applies every done batch, even if its protocol serial is behind.
// Serial acknowledgment gates outgoing protocol state, not these editor edits.
pub fn apply(self: *State, gpa: Allocator, batch: Batch) Error!Report {
    if (!self.target.eql(batch.target)) return .{ .outcome = .stale };
    try validateText(self.text);
    try validateSelection(self.text, self.selection);
    if (batch.commit) |text| try validateText(text);
    if (batch.preedit) |text| try validateText(text);
    if (self.composition) |span| {
        if (span.start >= span.end or !isBoundary(self.text, span.start) or !isBoundary(self.text, span.end)) {
            return error.InvalidComposition;
        }
    }

    var text = try gpa.dupe(u8, self.text);
    errdefer owned_text.wipeFree(gpa, text);
    var selection = self.selection;
    var report: Report = .{ .outcome = .applied };

    // Stage the complete transaction; no failure mutates the published state.
    if (self.composition) |span| {
        try replaceRange(gpa, &text, span.start, span.end, "", self.capacity);
        selection = .{ .cursor = span.start, .anchor = span.start };
    }

    const lo = @min(selection.cursor, selection.anchor);
    const hi = @max(selection.cursor, selection.anchor);
    const requested_start = lo -| @as(usize, batch.delete_before);
    const requested_end = @min(text.len, hi +| @as(usize, batch.delete_after));
    // Clamp inward: an invalid byte count must not delete a partial code point.
    const delete_start = ceilBoundary(text, requested_start);
    const delete_end = floorBoundary(text, requested_end);
    report.deletion_clamped = batch.delete_before > lo or batch.delete_after > text.len - hi or
        delete_start != requested_start or delete_end != requested_end;
    if (delete_end > hi) try replaceRange(gpa, &text, hi, delete_end, "", self.capacity);
    if (delete_start < lo) try replaceRange(gpa, &text, delete_start, lo, "", self.capacity);
    selection.cursor -= lo - delete_start;
    selection.anchor -= lo - delete_start;

    if (batch.commit) |commit| {
        const start = @min(selection.cursor, selection.anchor);
        const end = @max(selection.cursor, selection.anchor);
        try replaceRange(gpa, &text, start, end, commit, self.capacity);
        selection = .{ .cursor = start + commit.len, .anchor = start + commit.len };
    }

    var composition: ?Span = null;
    var cursor_hidden = false;
    var committed_selection = selection;
    if (batch.preedit) |preedit| {
        const start = @min(selection.cursor, selection.anchor);
        const end = @max(selection.cursor, selection.anchor);
        try replaceRange(gpa, &text, start, end, preedit, self.capacity);
        committed_selection = .{ .cursor = start, .anchor = start };
        selection = committed_selection;
        if (preedit.len > 0) {
            composition = .{ .start = start, .end = start + preedit.len };
            cursor_hidden = batch.cursor_begin == -1 and batch.cursor_end == -1;
            if (!cursor_hidden) {
                const begin = clampCursor(preedit, batch.cursor_begin);
                const finish = clampCursor(preedit, batch.cursor_end);
                report.cursor_clamped = begin.clamped or finish.clamped;
                selection = .{ .cursor = start + begin.offset, .anchor = start + finish.offset };
            }
        }
    }

    const committed = try withoutComposition(gpa, text, composition);
    const capacity = self.capacity;
    self.deinit(gpa);
    self.* = .{
        .text = text,
        .committed_text = committed,
        .selection = selection,
        .committed_selection = committed_selection,
        .composition = composition,
        .cursor_hidden = cursor_hidden,
        .target = batch.target,
        .capacity = capacity,
    };
    return report;
}

fn validateText(text: []const u8) Error!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}

fn validateSelection(text: []const u8, selection: Selection) Error!void {
    if (!isBoundary(text, selection.cursor) or !isBoundary(text, selection.anchor)) return error.InvalidSelection;
}

fn isBoundary(text: []const u8, offset: usize) bool {
    return offset <= text.len and (offset == text.len or text[offset] & 0xc0 != 0x80);
}

pub fn floorBoundary(text: []const u8, offset: usize) usize {
    var result = @min(offset, text.len);
    while (!isBoundary(text, result)) result -= 1;
    return result;
}

fn ceilBoundary(text: []const u8, offset: usize) usize {
    var result = @min(offset, text.len);
    while (!isBoundary(text, result)) result += 1;
    return result;
}

fn clampCursor(text: []const u8, offset: i32) struct { offset: usize, clamped: bool } {
    const nonnegative: usize = @intCast(@max(0, offset));
    const safe = floorBoundary(text, nonnegative);
    return .{ .offset = safe, .clamped = offset < 0 or safe != nonnegative };
}

fn replaceRange(gpa: Allocator, text: *[]u8, start: usize, end: usize, replacement: []const u8, capacity: usize) Error!void {
    const retained = text.*.len - (end - start);
    if (retained > capacity or replacement.len > capacity - retained) return error.CapacityExceeded;
    const next = try gpa.alloc(u8, retained + replacement.len);
    @memcpy(next[0..start], text.*[0..start]);
    @memcpy(next[start..][0..replacement.len], replacement);
    @memcpy(next[start + replacement.len ..], text.*[end..]);
    owned_text.wipeFree(gpa, text.*);
    text.* = next;
}

fn withoutComposition(gpa: Allocator, text: []const u8, composition: ?Span) Allocator.Error![]u8 {
    const span = composition orelse return gpa.dupe(u8, text);
    const committed = try gpa.alloc(u8, text.len - (span.end - span.start));
    @memcpy(committed[0..span.start], text[0..span.start]);
    @memcpy(committed[span.start..], text[span.end..]);
    return committed;
}

const test_target: Target = .{ .widget_id = 1, .generation = 7 };

test "preedit update and empty cancellation preserve surrounding text" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "ab", .{ .cursor = 1, .anchor = 1 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "xy", .cursor_begin = 0, .cursor_end = 2 });
    try std.testing.expectEqualStrings("axyb", state.text);
    try std.testing.expectEqualStrings("ab", state.snapshot().text);
    try std.testing.expectEqual(@as(usize, 1), state.snapshot().cursor);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "z", .cursor_begin = 1, .cursor_end = 1 });
    try std.testing.expectEqualStrings("azb", state.text);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "" });
    try std.testing.expectEqualStrings("ab", state.text);
    try std.testing.expect(state.composition == null);
    try std.testing.expectEqual(@as(usize, 1), state.selection.cursor);
}

test "commit replaces full composition despite a partial visible selection" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "xHELLOy", .{ .cursor = 1, .anchor = 6 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "ni", .cursor_begin = 0, .cursor_end = 1 });
    try std.testing.expectEqualStrings("xniy", state.text);
    try std.testing.expectEqualStrings("xy", state.snapshot().text);
    _ = try state.apply(gpa, .{ .target = test_target, .commit = "ok" });
    try std.testing.expectEqualStrings("xoky", state.text);
    try std.testing.expectEqualStrings("xoky", state.snapshot().text);
    try std.testing.expect(state.composition == null);
    try std.testing.expectEqual(@as(usize, 3), state.selection.cursor);
}

test "absent commit preserves selection but explicit empty commit deletes it" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "abcd", .{ .cursor = 3, .anchor = 1 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target });
    try std.testing.expectEqualStrings("abcd", state.text);
    try std.testing.expectEqual(@as(usize, 3), state.selection.cursor);
    _ = try state.apply(gpa, .{ .target = test_target, .commit = "" });
    try std.testing.expectEqualStrings("ad", state.text);
}

test "surrounding deletion excludes reversed selection and clamps UTF8 counts" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "a\xc3\xa9\xe4\xb8\xadbz", .{ .cursor = 3, .anchor = 6 }, test_target, 32);
    defer state.deinit(gpa);
    const first = try state.apply(gpa, .{ .target = test_target, .delete_before = 1, .delete_after = 1 });
    try std.testing.expect(first.deletion_clamped);
    try std.testing.expectEqualStrings("a\xc3\xa9\xe4\xb8\xadz", state.text);
    const second = try state.apply(gpa, .{ .target = test_target, .delete_before = 2, .delete_after = 99 });
    try std.testing.expect(second.deletion_clamped);
    try std.testing.expectEqualStrings("a\xe4\xb8\xad", state.text);
    try std.testing.expectEqual(@as(usize, 1), state.selection.cursor);
    try std.testing.expectEqual(@as(usize, 4), state.selection.anchor);
}

test "surrounding deletion operates on bytes rather than characters" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "a\xc3\xa9\xe4\xb8\xadz", .{ .cursor = 3, .anchor = 3 }, test_target, 32);
    defer state.deinit(gpa);
    const report = try state.apply(gpa, .{ .target = test_target, .delete_before = 2, .delete_after = 3 });
    try std.testing.expect(!report.deletion_clamped);
    try std.testing.expectEqualStrings("az", state.text);
}

test "preedit cursor hides or clamps malformed signed byte offsets" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "ab", .{ .cursor = 1, .anchor = 1 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "\xc3\xa9\xe4\xb8\xad", .cursor_begin = -1, .cursor_end = -1 });
    try std.testing.expect(state.cursor_hidden);
    const invalid = try state.apply(gpa, .{ .target = test_target, .preedit = "\xc3\xa9\xe4\xb8\xad", .cursor_begin = -7, .cursor_end = 99 });
    try std.testing.expect(!state.cursor_hidden);
    try std.testing.expect(invalid.cursor_clamped);
    try std.testing.expectEqual(@as(usize, 1), state.selection.cursor);
    try std.testing.expectEqual(@as(usize, 6), state.selection.anchor);
    const inside = try state.apply(gpa, .{ .target = test_target, .preedit = "\xc3\xa9\xe4\xb8\xad", .cursor_begin = 1, .cursor_end = 4 });
    try std.testing.expect(inside.cursor_clamped);
    try std.testing.expectEqual(@as(usize, 1), state.selection.cursor);
    try std.testing.expectEqual(@as(usize, 3), state.selection.anchor);
}

test "focus generations reject stale batches without changing new field text" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "ab", .{ .cursor = 1, .anchor = 1 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "xy" });
    const next: Target = .{ .widget_id = 1, .generation = 8 };
    try state.reset(gpa, "fresh", .{ .cursor = 5, .anchor = 5 }, next);
    const stale = try state.apply(gpa, .{ .target = test_target, .commit = "\xff" });
    try std.testing.expect(stale.outcome == .stale);
    const other = try state.apply(gpa, .{ .target = .{ .widget_id = 2, .generation = 8 }, .commit = "wrong" });
    try std.testing.expect(other.outcome == .stale);
    try std.testing.expectEqualStrings("fresh", state.text);
    try std.testing.expect(state.composition == null);
}

test "invalid UTF8 and capacity failures leave composition intact" {
    const gpa = std.testing.allocator;
    var state = try init(gpa, "ab", .{ .cursor = 1, .anchor = 1 }, test_target, 4);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "xy" });
    try std.testing.expectError(error.InvalidUtf8, state.apply(gpa, .{ .target = test_target, .commit = "\xff" }));
    try std.testing.expectError(error.CapacityExceeded, state.apply(gpa, .{ .target = test_target, .commit = "LONG!" }));
    try std.testing.expectEqualStrings("axyb", state.text);
    try std.testing.expectEqualStrings("ab", state.snapshot().text);
    try std.testing.expectEqual(@as(usize, 1), state.composition.?.start);
    try std.testing.expectEqual(@as(usize, 3), state.composition.?.end);
    try std.testing.expectError(error.InvalidSelection, init(gpa, "\xc3\xa9", .{ .cursor = 1, .anchor = 0 }, test_target, 4));
    try std.testing.expectError(error.InvalidSelection, init(gpa, "ab", .{ .cursor = 3, .anchor = 0 }, test_target, 4));
}

fn allocationAtomicity(gpa: Allocator) !void {
    var state = try init(gpa, "abc", .{ .cursor = 1, .anchor = 1 }, test_target, 32);
    defer state.deinit(gpa);
    _ = try state.apply(gpa, .{ .target = test_target, .preedit = "xy" });
    const report = state.apply(gpa, .{ .target = test_target, .delete_before = 1, .delete_after = 1, .commit = "Q", .preedit = "uv" }) catch |err| {
        try std.testing.expectEqualStrings("axybc", state.text);
        try std.testing.expectEqualStrings("abc", state.snapshot().text);
        try std.testing.expectEqual(@as(usize, 1), state.composition.?.start);
        try std.testing.expectEqual(@as(usize, 3), state.composition.?.end);
        return err;
    };
    try std.testing.expect(report.outcome == .applied);
    try std.testing.expectEqualStrings("Quvc", state.text);
    try std.testing.expectEqualStrings("Qc", state.snapshot().text);
}

test "all allocation failures are leak free and publication is atomic" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationAtomicity, .{});
}

const ErasureProbe = struct {
    threadlocal var calls: usize = 0;
    threadlocal var bytes: usize = 0;
    fn observe(text: []const u8) void {
        for (text) |byte| std.debug.assert(byte == 0);
        calls += 1;
        bytes += text.len;
    }
};

test "editor cleanup erases both owned credential copies before release" {
    var storage: [8]u8 = @splat(0xa5);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = backing.allocator();
    var editor = try init(gpa, "pin", .{ .cursor = 3, .anchor = 3 }, test_target, 8);
    ErasureProbe.calls = 0;
    ErasureProbe.bytes = 0;
    owned_text.TestObserver.callback = ErasureProbe.observe;
    defer owned_text.TestObserver.callback = null;
    editor.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), ErasureProbe.calls);
    try std.testing.expectEqual(@as(usize, 6), ErasureProbe.bytes);
}

test "editor initialization erases the first duplicate if the second allocation fails" {
    var storage: [3]u8 = @splat(0xa5);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    ErasureProbe.calls = 0;
    ErasureProbe.bytes = 0;
    owned_text.TestObserver.callback = ErasureProbe.observe;
    defer owned_text.TestObserver.callback = null;
    try std.testing.expectError(error.OutOfMemory, init(backing.allocator(), "pin", .{ .cursor = 3, .anchor = 3 }, test_target, 8));
    try std.testing.expectEqual(@as(usize, 1), ErasureProbe.calls);
    try std.testing.expectEqual(@as(usize, 3), ErasureProbe.bytes);
    try std.testing.expectEqual(@as(usize, 0), backing.end_index);
}

test "editor publication failure erases all discarded staging copies" {
    var storage: [6]u8 = @splat(0xa5);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = backing.allocator();
    var editor = try init(gpa, "a", .{ .cursor = 1, .anchor = 1 }, test_target, 8);
    ErasureProbe.calls = 0;
    ErasureProbe.bytes = 0;
    owned_text.TestObserver.callback = ErasureProbe.observe;
    defer owned_text.TestObserver.callback = null;
    defer editor.deinit(gpa);
    try std.testing.expectError(error.OutOfMemory, editor.apply(gpa, .{ .target = test_target, .commit = "b" }));
    try std.testing.expectEqualStrings("a", editor.text);
    try std.testing.expectEqualStrings("a", editor.snapshot().text);
    try std.testing.expectEqual(@as(usize, 2), ErasureProbe.calls);
    try std.testing.expectEqual(@as(usize, 3), ErasureProbe.bytes);
}
