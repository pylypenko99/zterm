//! Linux inotify watcher for configuration files, symlink targets, and imports.
//! Watches parent directories so atomic save-and-rename editor writes trigger reliably.
const std = @import("std");
const linux = std.os.linux;

const Target = struct {
    wd: i32,
    name: []u8,
};

const dir_mask: u32 = linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_TO |
    linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.MOVED_FROM |
    linux.IN.MODIFY |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF;

pub const ConfigWatch = struct {
    gpa: std.mem.Allocator,
    fd: linux.fd_t = -1,
    wds: std.ArrayList(i32) = .empty,
    targets: std.ArrayList(Target) = .empty,

    pub fn init(gpa: std.mem.Allocator) !ConfigWatch {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.InotifyInit;
        return .{ .gpa = gpa, .fd = @intCast(rc) };
    }

    pub fn deinit(cw: *ConfigWatch) void {
        cw.clear();
        cw.wds.deinit(cw.gpa);
        cw.targets.deinit(cw.gpa);
        if (cw.fd >= 0) {
            _ = linux.close(cw.fd);
            cw.fd = -1;
        }
    }

    pub fn clear(cw: *ConfigWatch) void {
        if (cw.fd >= 0) {
            for (cw.wds.items) |wd| {
                _ = linux.inotify_rm_watch(cw.fd, wd);
            }
        }
        cw.wds.clearRetainingCapacity();
        for (cw.targets.items) |t| cw.gpa.free(t.name);
        cw.targets.clearRetainingCapacity();
    }

    fn watchPath(cw: *ConfigWatch, path: []const u8) void {
        if (cw.fd < 0 or path.len == 0) return;
        const raw_dir = std.fs.path.dirname(path) orelse ".";
        const dir = if (raw_dir.len == 0) "." else raw_dir;
        const base = std.fs.path.basename(path);
        if (base.len == 0 or std.mem.eql(u8, base, "/") or std.mem.eql(u8, base, ".")) return;

        const dir_z = cw.gpa.dupeSentinel(u8, dir, 0) catch return;
        defer cw.gpa.free(dir_z);

        const rc = linux.inotify_add_watch(cw.fd, dir_z.ptr, dir_mask);
        if (linux.errno(rc) != .SUCCESS) return;
        const wd: i32 = @intCast(rc);

        var has_wd = false;
        for (cw.wds.items) |existing| {
            if (existing == wd) {
                has_wd = true;
                break;
            }
        }
        if (!has_wd) cw.wds.append(cw.gpa, wd) catch {};

        for (cw.targets.items) |t| {
            if (t.wd == wd and std.mem.eql(u8, t.name, base)) return;
        }
        const name_dup = cw.gpa.dupe(u8, base) catch return;
        cw.targets.append(cw.gpa, .{ .wd = wd, .name = name_dup }) catch cw.gpa.free(name_dup);
    }

    pub fn updatePaths(cw: *ConfigWatch, paths: []const []const u8) void {
        cw.clear();
        if (cw.fd < 0) return;
        for (paths) |p| {
            cw.watchPath(p);
            if (resolveSymlinkTarget(cw.gpa, p)) |resolved| {
                defer cw.gpa.free(resolved);
                if (!std.mem.eql(u8, resolved, p)) {
                    cw.watchPath(resolved);
                }
            }
        }
    }

    /// Drains all pending inotify events and returns true if any matched a watched config/import target.
    pub fn consumeRelevant(cw: *ConfigWatch) bool {
        if (cw.fd < 0) return false;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var relevant = false;
        while (true) {
            const rc = linux.read(cw.fd, &buf, buf.len);
            const err = linux.errno(rc);
            if (err == .AGAIN or err == .INTR) {
                if (err == .INTR) continue;
                break;
            }
            if (err != .SUCCESS or rc == 0) break;
            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
                offset += @sizeOf(linux.inotify_event) + ev.len;
                if ((ev.mask & linux.IN.Q_OVERFLOW) != 0) {
                    relevant = true;
                    continue;
                }
                if ((ev.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF)) != 0) {
                    relevant = true;
                    continue;
                }
                if (ev.getName()) |name| {
                    for (cw.targets.items) |t| {
                        if (t.wd == ev.wd and std.mem.eql(u8, t.name, name)) {
                            relevant = true;
                            break;
                        }
                    }
                }
            }
        }
        return relevant;
    }
};

fn resolveSymlinkTarget(gpa: std.mem.Allocator, start: []const u8) ?[]u8 {
    var cur = gpa.dupe(u8, start) catch return null;
    var hops: usize = 0;
    var followed = false;
    while (hops < 16) : (hops += 1) {
        const cur_z = gpa.dupeSentinel(u8, cur, 0) catch {
            gpa.free(cur);
            return null;
        };
        defer gpa.free(cur_z);
        var link_buf: [4096]u8 = undefined;
        const rc = linux.readlink(cur_z.ptr, &link_buf, link_buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) {
            if (!followed) {
                gpa.free(cur);
                return null;
            }
            return cur;
        }
        const target = link_buf[0..rc];
        const next = if (std.fs.path.isAbsolute(target))
            gpa.dupe(u8, target) catch {
                gpa.free(cur);
                return null;
            }
        else blk: {
            const raw_dir = std.fs.path.dirname(cur) orelse ".";
            const dir = if (raw_dir.len == 0) "." else raw_dir;
            break :blk std.mem.concat(gpa, u8, &.{ dir, "/", target }) catch {
                gpa.free(cur);
                return null;
            };
        };
        gpa.free(cur);
        cur = next;
        followed = true;
    }
    return cur;
}

test "ConfigWatch: direct write, repeated atomic replace, unrelated file, imports, symlink, and new missing import" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..base_len];

    const main_path = try std.fmt.allocPrint(gpa, "{s}/zterm.toml", .{base});
    defer gpa.free(main_path);
    const imp_path = try std.fmt.allocPrint(gpa, "{s}/theme.toml", .{base});
    defer gpa.free(imp_path);
    const missing_path = try std.fmt.allocPrint(gpa, "{s}/late.toml", .{base});
    defer gpa.free(missing_path);
    const real_path = try std.fmt.allocPrint(gpa, "{s}/real.toml", .{base});
    defer gpa.free(real_path);
    const sym_path = try std.fmt.allocPrint(gpa, "{s}/link.toml", .{base});
    defer gpa.free(sym_path);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.toml", .data = "a = 1\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme.toml", .data = "b = 1\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real.toml", .data = "c = 1\n" });

    // Create symlink link.toml -> real.toml
    const real_z = try gpa.dupeSentinel(u8, real_path, 0);
    defer gpa.free(real_z);
    const sym_z = try gpa.dupeSentinel(u8, sym_path, 0);
    defer gpa.free(sym_z);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(real_z.ptr, sym_z.ptr)));

    var cw = try ConfigWatch.init(gpa);
    defer cw.deinit();
    cw.updatePaths(&.{ main_path, imp_path, missing_path, sym_path });

    // 1. Direct file edit
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.toml", .data = "a = 2\n" });
    try std.testing.expect(cw.consumeRelevant());

    // 2. Unrelated file in same directory does not trigger
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "unrelated.txt", .data = "noise\n" });
    try std.testing.expect(!cw.consumeRelevant());

    // 3. Repeated atomic replace (write tmp + rename)
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.tmp", .data = "a = 3\n" });
    try tmp.dir.rename("zterm.tmp", tmp.dir, "zterm.toml", std.testing.io);
    try std.testing.expect(cw.consumeRelevant());
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zterm.tmp", .data = "a = 4\n" });
    try tmp.dir.rename("zterm.tmp", tmp.dir, "zterm.toml", std.testing.io);
    try std.testing.expect(cw.consumeRelevant());

    // 4. Imported file atomic replace
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme.tmp", .data = "b = 2\n" });
    try tmp.dir.rename("theme.tmp", tmp.dir, "theme.toml", std.testing.io);
    try std.testing.expect(cw.consumeRelevant());

    // 5. Symlink target edit
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real.toml", .data = "c = 2\n" });
    try std.testing.expect(cw.consumeRelevant());

    // 6. Initially missing import created later
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "late.toml", .data = "d = 1\n" });
    try std.testing.expect(cw.consumeRelevant());
}
