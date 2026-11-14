//! Track configure-time source reads without modifying dependency caches.
const std = @import("std");
pub fn read(b: *std.Build, dep: *std.Build.Dependency, relative: []const u8, limit: usize) ![]u8 {
    b.dependOnFileContents(dep.path(relative));
    const path = try dep.builder.root.joinString(b.allocator, relative);
    defer b.allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(limit));
}
