//! Throughput of the parser and grid without rendering.
const std = @import("std");
const builtin = @import("builtin");
const Terminal = @import("core/terminal.zig").Terminal;
const Parser = @import("core/parser.zig").Parser;

const Timer = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;

    freq: i64,

    fn init() @This() {
        var f: i64 = 1;
        _ = QueryPerformanceFrequency(&f);
        return .{ .freq = f };
    }
    fn now(_: @This()) i64 {
        var v: i64 = 0;
        _ = QueryPerformanceCounter(&v);
        return v;
    }
    fn seconds(self: @This(), start: i64, end: i64) f64 {
        return @as(f64, @floatFromInt(end - start)) / @as(f64, @floatFromInt(self.freq));
    }
} else struct {
    fn init() @This() {
        return .{};
    }
    fn now(_: @This()) u64 {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
    fn seconds(_: @This(), start: u64, end: u64) f64 {
        return @as(f64, @floatFromInt(end - start)) / std.time.ns_per_s;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const timer = Timer.init();

    const cases = [_]struct { name: []const u8, unit: []const u8 }{
        .{ .name = "ascii lines", .unit = "The quick brown fox jumps over the lazy dog, then runs back again 0123456789\r\n" },
        .{ .name = "short lines", .unit = "y\r\n" },
        .{ .name = "sgr colours", .unit = "\x1b[38;2;10;200;30mab\x1b[48;5;17mcd\x1b[1;4mef\x1b[0m " },
        .{ .name = "cyrillic", .unit = "Швидкий термінал мовою Zig без зайвих копіювань\r\n" },
        .{ .name = "cjk", .unit = "高速な端末エミュレータ\r\n" },
        .{ .name = "cursor moves", .unit = "\x1b[12;40Hx\x1b[3;7Hyz\x1b[K" },
        .{ .name = "scroll region", .unit = "\x1b[2;30r\x1b[30;1Hline\n\x1b[r" },
    };
    // Best of several short passes: quick, and less noisy than one long run.
    const passes = 3;
    const total = (64 << 20) / passes;
    const chunk = 64 << 10;
    for (cases) |c| {
        var t = try Terminal.init(gpa, 120, 32, 50_000);
        defer t.deinit();
        var p: Parser = .{ .gpa = gpa };
        defer p.deinit();
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        while (data.items.len < 1 << 20) try data.appendSlice(gpa, c.unit);

        var best: f64 = 0;
        for (0..passes) |_| {
            const start = timer.now();
            var done: usize = 0;
            while (done < total) {
                var i: usize = 0;
                while (i < data.items.len) : (i += chunk) p.feed(&t, data.items[i..@min(i + chunk, data.items.len)]);
                done += data.items.len;
            }
            const secs = timer.seconds(start, timer.now());
            best = @max(best, @as(f64, @floatFromInt(done)) / (1 << 20) / secs);
        }
        std.debug.print("{s:<14} {d:>8.0} MiB/s\n", .{ c.name, best });
    }
}
