//! TOML reader covering what terminal configuration files use (everything except dates).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const SourceLoc = struct {
    file: []const u8 = "",
    line: usize = 0,
};

pub const Table = struct {
    map: std.StringArrayHashMapUnmanaged(Value) = .empty,
    locs: std.StringArrayHashMapUnmanaged(SourceLoc) = .empty,
    loc: SourceLoc = .{},

    pub const empty: Table = .{};

    pub fn keys(t: *const Table) [][]const u8 {
        return t.map.keys();
    }
    pub fn values(t: *const Table) []Value {
        return t.map.values();
    }
    pub fn get(t: *const Table, k: []const u8) ?Value {
        return t.map.get(k);
    }
    pub fn getLoc(t: *const Table, k: []const u8) SourceLoc {
        return t.locs.get(k) orelse t.loc;
    }
    pub fn putWithLoc(t: *Table, arena: Allocator, k: []const u8, val: Value, loc: SourceLoc) Allocator.Error!void {
        try t.map.put(arena, k, val);
        try t.locs.put(arena, k, loc);
    }
};

pub const Array = struct {
    items: std.ArrayList(Value) = .empty,
    locs: std.ArrayList(SourceLoc) = .empty,

    pub const empty: Array = .{};
};

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    array: Array,
    table: *Table,

    /// Follows a dotted path through tables.
    pub fn get(v: Value, path: []const u8) ?Value {
        var cur = v;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |k| {
            if (cur != .table) return null;
            cur = cur.table.get(k) orelse return null;
        }
        return cur;
    }
    /// Source location of the key at `path` (or empty if missing).
    pub fn locAt(v: Value, path: []const u8) SourceLoc {
        var cur = v;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |k| {
            if (cur != .table) return .{};
            const next = cur.table.get(k) orelse return .{};
            if (it.peek() == null) return cur.table.getLoc(k);
            cur = next;
        }
        return .{};
    }
    pub fn str(v: Value, path: []const u8) ?[]const u8 {
        const x = v.get(path) orelse return null;
        return if (x == .string) x.string else null;
    }
    pub fn boolAt(v: Value, path: []const u8) ?bool {
        const x = v.get(path) orelse return null;
        return if (x == .boolean) x.boolean else null;
    }
    pub fn num(v: Value, path: []const u8) ?f64 {
        const x = v.get(path) orelse return null;
        return switch (x) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }
    pub fn list(v: Value, path: []const u8) []const Value {
        const x = v.get(path) orelse return &.{};
        return if (x == .array) x.array.items.items else &.{};
    }
    pub fn listLocs(v: Value, path: []const u8) []const SourceLoc {
        const x = v.get(path) orelse return &.{};
        return if (x == .array) x.array.locs.items else &.{};
    }

    /// Copies `over` on top of `v`: tables merge, everything else is replaced.
    pub fn merge(v: Value, arena: Allocator, over: Value) Allocator.Error!void {
        for (over.table.keys(), over.table.values()) |k, x| {
            if (x == .table) if (v.table.get(k)) |old| if (old == .table) {
                try old.merge(arena, x);
                continue;
            };
            try v.table.putWithLoc(arena, k, x, over.table.getLoc(k));
        }
    }
};

pub const Error = error{ Syntax, DuplicateKey, OutOfMemory };

pub const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    file: []const u8 = "",

    /// 1-based line of the current position, for error messages.
    pub fn line(p: *const Parser) usize {
        return 1 + std.mem.countScalar(u8, p.s[0..@min(p.i, p.s.len)], '\n');
    }

    fn peek(p: *Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }
    fn eat(p: *Parser, b: u8) bool {
        if (p.i >= p.s.len or p.s[p.i] != b) return false;
        p.i += 1;
        return true;
    }
    fn expect(p: *Parser, b: u8) Error!void {
        if (!p.eat(b)) return error.Syntax;
    }
    fn blanks(p: *Parser) void {
        while (p.peek() == ' ' or p.peek() == '\t') p.i += 1;
    }
    fn comment(p: *Parser) void {
        while (p.i < p.s.len and p.s[p.i] != '\n') p.i += 1;
    }
    /// Skips whitespace, newlines and comments.
    fn space(p: *Parser) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t', '\r', '\n' => p.i += 1,
            '#' => p.comment(),
            else => return,
        };
    }
    fn endOfLine(p: *Parser) Error!void {
        p.blanks();
        if (p.peek() == '#') p.comment();
        _ = p.eat('\r');
        if (p.i < p.s.len and !p.eat('\n')) return error.Syntax;
    }

    fn newTable(p: *Parser, loc: SourceLoc) Error!*Table {
        const t = try p.arena.create(Table);
        t.* = .{ .loc = loc };
        return t;
    }

    pub fn parse(p: *Parser) Error!Value {
        if (std.mem.startsWith(u8, p.s, "\xef\xbb\xbf")) p.i = 3;
        const root = try p.newTable(.{ .file = p.file, .line = 1 });
        var cur = root;
        while (true) {
            p.space();
            if (p.i >= p.s.len) return .{ .table = root };
            if (p.eat('[')) {
                const header_loc: SourceLoc = .{ .file = p.file, .line = p.line() };
                const many = p.eat('[');
                cur = root;
                while (true) {
                    p.blanks();
                    const k = try p.key();
                    p.blanks();
                    const last = !p.eat('.');
                    cur = if (last and many) try p.append(cur, k, header_loc) else try p.descend(cur, k, header_loc);
                    if (last) break;
                }
                try p.expect(']');
                if (many) try p.expect(']');
            } else try p.pair(cur);
            try p.endOfLine();
        }
    }

    fn descend(p: *Parser, t: *Table, k: []const u8, loc: SourceLoc) Error!*Table {
        const e = try t.map.getOrPut(p.arena, k);
        if (!e.found_existing) {
            e.value_ptr.* = .{ .table = try p.newTable(loc) };
            try t.locs.put(p.arena, k, loc);
        }
        switch (e.value_ptr.*) {
            .table => |x| return x,
            .array => |a| {
                const last = a.items.getLastOrNull() orelse return error.Syntax;
                return if (last == .table) last.table else error.Syntax;
            },
            else => return error.DuplicateKey,
        }
    }

    fn append(p: *Parser, t: *Table, k: []const u8, loc: SourceLoc) Error!*Table {
        const e = try t.map.getOrPut(p.arena, k);
        if (!e.found_existing) {
            e.value_ptr.* = .{ .array = .empty };
            try t.locs.put(p.arena, k, loc);
        }
        if (e.value_ptr.* != .array) return error.DuplicateKey;
        const new = try p.newTable(loc);
        try e.value_ptr.array.items.append(p.arena, .{ .table = new });
        try e.value_ptr.array.locs.append(p.arena, loc);
        return new;
    }

    fn pair(p: *Parser, into: *Table) Error!void {
        var t = into;
        while (true) {
            const key_pos = p.i;
            const key_loc: SourceLoc = .{ .file = p.file, .line = p.line() };
            const k = try p.key();
            p.blanks();
            if (p.eat('.')) {
                p.blanks();
                t = try p.descend(t, k, key_loc);
                continue;
            }
            try p.expect('=');
            p.blanks();
            const v = try p.value();
            const e = try t.map.getOrPut(p.arena, k);
            if (e.found_existing) {
                p.i = key_pos;
                return error.DuplicateKey;
            }
            e.value_ptr.* = v;
            try t.locs.put(p.arena, k, key_loc);
            return;
        }
    }

    fn key(p: *Parser) Error![]const u8 {
        if (p.peek() == '"' or p.peek() == '\'') return p.string();
        const start = p.i;
        while (std.ascii.isAlphanumeric(p.peek()) or p.peek() == '_' or p.peek() == '-') p.i += 1;
        return if (p.i == start) error.Syntax else p.s[start..p.i];
    }

    fn value(p: *Parser) Error!Value {
        switch (p.peek()) {
            '"', '\'' => return .{ .string = try p.string() },
            '[' => {
                p.i += 1;
                var a: Array = .empty;
                while (true) {
                    p.space();
                    if (p.eat(']')) return .{ .array = a };
                    const elem_loc: SourceLoc = .{ .file = p.file, .line = p.line() };
                    try a.items.append(p.arena, try p.value());
                    try a.locs.append(p.arena, elem_loc);
                    p.space();
                    if (p.eat(',')) continue;
                    try p.expect(']');
                    return .{ .array = a };
                }
            },
            '{' => {
                const tbl_loc: SourceLoc = .{ .file = p.file, .line = p.line() };
                p.i += 1;
                const t = try p.newTable(tbl_loc);
                while (true) {
                    p.space();
                    if (p.eat('}')) return .{ .table = t };
                    try p.pair(t);
                    p.space();
                    if (p.eat(',')) continue;
                    try p.expect('}');
                    return .{ .table = t };
                }
            },
            else => {},
        }
        const start = p.i;
        while (std.ascii.isAlphanumeric(p.peek()) or std.mem.findScalar(u8, "+-._", p.peek()) != null) p.i += 1;
        const w = p.s[start..p.i];
        if (std.mem.eql(u8, w, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, w, "false")) return .{ .boolean = false };
        if (std.fmt.parseInt(i64, w, 0)) |v| return .{ .int = v } else |_| {}
        if (std.fmt.parseFloat(f64, w)) |v| return .{ .float = v } else |_| {}
        return error.Syntax;
    }

    fn string(p: *Parser) Error![]const u8 {
        const q = p.s[p.i];
        const triple = p.s.len - p.i >= 3 and p.s[p.i + 1] == q and p.s[p.i + 2] == q;
        p.i += if (triple) 3 else 1;
        if (triple) {
            _ = p.eat('\r');
            _ = p.eat('\n');
        }
        var out: std.ArrayList(u8) = .empty;
        while (p.i < p.s.len) {
            const b = p.s[p.i];
            if (b == q) {
                if (!triple) {
                    p.i += 1;
                    return out.items;
                }
                if (std.mem.startsWith(u8, p.s[p.i..], &.{ q, q, q })) {
                    p.i += 3;
                    // Up to two quotes may directly precede the closing delimiter.
                    while (p.eat(q)) try out.append(p.arena, q);
                    return out.items;
                }
            }
            if (b == '\n' and !triple) return error.Syntax;
            p.i += 1;
            if (b != '\\' or q == '\'') {
                try out.append(p.arena, b);
                continue;
            }
            const e = p.peek();
            p.i += 1;
            switch (e) {
                'b' => try out.append(p.arena, 0x08),
                't' => try out.append(p.arena, '\t'),
                'n' => try out.append(p.arena, '\n'),
                'f' => try out.append(p.arena, 0x0c),
                'r' => try out.append(p.arena, '\r'),
                'e' => try out.append(p.arena, 0x1b),
                '"', '\\' => try out.append(p.arena, e),
                'x', 'u', 'U' => {
                    const n: usize = if (e == 'x') 2 else if (e == 'u') 4 else 8;
                    if (p.i + n > p.s.len) return error.Syntax;
                    const cp = std.fmt.parseInt(u21, p.s[p.i..][0..n], 16) catch return error.Syntax;
                    p.i += n;
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch return error.Syntax;
                    try out.appendSlice(p.arena, buf[0..len]);
                },
                ' ', '\t', '\r', '\n' => if (triple) {
                    while (std.ascii.isWhitespace(p.peek())) p.i += 1;
                } else return error.Syntax,
                else => return error.Syntax,
            }
        }
        return error.Syntax;
    }
};

test "tables, arrays of tables, inline tables and strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var p: Parser = .{ .arena = arena.allocator(), .s =
        \\# comment
        \\[general]
        \\working_directory = 'C:\Users\me' # path
        \\[window]
        \\dimensions = { columns = 120, lines = 32 }
        \\padding.x = 8
        \\[font]
        \\size = 12.5
        \\[[keyboard.bindings]]
        \\key = "N"
        \\chars = "\u001b[1m\x7f"
        \\[[keyboard.bindings]]
        \\key = "F11"
        \\[colors]
        \\list = [ 1, 0x10,
        \\  3, ]
    };
    const v = try p.parse();
    try std.testing.expectEqualStrings("C:\\Users\\me", v.str("general.working_directory").?);
    try std.testing.expectEqual(120, v.num("window.dimensions.columns").?);
    try std.testing.expectEqual(8, v.num("window.padding.x").?);
    try std.testing.expectEqual(12.5, v.num("font.size").?);
    const b = v.list("keyboard.bindings");
    try std.testing.expectEqual(2, b.len);
    try std.testing.expectEqualStrings("\x1b[1m\x7f", b[0].str("chars").?);
    try std.testing.expectEqual(16, v.list("colors.list")[1].int);
}

test "errors carry a line number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "a = 1\nb = \n", "a = 1\na = 2\n", "a = 1\n[x\n", "a = 1\nb = \"x\n" }) |s| {
        var p: Parser = .{ .arena = arena.allocator(), .s = s };
        if (p.parse()) |_| return error.TestUnexpectedResult else |_| {}
        try std.testing.expect(p.line() >= 2);
    }
}

test "source locations survive tables, inline tables, arrays, and merge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var p1: Parser = .{ .arena = a, .file = "base.toml", .s =
        \\[colors]
        \\theme = "dark"
        \\[window]
        \\dimensions = { columns = 80, lines = 24 }
        \\[[items]]
        \\name = "first"
        \\list = [
        \\  "one",
        \\  "two",
        \\]
    };
    const base = try p1.parse();

    var p2: Parser = .{ .arena = a, .file = "main.toml", .s =
        \\[colors]
        \\theme = "light"
        \\[font]
        \\size = 12
    };
    const over = try p2.parse();
    try base.merge(a, over);

    try std.testing.expectEqualStrings("main.toml", base.locAt("colors.theme").file);
    try std.testing.expectEqual(@as(usize, 2), base.locAt("colors.theme").line);
    try std.testing.expectEqualStrings("main.toml", base.locAt("font.size").file);
    try std.testing.expectEqual(@as(usize, 4), base.locAt("font.size").line);
    try std.testing.expectEqualStrings("base.toml", base.locAt("window.dimensions.columns").file);
    try std.testing.expectEqual(@as(usize, 4), base.locAt("window.dimensions.columns").line);
    const item_locs = base.listLocs("items");
    try std.testing.expectEqual(@as(usize, 1), item_locs.len);
    try std.testing.expectEqualStrings("base.toml", item_locs[0].file);
    try std.testing.expectEqual(@as(usize, 5), item_locs[0].line);
    const list_locs = base.list("items")[0].listLocs("list");
    try std.testing.expectEqual(@as(usize, 2), list_locs.len);
    try std.testing.expectEqual(@as(usize, 8), list_locs[0].line);
    try std.testing.expectEqual(@as(usize, 9), list_locs[1].line);

    // Duplicate key reports the duplicate's line, not the trailing line.
    var pd: Parser = .{ .arena = a, .file = "dup.toml", .s = "a = 1\na = 2\n" };
    try std.testing.expectError(error.DuplicateKey, pd.parse());
    try std.testing.expectEqual(@as(usize, 2), pd.line());
}