const std = @import("std");
const Grapheme = @import("Grapheme.zig");

test "Unicode 17.0.0 complete UAX29 grapheme conformance" {
    var lines = std.mem.splitScalar(u8, @embedFile("GraphemeBreakTest.txt"), '\n');
    var cases: usize = 0;
    while (lines.next()) |line| {
        const body = line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len];
        var tokens = std.mem.tokenizeAny(u8, body, " \t\r");
        var text: [8192]u8 = undefined;
        var length: usize = 0;
        var expected: [1024]usize = undefined;
        var boundaries: usize = 0;
        while (tokens.next()) |token| {
            if (std.mem.eql(u8, token, "÷")) {
                expected[boundaries] = length;
                boundaries += 1;
            } else if (!std.mem.eql(u8, token, "×")) {
                const cp = try std.fmt.parseInt(u21, token, 16);
                length += try std.unicode.utf8Encode(cp, text[length..][0..4]);
            }
        }
        if (boundaries == 0) continue;
        try std.testing.expectEqual(@as(usize, 0), expected[0]);
        var start: usize = 0;
        for (expected[1..boundaries]) |end| {
            try std.testing.expectEqual(end, Grapheme.nextEnd(text[0..length], start));
            const bounds = Grapheme.containing(text[0..length], start);
            try std.testing.expectEqual(start, bounds.start);
            try std.testing.expectEqual(end, bounds.end);
            start = end;
        }
        try std.testing.expectEqual(length, start);
        cases += 1;
    }
    try std.testing.expect(cases > 500);
}
