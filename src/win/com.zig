//! Small COM helpers for DirectWrite. IIDs are spelled out so that no GUID library is needed.
const c = @import("c");

pub const Error = error{Com};

pub fn check(hr: c.HRESULT) Error!void {
    if (hr < 0) {
        @import("std").log.err("HRESULT 0x{x:0>8}", .{@as(u32, @bitCast(hr))});
        return error.Com;
    }
}

pub fn release(p: anytype) void {
    if (p != null) _ = p.*.lpVtbl.*.Release.?(p);
}

fn guid(a: u32, b: u16, d: u16, e: [8]u8) c.GUID {
    return .{ .Data1 = a, .Data2 = b, .Data3 = d, .Data4 = e };
}

pub const IID_IDWriteFactory2 = guid(0x0439fc60, 0xca44, 0x4994, .{ 0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec });
