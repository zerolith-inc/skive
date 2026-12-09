const std = @import("std");
const Io = std.Io;
const skive = @import("skive");

const ParsedCli = union(enum) {
    help,
    version,
    info: []const u8,
    extract: struct { cmd: ExtractCmd, path: []const u8, threads: u32 },
    usage_error: []const u8,
};

const ExtractCmd = enum { extract, markdown, json };

fn parseArgs(args: []const []const u8) ParsedCli {
    if (args.len < 2) return .{ .usage_error = "error: missing command or <pdf> path\n" };
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) return .help;
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) return .version;

    if (std.mem.eql(u8, cmd, "info")) {
        if (args.len < 3) return .{ .usage_error = "error: missing <pdf> path\n" };
        return .{ .info = args[2] };
    }

    const extract_cmd: ?ExtractCmd = if (std.mem.eql(u8, cmd, "extract"))
        .extract
    else if (std.mem.eql(u8, cmd, "markdown"))
        .markdown
    else if (std.mem.eql(u8, cmd, "json"))
        .json
    else
        null;

    if (extract_cmd) |ec| {
        var threads: u32 = 1;
        var path: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--threads")) {
                if (i + 1 >= args.len) {
                    return .{ .usage_error = "error: --threads requires a positive integer\n" };
                }
                i += 1;
                const parsed = std.fmt.parseInt(u32, args[i], 10) catch {
                    return .{ .usage_error = "error: invalid --threads value\n" };
                };
                if (parsed == 0) {
                    return .{ .usage_error = "error: --threads must be >= 1\n" };
                }
                threads = parsed;
            } else if (std.mem.startsWith(u8, args[i], "-")) {
                return .{ .usage_error = "error: unknown option\n" };
            } else if (path == null) {
                path = args[i];
            } else {
                return .{ .usage_error = "error: unexpected extra argument\n" };
            }
        }
        const pdf_path = path orelse return .{ .usage_error = "error: missing <pdf> path\n" };
        return .{ .extract = .{ .cmd = ec, .path = pdf_path, .threads = threads } };
    }

    if (std.mem.startsWith(u8, cmd, "-")) {
        return .{ .usage_error = "error: unknown option\n" };
    }
    return .{ .info = cmd };
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr = &stderr_file.interface;

    switch (parseArgs(args)) {
        .help => {
            try printUsage(stdout);
            try stdout.flush();
            return 0;
        },
        .version => {
            try stdout.print("skive 0.1.0\n", .{});
            try stdout.flush();
            return 0;
        },
        .usage_error => |msg| {
            stderr.writeAll(msg) catch {};
            printUsage(stderr) catch {};
            stderr.flush() catch {};
            return 2;
        },
        .info => |pdf_path| {
            try runInfo(gpa, io, stdout, pdf_path);
            try stdout.flush();
            return 0;
        },
        .extract => |req| {
            switch (req.cmd) {
                .extract => try runExtract(gpa, io, stdout, req.path, req.threads),
                .markdown => try runMarkdown(gpa, io, stdout, req.path, req.threads),
                .json => try runJson(gpa, io, stdout, req.path, req.threads),
            }
            try stdout.flush();
            return 0;
        },
    }
}

fn printUsage(w: *Io.Writer) !void {
    try w.print(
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

test "parseArgs reports usage errors for missing paths and invalid flags" {
    const missing_json = [_][]const u8{ "skive", "json" };
    try std.testing.expect(parseArgs(&missing_json) == .usage_error);

    const missing_info = [_][]const u8{ "skive", "info" };
    try std.testing.expect(parseArgs(&missing_info) == .usage_error);

    const bad_threads = [_][]const u8{ "skive", "extract", "--threads", "0", "doc.pdf" };
    try std.testing.expect(parseArgs(&bad_threads) == .usage_error);

    const missing_threads_val = [_][]const u8{ "skive", "markdown", "--threads" };
    try std.testing.expect(parseArgs(&missing_threads_val) == .usage_error);

    const ok_json = [_][]const u8{ "skive", "json", "--threads", "4", "doc.pdf" };
    switch (parseArgs(&ok_json)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.json, req.cmd);
            try std.testing.expectEqual(@as(u32, 4), req.threads);
            try std.testing.expectEqualStrings("doc.pdf", req.path);
        },
        else => return error.TestUnexpectedResult,
    }
}
