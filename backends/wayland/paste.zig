const std = @import("std");
const Edit = @import("ime_edit.zig");
const Allocator = std.mem.Allocator;
const owned_text = @import("owned_text.zig");

pub const Token = struct {
    target: Edit.Target,
    revision: u64,

    pub fn matches(self: Token, current: Token) bool {
        return std.meta.eql(self.target, current.target) and self.revision == current.revision;
    }
};

pub const Pending = struct {
    request_id: u64,
    token: Token,
    selection_revision: u64,
};

// One per backend. The display owner cancels other backends before begin().
pub const State = struct {
    pending: ?Pending = null,

    pub fn begin(self: *State, request_id: u64, token: Token, selection_revision: u64) void {
        std.debug.assert(self.pending == null);
        self.pending = .{ .request_id = request_id, .token = token, .selection_revision = selection_revision };
    }

    pub fn pendingRequest(self: *const State) ?u64 {
        return if (self.pending) |pending| pending.request_id else null;
    }

    pub fn cancel(self: *State) ?u64 {
        const id = self.pendingRequest();
        self.pending = null;
        return id;
    }

    // Consume the matching receipt, including failures/stale offers; unrelated
    // receipts cannot clear a newer request. Editor revision is checked live.
    pub fn take(self: *State, request_id: u64, target: Edit.Target, selection_revision: u64, current_selection_revision: u64) ?Token {
        const pending = self.pending orelse return null;
        if (pending.request_id != request_id) return null;
        self.pending = null;
        if (!std.meta.eql(pending.token.target, target)) return null;
        if (pending.selection_revision != selection_revision or selection_revision != current_selection_revision) return null;
        return pending.token;
    }
};

// The caller owns normalized bytes and must wipe them before freeing.
pub fn normalize(gpa: Allocator, text: []const u8, multiline: bool) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    var len: usize = 0;
    for (text) |byte| {
        if (byte != '\r' and (multiline or byte != '\n')) len += 1;
    }
    const result = try gpa.alloc(u8, len);
    var index: usize = 0;
    for (text) |byte| {
        if (byte != '\r' and (multiline or byte != '\n')) {
            result[index] = byte;
            index += 1;
        }
    }
    return result;
}

const original: Token = .{ .target = .{ .widget_id = 42, .generation = 3 }, .revision = 7 };

test "paste tokens pin field focus generation and monotonic editor revision" {
    try std.testing.expect(original.matches(original));
    var changed = original;
    changed.revision += 1;
    try std.testing.expect(!original.matches(changed));
    changed = original;
    changed.target.generation += 1;
    try std.testing.expect(!original.matches(changed));
    changed = original;
    changed.target.widget_id += 1;
    try std.testing.expect(!original.matches(changed));
}

test "paste completion preserves unrelated pending and validates clipboard offer revision" {
    var state: State = .{};
    state.begin(1, original, 9);
    try std.testing.expect(state.take(2, original.target, 9, 9) == null);
    try std.testing.expectEqual(@as(?u64, 1), state.pendingRequest());
    const token = state.take(1, original.target, 9, 9).?;
    try std.testing.expect(token.matches(original));
    try std.testing.expect(state.pending == null);
    state.begin(2, original, 9);
    try std.testing.expect(state.take(2, original.target, 9, 10) == null);
    try std.testing.expect(state.pending == null);
    state.begin(3, original, 9);
    try std.testing.expect(state.take(3, original.target, 10, 10) == null);
    try std.testing.expect(state.pending == null);
}

test "paste cancellation and stale target consume only their request" {
    var state: State = .{};
    state.begin(1, original, 9);
    try std.testing.expectEqual(@as(?u64, 1), state.cancel());
    try std.testing.expect(state.cancel() == null);
    state.begin(2, original, 9);
    var stale = original.target;
    stale.generation += 1;
    try std.testing.expect(state.take(2, stale, 9, 9) == null);
    try std.testing.expect(state.pending == null);
}

test "paste normalization matches DVUI CR and single-line LF filtering" {
    const single = try normalize(std.testing.allocator, "\xc3\xa9\r\nx", false);
    defer owned_text.wipeFree(std.testing.allocator, single);
    try std.testing.expectEqualStrings("\xc3\xa9x", single);
    const multi = try normalize(std.testing.allocator, "a\r\nb\rc", true);
    defer owned_text.wipeFree(std.testing.allocator, multi);
    try std.testing.expectEqualStrings("a\nbc", multi);
    const empty = try normalize(std.testing.allocator, "\r\n", false);
    defer owned_text.wipeFree(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.InvalidUtf8, normalize(std.testing.allocator, "\xff", true));
}

test "paste normalization owns exactly one leak-free UTF8 allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

fn allocationCase(gpa: Allocator) !void {
    const text = try normalize(gpa, "a\r\nb", true);
    defer owned_text.wipeFree(gpa, text);
    try std.testing.expectEqualStrings("a\nb", text);
}
