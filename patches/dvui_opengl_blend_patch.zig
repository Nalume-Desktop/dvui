//! Native texture blending and GLES-compatible target readback for pinned DVUI.
const std = @import("std");
const dependency_source = @import("dependency_source.zig");
const Allocator = std.mem.Allocator;

pub fn apply(b: *std.Build, dep: *std.Build.Dependency, dvui: *std.Build.Module) !void {
    const original_renderer = dvui.import_table.get("render_backend") orelse return error.MissingRenderer;
    const platform = dvui.import_table.get("backend") orelse return error.MissingPlatform;
    const source = try dependency_source.read(b, dep, "src/backends/render/opengl.zig", 1024 * 1024);
    defer b.allocator.free(source);
    const patched = try patchRenderer(b.allocator, source);
    defer b.allocator.free(patched);
    const backend = try dependency_source.read(b, dep, "src/Backend.zig", 1024 * 1024);
    defer b.allocator.free(backend);
    var backend_patched = try b.allocator.dupe(u8, backend);
    defer b.allocator.free(backend_patched);
    // The optional operation is provided by the selected renderer, rather than the platform.
    try replaceOne(b.allocator, &backend_patched, "pub const support_texture_blend = @hasDecl(Implementation, \"textureBlend\");", "pub const support_texture_blend = @hasDecl(if (dvui.render_backend.kind == .default) Implementation else dvui.render_backend, \"textureBlend\");");
    const files = b.addWriteFiles();
    const renderer = b.createModule(.{ .root_source_file = files.add("opengl.zig", patched), .target = dvui.resolved_target, .optimize = dvui.optimize });
    var imports = original_renderer.import_table.iterator();
    while (imports.next()) |entry| renderer.addImport(entry.key_ptr.*, entry.value_ptr.*);
    dvui.addImport("render_backend", renderer);
    const common = b.createModule(.{ .root_source_file = dep.path("src/backends/common.zig"), .target = dvui.resolved_target, .optimize = dvui.optimize });
    common.addImport("../dvui.zig", dvui);
    const api = b.createModule(.{ .root_source_file = files.add("Backend.zig", backend_patched), .target = dvui.resolved_target, .optimize = dvui.optimize });
    api.addImport("dvui.zig", dvui);
    api.addImport("backend", platform);
    api.addImport("backends/common.zig", common);
    dvui.addImport("Backend.zig", api);
}

fn patchRenderer(gpa: Allocator, source: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, source, "zushell_opengl_texture_blend_patch") != null) return error.AlreadyPatched;
    var patched = try gpa.dupe(u8, source);
    errdefer gpa.free(patched);
    try replaceOne(gpa, &patched, "framebuffers: std.AutoHashMapUnmanaged(u32, u32) = .empty,", "framebuffers: std.AutoHashMapUnmanaged(u32, u32) = .empty,\ntexture_blends: std.AutoHashMapUnmanaged(u32, dvui.Backend.TextureBlend) = .empty,");
    try replaceOne(gpa, &patched, "    self.framebuffers.deinit(self.allocator);", "    self.texture_blends.deinit(self.allocator);\n    self.framebuffers.deinit(self.allocator);");
    const draw = "pub fn drawClippedTriangles(self: *@This(), physical_size: dvui.Size.Physical, maybe_texture: ?dvui.Texture, vtx: []const dvui.Vertex, idx: []const dvui.Vertex.Index, maybe_clipr: ?dvui.Rect.Physical) !void {";
    const selected = try std.mem.concat(gpa, u8, &.{ draw, "\n    const blend = if (maybe_texture) |texture| self.texture_blends.get(@intCast(@intFromPtr(texture.ptr))) orelse .over else .over;\n    switch (blend) {\n        .over => gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA),\n        .add => gl.blendFunc(gl.ONE, gl.ONE),\n        .copy => gl.blendFunc(gl.ONE, gl.ZERO),\n    }" });
    defer gpa.free(selected);
    try replaceOne(gpa, &patched, draw, selected);
    inline for (.{ "pub fn textureDestroy(self: *@This(), texture: dvui.Texture) void {", "pub fn textureDestroyTarget(self: *@This(), texture: dvui.Texture.Target) void {" }) |signature| {
        const anchor = signature ++ "\n    const handle: u32 = @intCast(@intFromPtr(texture.ptr));";
        const replacement = anchor ++ "\n    _ = self.texture_blends.remove(handle);";
        try replaceOne(gpa, &patched, anchor, replacement);
    }
    // Wayland uses GLES 3: glGetTexImage is desktop-only and may silently leave
    // the destination untouched. Read the existing framebuffer instead.
    try replaceOne(gpa, &patched, "pub fn textureReadTarget(_: *@This(), texture: dvui.TextureTarget, pixels_out: [*]u8) !void {\n    gl.bindTexture(gl.TEXTURE_2D, @intCast(@intFromPtr(texture.ptr)));\n    gl.getTexImage(gl.TEXTURE_2D, 0, gl.RGBA, gl.UNSIGNED_BYTE, pixels_out);\n}", read_target_method);
    const result = try std.mem.concat(gpa, u8, &.{ patched, blend_method });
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

const blend_method =
    \\
    \\pub const zushell_opengl_texture_blend_patch = true;
    \\pub fn textureBlend(self: *@This(), texture: dvui.Texture, blend: dvui.Backend.TextureBlend) !void {
    \\    const handle: u32 = @intCast(@intFromPtr(texture.ptr));
    \\    if (blend == .over) {
    \\        _ = self.texture_blends.remove(handle);
    \\    } else try self.texture_blends.put(self.allocator, handle, blend);
    \\}
    \\
;

const read_target_method =
    \\pub fn textureReadTarget(self: *@This(), texture: dvui.TextureTarget, pixels_out: [*]u8) !void {
    \\    const fbo = self.framebuffers.get(@intCast(@intFromPtr(texture.ptr))) orelse return error.TextureRead;
    \\    var previous: i32 = 0;
    \\    gl.getIntegerv(gl.READ_FRAMEBUFFER_BINDING, &previous);
    \\    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, fbo);
    \\    defer gl.bindFramebuffer(gl.READ_FRAMEBUFFER, @intCast(previous));
    \\    gl.readPixels(0, 0, @intCast(texture.width), @intCast(texture.height), gl.RGBA, gl.UNSIGNED_BYTE, pixels_out);
    \\}
;
