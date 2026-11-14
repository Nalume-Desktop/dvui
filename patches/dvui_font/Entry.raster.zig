fn loadFlags(self: *Entry) i32 {
    var flags: i32 = c.FT_LOAD_DEFAULT;
    if (!self.source.hinting or self.source.hint_style == 0) flags |= c.FT_LOAD_NO_HINTING;
    if (self.source.autohint) flags |= c.FT_LOAD_FORCE_AUTOHINT;
    if (!self.source.embedded_bitmap) flags |= c.FT_LOAD_NO_BITMAP;
    flags |= if (!self.source.antialias) c.FT_LOAD_TARGET_MONO else if (self.source.hint_style == 1) c.FT_LOAD_TARGET_LIGHT else c.FT_LOAD_TARGET_NORMAL;
    return flags;
}
fn bitmapAlpha(bitmap: c.FT_Bitmap, row: c_uint, col: c_uint) u8 {
    const pitch: usize = @intCast(@abs(bitmap.pitch));
    const actual_row: usize = if (bitmap.pitch < 0) bitmap.rows - 1 - row else row;
    const offset = actual_row * pitch;
    if (bitmap.pixel_mode == c.FT_PIXEL_MODE_MONO) {
        const mask: u8 = @as(u8, 0x80) >> @as(u3, @intCast(col % 8));
        return if (bitmap.buffer[offset + col / 8] & mask != 0) 255 else 0;
    }
    if (bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY) return bitmap.buffer[offset + col];
    // No color/subpixel interpretation in this grayscale-alpha backend.
    return 0;
}
