//! Platform-independent input: key names, bindings, Kitty protocol and mouse encoding.
const std = @import("std");

pub const Mods = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _: u4 = 0,
};

pub const ModeMask = packed struct(u8) {
    app_cursor: bool = false,
    alt: bool = false,
    vi: bool = false,
    search: bool = false,
    app_keypad: bool = false,
    _: u3 = 0,
};

pub const ModeFilter = struct {
    required: ModeMask = .{},
    forbidden: ModeMask = .{},

    pub fn matches(f: ModeFilter, m: ModeMask) bool {
        const req: u8 = @bitCast(f.required);
        const forb: u8 = @bitCast(f.forbidden);
        const cur: u8 = @bitCast(m);
        return (cur & req) == req and (cur & forb) == 0;
    }
};

pub const KeyEventKind = enum(u8) {
    press = 1,
    repeat = 2,
    release = 3,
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
    paste_selection,
    scroll_page_up,
    scroll_page_down,
    scroll_half_up,
    scroll_half_down,
    scroll_line_up,
    scroll_line_down,
    scroll_top,
    scroll_bottom,
    scroll_prev_prompt,
    scroll_next_prompt,
    clear_history,
    clear_selection,
    toggle_vi_mode,
    search_forward,
    search_backward,
    show_urls,
    quick_select,
    command_palette,
    copy_last_output,
    pipe_last_output,
    pipe_scrollback,
    new_tab,
    close_pane,
    next_tab,
    prev_tab,
    split_horizontal,
    split_vertical,
    focus_pane_left,
    focus_pane_right,
    focus_pane_up,
    focus_pane_down,
    resize_pane_left,
    resize_pane_right,
    resize_pane_up,
    resize_pane_down,
    rename_tab,
    toggle_pin_tab,
    move_tab_left,
    move_tab_right,
    toggle_pane_zoom,
    toggle_broadcast_input,
    toggle_theme,
    choose_theme,
    new_tab_profile,
    new_window_profile,
    config_editor,
    reload_config,
    opacity_up,
    opacity_down,
    opacity_reset,
    font_bigger,
    font_smaller,
    font_reset,
    fullscreen,
    maximize,
    minimize,
    new_window,
    save_session,
    restore_session,
    detach_session,
    quit,
    chars: []const u8,
    command: []const []const u8,
};

pub const Binding = struct {
    key: Key,
    mods: Mods,
    mode: ModeFilter = .{},
    action: Action,
};

pub const MouseButton = enum(u8) { left = 0, middle = 1, right = 2 };

pub const MouseBinding = struct {
    button: MouseButton,
    mods: Mods = .{},
    mode: ModeFilter = .{},
    action: Action,
};

/// Action names used by alacritty.toml.
pub const actions = std.StaticStringMap(Action).initComptime(.{
    .{ "None", .none },
    .{ "ReceiveChar", .receive_char },
    .{ "Copy", .copy },
    .{ "Paste", .paste },
    .{ "PasteSelection", .paste_selection },
    .{ "ClearLogNotice", .none },
    .{ "ScrollPageUp", .scroll_page_up },
    .{ "ScrollPageDown", .scroll_page_down },
    .{ "ScrollHalfPageUp", .scroll_half_up },
    .{ "ScrollHalfPageDown", .scroll_half_down },
    .{ "ScrollLineUp", .scroll_line_up },
    .{ "ScrollLineDown", .scroll_line_down },
    .{ "ScrollToTop", .scroll_top },
    .{ "ScrollToBottom", .scroll_bottom },
    .{ "ScrollPrevPrompt", .scroll_prev_prompt },
    .{ "ScrollNextPrompt", .scroll_next_prompt },
    .{ "PromptPrev", .scroll_prev_prompt },
    .{ "PromptNext", .scroll_next_prompt },
    .{ "ClearHistory", .clear_history },
    .{ "ClearSelection", .clear_selection },
    .{ "ToggleViMode", .toggle_vi_mode },
    .{ "SearchForward", .search_forward },
    .{ "SearchBackward", .search_backward },
    .{ "ShowUrls", .show_urls },
    .{ "OpenUrlHints", .show_urls },
    .{ "QuickSelect", .quick_select },
    .{ "ShowHints", .quick_select },
    .{ "CommandPalette", .command_palette },
    .{ "ToggleCommandPalette", .command_palette },
    .{ "CopyLastOutput", .copy_last_output },
    .{ "PipeLastOutput", .pipe_last_output },
    .{ "PipeScrollback", .pipe_scrollback },
    .{ "NewTab", .new_tab },
    .{ "CreateNewTab", .new_tab },
    .{ "ClosePane", .close_pane },
    .{ "CloseTab", .close_pane },
    .{ "NextTab", .next_tab },
    .{ "PrevTab", .prev_tab },
    .{ "PreviousTab", .prev_tab },
    .{ "SplitHorizontal", .split_horizontal },
    .{ "SplitVertical", .split_vertical },
    .{ "FocusPaneLeft", .focus_pane_left },
    .{ "FocusPaneRight", .focus_pane_right },
    .{ "FocusPaneUp", .focus_pane_up },
    .{ "FocusPaneDown", .focus_pane_down },
    .{ "ResizePaneLeft", .resize_pane_left },
    .{ "ResizePaneRight", .resize_pane_right },
    .{ "ResizePaneUp", .resize_pane_up },
    .{ "ResizePaneDown", .resize_pane_down },
    .{ "RenameTab", .rename_tab },
    .{ "TogglePinTab", .toggle_pin_tab },
    .{ "PinTab", .toggle_pin_tab },
    .{ "MoveTabLeft", .move_tab_left },
    .{ "MoveTabRight", .move_tab_right },
    .{ "TogglePaneZoom", .toggle_pane_zoom },
    .{ "ToggleBroadcastInput", .toggle_broadcast_input },
    .{ "BroadcastInput", .toggle_broadcast_input },
    .{ "ToggleTheme", .toggle_theme },
    .{ "ChooseTheme", .choose_theme },
    .{ "ThemePicker", .choose_theme },
    .{ "NewTabProfile", .new_tab_profile },
    .{ "NewWindowProfile", .new_window_profile },
    .{ "ConfigEditor", .config_editor },
    .{ "OpenConfigEditor", .config_editor },
    .{ "Settings", .config_editor },
    .{ "ReloadConfig", .reload_config },
    .{ "IncreaseOpacity", .opacity_up },
    .{ "DecreaseOpacity", .opacity_down },
    .{ "ResetOpacity", .opacity_reset },
    .{ "IncreaseFontSize", .font_bigger },
    .{ "DecreaseFontSize", .font_smaller },
    .{ "ResetFontSize", .font_reset },
    .{ "ToggleFullscreen", .fullscreen },
    .{ "ToggleMaximized", .maximize },
    .{ "Minimize", .minimize },
    .{ "CreateNewWindow", .new_window },
    .{ "SpawnNewInstance", .new_window },
    .{ "SaveSession", .save_session },
    .{ "RestoreSession", .restore_session },
    .{ "DetachSession", .detach_session },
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
    .{ "Key0", Key.char('0') },
    .{ "Key1", Key.char('1') },
    .{ "Key2", Key.char('2') },
    .{ "Key3", Key.char('3') },
    .{ "Key4", Key.char('4') },
    .{ "Key5", Key.char('5') },
    .{ "Key6", Key.char('6') },
    .{ "Key7", Key.char('7') },
    .{ "Key8", Key.char('8') },
    .{ "Key9", Key.char('9') },
    .{ "Copy", Key.function(24) },
    .{ "Paste", Key.function(24) },
});

const cs: Mods = .{ .ctrl = true, .shift = true };
const ctrl: Mods = .{ .ctrl = true };
const shift: Mods = .{ .shift = true };

pub const default_bindings = [_]Binding{
    .{ .key = .char('C'), .mods = cs, .action = .copy },
    .{ .key = .insert, .mods = ctrl, .action = .copy },
    .{ .key = .char('V'), .mods = cs, .action = .paste },
    .{ .key = .insert, .mods = shift, .action = .paste },
    .{ .key = .char(' '), .mods = cs, .action = .toggle_vi_mode },
    .{ .key = .char('F'), .mods = cs, .action = .search_forward },
    .{ .key = .char('B'), .mods = cs, .action = .search_backward },
    .{ .key = .char('Z'), .mods = cs, .action = .scroll_prev_prompt },
    .{ .key = .char('X'), .mods = cs, .action = .scroll_next_prompt },
    .{ .key = .char('O'), .mods = cs, .action = .show_urls },
    .{ .key = .char('U'), .mods = cs, .action = .quick_select },
    .{ .key = .char('P'), .mods = cs, .action = .command_palette },
    .{ .key = .char('Y'), .mods = cs, .action = .copy_last_output },
    .{ .key = .char('G'), .mods = cs, .action = .pipe_last_output },
    .{ .key = .char('E'), .mods = cs, .action = .pipe_scrollback },
    .{ .key = .char('T'), .mods = cs, .action = .new_tab },
    .{ .key = .char('W'), .mods = cs, .action = .close_pane },
    .{ .key = .tab, .mods = ctrl, .action = .next_tab },
    .{ .key = .tab, .mods = cs, .action = .prev_tab },
    .{ .key = .char('D'), .mods = cs, .action = .split_horizontal },
    .{ .key = .char('R'), .mods = cs, .action = .split_vertical },
    .{ .key = .char('M'), .mods = cs, .action = .toggle_pane_zoom },
    .{ .key = .char('B'), .mods = .{ .ctrl = true, .alt = true }, .action = .toggle_broadcast_input },
    .{ .key = .left, .mods = .{ .alt = true, .shift = true }, .action = .focus_pane_left },
    .{ .key = .right, .mods = .{ .alt = true, .shift = true }, .action = .focus_pane_right },
    .{ .key = .up, .mods = .{ .alt = true, .shift = true }, .action = .focus_pane_up },
    .{ .key = .down, .mods = .{ .alt = true, .shift = true }, .action = .focus_pane_down },
    .{ .key = .left, .mods = .{ .ctrl = true, .alt = true, .shift = true }, .action = .resize_pane_left },
    .{ .key = .right, .mods = .{ .ctrl = true, .alt = true, .shift = true }, .action = .resize_pane_right },
    .{ .key = .up, .mods = .{ .ctrl = true, .alt = true, .shift = true }, .action = .resize_pane_up },
    .{ .key = .down, .mods = .{ .ctrl = true, .alt = true, .shift = true }, .action = .resize_pane_down },
    .{ .key = .char('A'), .mods = cs, .action = .rename_tab },
    .{ .key = .char('I'), .mods = cs, .action = .toggle_pin_tab },
    .{ .key = .page_up, .mods = .{ .alt = true, .shift = true }, .action = .move_tab_left },
    .{ .key = .page_down, .mods = .{ .alt = true, .shift = true }, .action = .move_tab_right },
    .{ .key = .char('L'), .mods = cs, .action = .toggle_theme },
    .{ .key = .char('K'), .mods = cs, .action = .choose_theme },
    .{ .key = .char('N'), .mods = cs, .action = .new_tab_profile },
    .{ .key = .char(','), .mods = ctrl, .action = .config_editor },
    .{ .key = .char('Q'), .mods = cs, .action = .detach_session },
    .{ .key = .page_up, .mods = cs, .action = .opacity_up },
    .{ .key = .page_down, .mods = cs, .action = .opacity_down },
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

pub fn parseModsStrict(s: []const u8) ?Mods {
    var mods: Mods = .{};
    var it = std.mem.tokenizeAny(u8, s, "| ");
    while (it.next()) |m| {
        if (std.mem.eql(u8, m, "Shift")) {
            mods.shift = true;
        } else if (std.mem.eql(u8, m, "Alt") or std.mem.eql(u8, m, "Option")) {
            mods.alt = true;
        } else if (std.mem.eql(u8, m, "Control")) {
            mods.ctrl = true;
        } else if (std.mem.eql(u8, m, "Super") or std.mem.eql(u8, m, "Command")) {
            mods.super = true;
        } else if (std.mem.eql(u8, m, "None")) {
            // Valid explicit empty modifier.
        } else {
            return null;
        }
    }
    return mods;
}

pub fn parseModeFilter(s: []const u8) ModeFilter {
    var f: ModeFilter = .{};
    var it = std.mem.tokenizeAny(u8, s, "| ");
    while (it.next()) |raw| {
        const neg = raw.len > 0 and raw[0] == '~';
        const tok = if (neg) raw[1..] else raw;
        const dst: *ModeMask = if (neg) &f.forbidden else &f.required;
        if (std.mem.eql(u8, tok, "AppCursor")) dst.app_cursor = true;
        if (std.mem.eql(u8, tok, "AppKeypad")) dst.app_keypad = true;
        if (std.mem.eql(u8, tok, "Alt")) dst.alt = true;
        if (std.mem.eql(u8, tok, "Vi")) dst.vi = true;
        if (std.mem.eql(u8, tok, "Search")) dst.search = true;
    }
    return f;
}

pub fn parseModeFilterStrict(s: []const u8) ?ModeFilter {
    var f: ModeFilter = .{};
    var it = std.mem.tokenizeAny(u8, s, "| ");
    while (it.next()) |raw| {
        const neg = raw.len > 0 and raw[0] == '~';
        const tok = if (neg) raw[1..] else raw;
        if (tok.len == 0) return null;
        const dst: *ModeMask = if (neg) &f.forbidden else &f.required;
        if (std.mem.eql(u8, tok, "AppCursor")) {
            dst.app_cursor = true;
        } else if (std.mem.eql(u8, tok, "AppKeypad")) {
            dst.app_keypad = true;
        } else if (std.mem.eql(u8, tok, "Alt")) {
            dst.alt = true;
        } else if (std.mem.eql(u8, tok, "Vi")) {
            dst.vi = true;
        } else if (std.mem.eql(u8, tok, "Search")) {
            dst.search = true;
        } else {
            return null;
        }
    }
    return f;
}

pub fn parseMouseButton(s: []const u8) ?MouseButton {
    if (std.mem.eql(u8, s, "Left")) return .left;
    if (std.mem.eql(u8, s, "Middle")) return .middle;
    if (std.mem.eql(u8, s, "Right")) return .right;
    return null;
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

/// Encodes a key event using the Kitty keyboard protocol when `kitty_flags != 0`,
/// or falls back to legacy encoding otherwise.
pub fn encodeKeyKitty(
    buf: *[64]u8,
    key: Key,
    text_cp: ?u21,
    mods: Mods,
    kind: KeyEventKind,
    app_cursor: bool,
    kitty_flags: u8,
) ?[]const u8 {
    if (kitty_flags == 0) {
        if (kind == .release) return null;
        var legacy: [32]u8 = undefined;
        if (encodeKey(&legacy, key, mods, app_cursor)) |s| {
            @memcpy(buf[0..s.len], s);
            return buf[0..s.len];
        }
        return null;
    }

    const disambiguate = (kitty_flags & 1) != 0;
    const report_events = (kitty_flags & 2) != 0;
    const report_all = (kitty_flags & 8) != 0;
    const report_text = (kitty_flags & 16) != 0;
    if (kind == .release and !report_events) return null;

    const mod_bits: u8 = @as(u8, @as(u4, @truncate(@as(u8, @bitCast(mods)))));
    const m: u8 = 1 + mod_bits;
    const non_shift_mod = mods.ctrl or mods.alt or mods.super;
    const needs_event = report_events and kind != .press;

    const fn_num = key.functionNumber() orelse 0;
    // Functional keys (CSI 1;mod[:evt] letter)
    const letter: u8 = switch (key) {
        .up => 'A',
        .down => 'B',
        .right => 'C',
        .left => 'D',
        .home => 'H',
        .end => 'F',
        else => if (fn_num >= 1 and fn_num <= 4) @intCast('P' + fn_num - 1) else 0,
    };
    if (letter != 0) {
        if (!needs_event and m == 1) {
            const intro: u8 = if (app_cursor or letter >= 'P') 'O' else '[';
            return std.fmt.bufPrint(buf, "\x1b{c}{c}", .{ intro, letter }) catch null;
        }
        if (needs_event) {
            return std.fmt.bufPrint(buf, "\x1b[1;{d}:{d}{c}", .{ m, @intFromEnum(kind), letter }) catch null;
        }
        return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ m, letter }) catch null;
    }

    const tilde_num: u32 = switch (key) {
        .insert => 2,
        .delete => 3,
        .page_up => 5,
        .page_down => 6,
        else => switch (fn_num) {
            5 => 15,
            6...10 => fn_num + 11,
            11, 12 => fn_num + 12,
            else => 0,
        },
    };
    if (tilde_num != 0) {
        if (!needs_event and m == 1) return std.fmt.bufPrint(buf, "\x1b[{d}~", .{tilde_num}) catch null;
        if (needs_event) return std.fmt.bufPrint(buf, "\x1b[{d};{d}:{d}~", .{ tilde_num, m, @intFromEnum(kind) }) catch null;
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ tilde_num, m }) catch null;
    }

    // CSI u codepoint keys
    const key_cp: u32 = switch (key) {
        .escape => 27,
        .enter => 13,
        .tab => 9,
        .backspace => 127,
        else => blk: {
            const raw = @backingInt(key);
            if (raw < 0x110000) break :blk if (raw < 128) std.ascii.toLower(@intCast(raw)) else raw;
            break :blk 0;
        },
    };
    if (key_cp == 0) return null;

    const is_special = key == .escape or key == .enter or key == .tab or key == .backspace;
    const use_csi_u = report_all or needs_event or (disambiguate and (key == .escape or non_shift_mod));

    if (!use_csi_u) {
        if (is_special) {
            var legacy: [32]u8 = undefined;
            if (encodeKey(&legacy, key, mods, app_cursor)) |s| {
                @memcpy(buf[0..s.len], s);
                return buf[0..s.len];
            }
        }
        if (kind == .release) return null;
        return null;
    }

    var w: usize = 0;
    const head = if (needs_event)
        std.fmt.bufPrint(buf[w..], "\x1b[{d};{d}:{d}", .{ key_cp, m, @intFromEnum(kind) })
    else if (m > 1 or report_text)
        std.fmt.bufPrint(buf[w..], "\x1b[{d};{d}", .{ key_cp, m })
    else
        std.fmt.bufPrint(buf[w..], "\x1b[{d}", .{key_cp});
    w += (head catch return null).len;

    if (report_text and kind != .release) {
        if (text_cp) |tcp| if (tcp >= 0x20 and tcp != 0x7f) {
            const t = std.fmt.bufPrint(buf[w..], ";{d}", .{tcp}) catch return null;
            w += t.len;
        };
    }
    if (w >= buf.len) return null;
    buf[w] = 'u';
    return buf[0 .. w + 1];
}

pub const MouseKind = enum { press, release, motion };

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

test "kitty keyboard encoding and mode filters" {
    var b: [64]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    // Flag 1: disambiguate
    try eq("\x1b[27u", encodeKeyKitty(&b, .escape, null, .{}, .press, false, 1).?);
    try eq("\x1b[99;5u", encodeKeyKitty(&b, .char('C'), null, .{ .ctrl = true }, .press, false, 1).?);
    try eq("\r", encodeKeyKitty(&b, .enter, null, .{}, .press, false, 1).?);
    try std.testing.expectEqual(null, encodeKeyKitty(&b, .escape, null, .{}, .release, false, 1));
    // Flag 3: disambiguate + events
    try eq("\x1b[27;1:3u", encodeKeyKitty(&b, .escape, null, .{}, .release, false, 3).?);
    try eq("\x1b[1;5:2A", encodeKeyKitty(&b, .up, null, .{ .ctrl = true }, .repeat, false, 3).?);
    // Flag 25: disambiguate + report_all + report_text
    try eq("\x1b[97;2;65u", encodeKeyKitty(&b, .char('A'), 'A', .{ .shift = true }, .press, false, 25).?);
    try eq("\x1b[13;1u", encodeKeyKitty(&b, .enter, null, .{}, .press, false, 25).?);
    // Legacy mode (flags == 0)
    try eq("\x1b[A", encodeKeyKitty(&b, .up, null, .{}, .press, false, 0).?);
    try std.testing.expectEqual(null, encodeKeyKitty(&b, .up, null, .{}, .release, false, 0));

    // ModeFilter
    const mf = parseModeFilter("~Alt|Vi");
    try std.testing.expect(mf.matches(.{ .vi = true, .alt = false }));
    try std.testing.expect(!mf.matches(.{ .vi = true, .alt = true }));
    try std.testing.expect(!mf.matches(.{ .vi = false, .alt = false }));

    // Strict parsers
    try std.testing.expectEqual(Mods{ .ctrl = true, .shift = true }, parseModsStrict("Control|Shift").?);
    try std.testing.expectEqual(Mods{}, parseModsStrict("None").?);
    try std.testing.expectEqual(Mods{}, parseModsStrict("").?);
    try std.testing.expectEqual(@as(?Mods, null), parseModsStrict("Control|Bogus"));
    try std.testing.expectEqual(mf, parseModeFilterStrict("~Alt|Vi").?);
    try std.testing.expectEqual(@as(?ModeFilter, null), parseModeFilterStrict("~Unknown"));
    try std.testing.expectEqual(@as(?ModeFilter, null), parseModeFilterStrict("~"));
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

test "key names" {
    try std.testing.expectEqual(Key.function(11), keyFromName("F11").?);
    try std.testing.expectEqual(Key.char('F'), keyFromName("F").?);
    try std.testing.expectEqual(Key.char('n'), keyFromName("N").?);
    try std.testing.expectEqual(Key.char('='), keyFromName("+").?);
    try std.testing.expectEqual(null, keyFromName("Bogus"));
    try std.testing.expectEqual(.resize_pane_left, std.meta.activeTag(actions.get("ResizePaneLeft").?));
    try std.testing.expectEqual(.resize_pane_right, std.meta.activeTag(actions.get("ResizePaneRight").?));
    try std.testing.expectEqual(.resize_pane_up, std.meta.activeTag(actions.get("ResizePaneUp").?));
    try std.testing.expectEqual(.resize_pane_down, std.meta.activeTag(actions.get("ResizePaneDown").?));
    try std.testing.expectEqual(.rename_tab, std.meta.activeTag(actions.get("RenameTab").?));
    try std.testing.expectEqual(.toggle_pin_tab, std.meta.activeTag(actions.get("TogglePinTab").?));
    try std.testing.expectEqual(.toggle_pin_tab, std.meta.activeTag(actions.get("PinTab").?));
    try std.testing.expectEqual(.move_tab_left, std.meta.activeTag(actions.get("MoveTabLeft").?));
    try std.testing.expectEqual(.move_tab_right, std.meta.activeTag(actions.get("MoveTabRight").?));
    try std.testing.expectEqual(.detach_session, std.meta.activeTag(actions.get("DetachSession").?));
    try std.testing.expectEqual(.choose_theme, std.meta.activeTag(actions.get("ChooseTheme").?));
    try std.testing.expectEqual(.choose_theme, std.meta.activeTag(actions.get("ThemePicker").?));
    try std.testing.expectEqual(.new_tab_profile, std.meta.activeTag(actions.get("NewTabProfile").?));
    try std.testing.expectEqual(.new_window_profile, std.meta.activeTag(actions.get("NewWindowProfile").?));
    try std.testing.expectEqual(.config_editor, std.meta.activeTag(actions.get("ConfigEditor").?));
    try std.testing.expectEqual(.config_editor, std.meta.activeTag(actions.get("OpenConfigEditor").?));
    try std.testing.expectEqual(.config_editor, std.meta.activeTag(actions.get("Settings").?));
}
