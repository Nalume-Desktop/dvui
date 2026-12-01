const resolved = if (halfspace)
    try dvui.Font.Pipeline.resolve(fce, cw.gpa, " ", 0)
else
    try cursor.resolve(fce, cw.gpa, utf8_text, i);
var gi = resolved.glyph;
const glyph_atlas = resolved.entry.getTextureAtlas(cw.gpa, cw.backend) catch |err| switch (err) {
    error.OutOfMemory => return error.OutOfMemory,
    else => return error.BackendError,
};
const atlas_size: Size = .{ .w = @as(f32, @floatFromInt(glyph_atlas.width)) * resolved.ratio, .h = @as(f32, @floatFromInt(glyph_atlas.height)) * resolved.ratio };
