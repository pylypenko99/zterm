//! Wayland keyboard (XKB), pointer, seat, and IME (zwp_text_input_v3) listeners.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const appmod = @import("app");
const input = @import("input");
const render = @import("render");
const wl_util = @import("wl_util.zig");
const wl = @import("wayland.zig");
const WaylandApp = wl.WaylandApp;
const Window = WaylandApp.Window;
const mux = appmod.mux;

pub fn dispatchKey(app: *WaylandApp, w: *Window, key: input.Key, text_cp: ?u21, kind: input.KeyEventKind) void {
    if (kind != .release) {
        w.noteActivity();
        if (kind == .press and w.cfg.hide_mouse_when_typing and !app.pointer_hidden) {
            app.hidePointer();
        }
    }
    const p = w.activePane();
    var fx: appmod.Effects = .{};
    p.lock();
    const modal = p.state.search.active or p.state.vi_mode or p.state.palette.active or p.state.picker.isActive() or p.state.editor.active or p.state.rename_tab_active or p.state.pending_paste_active or p.state.hints_active;
    p.state.keyEvent(key, text_cp, app.kb_mods, kind, &fx);
    if (fx.unhandled and !modal and kind != .release) {
        p.state.resetToBottom();
    }
    p.unlock();
    if (fx.write_len > 0 and kind != .release) w.markKeySent();
    w.applyEffects(p, &fx);
    if (fx.unhandled and !modal and kind != .release) {
        if (text_cp) |cp| {
            var buf: [5]u8 = undefined;
            buf[0] = 0x1b;
            if (app.kb_mods.ctrl and cp < 128) {
                const ch = std.ascii.toLower(@intCast(cp));
                if (ch >= 'a' and ch <= 'z') {
                    const ctrl_b: u8 = ch - 'a' + 1;
                    w.markKeySent();
                    if (app.kb_mods.alt) {
                        w.writeInput(p, &.{ 0x1b, ctrl_b });
                    } else {
                        w.writeInput(p, &.{ctrl_b});
                    }
                    w.scheduleRender();
                    return;
                }
            }
            const n = std.unicode.utf8Encode(cp, buf[1..]) catch return;
            w.markKeySent();
            w.writeInput(p, if (app.kb_mods.alt) buf[0 .. n + 1] else buf[1 .. n + 1]);
            w.scheduleRender();
        }
    }
}

fn keysymToKey(sym: c.xkb_keysym_t) ?input.Key {
    return switch (sym) {
        c.XKB_KEY_Up => .up,
        c.XKB_KEY_Down => .down,
        c.XKB_KEY_Left => .left,
        c.XKB_KEY_Right => .right,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Insert => .insert,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => .tab,
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_KP_Add => .keypad_add,
        c.XKB_KEY_KP_Subtract => .keypad_subtract,
        c.XKB_KEY_F1...c.XKB_KEY_F24 => .function(@intCast(sym - c.XKB_KEY_F1 + 1)),
        else => {
            const cp = c.xkb_keysym_to_utf32(sym);
            if (cp >= 0x20 and cp < 0x110000 and cp != 0x7f) return .char(@intCast(cp));
            return null;
        },
    };
}

/// ASCII character `xkb_key` produces in the first layout that has one, at that layout's current shift level.
/// Lets Ctrl shortcuts work while a non-Latin layout (e.g. Cyrillic) is active.
fn latinChar(app: *WaylandApp, xkb_key: c.xkb_keycode_t) ?u21 {
    const xs = app.xkb_state orelse return null;
    const km = app.xkb_keymap orelse return null;
    for (0..c.xkb_keymap_num_layouts_for_key(km, xkb_key)) |i| {
        const layout: c.xkb_layout_index_t = @intCast(i);
        const level = c.xkb_state_key_get_level(xs, xkb_key, layout);
        if (level == c.XKB_LEVEL_INVALID) continue;
        var syms: [*c]const c.xkb_keysym_t = null;
        if (c.xkb_keymap_key_get_syms_by_level(km, xkb_key, layout, level, &syms) != 1) continue;
        const cp = c.xkb_keysym_to_utf32(syms[0]);
        if (cp >= 0x20 and cp < 0x7f) return @intCast(cp);
    }
    return null;
}

fn onKbKeymap(data: ?*anyopaque, _: ?*c.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    defer _ = linux.close(fd);
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    const map_rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(map_rc) != .SUCCESS) return;
    const ptr: [*]const u8 = @ptrFromInt(map_rc);
    defer _ = linux.munmap(@alignCast(@constCast(ptr)), size);
    const km = c.xkb_keymap_new_from_string(app.xkb_ctx, @ptrCast(ptr), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    const st = c.xkb_state_new(km) orelse {
        c.xkb_keymap_unref(km);
        return;
    };
    if (app.xkb_state) |old| c.xkb_state_unref(old);
    if (app.xkb_keymap) |old| c.xkb_keymap_unref(old);
    app.xkb_keymap = km;
    app.xkb_state = st;
}

fn onKbEnter(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, surface: ?*c.wl_surface, _: ?*c.wl_array) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    for (app.windows.items) |w| {
        if (w.surface == surface) {
            app.focused_win = w;
            const p = w.activePane();
            p.lock();
            p.state.focused = true;
            const wanted = p.state.term.modes.focus;
            p.unlock();
            if (wanted) p.pty.write("\x1b[I");
            if (app.text_input) |ti| {
                c.zwp_text_input_v3_enable(ti);
                c.zwp_text_input_v3_commit(ti);
            }
            w.noteActivity();
            w.scheduleRender();
            break;
        }
    }
}

fn onKbLeave(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    wl_util.disarmTimer(app.repeat_fd);
    app.repeat_key = null;
    if (app.text_input) |ti| {
        c.zwp_text_input_v3_disable(ti);
        c.zwp_text_input_v3_commit(ti);
    }
    app.ime_preedit.clearRetainingCapacity();
    if (app.focused_win) |w| {
        const p = w.activePane();
        p.lock();
        p.state.focused = false;
        const wanted = p.state.term.modes.focus;
        p.unlock();
        if (wanted) p.pty.write("\x1b[O");
        w.scheduleRender();
    }
}

fn onKbKey(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, _: u32, keycode: u32, state: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const w = app.focused_win orelse return;
    const xs = app.xkb_state orelse return;
    const xkb_key = keycode + 8;
    const sym = c.xkb_state_key_get_one_sym(xs, xkb_key);
    const cp_raw = c.xkb_state_key_get_utf32(xs, xkb_key);
    var text_cp: ?u21 = if (cp_raw >= 0x20 and cp_raw < 0x110000 and cp_raw != 0x7f) @intCast(cp_raw) else null;
    var k = keysymToKey(sym) orelse return;
    if (app.kb_mods.ctrl and c.xkb_keysym_to_utf32(sym) >= 0x80) {
        if (latinChar(app, xkb_key)) |cp| {
            k = .char(cp);
            text_cp = cp;
        }
    }

    if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        dispatchKey(app, w, k, text_cp, .press);
        if (app.repeat_rate > 0) {
            app.repeat_key = k;
            app.repeat_code = keycode;
            app.repeat_cp = text_cp;
            const iv: u64 = @intCast(@divTrunc(std.time.ns_per_s, @as(i64, @max(1, app.repeat_rate))));
            wl_util.setTimerNs(app.repeat_fd, @as(u64, @intCast(@max(1, app.repeat_delay))) * 1_000_000, iv);
        }
    } else {
        // Compare physical keys: the symbol changes if a modifier was released first.
        if (app.repeat_key != null and app.repeat_code == keycode) {
            wl_util.disarmTimer(app.repeat_fd);
            app.repeat_key = null;
        }
        dispatchKey(app, w, k, text_cp, .release);
    }
}

fn onKbModifiers(data: ?*anyopaque, _: ?*c.wl_keyboard, serial: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const xs = app.xkb_state orelse return;
    _ = c.xkb_state_update_mask(xs, depressed, latched, locked, 0, 0, group);
    app.kb_mods = .{
        .shift = c.xkb_state_mod_name_is_active(xs, "Shift", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .ctrl = c.xkb_state_mod_name_is_active(xs, "Control", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .alt = c.xkb_state_mod_name_is_active(xs, "Mod1", c.XKB_STATE_MODS_EFFECTIVE) > 0,
        .super = c.xkb_state_mod_name_is_active(xs, "Mod4", c.XKB_STATE_MODS_EFFECTIVE) > 0,
    };
}

fn onKbRepeatInfo(data: ?*anyopaque, _: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.repeat_rate = rate;
    app.repeat_delay = delay;
}

pub const keyboard_listener = c.wl_keyboard_listener{
    .keymap = onKbKeymap,
    .enter = onKbEnter,
    .leave = onKbLeave,
    .key = onKbKey,
    .modifiers = onKbModifiers,
    .repeat_info = onKbRepeatInfo,
};

fn onTiEnter(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {}
fn onTiLeave(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_preedit.clearRetainingCapacity();
    app.ime_pending_preedit.clearRetainingCapacity();
    app.ime_pending_commit.clearRetainingCapacity();
}
fn onTiPreedit(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8, _: i32, _: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_pending_preedit.clearRetainingCapacity();
    if (text != null) app.ime_pending_preedit.appendSlice(app.gpa, std.mem.span(text)) catch {};
}
fn onTiCommit(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_pending_commit.clearRetainingCapacity();
    if (text != null) app.ime_pending_commit.appendSlice(app.gpa, std.mem.span(text)) catch {};
}
fn onTiDelete(_: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32, _: u32) callconv(.c) void {}
fn onTiDone(data: ?*anyopaque, _: ?*c.zwp_text_input_v3, _: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.ime_preedit.clearRetainingCapacity();
    app.ime_preedit.appendSlice(app.gpa, app.ime_pending_preedit.items) catch {};
    const w = app.focused_win orelse return;
    if (app.ime_pending_commit.items.len > 0) {
        const p = w.activePane();
        w.writeInput(p, app.ime_pending_commit.items);
        app.ime_pending_commit.clearRetainingCapacity();
    }
    w.scheduleRender();
}

pub const text_input_listener = c.zwp_text_input_v3_listener{
    .enter = onTiEnter,
    .leave = onTiLeave,
    .preedit_string = onTiPreedit,
    .commit_string = onTiCommit,
    .delete_surrounding_text = onTiDelete,
    .done = onTiDone,
};

fn onPtrEnter(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, surface: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.pointer_serial = serial;
    app.pointer_pos_fixed = .{ sx, sy };
    app.pointer_win = null;
    for (app.windows.items) |w| if (w.surface == surface) {
        app.pointer_win = w;
        break;
    };
    app.setPointerShape(.text, true);
}

fn onPtrLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.pointer_win) |w| {
        w.clearDrags();
        const p = w.activePane();
        p.lock();
        const had = p.state.hovered_url != null;
        p.state.clearHover();
        p.unlock();
        if (had) w.scheduleRender();
    }
    app.pointer_win = null;
    app.pointer_shape = .text;
}

fn onPtrMotion(data: ?*anyopaque, _: ?*c.wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const w = app.pointer_win orelse return;
    if (app.pointer_hidden) app.setPointerShape(app.pointer_shape, true);
    app.pointer_pos_fixed = .{ sx, sy };
    const px = w.physFixed(app.pointer_pos_fixed[0]);
    const py = w.physFixed(app.pointer_pos_fixed[1]);
    const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(w.renderer.gpu.getWidth()), .h = @intCast(w.renderer.gpu.getHeight()) };

    if (w.drag_scrollbar_pane) |spid| {
        if (w.findPane(spid)) |sp| {
            const single = !w.workspace.tabBarVisible(w.tabBarH()) and w.pane_rects.items.len <= 1;
            const area: mux.Rect = if (single) vp else sp.rect;
            sp.lock();
            const g = sp.state.term.screen();
            const hist = g.history();
            if (render.scrollbarGeom(area.x, area.y, area.w, area.h, w.cfg.modules.scrollbar.width, hist, g.lines, sp.state.offset, sp.state.term.alt_active, w.cfg.modules.scrollbar.auto_hide, w.cfg.modules.scrollbar.min_thumb_px)) |geom| {
                sp.state.offset = render.scrollbarOffsetForY(geom, py, hist);
            }
            sp.unlock();
            w.scheduleRender();
        }
        return;
    }
    if (w.drag_divider) |hit| {
        if (mux.Workspace.dragDivider(hit, px, py, w.splitGap())) w.relayout();
        app.setPointerShape(if (hit.dir == .horizontal) .resize_ew else .resize_ns, false);
        return;
    }
    if (w.drag_tab) |from| {
        if (w.workspace.tabIndexAt(px, vp)) |target| {
            if (target != from) {
                const moved = w.workspace.moveTab(from, target);
                w.drag_tab = moved;
                w.scheduleRender();
            }
        }
        app.setPointerShape(.grab, false);
        return;
    }
    if (w.cfg.modules.mux.enabled and w.cfg.modules.mux.splits) {
        if (w.workspace.hitTestDivider(px, py, vp, w.tabBarH(), w.splitGap(), @max(4, w.physX(4)))) |hit| {
            app.setPointerShape(if (hit.dir == .horizontal) .resize_ew else .resize_ns, false);
            return;
        }
    }

    const p = w.activePane();
    const at = p.cellAt(&w.font, px, py);
    var fx: appmod.Effects = .{};
    p.lock();
    p.state.mouseEvent(.motion, 3, at[0], at[1], px - p.rect.x, py - p.rect.y, @intCast(p.rect.h), time, 400, app.kb_mods, &fx);
    const over_url = p.state.hovered_url != null;
    p.unlock();
    app.setPointerShape(if (over_url) .hand else .text, false);
    w.applyEffects(p, &fx);
}

fn onPtrButton(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.seat_serial = serial;
    const w = app.pointer_win orelse return;
    const px = w.physFixed(app.pointer_pos_fixed[0]);
    const py = w.physFixed(app.pointer_pos_fixed[1]);
    const vp: mux.Rect = .{ .x = 0, .y = 0, .w = @intCast(w.renderer.gpu.getWidth()), .h = @intCast(w.renderer.gpu.getHeight()) };

    if (state == c.WL_POINTER_BUTTON_STATE_RELEASED and button == 0x110) {
        if (w.drag_divider != null or w.drag_tab != null or w.drag_scrollbar_pane != null) {
            w.clearDrags();
            app.setPointerShape(.text, false);
            return;
        }
    }

    if (state == c.WL_POINTER_BUTTON_STATE_PRESSED and button == 0x110) {
        const ep = w.activePane();
        ep.lock();
        if (ep.state.editor.active) {
            var efx: appmod.Effects = .{};
            ep.state.handleEditorMouse(px, py, 0, 0, vp.w, vp.h, w.font.cell_w, w.font.cell_h, &efx);
            ep.unlock();
            w.applyEffects(ep, &efx);
            return;
        }
        ep.unlock();

        if (w.cfg.modules.scrollbar.enabled) {
            const sp = w.paneAt(px, py) orelse w.activePane();
            const single = !w.workspace.tabBarVisible(w.tabBarH()) and w.pane_rects.items.len <= 1;
            const area: mux.Rect = if (single) vp else sp.rect;
            sp.lock();
            const g = sp.state.term.screen();
            const hist = g.history();
            const hit_sb = render.scrollbarGeom(area.x, area.y, area.w, area.h, w.cfg.modules.scrollbar.width, hist, g.lines, sp.state.offset, sp.state.term.alt_active, w.cfg.modules.scrollbar.auto_hide, w.cfg.modules.scrollbar.min_thumb_px);
            if (hit_sb) |geom| {
                if (geom.track.contains(px, py)) {
                    sp.state.offset = render.scrollbarOffsetForY(geom, py, hist);
                    sp.unlock();
                    w.drag_scrollbar_pane = sp.id;
                    w.scheduleRender();
                    return;
                }
            }
            sp.unlock();
        }

        if (w.cfg.modules.mux.enabled and w.cfg.modules.mux.splits) {
            if (w.workspace.hitTestDivider(px, py, vp, w.tabBarH(), w.splitGap(), @max(4, w.physX(4)))) |hit| {
                w.drag_divider = hit;
                app.setPointerShape(if (hit.dir == .horizontal) .resize_ew else .resize_ns, false);
                return;
            }
        }
        switch (w.workspace.hitTest(px, py, vp, w.tabBarH(), w.splitGap())) {
            .tab => |ti| {
                const is_double = w.last_tab_click_idx == ti and (time -% w.last_tab_click_ms) < 400;
                w.workspace.selectTab(ti);
                if (is_double) {
                    w.last_tab_click_idx = null;
                    w.drag_tab = null;
                    const ap = w.activePane();
                    const cur_title = w.workspace.tabs.items[ti].title;
                    ap.lock();
                    ap.state.openRenameTab(cur_title);
                    ap.unlock();
                    w.relayout();
                } else {
                    w.last_tab_click_idx = ti;
                    w.last_tab_click_ms = time;
                    w.drag_tab = ti;
                    app.setPointerShape(.grab, false);
                    w.syncFontForActivePane();
                    w.relayout();
                }
                return;
            },
            .pane => |pid| {
                if (pid != w.workspace.activePane()) {
                    _ = w.workspace.focusPane(pid);
                    w.scheduleRender();
                }
            },
            .none => {},
        }
    }

    const b: u8 = switch (button) {
        0x110 => 0, // BTN_LEFT
        0x112 => 1, // BTN_MIDDLE
        0x111 => 2, // BTN_RIGHT
        else => return,
    };
    const p = w.activePane();
    const kind: appmod.MouseEventKind = if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) .press else .release;
    const at = p.cellAt(&w.font, px, py);
    var fx: appmod.Effects = .{};
    p.lock();
    p.state.mouseEvent(kind, b, at[0], at[1], px - p.rect.x, py - p.rect.y, @intCast(p.rect.h), time, 400, app.kb_mods, &fx);
    p.unlock();
    w.applyEffects(p, &fx);
}

fn onPtrAxis(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
    if (axis != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const w = app.pointer_win orelse return;
    app.axis_accum += c.wl_fixed_to_double(value);
    const step = 15.0;
    const ticks: i32 = @intFromFloat(@divTrunc(app.axis_accum, step));
    if (ticks == 0) return;
    app.axis_accum -= @as(f64, @floatFromInt(ticks)) * step;
    const px = w.physFixed(app.pointer_pos_fixed[0]);
    const py = w.physFixed(app.pointer_pos_fixed[1]);
    const p = w.activePane();
    var fx: appmod.Effects = .{};
    p.lock();
    if (p.state.editor.active) {
        p.state.handleEditorWheel(-ticks, 10, &fx);
        p.unlock();
        w.applyEffects(p, &fx);
        return;
    }
    const at = p.cellAt(&w.font, px, py);
    const lines = -ticks * p.state.cfg.scroll_multiplier;
    p.state.wheelEvent(lines, at[0], at[1], app.kb_mods, &fx);
    p.unlock();
    w.applyEffects(p, &fx);
}

fn onPtrFrame(_: ?*anyopaque, _: ?*c.wl_pointer) callconv(.c) void {}
fn onPtrAxisSource(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32) callconv(.c) void {}
fn onPtrAxisStop(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}
fn onPtrAxisDiscrete(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn onPtrAxisValue120(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: i32) callconv(.c) void {}
fn onPtrAxisRelDir(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}

pub const pointer_listener = c.wl_pointer_listener{
    .enter = onPtrEnter,
    .leave = onPtrLeave,
    .motion = onPtrMotion,
    .button = onPtrButton,
    .axis = onPtrAxis,
    .frame = onPtrFrame,
    .axis_source = onPtrAxisSource,
    .axis_stop = onPtrAxisStop,
    .axis_discrete = onPtrAxisDiscrete,
    .axis_value120 = onPtrAxisValue120,
    .axis_relative_direction = onPtrAxisRelDir,
};

fn onSeatCaps(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if ((caps & c.WL_SEAT_CAPABILITY_KEYBOARD) != 0 and app.keyboard == null) {
        app.keyboard = c.wl_seat_get_keyboard(seat);
        if (app.keyboard) |kb| _ = c.wl_keyboard_add_listener(kb, &keyboard_listener, app);
    }
    if ((caps & c.WL_SEAT_CAPABILITY_POINTER) != 0 and app.pointer == null) {
        app.pointer = c.wl_seat_get_pointer(seat);
        if (app.pointer) |p| _ = c.wl_pointer_add_listener(p, &pointer_listener, app);
    }
}

fn onSeatName(_: ?*anyopaque, _: ?*c.wl_seat, _: [*c]const u8) callconv(.c) void {}

pub const seat_listener = c.wl_seat_listener{ .capabilities = onSeatCaps, .name = onSeatName };
