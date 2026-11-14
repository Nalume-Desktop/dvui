const std = @import("std");
const dependency_source = @import("dependency_source.zig");
const Allocator = std.mem.Allocator;

pub const widget_import_name = "widgets/TextEntryWidget.zig";
pub const upstream_widget_path = "src/widgets/TextEntryWidget.zig";
pub const marker_name = "zushell_clipboard_empty_noop_patch";

// Override one imported leaf; the parent alias preserves DVUI type identity.
pub fn apply(b: *std.Build, dvui_dep: *std.Build.Dependency, dvui_mod: *std.Build.Module) !void {
    const source = try dependency_source.read(b, dvui_dep, upstream_widget_path, 512 * 1024);
    defer b.allocator.free(source);
    const patched = try patchSource(b.allocator, source);
    defer b.allocator.free(patched);
    const generated = b.addWriteFiles().add("TextEntryWidget.zig", patched);
    const widget_mod = b.createModule(.{
        .root_source_file = generated,
        .target = dvui_mod.resolved_target,
        .optimize = dvui_mod.optimize,
    });
    widget_mod.addImport("../dvui.zig", dvui_mod);
    dvui_mod.addImport(widget_import_name, widget_mod);
}

pub fn patchSource(gpa: Allocator, source: []const u8) ![]u8 {
    const paste = try replaceOnce(
        gpa,
        source,
        "pub fn paste(self: *TextEntryWidget) void {\n    self.insertText(dvui.clipboardText());\n}",
        "pub fn paste(self: *TextEntryWidget) void {\n    const text = dvui.clipboardText();\n    if (text.len != 0) self.insertText(text);\n}",
    );
    defer gpa.free(paste);
    const primary = try replaceOnce(
        gpa,
        paste,
        "pub fn pastePrimary(self: *TextEntryWidget) void {\n    self.insertText(dvui.primarySelectionText());\n}",
        "pub fn pastePrimary(self: *TextEntryWidget) void {\n    const text = dvui.primarySelectionText();\n    if (text.len != 0) self.insertText(text);\n}",
    );
    defer gpa.free(primary);
    if (std.mem.find(u8, source, marker_name) != null) return error.UpstreamShapeChanged;
    return std.mem.concat(gpa, u8, &.{ "pub const zushell_clipboard_empty_noop_patch = true;\n", primary });
}

fn replaceOnce(gpa: Allocator, source: []const u8, old: []const u8, new: []const u8) ![]u8 {
    const offset = std.mem.find(u8, source, old) orelse return error.UpstreamShapeChanged;
    if (std.mem.find(u8, source[offset + old.len ..], old) != null) return error.UpstreamShapeChanged;
    const result = try gpa.alloc(u8, source.len - old.len + new.len);
    @memcpy(result[0..offset], source[0..offset]);
    @memcpy(result[offset..][0..new.len], new);
    @memcpy(result[offset + new.len ..], source[offset + old.len ..]);
    return result;
}

const fixture = "const dvui = @import(\"../dvui.zig\");\npub fn paste(self: *TextEntryWidget) void {\n    self.insertText(dvui.clipboardText());\n}\npub fn pastePrimary(self: *TextEntryWidget) void {\n    self.insertText(dvui.primarySelectionText());\n}\n";

test "leaf patch guards both empty clipboard paths and marks override" {
    const patched = try patchSource(std.testing.allocator, fixture);
    defer std.testing.allocator.free(patched);
    try std.testing.expect(std.mem.startsWith(u8, patched, "pub const zushell_clipboard_empty_noop_patch = true;"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, patched, "if (text.len != 0) self.insertText(text);"));
    try std.testing.expect(std.mem.find(u8, patched, "@import(\"../dvui.zig\")") != null);
}

test "leaf patch rejects missing duplicated and already patched source" {
    try std.testing.expectError(error.UpstreamShapeChanged, patchSource(std.testing.allocator, ""));
    const duplicate = try std.mem.concat(std.testing.allocator, u8, &.{ fixture, fixture });
    defer std.testing.allocator.free(duplicate);
    try std.testing.expectError(error.UpstreamShapeChanged, patchSource(std.testing.allocator, duplicate));
    const patched = try patchSource(std.testing.allocator, fixture);
    defer std.testing.allocator.free(patched);
    try std.testing.expectError(error.UpstreamShapeChanged, patchSource(std.testing.allocator, patched));
}

test "leaf patch is leak-free for every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

fn allocationCase(gpa: Allocator) !void {
    const patched = try patchSource(gpa, fixture);
    defer gpa.free(patched);
}
