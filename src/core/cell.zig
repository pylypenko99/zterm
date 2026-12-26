//! 16-byte terminal cell. Rare attributes live in an interned side table.
const std = @import("std");

pub const Color = packed struct(u32) {
    /// r for rgb, palette index for indexed.
    a: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    kind: Kind = .default,

    pub const Kind = enum(u8) { default, indexed, rgb, _ };

    pub fn indexed(i: u8) Color {
        return .{ .a = i, .kind = .indexed };
    }
    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .a = r, .g = g, .b = b, .kind = .rgb };
    }
    pub fn eql(x: Color, y: Color) bool {
        return @as(u32, @bitCast(x)) == @as(u32, @bitCast(y));
    }
};

pub const Underline = enum(u3) { none, single, double, curly, dotted, dashed, _ };

pub const Flags = packed struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strike: bool = false,
    overline: bool = false,
    underline: Underline = .none,
    /// First half of a double-width character.
    wide: bool = false,
    /// Second half of a double-width character.
    tail: bool = false,
    /// Filler left at the line end when a wide character wrapped.
    filler: bool = false,
    _pad: u2 = 0,
};

pub const Cell = extern struct {
    /// 0 means empty.
    cp: u32 = 0,
    fg: Color = .{},
    bg: Color = .{},
    flags: Flags = .{},
    /// Index into `Extras`; 0 means none.
    extra: u16 = 0,

    /// True for the default cell, which is all zero bits.
    pub fn isDefault(c: Cell) bool {
        return @as(*align(@alignOf(Cell)) const u128, @ptrCast(&c)).* == 0;
    }

    pub fn isEmpty(c: Cell) bool {
        return (c.cp == 0 or c.cp == ' ') and c.bg.kind == .default and c.extra == 0 and
            !c.flags.inverse and !c.flags.tail and !c.flags.strike and
            !c.flags.overline and c.flags.underline == .none;
    }
};

comptime {
    std.debug.assert(@sizeOf(Cell) == 16);
}

pub const Extra = struct {
    combining: [4]u32 = @splat(0),
    underline_color: Color = .{},
    /// Hyperlink id, 0 means none.
    link: u32 = 0,
};

/// Interned extras: identical values share an id, so cells can be copied freely.
pub const Extras = struct {
    list: std.ArrayList(Extra) = .empty,
    map: std.AutoHashMapUnmanaged(Extra, u16) = .empty,

    pub const max = std.math.maxInt(u16);

    pub fn deinit(self: *Extras, gpa: std.mem.Allocator) void {
        self.list.deinit(gpa);
        self.map.deinit(gpa);
    }

    pub fn get(self: *const Extras, id: u16) Extra {
        return if (id == 0) .{} else self.list.items[id - 1];
    }

    /// Returns 0 (attribute dropped) when the table is full or out of memory.
    pub fn intern(self: *Extras, gpa: std.mem.Allocator, e: Extra) u16 {
        if (std.meta.eql(e, Extra{})) return 0;
        if (self.map.get(e)) |id| return id;
        if (self.list.items.len >= max) return 0;
        self.list.append(gpa, e) catch return 0;
        const id: u16 = @intCast(self.list.items.len);
        self.map.put(gpa, e, id) catch {
            _ = self.list.pop();
            return 0;
        };
        return id;
    }
};