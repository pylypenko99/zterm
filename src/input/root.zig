//! Platform-independent input: key names, bindings and the bytes sent to the program.
const std = @import("std");

pub const Mods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _: u4 = 0,
};

/// A key is either the character it types without modifiers (letters in upper case) or a named key.
pub const Key = enum(u32) {
    up = 0x110000,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    enter,
    tab,
    escape,
    backspace,
    keypad_add,
    keypad_subtract,
    f1 = 0x110100,
    _,

    pub fn char(cp: u21) Key {
        return @fromBackingInt(@intCast(if (cp < 128) std.ascii.toUpper(@intCast(cp)) else cp));
    }
    /// Function key 1..24.
    pub fn function(n: u32) Key {
        return @fromBackingInt(@intCast(@backingInt(Key.f1) + n - 1));
    }
    fn functionNumber(k: Key) ?u32 {
        const v = @backingInt(k) -% @backingInt(Key.f1);
        return if (v < 24) v + 1 else null;
    }
};

pub const Action = union(enum) {
    none,
    /// Passes the key on as if it was not bound.
    receive_char,
    copy,
    paste,
    scroll_page_up,
    scroll_page_down,
    scroll_half_up,
    scroll_half_down,
    scroll_line_up,
    scroll_line_down,
    scroll_top,
    scroll_bottom,
    clear_history,
    clear_selection,
    font_bigger,
    font_smaller,
    font_reset,
    fullscreen,
    maximize,
    minimize,
    new_window,
    quit,
    chars: []const u8,
    command: []const []const u8,
};

pub const Binding = struct { key: Key, mods: Mods, action: Action };

/// Action names used by alacritty.toml.
pub const actions = std.StaticStringMap(Action).initComptime(.{
    .{ "None", .none },
    .{ "ReceiveChar", .receive_char },
    .{ "Copy", .copy },
    .{ "Paste", .paste },
    .{ "ScrollPageUp", .scroll_page_up },
    .{ "ScrollPageDown", .scroll_page_down },
    .{ "ScrollHalfPageUp", .scroll_half_up },
    .{ "ScrollHalfPageDown", .scroll_half_down },
    .{ "ScrollLineUp", .scroll_line_up },
    .{ "ScrollLineDown", .scroll_line_down },
    .{ "ScrollToTop", .scroll_top },
    .{ "ScrollToBottom", .scroll_bottom },
    .{ "ClearHistory", .clear_history },
    .{ "ClearSelection", .clear_selection },
    .{ "IncreaseFontSize", .font_bigger },
    .{ "DecreaseFontSize", .font_smaller },
    .{ "ResetFontSize", .font_reset },
    .{ "ToggleFullscreen", .fullscreen },
    .{ "ToggleMaximized", .maximize },
    .{ "Minimize", .minimize },
    .{ "CreateNewWindow", .new_window },
    .{ "SpawnNewInstance", .new_window },
    .{ "Quit", .quit },
});

const names = std.StaticStringMap(Key).initComptime(.{
    .{ "Enter", .enter },
    .{ "Return", .enter },
    .{ "Space", Key.char(' ') },
    .{ "Tab", .tab },
    .{ "Escape", .escape },
    .{ "Back", .backspace },
    .{ "Backspace", .backspace },
    .{ "Insert", .insert },
    .{ "Delete", .delete },
    .{ "Home", .home },
    .{ "End", .end },
    .{ "PageUp", .page_up },
    .{ "PageDown", .page_down },
    .{ "Up", .up },
    .{ "ArrowUp", .up },
    .{ "Down", .down },
    .{ "ArrowDown", .down },
    .{ "Left", .left },
    .{ "ArrowLeft", .left },
    .{ "Right", .right },
    .{ "ArrowRight", .right },
    .{ "NumpadAdd", .keypad_add },
    .{ "NumpadSubtract", .keypad_subtract },
});

const cs: Mods = .{ .ctrl = true, .shift = true };
const ctrl: Mods = .{ .ctrl = true };
const shift: Mods = .{ .shift = true };

pub const default_bindings = [_]Binding{
    .{ .key = .char('C'), .mods = cs, .action = .copy },
    .{ .key = .char('V'), .mods = cs, .action = .paste },
    .{ .key = .insert, .mods = shift, .action = .paste },
    .{ .key = .page_up, .mods = shift, .action = .scroll_page_up },
    .{ .key = .page_down, .mods = shift, .action = .scroll_page_down },
    .{ .key = .home, .mods = shift, .action = .scroll_top },
    .{ .key = .end, .mods = shift, .action = .scroll_bottom },
    .{ .key = .char('='), .mods = ctrl, .action = .font_bigger },
    .{ .key = .char('='), .mods = cs, .action = .font_bigger },
    .{ .key = .keypad_add, .mods = ctrl, .action = .font_bigger },
    .{ .key = .char('-'), .mods = ctrl, .action = .font_smaller },
    .{ .key = .keypad_subtract, .mods = ctrl, .action = .font_smaller },
    .{ .key = .char('0'), .mods = ctrl, .action = .font_reset },
    .{ .key = .enter, .mods = .{ .alt = true }, .action = .fullscreen },
};

/// Finds the key for a name from the configuration file.
pub fn keyFromName(name: []const u8) ?Key {
    if (names.get(name)) |k| return k;
    if (name.len >= 2 and name[0] == 'F') {
        const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
        return if (n >= 1 and n <= 24) .function(n) else null;
    }
    // Exactly one character; utf8Decode itself requires a matching length.
    if (name.len == 0 or name.len != std.unicode.utf8ByteSequenceLength(name[0]) catch return null) return null;
    const cp = std.unicode.utf8Decode(name) catch return null;
    // Bindings match the key itself, so a shifted symbol means the key below it.
    const shifted = "+_{}|:\"<>?~";
    const plain = "=-[]\\;',./`";
    if (cp < 128) if (std.mem.findScalar(u8, shifted, @intCast(cp))) |i| return .char(plain[i]);
    return .char(cp);
}

pub fn parseMods(s: []const u8) Mods {
    var mods: Mods = .{};
    var it = std.mem.tokenizeAny(u8, s, "| ");
    while (it.next()) |m| {
        if (std.mem.eql(u8, m, "Shift")) mods.shift = true;
        if (std.mem.eql(u8, m, "Alt") or std.mem.eql(u8, m, "Option")) mods.alt = true;
        if (std.mem.eql(u8, m, "Control")) mods.ctrl = true;
        if (std.mem.eql(u8, m, "Super") or std.mem.eql(u8, m, "Command")) mods.super = true;
    }
    return mods;
}

/// Bytes for a key that types no text; null leaves the key to the system's text input.
pub fn encodeKey(buf: *[32]u8, key: Key, mods: Mods, app_cursor: bool) ?[]const u8 {
    const m = 1 + @as(u8, @as(u3, @truncate(@as(u8, @bitCast(mods)))));
    const n = key.functionNumber() orelse 0;
    const letter: u8 = switch (key) {
        .up => 'A',
        .down => 'B',
        .right => 'C',
        .left => 'D',
        .home => 'H',
        .end => 'F',
        else => if (n >= 1 and n <= 4) @intCast('P' + n - 1) else 0,
    };
    if (letter != 0) {
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, letter }) catch unreachable;
        const intro: u8 = if (app_cursor or letter >= 'P') 'O' else '[';
        return std.fmt.bufPrint(buf, "\x1b{c}{c}", .{ intro, letter }) catch unreachable;
    }
    const number: u32 = switch (key) {
        .insert => 2,
        .delete => 3,
        .page_up => 5,
        .page_down => 6,
        else => switch (n) {
            5 => 15,
            6...10 => n + 11,
            11, 12 => n + 12,
            else => 0,
        },
    };
    if (number != 0) {
        if (m > 1) return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ number, m }) catch unreachable;
        return std.fmt.bufPrint(buf, "\x1b[{d}~", .{number}) catch unreachable;
    }
    return switch (key) {
        .backspace => if (mods.ctrl) "\x08" else if (mods.alt) "\x1b\x7f" else "\x7f",
        .tab => if (mods.shift) "\x1b[Z" else "\t",
        .enter => if (mods.alt) "\x1b\r" else "\r",
        .escape => if (mods.alt) "\x1b\x1b" else "\x1b",
        else => null,
    };
}

pub const MouseKind = enum { press, release, motion };

/// Shift keeps the mouse for the terminal itself, except that a program which saw a button
/// go down must also see it released.
pub fn mouseForProgram(kind: MouseKind, mods: Mods) bool {
    return !mods.shift or kind == .release;
}

/// Mouse report for a cell; null if the old format cannot express the position.
/// Buttons: 0 left, 1 middle, 2 right, 3 none, 64 and 65 wheel up and down.
pub fn encodeMouse(buf: *[32]u8, button: u8, x: usize, y: usize, kind: MouseKind, mods: Mods, sgr: bool) ?[]const u8 {
    var b = button;
    if (kind == .motion) b += 32;
    if (mods.alt) b += 8;
    if (mods.ctrl) b += 16;
    if (sgr) {
        const end: u8 = if (kind == .release) 'm' else 'M';
        return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ b, x + 1, y + 1, end }) catch null;
    }
    if (x >= 223 or y >= 223) return null;
    if (kind == .release) b |= 3;
    buf[0..6].* = .{ 0x1b, '[', 'M', 32 + b, @intCast(33 + x), @intCast(33 + y) };
    return buf[0..6];
}

test "key encoding" {
    var b: [32]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try eq("\x1b[A", encodeKey(&b, .up, .{}, false).?);
    try eq("\x1bOA", encodeKey(&b, .up, .{}, true).?);
    try eq("\x1b[1;5D", encodeKey(&b, .left, .{ .ctrl = true }, true).?);
    try eq("\x1bOP", encodeKey(&b, .function(1), .{}, false).?);
    try eq("\x1b[15~", encodeKey(&b, .function(5), .{}, false).?);
    try eq("\x1b[17~", encodeKey(&b, .function(6), .{}, false).?);
    try eq("\x1b[23~", encodeKey(&b, .function(11), .{}, false).?);
    try eq("\x1b[24;2~", encodeKey(&b, .function(12), .{ .shift = true }, false).?);
    try eq("\x1b[3;3~", encodeKey(&b, .delete, .{ .alt = true }, false).?);
    try std.testing.expectEqual(null, encodeKey(&b, .char('a'), .{ .ctrl = true }, false));
}

test "mouse encoding" {
    var b: [32]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try eq("\x1b[<0;3;5M", encodeMouse(&b, 0, 2, 4, .press, .{}, true).?);
    try eq("\x1b[<0;3;5m", encodeMouse(&b, 0, 2, 4, .release, .{}, true).?);
    try eq("\x1b[<50;1;1M", encodeMouse(&b, 2, 0, 0, .motion, .{ .ctrl = true }, true).?);
    try eq("\x1b[M #%", encodeMouse(&b, 0, 2, 4, .press, .{}, false).?);
    try std.testing.expectEqual(null, encodeMouse(&b, 0, 300, 4, .press, .{}, false));
}

test "shift takes the mouse from the program, but not a release" {
    const shift_held: Mods = .{ .shift = true };
    try std.testing.expect(!mouseForProgram(.press, shift_held));
    try std.testing.expect(!mouseForProgram(.motion, shift_held));
    try std.testing.expect(mouseForProgram(.release, shift_held));
    try std.testing.expect(mouseForProgram(.press, .{ .ctrl = true }));
}

test "key names" {
    try std.testing.expectEqual(Key.function(11), keyFromName("F11").?);
    try std.testing.expectEqual(Key.char('F'), keyFromName("F").?);
    try std.testing.expectEqual(Key.char('n'), keyFromName("N").?);
    try std.testing.expectEqual(Key.char('='), keyFromName("+").?);
    try std.testing.expectEqual(null, keyFromName("Bogus"));
}
