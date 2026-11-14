const std = @import("std");
const builtin = @import("builtin");

pub const TestObserver = if (builtin.is_test) struct {
    pub threadlocal var callback: ?*const fn ([]const u8) void = null;
} else struct {};

pub fn wipe(text: anytype) void {
    std.crypto.secureZero(u8, @constCast(text));
    if (builtin.is_test) if (TestObserver.callback) |observe| observe(text);
}

// Keep the original slice type: sentinel allocations include the terminator.
pub fn wipeFree(gpa: std.mem.Allocator, text: anytype) void {
    wipe(text);
    gpa.free(text);
}

const Probe = struct {
    threadlocal var calls: usize = 0;
    threadlocal var bytes: usize = 0;
    fn observe(text: []const u8) void {
        for (text) |byte| std.debug.assert(byte == 0);
        calls += 1;
        bytes += text.len;
    }
};

test "owned text cleanup erases mutable and const payloads before free" {
    var storage: [32]u8 = @splat(0xa5);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = backing.allocator();
    const text: []const u8 = try gpa.dupe(u8, "credential");
    Probe.calls = 0;
    Probe.bytes = 0;
    TestObserver.callback = Probe.observe;
    defer TestObserver.callback = null;
    wipeFree(gpa, text);
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 10), Probe.bytes);
    try std.testing.expectEqual(@as(usize, 0), backing.end_index);
    try std.testing.expectEqual(@as(u8, 0xa5), storage[10]);
}

test "owned text cleanup preserves sentinel allocation size" {
    var storage: [32]u8 = @splat(0xa5);
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = backing.allocator();
    const text = try gpa.dupeSentinel(u8, "credential", 0);
    try std.testing.expectEqual(@as(u8, 0), text[text.len]);
    Probe.calls = 0;
    Probe.bytes = 0;
    TestObserver.callback = Probe.observe;
    defer TestObserver.callback = null;
    wipeFree(gpa, text);
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 10), Probe.bytes);
    try std.testing.expectEqual(@as(usize, 0), backing.end_index);
    try std.testing.expectEqual(@as(u8, 0xa5), storage[11]);
}
