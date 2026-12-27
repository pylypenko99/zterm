//! Wayland clipboard and primary-selection listeners and helpers.
const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const appmod = @import("app");
const server = @import("server.zig");
const wl = @import("wayland.zig");
const WaylandApp = wl.WaylandApp;
const Window = WaylandApp.Window;
const Pane = WaylandApp.Pane;

pub fn setClipboard(app: *WaylandApp, text: []const u8) void {
    app.clipboard_text.clearRetainingCapacity();
    app.clipboard_text.appendSlice(app.gpa, text) catch return;
    const dm = app.data_mgr orelse return;
    const dd = app.data_dev orelse return;
    if (app.data_src) |old| c.wl_data_source_destroy(old);
    const src = c.wl_data_device_manager_create_data_source(dm) orelse return;
    _ = c.wl_data_source_add_listener(src, &data_source_listener, app);
    c.wl_data_source_offer(src, "text/plain;charset=utf-8");
    c.wl_data_source_offer(src, "text/plain");
    c.wl_data_device_set_selection(dd, src, app.seat_serial);
    app.data_src = src;
}

pub fn setPrimary(app: *WaylandApp, text: []const u8) void {
    app.primary_text.clearRetainingCapacity();
    app.primary_text.appendSlice(app.gpa, text) catch return;
    const pm = app.prim_mgr orelse return;
    const pd = app.prim_dev orelse return;
    if (app.prim_src) |old| c.zwp_primary_selection_source_v1_destroy(old);
    const src = c.zwp_primary_selection_device_manager_v1_create_source(pm) orelse return;
    _ = c.zwp_primary_selection_source_v1_add_listener(src, &prim_source_listener, app);
    c.zwp_primary_selection_source_v1_offer(src, "text/plain;charset=utf-8");
    c.zwp_primary_selection_source_v1_offer(src, "text/plain");
    c.zwp_primary_selection_device_v1_set_selection(pd, src, app.seat_serial);
    app.prim_src = src;
}

pub fn requestPaste(app: *WaylandApp, w: *Window, p: *Pane, use_primary: bool) void {
    // While zterm owns the selection, its own event loop would have to serve the pipe: reading it here
    // would deadlock, so take the text directly.
    if (use_primary and app.prim_src != null) return pasteText(w, p, app.primary_text.items);
    const from_primary = use_primary and app.prim_offer != null;
    if (!from_primary and app.data_src != null) return pasteText(w, p, app.clipboard_text.items);

    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
    if (from_primary) {
        c.zwp_primary_selection_offer_v1_receive(app.prim_offer.?, "text/plain;charset=utf-8", fds[1]);
    } else if (app.current_offer != null) {
        c.wl_data_offer_receive(app.current_offer.?, "text/plain;charset=utf-8", fds[1]);
    } else {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return;
    }
    _ = linux.close(fds[1]);
    _ = c.wl_display_flush(app.display);

    // Bounded wait: an unresponsive selection owner must not freeze the terminal.
    var text = readPipeWithTimeout(app.gpa, fds[0], 64 << 20);
    defer text.deinit(app.gpa);
    _ = linux.close(fds[0]);
    pasteText(w, p, text.items);
}

pub fn readClipboard(app: *WaylandApp) ?[]u8 {
    if (app.data_src != null) return app.gpa.dupe(u8, app.clipboard_text.items) catch null;
    const offer = app.current_offer orelse return null;
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    c.wl_data_offer_receive(offer, "text/plain;charset=utf-8", fds[1]);
    _ = linux.close(fds[1]);
    _ = c.wl_display_flush(app.display);
    var text = readPipeWithTimeout(app.gpa, fds[0], 1 << 20);
    _ = linux.close(fds[0]);
    return text.toOwnedSlice(app.gpa) catch {
        text.deinit(app.gpa);
        return null;
    };
}

fn pasteText(w: *Window, p: *Pane, text: []const u8) void {
    if (text.len == 0) return;
    p.lock();
    const safe = p.state.submitPaste(text);
    const bracketed = p.state.term.modes.bracketed_paste;
    if (safe) p.state.resetToBottom();
    p.unlock();
    if (!safe) {
        w.scheduleRender();
        return;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.gpa);
    appmod.State.formatPaste(w.gpa, text, bracketed, &out) catch return;
    w.writeInput(p, out.items);
    w.scheduleRender();
}

fn onDataSourceSend(data: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8, fd: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    server.writeAll(fd, app.clipboard_text.items) catch {};
    _ = linux.close(fd);
}

fn onDataSourceCancelled(data: ?*anyopaque, src: ?*c.wl_data_source) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.data_src == src) app.data_src = null;
    if (src) |s| c.wl_data_source_destroy(s);
}

fn onDataSourceTarget(_: ?*anyopaque, _: ?*c.wl_data_source, _: [*c]const u8) callconv(.c) void {}
fn onDataSourceNoop(_: ?*anyopaque, _: ?*c.wl_data_source) callconv(.c) void {}
fn onDataSourceAction(_: ?*anyopaque, _: ?*c.wl_data_source, _: u32) callconv(.c) void {}

pub const data_source_listener = c.wl_data_source_listener{
    .target = onDataSourceTarget,
    .send = onDataSourceSend,
    .cancelled = onDataSourceCancelled,
    .dnd_drop_performed = onDataSourceNoop,
    .dnd_finished = onDataSourceNoop,
    .action = onDataSourceAction,
};

fn readPipeWithTimeout(gpa: std.mem.Allocator, fd: linux.fd_t, max_bytes: usize) std.ArrayList(u8) {
    var text: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var pfds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (text.items.len < max_bytes) {
        pfds[0].revents = 0;
        const prc = linux.poll(&pfds, 1, 500);
        if (linux.errno(prc) != .SUCCESS or prc == 0) break;
        const rc = linux.read(fd, &buf, buf.len);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) break;
        text.appendSlice(gpa, buf[0..rc]) catch break;
    }
    return text;
}

fn findOfferCaps(app: *WaylandApp, offer: *c.wl_data_offer) ?*wl.OfferCaps {
    for (&app.offer_caps) |*slot| {
        if (slot.*) |*caps| {
            if (caps.offer == offer) return caps;
        }
    }
    return null;
}

fn removeOfferCaps(app: *WaylandApp, offer: *c.wl_data_offer) void {
    for (&app.offer_caps) |*slot| {
        if (slot.*) |caps| {
            if (caps.offer == offer) {
                slot.* = null;
                return;
            }
        }
    }
}

fn preferredDndMime(caps: *const wl.OfferCaps) ?[*:0]const u8 {
    if (caps.has_uri_list) return "text/uri-list";
    if (caps.has_utf8) return "text/plain;charset=utf-8";
    if (caps.has_plain) return "text/plain";
    return null;
}

fn onDataOfferMime(data: ?*anyopaque, offer: ?*c.wl_data_offer, mime_c: [*c]const u8) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const o = offer orelse return;
    const caps = findOfferCaps(app, o) orelse return;
    const mime = std.mem.span(mime_c);
    if (std.mem.eql(u8, mime, "text/uri-list")) {
        caps.has_uri_list = true;
    } else if (std.mem.eql(u8, mime, "text/plain;charset=utf-8")) {
        caps.has_utf8 = true;
    } else if (std.mem.eql(u8, mime, "text/plain")) {
        caps.has_plain = true;
    }
}

fn onDataOfferSourceActions(_: ?*anyopaque, _: ?*c.wl_data_offer, _: u32) callconv(.c) void {}
fn onDataOfferAction(_: ?*anyopaque, _: ?*c.wl_data_offer, _: u32) callconv(.c) void {}

const data_offer_listener = c.wl_data_offer_listener{
    .offer = onDataOfferMime,
    .source_actions = onDataOfferSourceActions,
    .action = onDataOfferAction,
};

fn onDataSelection(data: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.current_offer) |old| {
        if (old != app.dnd_offer) {
            removeOfferCaps(app, old);
            c.wl_data_offer_destroy(old);
        }
    }
    app.current_offer = offer;
}

fn onDataOffer(data: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const o = offer orelse return;
    for (&app.offer_caps) |*slot| {
        if (slot.* == null) {
            slot.* = .{ .offer = o };
            break;
        }
    }
    _ = c.wl_data_offer_add_listener(o, &data_offer_listener, app);
}

fn onDataEnter(data: ?*anyopaque, _: ?*c.wl_data_device, serial: u32, surface: ?*c.wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t, offer: ?*c.wl_data_offer) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.dnd_offer) |old| {
        if (old != app.current_offer) {
            removeOfferCaps(app, old);
            c.wl_data_offer_destroy(old);
        }
    }
    app.dnd_offer = offer;
    app.dnd_serial = serial;
    app.dnd_pos = .{ sx, sy };
    app.dnd_win = null;
    for (app.windows.items) |w| {
        if (w.surface == surface) {
            app.dnd_win = w;
            break;
        }
    }
    const o = offer orelse return;
    const caps = findOfferCaps(app, o);
    const mime = if (caps) |cp| preferredDndMime(cp) else "text/plain;charset=utf-8";
    c.wl_data_offer_accept(o, serial, mime);
    if (mime != null) {
        c.wl_data_offer_set_actions(o, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY, c.WL_DATA_DEVICE_MANAGER_DND_ACTION_COPY);
    }
}

fn onDataLeave(data: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.dnd_offer) |old| {
        app.dnd_offer = null;
        if (old != app.current_offer) {
            removeOfferCaps(app, old);
            c.wl_data_offer_destroy(old);
        }
    }
    app.dnd_win = null;
}

fn onDataMotion(data: ?*anyopaque, _: ?*c.wl_data_device, _: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    app.dnd_pos = .{ sx, sy };
}

fn onDataDrop(data: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    const o = app.dnd_offer orelse return;
    const w = app.dnd_win orelse {
        app.dnd_offer = null;
        if (o != app.current_offer) {
            removeOfferCaps(app, o);
            c.wl_data_offer_destroy(o);
        }
        return;
    };
    const caps = findOfferCaps(app, o);
    const is_uri = if (caps) |cp| cp.has_uri_list else false;
    const mime = (if (caps) |cp| preferredDndMime(cp) else "text/plain;charset=utf-8") orelse {
        app.dnd_offer = null;
        app.dnd_win = null;
        if (o != app.current_offer) {
            removeOfferCaps(app, o);
            c.wl_data_offer_destroy(o);
        }
        return;
    };

    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) {
        app.dnd_offer = null;
        app.dnd_win = null;
        if (o != app.current_offer) {
            removeOfferCaps(app, o);
            c.wl_data_offer_destroy(o);
        }
        return;
    }
    c.wl_data_offer_receive(o, mime, fds[1]);
    _ = linux.close(fds[1]);
    _ = c.wl_display_flush(app.display);

    var raw = readPipeWithTimeout(app.gpa, fds[0], 1 << 20);
    defer raw.deinit(app.gpa);
    _ = linux.close(fds[0]);

    c.wl_data_offer_finish(o);
    app.dnd_offer = null;
    app.dnd_win = null;
    if (o != app.current_offer) {
        removeOfferCaps(app, o);
        c.wl_data_offer_destroy(o);
    }
    if (raw.items.len == 0) return;

    const px = w.physFixed(app.dnd_pos[0]);
    const py = w.physFixed(app.dnd_pos[1]);
    const p = w.paneAt(px, py) orelse w.activePane();

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(app.gpa);
    if (is_uri) {
        appmod.formatDroppedUriList(app.gpa, raw.items, &payload) catch return;
    } else {
        payload.appendSlice(app.gpa, raw.items) catch return;
    }
    if (payload.items.len == 0) return;

    p.lock();
    const needs_guard = !is_uri or std.mem.findScalar(u8, payload.items, '\n') != null;
    const safe = if (needs_guard) p.state.submitPaste(payload.items) else true;
    const bracketed = p.state.term.modes.bracketed_paste;
    if (safe) p.state.resetToBottom();
    p.unlock();
    if (!safe) {
        w.scheduleRender();
        return;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.gpa);
    appmod.State.formatPaste(w.gpa, payload.items, bracketed, &out) catch return;
    w.writeInput(p, out.items);
    w.scheduleRender();
}

pub const data_device_listener = c.wl_data_device_listener{
    .data_offer = onDataOffer,
    .enter = onDataEnter,
    .leave = onDataLeave,
    .motion = onDataMotion,
    .drop = onDataDrop,
    .selection = onDataSelection,
};

fn onPrimSourceSend(data: ?*anyopaque, _: ?*c.zwp_primary_selection_source_v1, _: [*c]const u8, fd: i32) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    server.writeAll(fd, app.primary_text.items) catch {};
    _ = linux.close(fd);
}

fn onPrimSourceCancelled(data: ?*anyopaque, src: ?*c.zwp_primary_selection_source_v1) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.prim_src == src) app.prim_src = null;
    if (src) |s| c.zwp_primary_selection_source_v1_destroy(s);
}

pub const prim_source_listener = c.zwp_primary_selection_source_v1_listener{
    .send = onPrimSourceSend,
    .cancelled = onPrimSourceCancelled,
};

fn onPrimOffer(_: ?*anyopaque, _: ?*c.zwp_primary_selection_device_v1, _: ?*c.zwp_primary_selection_offer_v1) callconv(.c) void {}
fn onPrimSelection(data: ?*anyopaque, _: ?*c.zwp_primary_selection_device_v1, offer: ?*c.zwp_primary_selection_offer_v1) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.prim_offer) |old| c.zwp_primary_selection_offer_v1_destroy(old);
    app.prim_offer = offer;
}

pub const prim_device_listener = c.zwp_primary_selection_device_v1_listener{
    .data_offer = onPrimOffer,
    .selection = onPrimSelection,
};
