const std = @import("std");
const Io = std.Io;
const skive = @import("skive");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        try printUsage(stdout);
        return;
    }
    if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V")) {
        try stdout.print("skive 0.1.0\n", .{});
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "info")) {
        if (args.len < 3) {
            try stdout.print("error: missing <pdf> path\n", .{});
            return;
        }
        try runInfo(gpa, io, stdout, args[2]);
    } else if (std.mem.eql(u8, cmd, "extract") or std.mem.eql(u8, cmd, "markdown") or std.mem.eql(u8, cmd, "json")) {
        var threads: u32 = 1;
        var path: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--threads") and i + 1 < args.len) {
                i += 1;
                threads = try std.fmt.parseInt(u32, args[i], 10);
            } else if (path == null) {
                path = args[i];
            }
        }
        const pdf_path = path orelse {
            try stdout.print("error: missing <pdf> path\n", .{});
            return;
        };
        if (std.mem.eql(u8, cmd, "extract")) {
            try runExtract(gpa, io, stdout, pdf_path, threads);
        } else if (std.mem.eql(u8, cmd, "markdown")) {
            try runMarkdown(gpa, io, stdout, pdf_path, threads);
        } else {
            try runJson(gpa, io, stdout, pdf_path, threads);
        }
    } else {
        // Backwards-compatible shorthand: `skive <pdf>` runs `info`.
        try runInfo(gpa, io, stdout, cmd);
    }
}

fn printUsage(stdout: *Io.Writer) !void {
    try stdout.print(
        \\skive 0.1.0 - pure Zig PDF engine
        \\
        \\Usage:
        \\  skive info <pdf>
        \\  skive extract [--threads N] <pdf>
        \\  skive markdown [--threads N] <pdf>
        \\  skive json [--threads N] <pdf>
        \\  skive --version
        \\
    , .{});
}

fn runInfo(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024 * 1024));
    defer gpa.free(bytes);

    var opened = try skive.extract.OpenedDocument.open(gpa, skive.ByteSource.fromMemory(bytes), .{});
    defer opened.close();

    const doc = &opened.doc;
    try stdout.print("PDF {d}.{d}\n", .{ doc.version.major, doc.version.minor });
    try stdout.print("Pages: {d}\n", .{doc.pageCount()});
    try stdout.print("Encrypted: {}\n", .{opened.crypto_adapter != null});
    try stdout.print("Reconstructed XRef: {}\n", .{doc.reconstructed_xref});
    if (doc.pageCount() > 0) {
        const mb = doc.pages[0].media_box;
        try stdout.print("Page 1 MediaBox: [{d:.2} {d:.2} {d:.2} {d:.2}] Rotate: {d}\n", .{
            mb[0], mb[1], mb[2], mb[3], doc.pages[0].rotate,
        });
    }
}

fn runExtract(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, path: []const u8, threads: u32) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024 * 1024));
    defer gpa.free(bytes);

    var res = try skive.extractUtf8(gpa, skive.ByteSource.fromMemory(bytes), .{
        .threads = @max(threads, 1),
    });
    defer res.deinit(gpa);

    try stdout.writeAll(res.utf8);
}

fn runMarkdown(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, path: []const u8, threads: u32) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024 * 1024));
    defer gpa.free(bytes);

    var res = try skive.extractMarkdown(gpa, skive.ByteSource.fromMemory(bytes), .{
        .threads = @max(threads, 1),
    });
    defer res.deinit(gpa);

    try stdout.writeAll(res.markdown);
}

fn runJson(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, path: []const u8, threads: u32) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(512 * 1024 * 1024));
    defer gpa.free(bytes);

    const json = try skive.extractJson(gpa, skive.ByteSource.fromMemory(bytes), .{
        .threads = @max(threads, 1),
    });
    defer gpa.free(json);

    try stdout.writeAll(json);
}
