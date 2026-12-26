//! Platform-independent Kitty Graphics Protocol and Sixel image decoder & store.
//! Includes a pure-Zig bounded PNG decoder using `std.compress.flate`.
const std = @import("std");
const flate = std.compress.flate;

pub const max_total_bytes: usize = 64 << 20;
pub const max_dim: u32 = 8192;

pub const Image = struct {
    id: u32,
    width: u32,
    height: u32,
    /// Straight RGBA8 pixels, length = width * height * 4.
    rgba: []u8,
    gen: u64,
};

pub const Placement = struct {
    image_id: u32,
    placement_id: u32 = 0,
    row_id: u64,
    col: usize,
    cols: usize,
    rows: usize,
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    z_index: i32 = 0,
};

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    rgba: []u8,
};

pub const FileLoaderFn = *const fn (ctx: ?*anyopaque, path: []const u8, is_temp: bool, gpa: std.mem.Allocator) ?[]u8;

pub const Store = struct {
    images: std.AutoHashMapUnmanaged(u32, Image) = .empty,
    image_order: std.ArrayList(u32) = .empty,
    placements: std.ArrayList(Placement) = .empty,
    total_bytes: usize = 0,
    max_bytes: usize = max_total_bytes,
    next_id: u32 = 1,
    gen: u64 = 0,
    cell_w: u32 = 8,
    cell_h: u32 = 16,

    // Chunked Kitty transmission state
    chunk_active: bool = false,
    chunk_params: KittyParams = .{},
    chunk_data: std.ArrayList(u8) = .empty,

    // Optional OS hook for Kitty t=f / t=t file loading
    file_ctx: ?*anyopaque = null,
    file_loader: ?FileLoaderFn = null,

    pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
        var it = s.images.valueIterator();
        while (it.next()) |img| gpa.free(img.rgba);
        s.images.deinit(gpa);
        s.image_order.deinit(gpa);
        s.placements.deinit(gpa);
        s.chunk_data.deinit(gpa);
    }

    pub fn clear(s: *Store, gpa: std.mem.Allocator) void {
        var it = s.images.valueIterator();
        while (it.next()) |img| gpa.free(img.rgba);
        s.images.clearRetainingCapacity();
        s.image_order.clearRetainingCapacity();
        s.placements.clearRetainingCapacity();
        s.total_bytes = 0;
        s.gen +%= 1;
    }

    pub fn evictOldestRows(s: *Store, min_row_id: u64) void {
        var i: usize = 0;
        var changed = false;
        while (i < s.placements.items.len) {
            const p = s.placements.items[i];
            if (p.row_id + p.rows <= min_row_id) {
                _ = s.placements.swapRemove(i);
                changed = true;
                continue;
            }
            i += 1;
        }
        if (changed) s.gen +%= 1;
    }

    fn isPlaced(s: *const Store, id: u32) bool {
        for (s.placements.items) |p| if (p.image_id == id) return true;
        return false;
    }

    fn removeImage(s: *Store, gpa: std.mem.Allocator, id: u32) void {
        if (s.images.fetchRemove(id)) |kv| {
            s.total_bytes -|= kv.value.rgba.len;
            gpa.free(kv.value.rgba);
        }
        for (s.image_order.items, 0..) |oid, idx| {
            if (oid == id) {
                _ = s.image_order.orderedRemove(idx);
                break;
            }
        }
        var i: usize = 0;
        while (i < s.placements.items.len) {
            if (s.placements.items[i].image_id == id) {
                _ = s.placements.swapRemove(i);
                continue;
            }
            i += 1;
        }
    }

    fn ensureBudget(s: *Store, gpa: std.mem.Allocator, need: usize) void {
        if (need > s.max_bytes) return;
        // First evict unplaced images.
        var idx: usize = 0;
        while (s.total_bytes + need > s.max_bytes and idx < s.image_order.items.len) {
            const id = s.image_order.items[idx];
            if (!s.isPlaced(id)) {
                s.removeImage(gpa, id);
                continue;
            }
            idx += 1;
        }
        // If still over budget, evict oldest images regardless of placement.
        while (s.total_bytes + need > s.max_bytes and s.image_order.items.len > 0) {
            s.removeImage(gpa, s.image_order.items[0]);
        }
    }

    fn storeImage(s: *Store, gpa: std.mem.Allocator, req_id: u32, w: u32, h: u32, rgba: []u8) !u32 {
        // Auto-assigned ids (Sixel, Kitty without `i=`) must never collide with an id
        // the client chose explicitly, otherwise the new image would evict it.
        const id = if (req_id != 0) req_id else blk: {
            var v = s.next_id;
            var tries: usize = 0;
            while (s.images.contains(v) and tries < s.images.count() + 1) : (tries += 1) {
                v +%= 1;
                if (v == 0) v = 1;
            }
            s.next_id = v +% 1;
            if (s.next_id == 0) s.next_id = 1;
            break :blk v;
        };
        if (s.images.contains(id)) s.removeImage(gpa, id);
        s.ensureBudget(gpa, rgba.len);
        if (s.total_bytes + rgba.len > s.max_bytes) {
            gpa.free(rgba);
            return error.OutOfMemory;
        }
        s.gen +%= 1;
        try s.images.put(gpa, id, .{ .id = id, .width = w, .height = h, .rgba = rgba, .gen = s.gen });
        errdefer {
            if (s.images.fetchRemove(id)) |kv| s.total_bytes -|= kv.value.rgba.len;
        }
        try s.image_order.append(gpa, id);
        s.total_bytes += rgba.len;
        return id;
    }

    fn addPlacement(s: *Store, gpa: std.mem.Allocator, p_in: Placement, img: *const Image) !usize {
        var p = p_in;
        const cw: u32 = @max(1, s.cell_w);
        const ch: u32 = @max(1, s.cell_h);
        const sw = if (p.src_w > 0) p.src_w else img.width;
        const sh = if (p.src_h > 0) p.src_h else img.height;
        if (p.cols == 0) p.cols = @max(1, (sw + cw - 1) / cw);
        if (p.rows == 0) p.rows = @max(1, (sh + ch - 1) / ch);

        if (p.placement_id != 0) {
            for (s.placements.items) |*existing| {
                if (existing.image_id == p.image_id and existing.placement_id == p.placement_id) {
                    existing.* = p;
                    s.gen +%= 1;
                    return p.rows;
                }
            }
        }
        try s.placements.append(gpa, p);
        s.gen +%= 1;
        return p.rows;
    }

    /// Handles APC payload starting with `'G'` (Kitty Graphics Protocol).
    /// Returns number of rows the cursor should advance (0 if `C=1` or non-display action).
    pub fn handleKitty(
        s: *Store,
        gpa: std.mem.Allocator,
        payload: []const u8,
        cur_row_id: u64,
        cur_col: usize,
        reply: *std.ArrayList(u8),
    ) usize {
        if (payload.len == 0 or payload[0] != 'G') return 0;
        const body = payload[1..];
        const semi = std.mem.findScalar(u8, body, ';');
        const kv_str = if (semi) |i| body[0..i] else body;
        const b64 = if (semi) |i| body[i + 1 ..] else "";

        const parsed = parseKittyParams(kv_str);
        if (s.chunk_active) {
            if (b64.len > 0) {
                if (s.chunk_data.items.len + b64.len > max_total_bytes * 2) {
                    s.chunk_active = false;
                    s.chunk_data.clearRetainingCapacity();
                    return 0;
                }
                s.chunk_data.appendSlice(gpa, b64) catch {
                    s.chunk_active = false;
                    s.chunk_data.clearRetainingCapacity();
                    return 0;
                };
            }
            if (parsed.more) return 0;
            s.chunk_active = false;
            const kp = s.chunk_params;
            const rows = s.execKitty(gpa, kp, s.chunk_data.items, cur_row_id, cur_col, reply);
            s.chunk_data.clearRetainingCapacity();
            if (s.chunk_data.capacity > 1 << 20) s.chunk_data.clearAndFree(gpa);
            return rows;
        }

        if (parsed.more) {
            s.chunk_active = true;
            s.chunk_params = parsed;
            s.chunk_data.clearRetainingCapacity();
            if (b64.len > 0) s.chunk_data.appendSlice(gpa, b64) catch {
                s.chunk_active = false;
            };
            return 0;
        }

        return s.execKitty(gpa, parsed, b64, cur_row_id, cur_col, reply);
    }

    fn execKitty(
        s: *Store,
        gpa: std.mem.Allocator,
        kp: KittyParams,
        b64: []const u8,
        cur_row_id: u64,
        cur_col: usize,
        reply: *std.ArrayList(u8),
    ) usize {
        switch (kp.action) {
            'd' => {
                s.deleteKitty(gpa, kp, cur_row_id, cur_col);
                return 0;
            },
            'p' => {
                const img = s.images.getPtr(kp.id) orelse {
                    sendKittyReply(gpa, reply, kp, "ENOENT:image not found");
                    return 0;
                };
                const rows = s.addPlacement(gpa, .{
                    .image_id = kp.id,
                    .placement_id = kp.placement_id,
                    .row_id = cur_row_id,
                    .col = cur_col,
                    .cols = kp.cols,
                    .rows = kp.rows,
                    .src_x = kp.src_x,
                    .src_y = kp.src_y,
                    .src_w = kp.src_w,
                    .src_h = kp.src_h,
                    .z_index = kp.z_index,
                }, img) catch {
                    sendKittyReply(gpa, reply, kp, "ENOMEM:out of memory");
                    return 0;
                };
                sendKittyReply(gpa, reply, kp, "OK");
                return if (kp.no_cursor_move) 0 else rows;
            },
            'q', 't', 'T' => {},
            else => return 0,
        }

        const raw_bytes = decodeKittyPayload(gpa, s, kp, b64) catch |err| {
            sendKittyReply(gpa, reply, kp, @errorName(err));
            return 0;
        };
        defer gpa.free(raw_bytes);

        const inflated = if (kp.compression == 'z')
            inflateZlib(gpa, raw_bytes, max_total_bytes) catch |err| {
                sendKittyReply(gpa, reply, kp, @errorName(err));
                return 0;
            }
        else
            null;
        defer if (inflated) |inf| gpa.free(inf);
        const data = inflated orelse raw_bytes;

        const decoded = switch (kp.format) {
            100 => decodePng(gpa, data) catch |err| {
                sendKittyReply(gpa, reply, kp, @errorName(err));
                return 0;
            },
            32 => decodeRgba(gpa, data, kp.width, kp.height) catch |err| {
                sendKittyReply(gpa, reply, kp, @errorName(err));
                return 0;
            },
            24 => decodeRgb(gpa, data, kp.width, kp.height) catch |err| {
                sendKittyReply(gpa, reply, kp, @errorName(err));
                return 0;
            },
            else => {
                sendKittyReply(gpa, reply, kp, "EINVAL:unsupported format");
                return 0;
            },
        };

        if (kp.action == 'q') {
            gpa.free(decoded.rgba);
            sendKittyReply(gpa, reply, kp, "OK");
            return 0;
        }

        const stored_id = s.storeImage(gpa, kp.id, decoded.width, decoded.height, decoded.rgba) catch {
            sendKittyReply(gpa, reply, kp, "ENOMEM:out of memory");
            return 0;
        };

        var r_kp = kp;
        r_kp.id = stored_id;
        var rows_adv: usize = 0;
        if (kp.action == 'T') {
            if (s.images.getPtr(stored_id)) |img| {
                rows_adv = s.addPlacement(gpa, .{
                    .image_id = stored_id,
                    .placement_id = kp.placement_id,
                    .row_id = cur_row_id,
                    .col = cur_col,
                    .cols = kp.cols,
                    .rows = kp.rows,
                    .src_x = kp.src_x,
                    .src_y = kp.src_y,
                    .src_w = kp.src_w,
                    .src_h = kp.src_h,
                    .z_index = kp.z_index,
                }, img) catch 0;
            }
        }
        sendKittyReply(gpa, reply, r_kp, "OK");
        return if (kp.action == 'T' and !kp.no_cursor_move) rows_adv else 0;
    }

    fn deleteKitty(s: *Store, gpa: std.mem.Allocator, kp: KittyParams, cur_row_id: u64, cur_col: usize) void {
        const free_data = kp.delete_sel >= 'A' and kp.delete_sel <= 'Z';
        switch (kp.delete_sel) {
            'a', 'A' => {
                if (free_data) s.clear(gpa) else {
                    s.placements.clearRetainingCapacity();
                    s.gen +%= 1;
                }
            },
            'i', 'I' => {
                if (free_data) {
                    s.removeImage(gpa, kp.id);
                    s.gen +%= 1;
                } else {
                    var i: usize = 0;
                    while (i < s.placements.items.len) {
                        const p = s.placements.items[i];
                        if (p.image_id == kp.id and (kp.placement_id == 0 or p.placement_id == kp.placement_id)) {
                            _ = s.placements.swapRemove(i);
                            s.gen +%= 1;
                            continue;
                        }
                        i += 1;
                    }
                }
            },
            'c', 'C' => {
                var i: usize = 0;
                while (i < s.placements.items.len) {
                    const p = s.placements.items[i];
                    const hit_r = cur_row_id >= p.row_id and cur_row_id < p.row_id + p.rows;
                    const hit_c = cur_col >= p.col and cur_col < p.col + p.cols;
                    if (hit_r and hit_c) {
                        const id = p.image_id;
                        _ = s.placements.swapRemove(i);
                        if (free_data and !s.isPlaced(id)) s.removeImage(gpa, id);
                        s.gen +%= 1;
                        continue;
                    }
                    i += 1;
                }
            },
            'p', 'P' => {
                const tx = if (kp.src_x > 0) kp.src_x - 1 else cur_col;
                const ty = if (kp.src_y > 0) @as(u64, kp.src_y - 1) else cur_row_id;
                var i: usize = 0;
                while (i < s.placements.items.len) {
                    const p = s.placements.items[i];
                    const hit_r = ty >= p.row_id and ty < p.row_id + p.rows;
                    const hit_c = tx >= p.col and tx < p.col + p.cols;
                    if (hit_r and hit_c) {
                        const id = p.image_id;
                        _ = s.placements.swapRemove(i);
                        if (free_data and !s.isPlaced(id)) s.removeImage(gpa, id);
                        s.gen +%= 1;
                        continue;
                    }
                    i += 1;
                }
            },
            else => {},
        }
    }

    /// Handles DCS Sixel sequence (`P1;P2;P3 q <body>`).
    /// Returns number of rows the cursor should advance.
    pub fn handleSixel(
        s: *Store,
        gpa: std.mem.Allocator,
        data: []const u8,
        cur_row_id: u64,
        cur_col: usize,
    ) usize {
        const img_dec = decodeSixel(gpa, data) catch return 0;
        const id = s.storeImage(gpa, 0, img_dec.width, img_dec.height, img_dec.rgba) catch return 0;
        const img = s.images.getPtr(id) orelse return 0;
        return s.addPlacement(gpa, .{
            .image_id = id,
            .row_id = cur_row_id,
            .col = cur_col,
            .cols = 0,
            .rows = 0,
        }, img) catch 0;
    }
};

const KittyParams = struct {
    action: u8 = 'T',
    format: u32 = 32,
    transmission: u8 = 'd',
    compression: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    id: u32 = 0,
    placement_id: u32 = 0,
    cols: usize = 0,
    rows: usize = 0,
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    z_index: i32 = 0,
    more: bool = false,
    no_cursor_move: bool = false,
    quiet: u8 = 0,
    delete_sel: u8 = 'a',
};

fn parseKittyParams(kv: []const u8) KittyParams {
    var p: KittyParams = .{};
    var it = std.mem.tokenizeScalar(u8, kv, ',');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq];
        const v = pair[eq + 1 ..];
        if (k.len != 1 or v.len == 0) continue;
        switch (k[0]) {
            'a' => p.action = v[0],
            'f' => p.format = std.fmt.parseInt(u32, v, 10) catch p.format,
            't' => p.transmission = v[0],
            'o' => p.compression = v[0],
            's' => p.width = std.fmt.parseInt(u32, v, 10) catch 0,
            'v' => p.height = std.fmt.parseInt(u32, v, 10) catch 0,
            'i' => p.id = std.fmt.parseInt(u32, v, 10) catch 0,
            'p' => p.placement_id = std.fmt.parseInt(u32, v, 10) catch 0,
            'c' => p.cols = std.fmt.parseInt(usize, v, 10) catch 0,
            'r' => p.rows = std.fmt.parseInt(usize, v, 10) catch 0,
            'x' => p.src_x = std.fmt.parseInt(u32, v, 10) catch 0,
            'y' => p.src_y = std.fmt.parseInt(u32, v, 10) catch 0,
            'w' => p.src_w = std.fmt.parseInt(u32, v, 10) catch 0,
            'h' => p.src_h = std.fmt.parseInt(u32, v, 10) catch 0,
            'z' => p.z_index = std.fmt.parseInt(i32, v, 10) catch 0,
            'm' => p.more = v[0] == '1',
            'C' => p.no_cursor_move = v[0] == '1',
            'q' => p.quiet = @intCast(std.fmt.parseInt(u8, v, 10) catch 0),
            'd' => p.delete_sel = v[0],
            else => {},
        }
    }
    return p;
}

fn sendKittyReply(gpa: std.mem.Allocator, reply: *std.ArrayList(u8), kp: KittyParams, msg: []const u8) void {
    const is_ok = std.mem.eql(u8, msg, "OK");
    if (kp.quiet == 2 or (kp.quiet == 1 and is_ok)) return;
    if (kp.id == 0 and kp.action != 'q') return;
    var buf: [256]u8 = undefined;
    const s = if (kp.id != 0)
        std.fmt.bufPrint(&buf, "\x1b_Gi={d};{s}\x1b\\", .{ kp.id, msg }) catch return
    else
        std.fmt.bufPrint(&buf, "\x1b_G;{s}\x1b\\", .{msg}) catch return;
    reply.appendSlice(gpa, s) catch {};
}

fn decodeBase64(gpa: std.mem.Allocator, b64: []const u8) ![]u8 {
    // Strip ASCII whitespace safely before decoding
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    for (b64) |b| {
        if (b != ' ' and b != '\n' and b != '\r' and b != '\t') try clean.append(gpa, b);
    }
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(clean.items) catch return error.InvalidBase64;
    if (n > max_total_bytes * 2) return error.TooLarge;
    const out = try gpa.alloc(u8, n);
    errdefer gpa.free(out);
    dec.decode(out, clean.items) catch return error.InvalidBase64;
    return out;
}

fn decodeKittyPayload(gpa: std.mem.Allocator, s: *Store, kp: KittyParams, b64: []const u8) ![]u8 {
    const decoded = try decodeBase64(gpa, b64);
    if (kp.transmission == 'd') return decoded;
    defer gpa.free(decoded);
    if (kp.transmission == 'f' or kp.transmission == 't') {
        const loader = s.file_loader orelse return error.UnsupportedTransmission;
        return loader(s.file_ctx, decoded, kp.transmission == 't', gpa) orelse error.FileLoadFailed;
    }
    return error.UnsupportedTransmission;
}

fn decodeRgba(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32) !DecodedImage {
    if (w == 0 or h == 0 or w > max_dim or h > max_dim) return error.InvalidDimensions;
    const need: usize = @as(usize, w) * h * 4;
    if (data.len < need or need > max_total_bytes) return error.InvalidData;
    return .{ .width = w, .height = h, .rgba = try gpa.dupe(u8, data[0..need]) };
}

fn decodeRgb(gpa: std.mem.Allocator, data: []const u8, w: u32, h: u32) !DecodedImage {
    if (w == 0 or h == 0 or w > max_dim or h > max_dim) return error.InvalidDimensions;
    const px: usize = @as(usize, w) * h;
    if (data.len < px * 3 or px * 4 > max_total_bytes) return error.InvalidData;
    const rgba = try gpa.alloc(u8, px * 4);
    for (0..px) |i| {
        rgba[i * 4] = data[i * 3];
        rgba[i * 4 + 1] = data[i * 3 + 1];
        rgba[i * 4 + 2] = data[i * 3 + 2];
        rgba[i * 4 + 3] = 255;
    }
    return .{ .width = w, .height = h, .rgba = rgba };
}

fn inflateZlib(gpa: std.mem.Allocator, compressed: []const u8, max_out: usize) ![]u8 {
    var in_reader: std.Io.Reader = .fixed(compressed);
    var window: [flate.max_window_len]u8 = undefined;
    var dec: flate.Decompress = .init(&in_reader, .zlib, &window);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var tmp: [16384]u8 = undefined;
    while (true) {
        const n = dec.reader.readSliceShort(&tmp) catch return error.InvalidZlib;
        if (n == 0) break;
        if (out.items.len + n > max_out) return error.TooLarge;
        try out.appendSlice(gpa, tmp[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = a;
    const ib: i32 = b;
    const ic: i32 = c;
    const p = ia + ib - ic;
    const pa = @abs(p - ia);
    const pb = @abs(p - ib);
    const pc = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Pure-Zig PNG decoder supporting 8-bit Gray, RGB, Palette (+tRNS), Gray+Alpha, RGBA (non-interlaced).
pub fn decodePng(gpa: std.mem.Allocator, bytes: []const u8) !DecodedImage {
    const sig = "\x89PNG\r\n\x1a\n";
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], sig)) return error.InvalidPng;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var interlace: u8 = 0;
    var got_ihdr = false;

    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var plte: [256][3]u8 = @splat(.{ 0, 0, 0 });
    var plte_len: usize = 0;
    var trns: [256]u8 = @splat(255);

    while (pos + 12 <= bytes.len) {
        const len: usize = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const typ = bytes[pos + 4 ..][0..4];
        pos += 8;
        if (len > bytes.len - pos or bytes.len - pos - len < 4) return error.InvalidPng;
        const data = bytes[pos .. pos + len];
        pos += len + 4;

        if (std.mem.eql(u8, typ, "IHDR")) {
            if (len < 13) return error.InvalidPng;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            bit_depth = data[8];
            color_type = data[9];
            interlace = data[12];
            got_ihdr = true;
            if (width == 0 or height == 0 or width > max_dim or height > max_dim) return error.InvalidDimensions;
            if (bit_depth != 8 or interlace != 0) return error.UnsupportedPng;
        } else if (std.mem.eql(u8, typ, "PLTE")) {
            plte_len = @min(256, len / 3);
            for (0..plte_len) |i| {
                plte[i] = .{ data[i * 3], data[i * 3 + 1], data[i * 3 + 2] };
            }
        } else if (std.mem.eql(u8, typ, "tRNS")) {
            for (0..@min(256, len)) |i| trns[i] = data[i];
        } else if (std.mem.eql(u8, typ, "IDAT")) {
            if (idat.items.len + data.len > max_total_bytes) return error.TooLarge;
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, typ, "IEND")) {
            break;
        }
    }
    if (!got_ihdr or idat.items.len == 0) return error.InvalidPng;

    const bpp: usize = switch (color_type) {
        0, 3 => 1, // Gray, Indexed
        2 => 3, // RGB
        4 => 2, // Gray+Alpha
        6 => 4, // RGBA
        else => return error.UnsupportedPng,
    };
    const row_bytes: usize = @as(usize, width) * bpp;
    const expected_raw: usize = (@as(usize, height) * (1 + row_bytes));
    if (expected_raw > max_total_bytes) return error.TooLarge;

    const raw = try inflateZlib(gpa, idat.items, expected_raw + 1024);
    defer gpa.free(raw);
    if (raw.len < expected_raw) return error.InvalidPng;

    const unfiltered = try gpa.alloc(u8, @as(usize, height) * row_bytes);
    defer gpa.free(unfiltered);

    for (0..height) |y| {
        const filter = raw[y * (1 + row_bytes)];
        const src = raw[y * (1 + row_bytes) + 1 ..][0..row_bytes];
        const dst = unfiltered[y * row_bytes ..][0..row_bytes];
        const prev: ?[]const u8 = if (y > 0) unfiltered[(y - 1) * row_bytes ..][0..row_bytes] else null;
        for (0..row_bytes) |x| {
            const a: u8 = if (x >= bpp) dst[x - bpp] else 0;
            const b: u8 = if (prev) |pr| pr[x] else 0;
            const c: u8 = if (prev != null and x >= bpp) prev.?[x - bpp] else 0;
            dst[x] = switch (filter) {
                0 => src[x],
                1 => src[x] +% a,
                2 => src[x] +% b,
                3 => src[x] +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => src[x] +% paeth(a, b, c),
                else => return error.InvalidPng,
            };
        }
    }

    const px: usize = @as(usize, width) * height;
    if (px * 4 > max_total_bytes) return error.TooLarge;
    const rgba = try gpa.alloc(u8, px * 4);
    for (0..px) |i| {
        switch (color_type) {
            0 => {
                const v = unfiltered[i];
                rgba[i * 4 ..][0..4].* = .{ v, v, v, 255 };
            },
            2 => rgba[i * 4 ..][0..4].* = .{ unfiltered[i * 3], unfiltered[i * 3 + 1], unfiltered[i * 3 + 2], 255 },
            3 => {
                const idx = unfiltered[i];
                rgba[i * 4 ..][0..4].* = .{ plte[idx][0], plte[idx][1], plte[idx][2], trns[idx] };
            },
            4 => {
                const v = unfiltered[i * 2];
                const a = unfiltered[i * 2 + 1];
                rgba[i * 4 ..][0..4].* = .{ v, v, v, a };
            },
            6 => rgba[i * 4 ..][0..4].* = unfiltered[i * 4 ..][0..4].*,
            else => unreachable,
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn defaultSixelPalette() [256][4]u8 {
    var pal: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    const base = [16][3]u8{
        .{ 0, 0, 0 },       .{ 51, 51, 204 },   .{ 204, 33, 33 },   .{ 51, 204, 51 },
        .{ 51, 51, 153 },   .{ 204, 51, 204 },  .{ 51, 204, 204 },  .{ 153, 153, 153 },
        .{ 68, 68, 68 },    .{ 85, 85, 255 },   .{ 255, 85, 85 },   .{ 85, 255, 85 },
        .{ 85, 85, 204 },   .{ 255, 85, 255 },  .{ 85, 255, 255 },  .{ 255, 255, 255 },
    };
    for (base, 0..) |c, i| pal[i] = .{ c[0], c[1], c[2], 255 };
    return pal;
}

fn hlsToRgb(h_deg: f32, l_pct: f32, s_pct: f32) [3]u8 {
    const l = std.math.clamp(l_pct / 100.0, 0.0, 1.0);
    const s = std.math.clamp(s_pct / 100.0, 0.0, 1.0);
    const h = @mod(h_deg, 360.0) / 60.0;
    const c = (1.0 - @abs(2.0 * l - 1.0)) * s;
    const x = c * (1.0 - @abs(@mod(h, 2.0) - 1.0));
    const m = l - c * 0.5;
    const rgb: [3]f32 = if (h < 1)
        .{ c, x, 0 }
    else if (h < 2)
        .{ x, c, 0 }
    else if (h < 3)
        .{ 0, c, x }
    else if (h < 4)
        .{ 0, x, c }
    else if (h < 5)
        .{ x, 0, c }
    else
        .{ c, 0, x };
    return .{
        @intFromFloat(std.math.clamp((rgb[0] + m) * 255.0 + 0.5, 0.0, 255.0)),
        @intFromFloat(std.math.clamp((rgb[1] + m) * 255.0 + 0.5, 0.0, 255.0)),
        @intFromFloat(std.math.clamp((rgb[2] + m) * 255.0 + 0.5, 0.0, 255.0)),
    };
}

fn parseUint(s: []const u8, pos: *usize) u32 {
    var v: u32 = 0;
    while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') : (pos.* += 1) {
        v = v *| 10 +| (s[pos.*] - '0');
    }
    return v;
}

/// Pure-Zig Sixel decoder (`DCS P1;P2;P3 q <body>`).
pub fn decodeSixel(gpa: std.mem.Allocator, data: []const u8) !DecodedImage {
    const qpos = std.mem.findScalar(u8, data, 'q') orelse return error.InvalidSixel;
    const body = data[qpos + 1 ..];

    var pal = defaultSixelPalette();
    var color_idx: u8 = 0;
    var cur_x: u32 = 0;
    var cur_y: u32 = 0;
    var max_w: u32 = 0;
    var max_h: u32 = 0;

    // Two-pass would avoid reallocs, or simple dynamic pixel canvas grown by bands.
    var canvas: std.ArrayList(u8) = .empty;
    defer canvas.deinit(gpa);
    var cw: u32 = 0;
    var ch: u32 = 0;

    const ensureSize = struct {
        fn f(g: std.mem.Allocator, buf: *std.ArrayList(u8), cur_w: *u32, cur_h: *u32, nw: u32, nh: u32) !void {
            const tw = @min(max_dim, @max(cur_w.*, nw));
            const th = @min(max_dim, @max(cur_h.*, nh));
            if (tw == cur_w.* and th == cur_h.*) return;
            if (@as(usize, tw) * th * 4 > max_total_bytes) return error.TooLarge;
            if (tw == cur_w.*) {
                const old_len = buf.items.len;
                try buf.resize(g, @as(usize, tw) * th * 4);
                @memset(buf.items[old_len..], 0);
                cur_h.* = th;
                return;
            }
            const next_w = @min(max_dim, @max(tw, cur_w.* * 2 + 64));
            if (@as(usize, next_w) * th * 4 > max_total_bytes) return error.TooLarge;
            var nbuf = try g.alloc(u8, @as(usize, next_w) * th * 4);
            @memset(nbuf, 0);
            for (0..cur_h.*) |row| {
                const copy = @as(usize, cur_w.*) * 4;
                @memcpy(nbuf[row * @as(usize, next_w) * 4 ..][0..copy], buf.items[row * copy ..][0..copy]);
            }
            buf.deinit(g);
            buf.* = .fromOwnedSlice(nbuf);
            cur_w.* = next_w;
            cur_h.* = th;
        }
    }.f;

    var i: usize = 0;
    while (i < body.len) {
        const b = body[i];
        switch (b) {
            '$' => {
                cur_x = 0;
                i += 1;
            },
            '-' => {
                cur_x = 0;
                cur_y +|= 6;
                i += 1;
            },
            '"' => {
                i += 1;
                _ = parseUint(body, &i); // Pan
                if (i < body.len and body[i] == ';') i += 1;
                _ = parseUint(body, &i); // Pad
                if (i < body.len and body[i] == ';') {
                    i += 1;
                    const ph = parseUint(body, &i);
                    if (i < body.len and body[i] == ';') {
                        i += 1;
                        const pv = parseUint(body, &i);
                        if (ph > 0 and pv > 0 and ph <= max_dim and pv <= max_dim) {
                            try ensureSize(gpa, &canvas, &cw, &ch, ph, pv);
                            max_w = @max(max_w, ph);
                            max_h = @max(max_h, pv);
                        }
                    }
                }
            },
            '#' => {
                i += 1;
                const pc: u8 = @truncate(parseUint(body, &i));
                if (i < body.len and body[i] == ';') {
                    i += 1;
                    const cspace = parseUint(body, &i);
                    if (i < body.len and body[i] == ';') i += 1;
                    const p1 = parseUint(body, &i);
                    if (i < body.len and body[i] == ';') i += 1;
                    const p2 = parseUint(body, &i);
                    if (i < body.len and body[i] == ';') i += 1;
                    const p3 = parseUint(body, &i);
                    if (cspace == 2) {
                        pal[pc] = .{
                            @intCast((@as(u32, @min(100, p1)) * 255 + 50) / 100),
                            @intCast((@as(u32, @min(100, p2)) * 255 + 50) / 100),
                            @intCast((@as(u32, @min(100, p3)) * 255 + 50) / 100),
                            255,
                        };
                    } else if (cspace == 1) {
                        const rgb = hlsToRgb(@floatFromInt(@as(u32, @min(360, p1))), @floatFromInt(@as(u32, @min(100, p2))), @floatFromInt(@as(u32, @min(100, p3))));
                        pal[pc] = .{ rgb[0], rgb[1], rgb[2], 255 };
                    }
                }
                color_idx = pc;
            },
            '!', 0x3f...0x7e => {
                var repeat: u32 = 1;
                if (b == '!') {
                    i += 1;
                    repeat = @max(1, parseUint(body, &i));
                    if (i >= body.len) break;
                }
                const ch_b = body[i];
                i += 1;
                if (ch_b < 0x3f or ch_b > 0x7e) continue;
                const bits: u6 = @intCast(ch_b - 0x3f);
                const end_x = @min(max_dim, cur_x +| repeat);
                if (bits != 0 and end_x > cur_x and cur_y < max_dim) {
                    try ensureSize(gpa, &canvas, &cw, &ch, end_x, cur_y +| 6);
                    const col = pal[color_idx];
                    for (0..6) |bit| {
                        if ((bits >> @intCast(bit)) & 1 == 0) continue;
                        const py = cur_y + @as(u32, @intCast(bit));
                        if (py >= ch) break;
                        const row_off = @as(usize, py) * cw * 4;
                        var px = cur_x;
                        while (px < end_x and px < cw) : (px += 1) {
                            canvas.items[row_off + px * 4 ..][0..4].* = col;
                        }
                        max_h = @max(max_h, py + 1);
                    }
                    max_w = @max(max_w, end_x);
                }
                cur_x = end_x;
            },
            else => i += 1,
        }
    }

    if (max_w == 0 or max_h == 0) return error.InvalidSixel;
    const out = try gpa.alloc(u8, @as(usize, max_w) * max_h * 4);
    for (0..max_h) |y| {
        const src = canvas.items[y * cw * 4 ..][0 .. @as(usize, max_w) * 4];
        @memcpy(out[y * max_w * 4 ..][0 .. @as(usize, max_w) * 4], src);
    }
    return .{ .width = max_w, .height = max_h, .rgba = out };
}

test "kitty graphics: query, RGBA, RGB, zlib, chunked, PNG, and delete" {
    const gpa = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);

    // 1. Query action (a=q)
    _ = store.handleKitty(gpa, "Ga=q,i=7,f=32,s=1,v=1;/////w==", 0, 0, &reply);
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", reply.items);
    try std.testing.expectEqual(@as(usize, 0), store.images.count());

    // 2. Direct RGBA 1x1 white pixel (a=T)
    reply.clearRetainingCapacity();
    const adv = store.handleKitty(gpa, "Ga=T,i=1,f=32,s=1,v=1,c=2,r=3;/////w==", 5, 4, &reply);
    try std.testing.expectEqual(@as(usize, 3), adv);
    try std.testing.expectEqualStrings("\x1b_Gi=1;OK\x1b\\", reply.items);
    try std.testing.expectEqual(@as(usize, 1), store.placements.items.len);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, store.images.get(1).?.rgba);

    // 3. Chunked RGB 1x1 red pixel (m=1 then m=0)
    reply.clearRetainingCapacity();
    _ = store.handleKitty(gpa, "Ga=t,i=2,f=24,s=1,v=1,m=1;/w", 0, 0, &reply);
    try std.testing.expect(store.chunk_active);
    _ = store.handleKitty(gpa, "Gm=0;AA", 0, 0, &reply);
    try std.testing.expect(!store.chunk_active);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, store.images.get(2).?.rgba);

    // 4. PNG 1x1 red pixel (standard minimal valid PNG)
    const png_1x1 = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d,
        0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
        0x44, 0xae, 0x42, 0x60, 0x82,
    };
    const dec = try decodePng(gpa, &png_1x1);
    defer gpa.free(dec.rgba);
    try std.testing.expectEqual(@as(u32, 1), dec.width);
    try std.testing.expectEqual(@as(u32, 1), dec.height);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, dec.rgba);

    // 5. Delete image + placement (a=d, d=I)
    _ = store.handleKitty(gpa, "Ga=d,d=I,i=1", 0, 0, &reply);
    try std.testing.expect(store.images.get(1) == null);
    try std.testing.expectEqual(@as(usize, 0), store.placements.items.len);
}

test "sixel decoder: color registers, RLE, CR/LF" {
    const gpa = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(gpa);

    // Red 4x6 band, then CR + green pixel at x=0, then LF + blue 2x6 band
    const adv = store.handleSixel(gpa, "0;0;0q#0;2;100;0;0#0!4~#1;2;0;100;0$#1~-#2;2;0;0;100#2!2~", 2, 1);
    try std.testing.expect(adv >= 1);
    try std.testing.expectEqual(@as(usize, 1), store.placements.items.len);
    const id = store.placements.items[0].image_id;
    const img = store.images.get(id).?;
    try std.testing.expectEqual(@as(u32, 4), img.width);
    try std.testing.expectEqual(@as(u32, 12), img.height);
    // (0, 0) overwritten by green
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, img.rgba[0..4]);
    // (1, 0) is red
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.rgba[4..8]);
    // (0, 6) is blue
    const y6 = 6 * 4 * 4;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, img.rgba[y6 .. y6 + 4]);
}

test "fuzz decodePng on malformed, mutated, and random inputs" {
    const gpa = std.testing.allocator;
    const seed_png = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d,
        0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
        0x44, 0xae, 0x42, 0x60, 0x82,
    };
    const bad_cases = [_][]const u8{
        "",
        "\x89PNG\r\n\x1a\n",
        "\x89PNG\r\n\x1a\n\xff\xff\xff\xffIHDR\x00\x00\x00\x00",
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x00\x00\x00\x00",
        "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x40\x00\x00\x00\x40\x00\x08\x06\x00\x00\x00\x00\x00\x00\x00",
    };
    for (bad_cases) |bc| {
        if (decodePng(gpa, bc)) |img| gpa.free(img.rgba) else |_| {}
    }

    var prng = std.Random.DefaultPrng.init(0x5eed_c0de_1234);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..500) |i| {
        const len: usize = if (i < seed_png.len * 2) seed_png.len else rng.intRangeAtMost(usize, 0, buf.len);
        if (i < seed_png.len * 2) {
            @memcpy(buf[0..seed_png.len], &seed_png);
            const flips = rng.intRangeAtMost(usize, 1, 5);
            for (0..flips) |_| {
                const pos = rng.uintLessThan(usize, seed_png.len);
                buf[pos] ^= @intCast(rng.intRangeAtMost(u8, 1, 255));
            }
        } else {
            rng.bytes(buf[0..len]);
            if (len >= 8 and i % 3 == 0) @memcpy(buf[0..8], "\x89PNG\r\n\x1a\n");
        }
        if (decodePng(gpa, buf[0..len])) |img| {
            try std.testing.expectEqual(@as(usize, img.width) * img.height * 4, img.rgba.len);
            gpa.free(img.rgba);
        } else |_| {}
    }
}

test "auto-assigned Sixel id does not evict an explicit Kitty i=1 image" {
    const gpa = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    _ = store.handleKitty(gpa, "Ga=T,i=1,f=32,s=1,v=1,q=2;/////w==", 0, 0, &reply);
    _ = store.handleSixel(gpa, "0;0;0q#0;2;100;0;0#0!4~", 0, 10);
    try std.testing.expectEqual(@as(usize, 2), store.images.count());
    try std.testing.expectEqual(@as(usize, 2), store.placements.items.len);
    try std.testing.expect(store.images.contains(1));
    var kitty_placed = false;
    for (store.placements.items) |p| {
        if (p.image_id == 1) kitty_placed = true;
    }
    try std.testing.expect(kitty_placed);
}

test "fuzz decodeSixel and Store.handleSixel on malformed and extreme RLE inputs" {
    const gpa = std.testing.allocator;
    const extremes = [_][]const u8{
        "",
        "q",
        "0;0;0q!999999999~",
        "0;0;0q\"1;1;99999;99999#0;2;999999999;999999999;999999999~",
        "0;0;0q#99999999;1;99999999;99999999;99999999!5~",
        "0;0;0q\"1;1;1;1#0;2;100;0;0\x00\xff!0\x7f",
        "0;0;0q#0;2;50;50;50!",
    };
    var store: Store = .{};
    defer store.deinit(gpa);
    for (extremes) |ex| {
        if (decodeSixel(gpa, ex)) |img| gpa.free(img.rgba) else |_| {}
        _ = store.handleSixel(gpa, ex, 0, 0);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }

    var prng = std.Random.DefaultPrng.init(0x51a1_f022);
    const rng = prng.random();
    const alphabet = "0123456789;#\"$!-?@~qABC\x00\xff";
    var buf: [192]u8 = undefined;
    for (0..500) |i| {
        const len = rng.intRangeAtMost(usize, 0, buf.len);
        if (len >= 2) {
            buf[0] = '0';
            buf[1] = 'q';
            for (2..len) |j| buf[j] = alphabet[rng.uintLessThan(usize, alphabet.len)];
        } else {
            rng.bytes(buf[0..len]);
        }
        if (decodeSixel(gpa, buf[0..len])) |img| {
            try std.testing.expectEqual(@as(usize, img.width) * img.height * 4, img.rgba.len);
            gpa.free(img.rgba);
        } else |_| {}
        if (i % 5 == 0) _ = store.handleSixel(gpa, buf[0..len], 0, 0);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }
}

test "fuzz Store.handleKitty on malformed params, chunking, zlib, and random payloads" {
    const gpa = std.testing.allocator;
    var store: Store = .{};
    defer store.deinit(gpa);
    store.max_bytes = 4 << 20;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);

    const cases = [_][]const u8{
        "",
        "G",
        "Ga=T,f=32,s=999999,v=999999;AAAA",
        "Ga=T,f=24,s=1,v=1,o=z;not-valid-base64!!!",
        "Ga=T,f=100,o=z;eJw=",
        "Ga=t,f=32,s=1,v=1,m=1;////",
        "Gm=1;////",
        "Gm=0;w==",
        "Ga=d,d=a",
        "Ga=d,d=i,i=999999",
        "Ga=d,d=c",
        "Ga=d,d=p,p=1",
        "Ga=p,i=1,x=999,y=999,w=999,h=999,c=50,r=50",
        "Ga=q,i=1,f=32,s=1,v=1;!!!",
    };
    for (cases) |cs| {
        reply.clearRetainingCapacity();
        _ = store.handleKitty(gpa, cs, 0, 0, &reply);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }

    var prng = std.Random.DefaultPrng.init(0x4177_beef);
    const rng = prng.random();
    const actions = [_]u8{ 'T', 't', 'p', 'd', 'q', 'x' };
    const fmts = [_]u32{ 24, 32, 100, 99 };
    var pbuf: [256]u8 = undefined;
    for (0..500) |_| {
        const a = actions[rng.uintLessThan(usize, actions.len)];
        const f = fmts[rng.uintLessThan(usize, fmts.len)];
        const s = rng.intRangeAtMost(u32, 0, 16);
        const v = rng.intRangeAtMost(u32, 0, 16);
        const id = rng.intRangeAtMost(u32, 0, 8);
        const m: u8 = if (rng.boolean()) '1' else '0';
        const oz: []const u8 = if (rng.boolean()) ",o=z" else "";
        const head = std.fmt.bufPrint(&pbuf, "Ga={c},i={d},f={d},s={d},v={d},m={c}{s};", .{ a, id, f, s, v, m, oz }) catch continue;
        const tail_len = rng.intRangeAtMost(usize, 0, pbuf.len - head.len);
        rng.bytes(pbuf[head.len .. head.len + tail_len]);
        reply.clearRetainingCapacity();
        _ = store.handleKitty(gpa, pbuf[0 .. head.len + tail_len], 0, 0, &reply);
        try std.testing.expect(store.total_bytes <= store.max_bytes);
    }
}
