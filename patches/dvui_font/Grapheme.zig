//! UAX #29 extended grapheme boundaries (Unicode 17.0.0), with GB9c and GB11.
//! Clustering selects a face; it does not add shaping or change editor indices.
const std = @import("std");
const data = @import("UnicodeGrapheme.zig");
pub const Bounds = struct { start: usize, end: usize };
fn lookup(comptime T: type, ranges: []const T, cp: u21) ?T {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.first) hi = mid else if (cp > r.last) lo = mid + 1 else return r;
    }
    return null;
}
fn property(cp: u21) data.Property {
    return if (lookup(data.Range, &data.ranges, cp)) |r| r.property else .Other;
}
fn incb(cp: u21) data.InCB {
    return if (lookup(data.InCBRange, &data.incb, cp)) |r| r.property else .None;
}
fn pictographic(cp: u21) bool {
    // Emoji property rows are sorted in the generated table.
    return lookup(data.SimpleRange, &data.pictographic, cp) != null;
}
fn control(p: data.Property) bool {
    return p == .CR or p == .LF or p == .Control;
}

pub fn nextEnd(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    var i = start;
    var prev: data.Property = .Other;
    var regional_count: usize = 0;
    var ep_chain = false;
    var zwj_after_ep = false;
    var consonant_chain = false;
    var linker_seen = false;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return i + 1;
        if (i + len > text.len) return text.len;
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return i + 1;
        const prop = property(cp);
        const ic = incb(cp);
        const ep = pictographic(cp);
        if (i != start) {
            const join = if (prev == .CR and prop == .LF) true else if (control(prev) or control(prop)) false else if (prev == .L and (prop == .L or prop == .V or prop == .LV or prop == .LVT)) true else if ((prev == .LV or prev == .V) and (prop == .V or prop == .T)) true else if ((prev == .LVT or prev == .T) and prop == .T) true else if (prop == .Extend or prop == .ZWJ or prop == .SpacingMark or prev == .Prepend) true else if (ic == .Consonant and consonant_chain and linker_seen) true else if (ep and prev == .ZWJ and zwj_after_ep) true else if (prev == .Regional_Indicator and prop == .Regional_Indicator and regional_count % 2 == 1) true else false;
            if (!join) return i;
        }
        if (prop == .ZWJ) {
            zwj_after_ep = ep_chain;
            ep_chain = false;
        } else {
            zwj_after_ep = false;
            if (prop != .Extend) ep_chain = ep;
        }
        switch (ic) {
            .Consonant => {
                consonant_chain = true;
                linker_seen = false;
            },
            .Linker => {
                if (consonant_chain) linker_seen = true;
            },
            .Extend => {},
            .None => {
                consonant_chain = false;
                linker_seen = false;
            },
        }
        regional_count = if (prop == .Regional_Indicator) regional_count + 1 else 0;
        prev = prop;
        i += len;
    }
    return i;
}
pub fn containing(text: []const u8, byte: usize) Bounds {
    var start: usize = 0;
    while (start < text.len) {
        const end = nextEnd(text, start);
        if (byte < end) return .{ .start = start, .end = end };
        start = end;
    }
    return .{ .start = text.len, .end = text.len };
}

test "combining supplementary joiner and regional clusters preserve UTF-8 offsets" {
    const s = "a\u{301}\u{1f469}\u{200d}\u{1f4bb}\u{1f1e6}\u{1f1e8}x";
    try std.testing.expectEqual(@as(usize, 3), nextEnd(s, 0));
    try std.testing.expectEqual(@as(usize, 14), nextEnd(s, 3));
    try std.testing.expectEqual(@as(usize, 22), nextEnd(s, 14));
    try std.testing.expectEqual(@as(usize, 23), nextEnd(s, 22));
    try std.testing.expectEqual(Bounds{ .start = 3, .end = 14 }, containing(s, 10));
}

test "Indic linker and Hangul syllables stay together" {
    const indic = "\u{915}\u{94d}\u{915}";
    try std.testing.expectEqual(indic.len, nextEnd(indic, 0));
    const hangul = "\u{1100}\u{1161}\u{11a8}";
    try std.testing.expectEqual(hangul.len, nextEnd(hangul, 0));
}
