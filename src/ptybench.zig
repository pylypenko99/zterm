//! Linux only: how fast a program's output passes through the PTY, alone and with the terminal core.
//! Usage: zterm-ptybench drain|core <command> [args...]
const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const Pty = @import("linux/pty.zig").Pty;

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const parse = std.mem.eql(u8, args[1], "core");
    var argv: std.ArrayList([]const u8) = .empty;
    for (args[2..]) |a| try argv.append(init.arena.allocator(), a);

    var term = try core.terminal.Terminal.init(gpa, 120, 32, 50_000);
    var parser: core.parser.Parser = .{ .gpa = gpa };
    var pty = try Pty.spawn(gpa, init.environ_map, argv.items, null, 120, 32);
    const buf = try gpa.alloc(u8, 1 << 20);
    var total: usize = 0;
    var reads: usize = 0;
    var start: u64 = 0;
    while (pty.read(buf)) |data| {
        // Time from the first output, so that program startup does not count.
        if (start == 0) start = now();
        if (parse) parser.feed(&term, data);
        total += data.len;
        reads += 1;
    }
    if (total == 0) {
        std.debug.print("{s}: the command printed nothing\n", .{args[1]});
        _ = pty.close();
        return;
    }
    const secs = @as(f64, @floatFromInt(now() - start)) / std.time.ns_per_s;
    const mib = @as(f64, @floatFromInt(total)) / (1 << 20);
    std.debug.print("{s:<6} {d:>7.1} MiB in {d:>6.1} ms = {d:>7.1} MiB/s, {d} bytes per read\n", .{ args[1], mib, secs * 1000, mib / secs, total / @max(reads, 1) });
    _ = pty.close();
}
