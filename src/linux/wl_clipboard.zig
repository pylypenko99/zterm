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
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
    if (use_primary and app.prim_offer != null) {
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

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(app.gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fds[0], &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        text.appendSlice(app.gpa, buf[0..rc]) catch break;
    }
    _ = linux.close(fds[0]);
    if (text.items.len == 0) return;

    p.lock();
    const safe = p.state.submitPaste(text.items);
    const bracketed = p.state.term.modes.bracketed_paste;
    if (safe) p.state.resetToBottom();
    p.unlock();
    if (!safe) {
        w.scheduleRender();
        return;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.gpa);
    appmod.State.formatPaste(w.gpa, text.items, bracketed, &out) catch return;
    p.pty.write(out.items);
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

fn onDataSelection(data: ?*anyopaque, _: ?*c.wl_data_device, offer: ?*c.wl_data_offer) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (app.current_offer) |old| c.wl_data_offer_destroy(old);
    app.current_offer = offer;
}

fn onDataOffer(_: ?*anyopaque, _: ?*c.wl_data_device, _: ?*c.wl_data_offer) callconv(.c) void {}
fn onDataEnter(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: ?*c.wl_surface, _: c.wl_fixed_t, _: c.wl_fixed_t, _: ?*c.wl_data_offer) callconv(.c) void {}
fn onDataLeave(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}
fn onDataMotion(_: ?*anyopaque, _: ?*c.wl_data_device, _: u32, _: c.wl_fixed_t, _: c.wl_fixed_t) callconv(.c) void {}
fn onDataDrop(_: ?*anyopaque, _: ?*c.wl_data_device) callconv(.c) void {}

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
