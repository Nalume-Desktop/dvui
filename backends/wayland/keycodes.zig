const std = @import("std");
const dvui = @import("dvui");
const xkb = @import("xkb");
const Sym = xkb.Keysym;

pub fn waylandButtonToDvui(button: u32) ?dvui.enums.Button {
    return switch (button) {
        0x110 => .left,
        0x111 => .right,
        0x112 => .middle,
        0x113 => .four,
        0x114 => .five,
        else => null,
    };
}

pub fn keycodeToDvui(key: u32) dvui.enums.Key {
    return switch (key) {
        1 => .escape,
        2 => .one,
        3 => .two,
        4 => .three,
        5 => .four,
        6 => .five,
        7 => .six,
        8 => .seven,
        9 => .eight,
        10 => .nine,
        11 => .zero,
        12 => .minus,
        13 => .equal,
        14 => .backspace,
        15 => .tab,
        16 => .q,
        17 => .w,
        18 => .e,
        19 => .r,
        20 => .t,
        21 => .y,
        22 => .u,
        23 => .i,
        24 => .o,
        25 => .p,
        26 => .left_bracket,
        27 => .right_bracket,
        28 => .enter,
        29 => .left_control,
        30 => .a,
        31 => .s,
        32 => .d,
        33 => .f,
        34 => .g,
        35 => .h,
        36 => .j,
        37 => .k,
        38 => .l,
        39 => .semicolon,
        40 => .apostrophe,
        41 => .grave,
        42 => .left_shift,
        43 => .backslash,
        44 => .z,
        45 => .x,
        46 => .c,
        47 => .v,
        48 => .b,
        49 => .n,
        50 => .m,
        51 => .comma,
        52 => .period,
        53 => .slash,
        54 => .right_shift,
        55 => .kp_multiply,
        56 => .left_alt,
        57 => .space,
        58 => .caps_lock,
        59 => .f1,
        60 => .f2,
        61 => .f3,
        62 => .f4,
        63 => .f5,
        64 => .f6,
        65 => .f7,
        66 => .f8,
        67 => .f9,
        68 => .f10,
        69 => .num_lock,
        70 => .scroll_lock,
        71 => .kp_7,
        72 => .kp_8,
        73 => .kp_9,
        74 => .kp_subtract,
        75 => .kp_4,
        76 => .kp_5,
        77 => .kp_6,
        78 => .kp_add,
        79 => .kp_1,
        80 => .kp_2,
        81 => .kp_3,
        82 => .kp_0,
        83 => .kp_decimal,
        87 => .f11,
        88 => .f12,
        96 => .kp_enter,
        97 => .right_control,
        98 => .kp_divide,
        99 => .print,
        100 => .right_alt,
        102 => .home,
        103 => .up,
        104 => .page_up,
        105 => .left,
        106 => .right,
        107 => .end,
        108 => .down,
        109 => .page_down,
        110 => .insert,
        111 => .delete,
        119 => .pause,
        125 => .left_command,
        126 => .right_command,
        127 => .menu,
        183 => .f13,
        184 => .f14,
        185 => .f15,
        186 => .f16,
        187 => .f17,
        188 => .f18,
        189 => .f19,
        190 => .f20,
        191 => .f21,
        192 => .f22,
        193 => .f23,
        194 => .f24,
        else => .unknown,
    };
}

pub fn keyToDvui(key: u32, sym: ?xkb.Keysym) dvui.enums.Key {
    if (sym) |symbol| {
        if (keysymToDvui(symbol)) |mapped| return mapped;
    }
    return keycodeToDvui(key);
}

pub fn keysymToDvui(sym: xkb.Keysym) ?dvui.enums.Key {
    return switch (sym) {
        Sym.BackSpace => .backspace,
        Sym.Tab, Sym.ISO_Left_Tab, Sym.KP_Tab => .tab,
        Sym.Return, Sym.Linefeed, Sym.ISO_Enter => .enter,
        Sym.Escape => .escape,
        Sym.Delete => .delete,
        Sym.Home => .home,
        Sym.End => .end,
        Sym.Page_Up => .page_up,
        Sym.Page_Down => .page_down,
        Sym.Insert => .insert,
        Sym.Left => .left,
        Sym.Right => .right,
        Sym.Up => .up,
        Sym.Down => .down,
        Sym.Pause, Sym.Break => .pause,
        Sym.Print, Sym.Sys_Req => .print,
        Sym.Scroll_Lock => .scroll_lock,
        Sym.Num_Lock => .num_lock,
        Sym.Caps_Lock, Sym.Shift_Lock => .caps_lock,
        Sym.Menu => .menu,
        Sym.Shift_L => .left_shift,
        Sym.Shift_R => .right_shift,
        Sym.Control_L => .left_control,
        Sym.Control_R => .right_control,
        Sym.Alt_L => .left_alt,
        Sym.Alt_R, Sym.ISO_Level3_Shift, Sym.ISO_Level5_Shift, Sym.Mode_switch => .right_alt,
        Sym.Super_L, Sym.Meta_L, Sym.Hyper_L => .left_command,
        Sym.Super_R, Sym.Meta_R, Sym.Hyper_R => .right_command,
        Sym.F1, Sym.KP_F1 => .f1,
        Sym.F2, Sym.KP_F2 => .f2,
        Sym.F3, Sym.KP_F3 => .f3,
        Sym.F4, Sym.KP_F4 => .f4,
        Sym.F5 => .f5,
        Sym.F6 => .f6,
        Sym.F7 => .f7,
        Sym.F8 => .f8,
        Sym.F9 => .f9,
        Sym.F10 => .f10,
        Sym.F11 => .f11,
        Sym.F12 => .f12,
        Sym.F13 => .f13,
        Sym.F14 => .f14,
        Sym.F15 => .f15,
        Sym.F16 => .f16,
        Sym.F17 => .f17,
        Sym.F18 => .f18,
        Sym.F19 => .f19,
        Sym.F20 => .f20,
        Sym.F21 => .f21,
        Sym.F22 => .f22,
        Sym.F23 => .f23,
        Sym.F24 => .f24,
        Sym.F25 => .f25,
        Sym.KP_Divide => .kp_divide,
        Sym.KP_Multiply => .kp_multiply,
        Sym.KP_Subtract => .kp_subtract,
        Sym.KP_Add => .kp_add,
        Sym.KP_Equal => .kp_equal,
        Sym.KP_Enter => .kp_enter,
        // Keep keypad identity when Num Lock selects navigation symbols.
        Sym.KP_0, Sym.KP_Insert => .kp_0,
        Sym.KP_1, Sym.KP_End => .kp_1,
        Sym.KP_2, Sym.KP_Down => .kp_2,
        Sym.KP_3, Sym.KP_Page_Down => .kp_3,
        Sym.KP_4, Sym.KP_Left => .kp_4,
        Sym.KP_5, Sym.KP_Begin => .kp_5,
        Sym.KP_6, Sym.KP_Right => .kp_6,
        Sym.KP_7, Sym.KP_Home => .kp_7,
        Sym.KP_8, Sym.KP_Up => .kp_8,
        Sym.KP_9, Sym.KP_Page_Up => .kp_9,
        Sym.KP_Decimal, Sym.KP_Separator, Sym.KP_Delete => .kp_decimal,
        Sym.space, Sym.KP_Space => .space,
        Sym.a, Sym.A => .a,
        Sym.b, Sym.B => .b,
        Sym.c, Sym.C => .c,
        Sym.d, Sym.D => .d,
        Sym.e, Sym.E => .e,
        Sym.f, Sym.F => .f,
        Sym.g, Sym.G => .g,
        Sym.h, Sym.H => .h,
        Sym.i, Sym.I => .i,
        Sym.j, Sym.J => .j,
        Sym.k, Sym.K => .k,
        Sym.l, Sym.L => .l,
        Sym.m, Sym.M => .m,
        Sym.n, Sym.N => .n,
        Sym.o, Sym.O => .o,
        Sym.p, Sym.P => .p,
        Sym.q, Sym.Q => .q,
        Sym.r, Sym.R => .r,
        Sym.s, Sym.S => .s,
        Sym.t, Sym.T => .t,
        Sym.u, Sym.U => .u,
        Sym.v, Sym.V => .v,
        Sym.w, Sym.W => .w,
        Sym.x, Sym.X => .x,
        Sym.y, Sym.Y => .y,
        Sym.z, Sym.Z => .z,
        // DVUI represents shifted ASCII symbols with their base key plus modifiers.
        Sym.@"0", Sym.parenright => .zero,
        Sym.@"1", Sym.exclam => .one,
        Sym.@"2", Sym.at => .two,
        Sym.@"3", Sym.numbersign => .three,
        Sym.@"4", Sym.dollar => .four,
        Sym.@"5", Sym.percent => .five,
        Sym.@"6", Sym.asciicircum => .six,
        Sym.@"7", Sym.ampersand => .seven,
        Sym.@"8", Sym.asterisk => .eight,
        Sym.@"9", Sym.parenleft => .nine,
        Sym.minus, Sym.underscore => .minus,
        Sym.equal, Sym.plus => .equal,
        Sym.bracketleft, Sym.braceleft => .left_bracket,
        Sym.bracketright, Sym.braceright => .right_bracket,
        Sym.backslash, Sym.bar => .backslash,
        Sym.semicolon, Sym.colon => .semicolon,
        Sym.apostrophe, Sym.quotedbl => .apostrophe,
        Sym.comma, Sym.less => .comma,
        Sym.period, Sym.greater => .period,
        Sym.slash, Sym.question => .slash,
        Sym.grave, Sym.asciitilde => .grave,
        else => null,
    };
}

pub fn isTextInput(text: []const u8) bool {
    if (text.len == 0) return false;
    // Control keys are delivered as key events, not committed text.
    return text[0] >= 0x20 and text[0] != 0x7f;
}

test "evdev control keys retain physical mappings" {
    const cases = .{
        .{ @as(u32, 1), dvui.enums.Key.escape },
        .{ @as(u32, 14), dvui.enums.Key.backspace },
        .{ @as(u32, 15), dvui.enums.Key.tab },
        .{ @as(u32, 28), dvui.enums.Key.enter },
        .{ @as(u32, 29), dvui.enums.Key.left_control },
        .{ @as(u32, 96), dvui.enums.Key.kp_enter },
        .{ @as(u32, 97), dvui.enums.Key.right_control },
        .{ @as(u32, 111), dvui.enums.Key.delete },
        .{ @as(u32, 125), dvui.enums.Key.left_command },
        .{ @as(u32, 126), dvui.enums.Key.right_command },
        .{ @as(u32, 194), dvui.enums.Key.f24 },
    };
    inline for (cases) |case| try std.testing.expectEqual(case[1], keycodeToDvui(case[0]));
    try std.testing.expectEqual(dvui.enums.Key.unknown, keycodeToDvui(0));
    try std.testing.expectEqual(dvui.enums.Key.unknown, keycodeToDvui(std.math.maxInt(u32)));
}

test "Wayland buttons exclude unsupported button codes" {
    try std.testing.expectEqual(dvui.enums.Button.left, waylandButtonToDvui(0x110).?);
    try std.testing.expectEqual(dvui.enums.Button.right, waylandButtonToDvui(0x111).?);
    try std.testing.expectEqual(dvui.enums.Button.middle, waylandButtonToDvui(0x112).?);
    try std.testing.expectEqual(dvui.enums.Button.four, waylandButtonToDvui(0x113).?);
    try std.testing.expectEqual(dvui.enums.Button.five, waylandButtonToDvui(0x114).?);
    try std.testing.expectEqual(@as(?dvui.enums.Button, null), waylandButtonToDvui(0));
    try std.testing.expectEqual(@as(?dvui.enums.Button, null), waylandButtonToDvui(0x115));
    try std.testing.expectEqual(@as(?dvui.enums.Button, null), waylandButtonToDvui(std.math.maxInt(u32)));
}

test "text classifier keeps unicode and excludes control key text" {
    try std.testing.expect(!isTextInput(""));
    for ([_][]const u8{ "\x00", "\x08", "\t", "\n", "\r", "\x1b", "\x1f", "\x7f" }) |text| {
        try std.testing.expect(!isTextInput(text));
    }
    for ([_][]const u8{ " ", "a", "\xc3\xa9", "\xe4\xb8\xad", "\xf0\x9f\x98\x80" }) |text| {
        try std.testing.expect(isTextInput(text));
    }
}

test "keysyms override arbitrary physical codes for navigation and activation" {
    try std.testing.expectEqual(dvui.enums.Key.tab, keyToDvui(1, Sym.Tab));
    try std.testing.expectEqual(dvui.enums.Key.enter, keyToDvui(2, Sym.Return));
    try std.testing.expectEqual(dvui.enums.Key.space, keyToDvui(3, Sym.space));
    const cases = .{
        .{ Sym.ISO_Left_Tab, dvui.enums.Key.tab },
        .{ Sym.BackSpace, dvui.enums.Key.backspace },
        .{ Sym.Escape, dvui.enums.Key.escape },
        .{ Sym.Delete, dvui.enums.Key.delete },
        .{ Sym.Home, dvui.enums.Key.home },
        .{ Sym.End, dvui.enums.Key.end },
        .{ Sym.Insert, dvui.enums.Key.insert },
        .{ Sym.Page_Up, dvui.enums.Key.page_up },
        .{ Sym.Page_Down, dvui.enums.Key.page_down },
        .{ Sym.Left, dvui.enums.Key.left },
        .{ Sym.Right, dvui.enums.Key.right },
        .{ Sym.Up, dvui.enums.Key.up },
        .{ Sym.Down, dvui.enums.Key.down },
        .{ Sym.F1, dvui.enums.Key.f1 },
        .{ Sym.F12, dvui.enums.Key.f12 },
        .{ Sym.F24, dvui.enums.Key.f24 },
        .{ Sym.F25, dvui.enums.Key.f25 },
        .{ Sym.Shift_L, dvui.enums.Key.left_shift },
        .{ Sym.Shift_R, dvui.enums.Key.right_shift },
        .{ Sym.Control_L, dvui.enums.Key.left_control },
        .{ Sym.Control_R, dvui.enums.Key.right_control },
        .{ Sym.Alt_L, dvui.enums.Key.left_alt },
        .{ Sym.Alt_R, dvui.enums.Key.right_alt },
        .{ Sym.ISO_Level3_Shift, dvui.enums.Key.right_alt },
        .{ Sym.Super_L, dvui.enums.Key.left_command },
        .{ Sym.Super_R, dvui.enums.Key.right_command },
        .{ Sym.Menu, dvui.enums.Key.menu },
    };
    inline for (cases) |case| try std.testing.expectEqual(case[1], keysymToDvui(case[0]).?);
}

test "layout letters and uppercase keysyms normalize to the same key" {
    try std.testing.expectEqual(dvui.enums.Key.y, keyToDvui(44, Sym.y));
    try std.testing.expectEqual(dvui.enums.Key.z, keyToDvui(21, Sym.Z));
    const letters = [_]dvui.enums.Key{
        .a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m,
        .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z,
    };
    for (letters, 0..) |expected, index| {
        const offset: u32 = @intCast(index);
        try std.testing.expectEqual(expected, keysymToDvui(@fromBackingInt(@intCast('a' + offset))).?);
        try std.testing.expectEqual(expected, keysymToDvui(@fromBackingInt(@intCast('A' + offset))).?);
    }
}

test "shifted punctuation and digits retain base key identity" {
    const cases = .{
        .{ Sym.parenright, Sym.@"0", dvui.enums.Key.zero },
        .{ Sym.exclam, Sym.@"1", dvui.enums.Key.one },
        .{ Sym.at, Sym.@"2", dvui.enums.Key.two },
        .{ Sym.numbersign, Sym.@"3", dvui.enums.Key.three },
        .{ Sym.dollar, Sym.@"4", dvui.enums.Key.four },
        .{ Sym.percent, Sym.@"5", dvui.enums.Key.five },
        .{ Sym.asciicircum, Sym.@"6", dvui.enums.Key.six },
        .{ Sym.ampersand, Sym.@"7", dvui.enums.Key.seven },
        .{ Sym.asterisk, Sym.@"8", dvui.enums.Key.eight },
        .{ Sym.parenleft, Sym.@"9", dvui.enums.Key.nine },
        .{ Sym.underscore, Sym.minus, dvui.enums.Key.minus },
        .{ Sym.plus, Sym.equal, dvui.enums.Key.equal },
        .{ Sym.braceleft, Sym.bracketleft, dvui.enums.Key.left_bracket },
        .{ Sym.braceright, Sym.bracketright, dvui.enums.Key.right_bracket },
        .{ Sym.bar, Sym.backslash, dvui.enums.Key.backslash },
        .{ Sym.colon, Sym.semicolon, dvui.enums.Key.semicolon },
        .{ Sym.quotedbl, Sym.apostrophe, dvui.enums.Key.apostrophe },
        .{ Sym.less, Sym.comma, dvui.enums.Key.comma },
        .{ Sym.greater, Sym.period, dvui.enums.Key.period },
        .{ Sym.question, Sym.slash, dvui.enums.Key.slash },
        .{ Sym.asciitilde, Sym.grave, dvui.enums.Key.grave },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(case[2], keysymToDvui(case[0]).?);
        try std.testing.expectEqual(case[2], keysymToDvui(case[1]).?);
    }
}

test "keypad symbols preserve keypad identity with and without num lock" {
    const cases = .{
        .{ Sym.KP_0, Sym.KP_Insert, dvui.enums.Key.kp_0 },
        .{ Sym.KP_1, Sym.KP_End, dvui.enums.Key.kp_1 },
        .{ Sym.KP_2, Sym.KP_Down, dvui.enums.Key.kp_2 },
        .{ Sym.KP_3, Sym.KP_Page_Down, dvui.enums.Key.kp_3 },
        .{ Sym.KP_4, Sym.KP_Left, dvui.enums.Key.kp_4 },
        .{ Sym.KP_5, Sym.KP_Begin, dvui.enums.Key.kp_5 },
        .{ Sym.KP_6, Sym.KP_Right, dvui.enums.Key.kp_6 },
        .{ Sym.KP_7, Sym.KP_Home, dvui.enums.Key.kp_7 },
        .{ Sym.KP_8, Sym.KP_Up, dvui.enums.Key.kp_8 },
        .{ Sym.KP_9, Sym.KP_Page_Up, dvui.enums.Key.kp_9 },
        .{ Sym.KP_Decimal, Sym.KP_Delete, dvui.enums.Key.kp_decimal },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(case[2], keysymToDvui(case[0]).?);
        try std.testing.expectEqual(case[2], keysymToDvui(case[1]).?);
    }
    try std.testing.expectEqual(dvui.enums.Key.kp_enter, keyToDvui(1, Sym.KP_Enter));
    try std.testing.expectEqual(dvui.enums.Key.kp_equal, keyToDvui(1, Sym.KP_Equal));
    try std.testing.expectEqual(dvui.enums.Key.kp_divide, keyToDvui(1, Sym.KP_Divide));
    try std.testing.expectEqual(dvui.enums.Key.kp_multiply, keyToDvui(1, Sym.KP_Multiply));
    try std.testing.expectEqual(dvui.enums.Key.kp_subtract, keyToDvui(1, Sym.KP_Subtract));
    try std.testing.expectEqual(dvui.enums.Key.kp_add, keyToDvui(1, Sym.KP_Add));
}

test "missing and unsupported keysyms retain every physical key fallback" {
    const unknown: xkb.Keysym = @fromBackingInt(@intCast(0x0101f600));
    try std.testing.expectEqual(@as(?dvui.enums.Key, null), keysymToDvui(unknown));
    for (0..256) |code| {
        const key: u32 = @intCast(code);
        const expected = keycodeToDvui(key);
        try std.testing.expectEqual(expected, keyToDvui(key, null));
        try std.testing.expectEqual(expected, keyToDvui(key, Sym.NoSymbol));
        try std.testing.expectEqual(expected, keyToDvui(key, Sym.VoidSymbol));
        try std.testing.expectEqual(expected, keyToDvui(key, unknown));
    }
}
