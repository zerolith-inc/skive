const std = @import("std");
const Io = std.Io;
const skive = @import("skive");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buf: [1024]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;

    if (args.len < 2) {
        try stdout.print("skive 0.0.0\n", .{});
        try stdout.flush();
        return;
    }

    const file = try Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);

    var header_buf: [1024]u8 = undefined;
    const n = try file.readPositionalAll(io, &header_buf, 0);
    const ver = try skive.parseHeader(header_buf[0..n]);
    try stdout.print("PDF {d}.{d}\n", .{ ver.major, ver.minor });
    try stdout.flush();
}
