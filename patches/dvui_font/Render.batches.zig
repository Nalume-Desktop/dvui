const FontBatch = struct { start: usize, texture: dvui.Texture };
var batches: std.ArrayList(FontBatch) = .empty;
