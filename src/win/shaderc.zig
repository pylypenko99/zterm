//! Build tool: compiles shader.hlsl to bytecode, so that zterm does not do it at every start.
const std = @import("std");
const c = @import("c");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    try compile(init.io, "vs", "vs_4_0", args[1]);
    try compile(init.io, "ps", "ps_4_0", args[2]);
}

fn compile(io: std.Io, entry: [*:0]const u8, model: [*:0]const u8, path: []const u8) !void {
    const src = @embedFile("shader.hlsl");
    const optimization_level3 = 1 << 15;
    var blob: [*c]c.ID3DBlob = null;
    var errors: [*c]c.ID3DBlob = null;
    const hr = c.D3DCompile(src.ptr, src.len, "shader.hlsl", null, null, entry, model, optimization_level3, 0, &blob, &errors);
    if (errors != null) {
        const text: [*:0]const u8 = @ptrCast(errors.*.lpVtbl.*.GetBufferPointer.?(errors).?);
        std.debug.print("{s}\n", .{text});
    }
    if (hr < 0) return error.ShaderCompilation;
    const data: [*]const u8 = @ptrCast(blob.*.lpVtbl.*.GetBufferPointer.?(blob).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data[0..blob.*.lpVtbl.*.GetBufferSize.?(blob)] });
}