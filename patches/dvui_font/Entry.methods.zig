pub fn charIndex(self: *Entry, codepoint: u32) u32 {
    return if (impl == .FreeType) (if (codepoint & 0x80000000 != 0) codepoint & 0x7fffffff else c.FT_Get_Char_Index(self.face, codepoint)) else @intCast(c.stbtt_FindGlyphIndex(&self.face, @intCast(codepoint)));
}
pub fn hasGlyph(self: *Entry, codepoint: u32) bool {
    return self.charIndex(codepoint) != 0;
}
// Size script-specific fonts using face metrics when Latin M is absent.
fn sizingHeight(self: *Entry, face_ascent: f32) Error!f32 {
    if (self.hasGlyph('M')) {
        const glyph = try self.glyphInfoGenerate('M');
        if (glyph.h > 0) return glyph.h;
    }
    if (!std.math.isFinite(face_ascent) or face_ascent <= 0) return error.FontError;
    return face_ascent;
}

fn loadGlyph(self: *Entry, codepoint: u32) !void {
    return FreeType.intToError(if (codepoint & 0x80000000 != 0)
        c.FT_Load_Glyph(self.face, self.charIndex(codepoint), self.loadFlags())
    else
        c.FT_Load_Char(self.face, codepoint, self.loadFlags()));
}
