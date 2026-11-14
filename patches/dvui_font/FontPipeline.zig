//! Shared coverage/metrics boundary. Codepoint rasterization remains DVUI's;
//! these runs do not claim shaping, bidi, color emoji, or grapheme editing.
const std = @import("std");
const dvui = @import("dvui.zig");
const Grapheme = @import("Grapheme.zig");
const Entry = dvui.Font.Cache.Entry;

pub const MissFn = *const fn (?*anyopaque, u64, []const u8, dvui.Font.Weight, dvui.Font.Style, []const u8) void;
pub const ResolvedGlyph = struct {
    entry: *Entry,
    codepoint: u32,
    glyph: Entry.GlyphInfo,
    ratio: f32,
    byte_start: usize,
    byte_end: usize,
    cluster_start: usize,
    cluster_end: usize,
    missing: bool,
};
pub const Metrics = struct { ascent: f32, descent: f32, height: f32 };

pub fn ignorable(cp: u32) bool {
    return cp == 0x00ad or cp == 0x034f or cp == 0x061c or
        (cp >= 0x115f and cp <= 0x1160) or (cp >= 0x17b4 and cp <= 0x17b5) or
        (cp >= 0x180b and cp <= 0x180f) or (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or
        cp == 0x3164 or (cp >= 0xfe00 and cp <= 0xfe0f) or cp == 0xfeff or
        cp == 0xffa0 or (cp >= 0xfff0 and cp <= 0xfff8) or
        (cp >= 0x1bca0 and cp <= 0x1bca3) or (cp >= 0x1d173 and cp <= 0x1d17a) or
        (cp >= 0xe0000 and cp <= 0xe0fff);
}
fn selector(cp: u32) bool {
    return (cp >= 0xfe00 and cp <= 0xfe0f) or (cp >= 0xe0100 and cp <= 0xe01ef);
}
fn covers(entry: *Entry, cluster: []const u8) bool {
    var it = std.unicode.Utf8View.initUnchecked(cluster).iterator();
    var previous: u32 = 0;
    while (it.nextCodepoint()) |cp| {
        if (selector(cp)) {
            // cmap format 14 coverage is distinct from a standalone selector glyph.
            if (dvui.useFreeType and @hasDecl(dvui.c, "FT_Face_GetCharVariantIndex")) {
                if (dvui.c.FT_Face_GetCharVariantIndex(entry.face, previous, cp) == 0) return false;
            } else return false;
        } else if (!ignorable(cp) and cp != '\n' and cp != '\r' and !entry.hasGlyph(cp)) return false;
        if (!ignorable(cp)) previous = cp;
    }
    return true;
}

/// A source-id-qualified Font is never recursively resolved to other faces.
/// getOrCreate warms the relevant entries before handing out map pointers.
/// Input must be validated UTF-8, byte must start a codepoint, and one Cursor
/// belongs to one immutable text slice. Native DVUI widgets sanitize via toUtf8.
pub const Cursor = struct {
    bounds: Grapheme.Bounds = .{ .start = 0, .end = 0 },
    pub fn resolve(self: *Cursor, primary: *Entry, gpa: std.mem.Allocator, text: []const u8, byte: usize) std.mem.Allocator.Error!ResolvedGlyph {
        if (byte < self.bounds.start) self.bounds = .{ .start = 0, .end = 0 };
        while (byte >= self.bounds.end and self.bounds.end < text.len) {
            self.bounds.start = self.bounds.end;
            self.bounds.end = Grapheme.nextEnd(text, self.bounds.start);
        }
        return resolveCluster(primary, gpa, text, byte, self.bounds);
    }
};
/// Same validated UTF-8/codepoint-boundary preconditions as Cursor.resolve.
pub fn resolve(primary: *Entry, gpa: std.mem.Allocator, text: []const u8, byte: usize) std.mem.Allocator.Error!ResolvedGlyph {
    return resolveCluster(primary, gpa, text, byte, Grapheme.containing(text, byte));
}
fn resolveCluster(primary: *Entry, gpa: std.mem.Allocator, text: []const u8, byte: usize, bounds: Grapheme.Bounds) std.mem.Allocator.Error!ResolvedGlyph {
    const cp_len = std.unicode.utf8ByteSequenceLength(text[byte]) catch unreachable;
    const cp = std.unicode.utf8Decode(text[byte..][0..cp_len]) catch unreachable;
    const cluster = text[bounds.start..bounds.end];
    const cw = dvui.currentWindow();
    var chosen = primary;
    var found = covers(primary, cluster);
    if (!found and primary.request_font.source_id == 0) {
        for (cw.fonts.database.items) |source| {
            if (source.generation != primary.source_generation or source.identity == 0 or
                source.weight != primary.request_font.weight or source.style != primary.request_font.style or
                !std.mem.eql(u8, source.familyName(), primary.request_font.familyName())) continue;
            const font = source.font().withSize(primary.request_font.size);
            const entry = cw.fonts.cache.getPtr(font.hash()) orelse continue;
            if (covers(entry, cluster)) {
                chosen = entry;
                found = true;
                break;
            }
        }
    }
    if (!found) {
        // Bounded negative cache. The service coalesces work; reset on publication.
        const hash = std.hash.Wyhash.hash(primary.request_font.hash(), cluster);
        if (!cw.fonts.coverage_misses.contains(hash)) {
            if (cw.fonts.coverage_misses.count() < 256) cw.fonts.coverage_misses.put(gpa, hash, {}) catch {};
            if (cw.fonts.coverage_miss) |callback| callback(cw.fonts.coverage_context, primary.source_generation, primary.request_font.familyName(), primary.request_font.weight, primary.request_font.style, cluster);
        }
    }
    // Preserve one-to-one original byte mappings. Missing printable codepoints
    // use U+FFFD, then the face's .notdef; controls consume no horizontal space.
    var display: u32 = if (cp == 10 or cp == 13) ' ' else if (!found) 0xfffd else cp;
    if (dvui.useFreeType and found and !ignorable(cp) and byte + cp_len < bounds.end) {
        const next_byte = byte + cp_len;
        const next_len = std.unicode.utf8ByteSequenceLength(text[next_byte]) catch unreachable;
        const next = std.unicode.utf8Decode(text[next_byte..][0..next_len]) catch unreachable;
        if (selector(next) and @hasDecl(dvui.c, "FT_Face_GetCharVariantIndex")) {
            const index = dvui.c.FT_Face_GetCharVariantIndex(chosen.face, cp, next);
            if (index != 0) display = 0x80000000 | index;
        }
    }
    var gi = try chosen.glyphInfoGetOrReplacement(gpa, display);
    if (ignorable(cp)) {
        gi.w = 0;
        gi.h = 0;
        gi.advance = 0;
    }
    const ratio = if (cw.snap_to_pixels) @as(f32, 1) else primary.em_height / chosen.em_height;
    gi.w *= ratio;
    gi.h *= ratio;
    gi.advance *= ratio;
    gi.leftBearing *= ratio;
    gi.topBearing *= ratio;
    return .{ .entry = chosen, .codepoint = display, .glyph = gi, .ratio = ratio, .byte_start = byte, .byte_end = byte + cp_len, .cluster_start = bounds.start, .cluster_end = bounds.end, .missing = !found };
}

pub fn kern(previous: ?ResolvedGlyph, current: ResolvedGlyph) f32 {
    const prev = previous orelse return 0;
    if (prev.entry != current.entry or prev.missing or current.missing) return 0;
    return current.entry.kern(prev.codepoint, current.codepoint) * current.ratio;
}

/// Input must be validated UTF-8 (native widget input already is).
pub fn metrics(primary: *Entry, gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Metrics {
    var ascent = primary.ascent;
    var descent = primary.height - primary.ascent;
    var cursor: Cursor = .{};
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') break;
        const glyph = try cursor.resolve(primary, gpa, text, i);
        ascent = @max(ascent, @max(glyph.entry.ascent * glyph.ratio, glyph.glyph.topBearing));
        descent = @max(descent, @max((glyph.entry.height - glyph.entry.ascent) * glyph.ratio, glyph.glyph.h - glyph.glyph.topBearing));
        i = glyph.byte_end;
    }
    return .{ .ascent = ascent, .descent = descent, .height = ascent + descent };
}
