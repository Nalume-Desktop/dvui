//! Hover-only scrollbars for the pinned DVUI source, without modifying its cache.
const std = @import("std");
const dependency_source = @import("dependency_source.zig");
const Allocator = std.mem.Allocator;
const leaf = "widgets/ScrollAreaWidget.zig";
pub const marker_name = "zushell_hover_scrollbars_patch";

pub fn apply(b: *std.Build, dep: *std.Build.Dependency, dvui: *std.Build.Module) !void {
    const source = try dependency_source.read(b, dep, "src/" ++ leaf, 1024 * 1024);
    defer b.allocator.free(source);
    const patched = try patchSource(b.allocator, source);
    defer b.allocator.free(patched);
    const files = b.addWriteFiles();
    const module = b.createModule(.{ .root_source_file = files.add(leaf, patched), .target = dvui.resolved_target, .optimize = dvui.optimize });
    module.addImport("../dvui.zig", dvui);
    dvui.addImport(leaf, module);
}

pub fn patchSource(gpa: Allocator, source: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, source, marker_name) != null) return error.AlreadyPatched;
    var patched = try gpa.dupe(u8, source);
    errdefer gpa.free(patched);
    try replaceOne(gpa, &patched, "vbar_grab: ?ScrollBarWidget.Grab = null,", "vbar_grab: ?ScrollBarWidget.Grab = null,\nvbar_id: ?dvui.Id = null,");
    try replaceOne(gpa, &patched, "hbar_grab: ?ScrollBarWidget.Grab = null,", "hbar_grab: ?ScrollBarWidget.Grab = null,\nhbar_id: ?dvui.Id = null,");
    try replaceOne(gpa, &patched, "        if (overlay) {\n            self.vbar_grab = vbar.grab();", "        self.vbar_id = vbar.data().id;\n        if (overlay) {\n            self.vbar_grab = vbar.grab();");
    try replaceOne(gpa, &patched, "        if (overlay) {\n            self.hbar_grab = hbar.grab();", "        self.hbar_id = hbar.data().id;\n        if (overlay) {\n            self.hbar_grab = hbar.grab();");
    try replaceOne(gpa, &patched, "            vbar.grab().draw();", "            if (self.showScrollbar(.vertical, self.vbar_id)) vbar.grab().draw();");
    try replaceOne(gpa, &patched, "            hbar.grab().draw();", "            if (self.showScrollbar(.horizontal, self.hbar_id)) hbar.grab().draw();");
    try replaceOne(gpa, &patched, "    if (self.hbar_grab) |hb| hb.draw();", "    if (self.hbar_grab) |hb| {\n        if (self.showScrollbar(.horizontal, self.hbar_id)) hb.draw();\n    }");
    try replaceOne(gpa, &patched, "    if (self.vbar_grab) |vb| vb.draw();", "    if (self.vbar_grab) |vb| {\n        if (self.showScrollbar(.vertical, self.vbar_id)) vb.draw();\n    }");
    const result = try std.mem.concat(gpa, u8, &.{ patched, @embedFile("dvui_scrollbar/hover.zig") });
    gpa.free(patched);
    return result;
}

fn replaceOne(gpa: Allocator, source: *[]u8, anchor: []const u8, replacement: []const u8) !void {
    const offset = std.mem.indexOf(u8, source.*, anchor) orelse return error.SourceDrift;
    if (std.mem.indexOf(u8, source.*[offset + anchor.len ..], anchor) != null) return error.SourceDrift;
    const updated = try std.mem.concat(gpa, u8, &.{ source.*[0..offset], replacement, source.*[offset + anchor.len ..] });
    gpa.free(source.*);
    source.* = updated;
}

const fixture =
    "vbar_grab: ?ScrollBarWidget.Grab = null,\n" ++
    "hbar_grab: ?ScrollBarWidget.Grab = null,\n" ++
    "        if (overlay) {\n            self.vbar_grab = vbar.grab();\n" ++
    "            vbar.grab().draw();\n" ++
    "        if (overlay) {\n            self.hbar_grab = hbar.grab();\n" ++
    "            hbar.grab().draw();\n" ++
    "    if (self.hbar_grab) |hb| hb.draw();\n" ++
    "    if (self.vbar_grab) |vb| vb.draw();\n";

test "overlay guards pinned source drift and duplicate application" {
    const a = std.testing.allocator;
    const patched = try patchSource(a, fixture);
    defer a.free(patched);
    try std.testing.expectError(error.AlreadyPatched, patchSource(a, patched));
    try std.testing.expectError(error.SourceDrift, patchSource(a, "changed upstream scroll area"));
    const duplicated = try std.mem.concat(a, u8, &.{ fixture, "\nvbar_grab: ?ScrollBarWidget.Grab = null," });
    defer a.free(duplicated);
    try std.testing.expectError(error.SourceDrift, patchSource(a, duplicated));
}
