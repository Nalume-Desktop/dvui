//! Guarded imported-leaf overlay for DVUI 164b69f397419b8d06e4579b9b8a86fa0b1ed071.
//! No writes to the dependency cache. Composes the clipboard TextEntry overlay.
const std = @import("std");
const dependency_source = @import("dependency_source.zig");
const clipboard = @import("dvui_clipboard_patch.zig");
const Allocator = std.mem.Allocator;
pub const marker_name = "zushell_font_pipeline_patch";

pub fn apply(b: *std.Build, dep: *std.Build.Dependency, dvui: *std.Build.Module) !void {
    const files = b.addWriteFiles();
    _ = files.add("FontPipeline.zig", @embedFile("dvui_font/FontPipeline.zig"));
    _ = files.add("Grapheme.zig", @embedFile("dvui_font/Grapheme.zig"));
    _ = files.add("UnicodeGrapheme.zig", @embedFile("dvui_font/UnicodeGrapheme.zig"));
    _ = files.addCopyFile(dep.path("src/fonts/bitstream-vera/Vera.ttf"), "fonts/bitstream-vera/Vera.ttf");
    inline for (.{ "Font.zig", "FontCache.zig", "Window.zig", "render.zig", "widgets/TextLayoutWidget.zig", "widgets/TextEntryWidget.zig" }) |leaf| {
        const source = try dependency_source.read(b, dep, "src/" ++ leaf, 1024 * 1024);
        defer b.allocator.free(source);
        const patched = try patchSource(b.allocator, leaf, source);
        defer b.allocator.free(patched);
        const module = b.createModule(.{ .root_source_file = files.add(leaf, patched), .target = dvui.resolved_target, .optimize = dvui.optimize });
        module.addImport(if (std.mem.startsWith(u8, leaf, "widgets/")) "../dvui.zig" else "dvui.zig", dvui);
        if (std.mem.eql(u8, leaf, "Window.zig")) {
            const stack = b.createModule(.{ .root_source_file = dep.path("src/WidgetStack.zig"), .target = dvui.resolved_target, .optimize = dvui.optimize });
            stack.addImport("dvui.zig", dvui);
            module.addImport("WidgetStack.zig", stack);
        }
        dvui.addImport(leaf, module);
    }
}

pub fn patchSource(gpa: Allocator, leaf: []const u8, source: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, source, marker_name) != null) return error.AlreadyPatched;
    var p = try gpa.dupe(u8, source);
    errdefer gpa.free(p);
    if (std.mem.eql(u8, leaf, "Font.zig")) try patchFont(gpa, &p) else if (std.mem.eql(u8, leaf, "FontCache.zig")) try patchCache(gpa, &p) else if (std.mem.eql(u8, leaf, "Window.zig")) {
        try before(gpa, &p, "fonts: dvui.Font.Cache = .{},", "font_epoch: u64 = 0,\n");
        try append(gpa, &p, @embedFile("dvui_font/Window.methods.zig"));
    } else if (std.mem.eql(u8, leaf, "render.zig")) try patchRender(gpa, &p) else if (std.mem.eql(u8, leaf, "widgets/TextLayoutWidget.zig")) {
        try before(gpa, &p, "    self.selection = if (init_opts.selection)", @embedFile("dvui_font/Layout.epoch.zig"));
        // Layout advances txt while wrapping; only the original conversion can own memory.
        try one(gpa, &p, "    var txt = dvui.toUtf8(cw.lifo(), text_in) catch |err| blk: {", "    const utf8_text = dvui.toUtf8(cw.lifo(), text_in) catch |err| blk: {");
        try one(gpa, &p, "    defer if (txt.ptr != text_in.ptr) cw.lifo().free(txt);", "    defer if (utf8_text.ptr != text_in.ptr) cw.lifo().free(utf8_text);\n    var txt = utf8_text;");
    } else if (std.mem.eql(u8, leaf, "widgets/TextEntryWidget.zig")) {
        const q = try clipboard.patchSource(gpa, p);
        gpa.free(p);
        p = q;
    } else return error.UnsupportedLeaf;
    try append(gpa, &p, "\npub const zushell_font_pipeline_patch = true;\n");
    return p;
}

fn patchFont(gpa: Allocator, p: *[]u8) !void {
    try before(gpa, p, "\nstyle: Style = .normal,", "\nsource_id: u64 = 0,");
    try one(gpa, p, "    h.update(std.mem.asBytes(&self.style));", "    h.update(std.mem.asBytes(&self.style));\n    h.update(std.mem.asBytes(&self.source_id));");
    try before(gpa, p, "    // currently we assume that a single ttf only produces one", @embedFile("dvui_font/Source.fields.zig"));
    try one(gpa, p, "            .family = self.family,", "            .family = self.family,\n            .source_id = self.identity,");
    try one(gpa, p, "        ao.* = fce.ascent;", "        const end = if (opts.end_idx) |out| out.* else text.len;\n        const mixed = Pipeline.metrics(fce, cw.gpa, text[0..end]) catch return .{ .w = 10, .h = 10 };\n        ao.* = mixed.ascent;");
    try append(gpa, p, "\npub const Pipeline = @import(\"FontPipeline.zig\");\n");
}

fn patchCache(gpa: Allocator, p: *[]u8) !void {
    // Cache moved out of Font.zig; normalize its outer indentation for the
    // guarded cache/entry hooks and embedded method bodies.
    var indented: std.ArrayList(u8) = .empty;
    defer indented.deinit(gpa);
    var lines = std.mem.splitScalar(u8, p.*, '\n');
    while (lines.next()) |line| {
        try indented.appendSlice(gpa, "    ");
        try indented.appendSlice(gpa, line);
        try indented.append(gpa, '\n');
    }
    const normalized = try indented.toOwnedSlice(gpa);
    gpa.free(p.*);
    p.* = normalized;
    try one(gpa, p, "const Font = @import(\"Font.zig\");", "const Font = dvui.Font;\nconst Pipeline = Font.Pipeline;");
    try before(gpa, p, "    database: std.ArrayList(Source) = .empty,", @embedFile("dvui_font/Cache.fields.zig"));
    try before(gpa, p, "        self.database.deinit(gpa);", "        self.coverage_misses.deinit(gpa);\n");
    try one(gpa, p, "            if (std.mem.eql(u8, font.familyName(), source.familyName())) {", "            if ((font.source_id == 0 or font.source_id == source.identity) and std.mem.eql(u8, font.familyName(), source.familyName())) {");
    try one(gpa, p, "    pub fn getOrCreate(self: *Cache, gpa: std.mem.Allocator, font: Font) std.mem.Allocator.Error!*Entry {", "    fn getOrCreateSingle(self: *Cache, gpa: std.mem.Allocator, font: Font) std.mem.Allocator.Error!*Entry {");
    try before(gpa, p, "    fn getOrCreateSingle(", @embedFile("dvui_font/Cache.methods.zig"));
    try before(gpa, p, "        face: if (impl == .FreeType)", "        request_font: Font = .{},\n        source_generation: u64 = 0,\n        source: Source = Source.fallback,\n");
    try one(gpa, p, "        const GlyphInfo = struct {", "        pub const GlyphInfo = struct {");
    try before(gpa, p, "        pub fn init(gpa: std.mem.Allocator, source: Source, font: Font, embolden: bool) Error!Entry {", @embedFile("dvui_font/Entry.methods.zig"));
    try before(gpa, p, "        pub fn init(gpa: std.mem.Allocator, source: Source, font: Font, embolden: bool) Error!Entry {", @embedFile("dvui_font/Entry.raster.zig"));
    try one(gpa, p, "c.FT_Open_Face(dvui.ft2lib, &args, 0, &face)", "c.FT_Open_Face(dvui.ft2lib, &args, @intCast(source.face_index), &face)");
    try before(gpa, p, "                var pixel_size =", @embedFile("dvui_font/Entry.transform.zig"));
    try one(gpa, p, "c.stbtt_GetFontOffsetForIndex(source.bytes.ptr, 0)", "c.stbtt_GetFontOffsetForIndex(source.bytes.ptr, @intCast(source.face_index))");
    try between(gpa, p, "                    const M = try entry.glyphInfoGenerate('M');", "                    if (M.h <= font.size", "                    const sizing_height = try entry.sizingHeight(fascent);\n\n");
    try one(gpa, p, "if (M.h <= font.size", "if (sizing_height <= font.size");
    try one(gpa, p, "entry.em_height = M.h;", "entry.em_height = sizing_height;");
    try between(gpa, p, "                const M = try entry.glyphInfoGenerate('M');\n                if", "                entry.scaleFactor =", "                const sizing_height = try entry.sizingHeight(@floatFromInt(face_ascent));\n");
    try one(gpa, p, " / M.h;", " / sizing_height;");
    try one(gpa, p, "entry.scaleFactor * M.h;", "entry.scaleFactor * sizing_height;");
    try each(gpa, p, ".face = face,", ".source = source,\n                    .request_font = font,\n                    .source_generation = source.generation,\n                    .face = face,", 2);
    try each(gpa, p, "entry.embolden = embolden;", "entry.embolden = embolden or source.embolden or (source.generation != 0 and font.weight == .bold and source.actual_weight < 180);", 2);
    try between(gpa, p, "        pub fn glyphInfoGetOrReplacement(", "        pub fn glyphInfoGet(", @embedFile("dvui_font/Replacement.methods.zig"));
    try one(gpa, p, "        pub fn glyphInfoGet(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) (std.mem.Allocator.Error || Error)!GlyphInfo {", "        pub fn glyphInfoGet(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) (std.mem.Allocator.Error || Error)!GlyphInfo {\n            if (codepoint != 0 and !self.hasGlyph(codepoint)) return error.FontError;");
    try each(gpa, p, "FreeType.intToError(c.FT_Load_Char(self.face, codepoint, @as(i32, @bitCast(FreeType.LoadFlags{ .render = false }))))", "self.loadGlyph(codepoint)", 2);
    try one(gpa, p, "c.FT_Render_Glyph(self.face.*.glyph, c.FT_RENDER_MODE_NORMAL)", "c.FT_Render_Glyph(self.face.*.glyph, if (self.source.antialias) c.FT_RENDER_MODE_NORMAL else c.FT_RENDER_MODE_MONO)");
    try one(gpa, p, "bitmap.buffer[@as(usize, @intCast(row * bitmap.pitch + col))]", "bitmapAlpha(bitmap, @intCast(row), @intCast(col))");
    try one(gpa, p, "c.FT_Get_Char_Index(fce.face, codepoint1)", "fce.charIndex(codepoint1)");
    try one(gpa, p, "c.FT_Get_Char_Index(fce.face, codepoint2)", "fce.charIndex(codepoint2)");
    try one(gpa, p, "            var last_codepoint: u32 = 0;", "            var last_codepoint: u32 = 0;\n            var previous: ?Pipeline.ResolvedGlyph = null;\n            var cursor: Pipeline.Cursor = .{};");
    try one(gpa, p, "                const gi = try self.glyphInfoGetOrReplacement(gpa, codepoint);", "                const resolved = try cursor.resolve(self, gpa, text, i);\n                const gi = resolved.glyph;");
    try one(gpa, p, "                    const kk = self.kern(last_codepoint, codepoint);", "                    const kk = Pipeline.kern(previous, resolved);");
    try one(gpa, p, "                last_codepoint = codepoint;", "                last_codepoint = codepoint;\n                previous = resolved;");
    try one(gpa, p, "            return Size{ .w = tw, .h = th };", "            const mixed = try Pipeline.metrics(self, gpa, text[0..ei]);\n            return Size{ .w = tw, .h = @max(th, mixed.height) };");
}

fn patchRender(gpa: Allocator, p: *[]u8) !void {
    try one(gpa, p, "    var fce_ascent = fce.ascent;", "    const mixed = try dvui.Font.Pipeline.metrics(fce, cw.gpa, utf8_text);\n    var fce_ascent = mixed.ascent;");
    try between(gpa, p, "    // make sure the cache has all the glyphs we need", "    // Generate new texture atlas", @embedFile("dvui_font/Render.prewarm.zig"));
    try one(gpa, p, "    const texture_atlas = fce.getTextureAtlas", "    _ = fce.getTextureAtlas");
    try one(gpa, p, "    const atlas_size: Size = .{ .w = @floatFromInt(texture_atlas.width), .h = @floatFromInt(texture_atlas.height) };", @embedFile("dvui_font/Render.batches.zig"));
    try one(gpa, p, "    var last_codepoint: u32 = 0;", "    var last_codepoint: u32 = 0;\n    var previous: ?dvui.Font.Pipeline.ResolvedGlyph = null;\n    var cursor: dvui.Font.Pipeline.Cursor = .{};");
    try one(gpa, p, "        var gi = try fce.glyphInfoGetOrReplacement(cw.gpa, if (halfspace) ' ' else codepoint);", @embedFile("dvui_font/Render.resolve.zig"));
    try one(gpa, p, "            const kk = fce.kern(last_codepoint, codepoint);", "            const kk = dvui.Font.Pipeline.kern(previous, resolved);");
    try one(gpa, p, "        last_codepoint = codepoint;", "        last_codepoint = codepoint;\n        previous = resolved;");
    try one(gpa, p, "        if (gi.w > 0) {", "        if (gi.w > 0) {\n            if (batches.items.len == 0 or batches.items[batches.items.len - 1].texture.ptr != glyph_atlas.ptr) {\n                try batches.append(cw.arena(), .{ .start = builder.indices.items.len, .texture = glyph_atlas });\n            }");
    try each(gpa, p, "fce.height * target_fraction * opts.font.line_height_factor", "mixed.height * target_fraction * opts.font.line_height_factor", 2);
    try one(gpa, p, "    try renderTriangles(tri, texture_atlas);", @embedFile("dvui_font/Render.submit.zig"));
}

fn one(gpa: Allocator, p: *[]u8, old: []const u8, replacement: []const u8) !void {
    try each(gpa, p, old, replacement, 1);
}
fn each(gpa: Allocator, p: *[]u8, old: []const u8, replacement: []const u8, expected: usize) !void {
    if (old.len == 0 or std.mem.count(u8, p.*, old) != expected) {
        if (!@import("builtin").is_test) std.debug.print("DVUI font overlay drift: expected {d} occurrences of {s}\n", .{ expected, old });
        return error.PinnedSourceDrift;
    }
    const next = try std.mem.replaceOwned(u8, gpa, p.*, old, replacement);
    gpa.free(p.*);
    p.* = next;
}
fn before(gpa: Allocator, p: *[]u8, needle: []const u8, text: []const u8) !void {
    const q = try std.mem.concat(gpa, u8, &.{ text, needle });
    defer gpa.free(q);
    try one(gpa, p, needle, q);
}
fn append(gpa: Allocator, p: *[]u8, text: []const u8) !void {
    const q = try std.mem.concat(gpa, u8, &.{ p.*, text });
    gpa.free(p.*);
    p.* = q;
}
fn between(gpa: Allocator, p: *[]u8, start: []const u8, end: []const u8, replacement: []const u8) !void {
    if (std.mem.count(u8, p.*, start) != 1 or std.mem.count(u8, p.*, end) != 1) return error.PinnedSourceDrift;
    const a = std.mem.indexOf(u8, p.*, start).?;
    const z = std.mem.indexOfPos(u8, p.*, a, end) orelse return error.PinnedSourceDrift;
    const q = try std.mem.concat(gpa, u8, &.{ p.*[0..a], replacement, p.*[z..] });
    gpa.free(p.*);
    p.* = q;
}

test "guard rejects source drift and double patch" {
    try std.testing.expectError(error.PinnedSourceDrift, patchSource(std.testing.allocator, "Font.zig", "different dependency"));
    try std.testing.expectError(error.AlreadyPatched, patchSource(std.testing.allocator, "Font.zig", marker_name));
}

comptime {
    _ = @import("dvui_font/GraphemeTests.zig");
}
