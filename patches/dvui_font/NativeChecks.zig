//! Run from a dedicated initialized native DVUI Window with its renderer current,
//! outside begin/end. The parent supplies the backend and serial build target.
const std = @import("std");
const dvui = @import("dvui");

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .big);
}
fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .big);
}

/// Remove a mapping from pinned Vera's format-4 cmap without a host font.
/// The fixture may remap other characters in the same segment.
fn withoutAscii(gpa: std.mem.Allocator, codepoint: u16) ![]u8 {
    const bytes = try gpa.dupe(u8, dvui.Font.Source.fallback.bytes);
    errdefer gpa.free(bytes);
    var table: usize = 12;
    for (0..readU16(bytes, 4)) |_| {
        if (std.mem.eql(u8, bytes[table..][0..4], "cmap")) {
            const cmap: usize = readU32(bytes, table + 8);
            var record = cmap + 4;
            for (0..readU16(bytes, cmap + 2)) |_| {
                const sub = cmap + readU32(bytes, record + 4);
                if (readU16(bytes, sub) == 4) {
                    const count: usize = readU16(bytes, sub + 6) / 2;
                    const ends = sub + 14;
                    const starts = ends + count * 2 + 2;
                    const deltas = starts + count * 2;
                    const offsets = deltas + count * 2;
                    for (0..count) |i| {
                        if (readU16(bytes, starts + i * 2) <= codepoint and readU16(bytes, ends + i * 2) >= codepoint) {
                            if (readU16(bytes, offsets + i * 2) != 0) return error.UnexpectedFixtureCmap;
                            std.mem.writeInt(u16, bytes[deltas + i * 2 ..][0..2], 0 -% codepoint, .big);
                            return bytes;
                        }
                    }
                }
                record += 8;
            }
            return error.UnexpectedFixtureCmap;
        }
        table += 16;
    }
    return error.UnexpectedFixtureCmap;
}

var misses: usize = 0;
fn miss(_: ?*anyopaque, _: u64, _: []const u8, _: dvui.Font.Weight, _: dvui.Font.Style, _: []const u8) void {
    misses += 1;
}
fn layout(result: *dvui.TextLayoutWidget, font: dvui.Font) void {
    result.init(@src(), .{ .cache_layout = true }, .{ .font = font });
}

/// Run for each native view with that view's renderer current. Both role/style
/// slots begin with cached misses, reject malformed bytes during actual FreeType
/// staging, retry once, and then publish the later valid pinned candidate.
pub fn runRecovery(window: *dvui.Window) !void {
    const t = std.testing;
    const primary_bytes = try withoutAscii(window.gpa, 'A');
    defer window.gpa.free(primary_bytes);
    defer {
        if (window.fonts.active_generation == 0xf010 or window.fonts.active_generation == 0xf012)
            window.fonts.active_generation = 0;
        window.retireFontGeneration(0xf010);
        window.retireFontGeneration(0xf012);
    }
    const alias = dvui.Font.array("test:retry:body");
    const mono_alias = dvui.Font.array("test:retry:mono");
    const primaries = [_]dvui.Font.Source{
        .{ .family = alias, .bytes = primary_bytes, .identity = 10, .generation = 0xf010, .actual_weight = 80 },
        .{ .family = mono_alias, .weight = .bold, .bytes = primary_bytes, .identity = 11, .generation = 0xf010, .actual_weight = 200 },
    };
    try window.stageFontSources(&primaries);
    window.publishFontGeneration(0xf010, miss, null);
    misses = 0;
    const fonts = [_]dvui.Font{
        (dvui.Font{}).withFamily("test:retry:body").withSize(16),
        (dvui.Font{}).withFamily("test:retry:mono").withSize(24).withWeight(.bold),
    };
    var ended = true;
    defer {
        if (!ended) {
            _ = window.end(.{}) catch {};
        }
    }
    try window.begin(0);
    ended = false;
    for (fonts) |font| {
        const entry = try window.fonts.getOrCreate(window.gpa, font);
        try t.expect((try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0)).missing);
        _ = try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0);
    }
    try t.expectEqual(@as(usize, 2), misses);
    _ = try window.end(.{});
    ended = true;
    const old_epoch = window.font_epoch;
    const source_count = window.fonts.database.items.len;
    const bad = [_]dvui.Font.Source{.{ .family = alias, .bytes = "malformed first candidate", .identity = 12, .generation = 0xf011, .actual_weight = 80 }};
    try t.expectError(error.FontError, window.stageFontSources(&bad));
    try t.expectEqual(source_count, window.fonts.database.items.len);
    try t.expectEqual(@as(u64, 0xf010), window.fonts.active_generation);
    try t.expectEqual(old_epoch, window.font_epoch);
    // The owner calls this only once after excluding the bad snapshot candidate.
    window.retryFontCoverage(0xf010);
    try t.expectEqual(old_epoch + 1, window.font_epoch);
    try t.expectEqual(@as(u64, 0xf010), window.fonts.active_generation);
    try t.expectEqual(source_count, window.fonts.database.items.len);
    try window.begin(1);
    ended = false;
    for (fonts) |font| {
        const entry = try window.fonts.getOrCreate(window.gpa, font);
        _ = try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0);
        _ = try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0);
    }
    try t.expectEqual(@as(usize, 4), misses);
    _ = try window.end(.{});
    ended = true;
    var later: [4]dvui.Font.Source = undefined;
    for (primaries, 0..) |source, i| {
        later[i] = source;
        later[i].generation = 0xf012;
        later[i + 2] = source;
        later[i + 2].generation = 0xf012;
        later[i + 2].identity += 100;
        later[i + 2].bytes = dvui.Font.Source.fallback.bytes;
    }
    try window.stageFontSources(&later);
    window.publishFontGeneration(0xf012, miss, null);
    window.retireFontGeneration(0xf010);
    const published_epoch = window.font_epoch;
    window.retryFontCoverage(0xf010); // Late failure must not invalidate the new view.
    try t.expectEqual(published_epoch, window.font_epoch);
    try window.begin(2);
    ended = false;
    for (fonts) |font| {
        const entry = try window.fonts.getOrCreate(window.gpa, font);
        const glyph = try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0);
        try t.expect(!glyph.missing);
        try t.expect(glyph.entry.source.identity >= 100);
    }
    try t.expectEqual(@as(usize, 4), misses);
    _ = try window.end(.{});
    ended = true;
}

fn checkFontWithoutLatinM(window: *dvui.Window) !void {
    const bytes = try withoutAscii(window.gpa, 'M');
    defer window.gpa.free(bytes);
    const source: dvui.Font.Source = .{
        .family = dvui.Font.array("test:sizing:no-latin-m"),
        .bytes = bytes,
        .identity = 1,
        .generation = 0xf003,
        .actual_weight = 80,
    };
    try window.stageFontSources(&.{source});
    defer window.retireFontGeneration(source.generation);

    var entry = try dvui.Font.Cache.Entry.init(window.gpa, source, source.font().withSize(16), false);
    defer entry.deinit(window.gpa, window.backend);
    try std.testing.expect(!entry.hasGlyph('M'));
    try std.testing.expect(std.math.isFinite(entry.em_height) and entry.em_height > 0);
}

pub fn run(window: *dvui.Window) !void {
    try checkFontWithoutLatinM(window);
    try runRecovery(window);
    const primary_bytes = try withoutAscii(window.gpa, 'A');
    defer {
        // Dedicated test-window cleanup must retire the lease even on assertion
        // failure; any frame defer below drains commands before this defer runs.
        if (window.fonts.active_generation == 0xf001) window.fonts.active_generation = 0;
        window.retireFontGeneration(0xf001);
        window.gpa.free(primary_bytes);
    }
    const alias = dvui.Font.array("test:coverage:1");
    const sources = [_]dvui.Font.Source{
        .{ .family = alias, .bytes = primary_bytes, .identity = 1, .generation = 0xf001, .actual_weight = 80 },
        .{ .family = alias, .bytes = dvui.Font.Source.fallback.bytes, .identity = 2, .generation = 0xf001, .actual_weight = 80 },
    };
    try window.stageFontSources(&sources);
    misses = 0;
    window.publishFontGeneration(0xf001, miss, null);
    try window.begin(0);
    var ended = false;
    defer {
        if (!ended) {
            _ = window.end(.{}) catch {};
        }
    }
    const font = (dvui.Font{}).withFamily("test:coverage:1").withSize(16);
    const entry = try window.fonts.getOrCreate(window.gpa, font);
    try std.testing.expect(!entry.hasGlyph('A'));
    const glyph = try dvui.Font.Pipeline.resolve(entry, window.gpa, "A", 0);
    try std.testing.expectEqual(@as(u64, 2), glyph.entry.source.identity);
    try std.testing.expect(!glyph.missing);
    const measured = try entry.textSizeRaw(window.gpa, "A", .{});
    try std.testing.expectApproxEqAbs(glyph.glyph.advance, measured.w, 0.001);
    try dvui.renderText(.{ .font = font, .text = "A", .color = .{ .r = 255, .g = 255, .b = 255 }, .rs = .{ .r = .{ .x = 0, .y = 0, .w = 300, .h = 100 }, .s = 1 } });
    try std.testing.expect(glyph.entry.texture_atlas_cache != null);
    // U+4E00 is absent from both pinned Vera faces, even though FT_Load_Char
    // succeeds by returning glyph zero. Measurement/drawing must report a miss.
    _ = try dvui.Font.Pipeline.resolve(entry, window.gpa, "中", 0);
    _ = try dvui.Font.Pipeline.resolve(entry, window.gpa, "中", 0);
    try std.testing.expectEqual(@as(usize, 1), misses);
    for ([_]u32{ 0x061c, 0x115f, 0x180e, 0x3164, 0xffa0, 0x1bca0, 0x1d173 }) |cp|
        try std.testing.expect(dvui.Font.Pipeline.ignorable(cp));

    const id = first_layout: {
        var first: dvui.TextLayoutWidget = undefined;
        layout(&first, font);
        defer first.deinit();
        first.addText("AAA", .{});
        break :first_layout first.wd.id;
    };
    const selection: dvui.TextLayoutWidget.Selection = .{ .cursor = 3, .start = 1, .end = 3, .affinity = .before };
    dvui.dataSet(null, id, "_selection", selection);
    dvui.dataSet(null, id, "_sel_start_r", dvui.Rect{ .x = 9, .y = 9, .w = 9, .h = 9 });
    // Logical text/IME data belongs to its owner; the epoch must preserve it.
    dvui.dataSet(null, id, "test_owned_ime", @as(u32, 42));
    const previous_epoch = window.font_epoch;
    _ = try window.end(.{});
    ended = true;
    // Publish at the actual frame boundary; the stored epoch is now stale.
    const replacement = [_]dvui.Font.Source{.{ .family = dvui.Font.array("test:coverage:2"), .bytes = dvui.Font.Source.fallback.bytes, .identity = 3, .generation = 0xf002, .actual_weight = 80 }};
    try window.stageFontSources(&replacement);
    window.publishFontGeneration(0xf002, null, null);
    try std.testing.expectEqual(previous_epoch + 1, window.font_epoch);
    const after_font = font.withFamily("test:coverage:2");
    try window.begin(1);
    ended = false;
    {
        var after: dvui.TextLayoutWidget = undefined;
        layout(&after, after_font);
        defer after.deinit();
        try std.testing.expectEqual(id, after.wd.id);
        try std.testing.expectEqualDeep(selection, after.selection.*);
        try std.testing.expectEqual(@as(?u32, 42), dvui.dataGet(null, id, "test_owned_ime", u32));
        try std.testing.expect(dvui.dataGet(null, id, "_sel_start_r", dvui.Rect) == null);
        try std.testing.expect(!after.cache_layout);
        after.addText("AAA", .{});
    }
    _ = try window.end(.{});
    ended = true;
    // Retire after both frames, including entries from the paused old view.
    window.retireFontGeneration(0xf001);
    for (window.fonts.database.items) |source| try std.testing.expect(source.generation != 0xf001);
    var cache = window.fonts.cache.iterator();
    while (cache.next()) |item| try std.testing.expect(item.value_ptr.source_generation != 0xf001);
    // The borrowed primary_bytes is released only after its entries/atlases/face
    // have been removed, including if the owning view is paused.
}
