    // All coverage, advances, kerning and atlas glyphs use the same resolver.
    var warm_cursor: dvui.Font.Pipeline.Cursor = .{};
    var warm_entries: std.ArrayList(*dvui.Font.Cache.Entry) = .empty;
    var warm_byte: usize = 0;
    while (warm_byte < utf8_text.len) {
        const glyph = try warm_cursor.resolve(fce, cw.gpa, utf8_text, warm_byte);
        var seen = false;
        for (warm_entries.items) |entry| { if (entry == glyph.entry) { seen = true; break; } }
        if (!seen) try warm_entries.append(cw.arena(), glyph.entry);
        warm_byte = glyph.byte_end;
    }
    for (warm_entries.items) |entry| {
        _ = entry.getTextureAtlas(cw.gpa, cw.backend) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BackendError,
        };
    }

