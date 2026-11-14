pub fn charIndex(self: *Entry, codepoint: u32) u32 {
    return if (impl == .FreeType) (if (codepoint & 0x80000000 != 0) codepoint & 0x7fffffff else c.FT_Get_Char_Index(self.face, codepoint)) else @intCast(c.stbtt_FindGlyphIndex(&self.face, @intCast(codepoint)));
}
pub fn hasGlyph(self: *Entry, codepoint: u32) bool {
    return self.charIndex(codepoint) != 0;
}
fn loadGlyph(self: *Entry, codepoint: u32) !void {
    return FreeType.intToError(if (codepoint & 0x80000000 != 0)
        c.FT_Load_Glyph(self.face, self.charIndex(codepoint), self.loadFlags())
    else
        c.FT_Load_Char(self.face, codepoint, self.loadFlags()));
}
