/// Warm all registered faces before returning map pointers. Coverage lookup
/// then only uses getPtr, so choosing a fallback never reallocates this map.
pub fn getOrCreate(self: *Cache, gpa: std.mem.Allocator, font: Font) std.mem.Allocator.Error!*Entry {
    if (font.source_id == 0) {
        for (self.database.items) |source| {
            if (source.identity != 0 and source.weight == font.weight and source.style == font.style and std.mem.eql(u8, source.familyName(), font.familyName())) {
                _ = try self.getOrCreateSingle(gpa, source.font().withSize(font.size));
            }
        }
    }
    return self.getOrCreateSingle(gpa, font);
}
