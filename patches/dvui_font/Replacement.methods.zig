pub fn glyphInfoGetOrReplacement(self: *Entry, gpa: std.mem.Allocator, codepoint: u32) std.mem.Allocator.Error!GlyphInfo {
    const cp: u32 = if (codepoint == 0 or self.hasGlyph(codepoint)) codepoint else if (self.hasGlyph(std.unicode.replacement_character)) std.unicode.replacement_character else 0;
    return self.glyphInfoGet(gpa, cp) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A font can have no U+FFFD. Never assume replacement lookup succeeds.
        error.FontError => self.glyphInfoGet(gpa, 0) catch |fallback_err| switch (fallback_err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FontError => .{ .advance = self.em_height * 0.5, .leftBearing = 0, .topBearing = 0, .w = 0, .h = 0, .uv = .{ 0, 0 } },
        },
    };
}
