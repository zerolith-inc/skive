const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const skive = @import("skive");

const default_max_input_bytes: usize = 512 * 1024 * 1024;

const InfoReq = struct {
    path: []const u8,
    mem_budget_bytes: usize = 0,
};

const ExtractReq = struct {
    cmd: ExtractCmd,
    path: []const u8,
    threads: u32,
    mem_budget_bytes: usize = 0,
    born_digital_only: bool = false,
    include_spans: bool = true,
};

const ParsedCli = union(enum) {
    help,
    version,
    info: InfoReq,
    extract: ExtractReq,
    usage_error: []const u8,
};

const ExtractCmd = enum { extract, markdown, json };

pub const CliExitCode = struct {
    pub const ok: u8 = 0;
    pub const invalid_pdf: u8 = 1;
    pub const usage_error: u8 = 2;
    pub const unsupported_feature: u8 = 3;
    pub const encrypted: u8 = 4;
    pub const memory_budget_exceeded: u8 = 5;
    pub const io_error: u8 = 7;
    pub const internal_error: u8 = 8;
};

pub const ClassifiedError = struct {
    code: u8,
    message: []const u8,
};

inline fn isOptionFlag(arg: []const u8) bool {
    return arg.len > 1 and arg[0] == '-';
}

fn parseStrictUint(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn parseArgs(args: []const []const u8) ParsedCli {
    if (args.len < 2) return .{ .usage_error = "error: missing command or <pdf> path\n" };
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) return .help;
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) return .version;

    if (std.mem.eql(u8, cmd, "info")) {
        var mem_budget_bytes: usize = 0;
        var path: ?[]const u8 = null;
        var end_of_options = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (!end_of_options and std.mem.eql(u8, args[i], "--")) {
                end_of_options = true;
                continue;
            }
            if (!end_of_options and std.mem.eql(u8, args[i], "--mem-budget")) {
                if (i + 1 >= args.len) {
                    return .{ .usage_error = "error: --mem-budget requires a non-negative integer\n" };
                }
                i += 1;
                const parsed = parseStrictUint(usize, args[i]) orelse {
                    return .{ .usage_error = "error: invalid --mem-budget value\n" };
                };
                mem_budget_bytes = parsed;
            } else if (!end_of_options and isOptionFlag(args[i])) {
                return .{ .usage_error = "error: unknown option\n" };
            } else if (path == null) {
                path = args[i];
            } else {
                return .{ .usage_error = "error: unexpected extra argument\n" };
            }
        }
        const pdf_path = path orelse return .{ .usage_error = "error: missing <pdf> path\n" };
        return .{ .info = .{
            .path = pdf_path,
            .mem_budget_bytes = mem_budget_bytes,
        } };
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
        var mem_budget_bytes: usize = 0;
        var born_digital_only = false;
        var include_spans = true;
        var path: ?[]const u8 = null;
        var end_of_options = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (!end_of_options and std.mem.eql(u8, args[i], "--")) {
                end_of_options = true;
                continue;
            }
            if (!end_of_options and std.mem.eql(u8, args[i], "--threads")) {
                if (i + 1 >= args.len) {
                    return .{ .usage_error = "error: --threads requires a positive integer\n" };
                }
                i += 1;
                const parsed = parseStrictUint(u32, args[i]) orelse {
                    return .{ .usage_error = "error: invalid --threads value\n" };
                };
                if (parsed == 0) {
                    return .{ .usage_error = "error: --threads must be >= 1\n" };
                }
                threads = parsed;
            } else if (!end_of_options and std.mem.eql(u8, args[i], "--mem-budget")) {
                if (i + 1 >= args.len) {
                    return .{ .usage_error = "error: --mem-budget requires a non-negative integer\n" };
                }
                i += 1;
                const parsed = parseStrictUint(usize, args[i]) orelse {
                    return .{ .usage_error = "error: invalid --mem-budget value\n" };
                };
                mem_budget_bytes = parsed;
            } else if (!end_of_options and std.mem.eql(u8, args[i], "--born-digital-only")) {
                born_digital_only = true;
            } else if (!end_of_options and std.mem.eql(u8, args[i], "--no-spans")) {
                if (ec != .json) {
                    return .{ .usage_error = "error: --no-spans is only supported for the json command\n" };
                }
                include_spans = false;
            } else if (!end_of_options and isOptionFlag(args[i])) {
                return .{ .usage_error = "error: unknown option\n" };
            } else if (path == null) {
                path = args[i];
            } else {
                return .{ .usage_error = "error: unexpected extra argument\n" };
            }
        }
        const pdf_path = path orelse return .{ .usage_error = "error: missing <pdf> path\n" };
        return .{ .extract = .{
            .cmd = ec,
            .path = pdf_path,
            .threads = threads,
            .mem_budget_bytes = mem_budget_bytes,
            .born_digital_only = born_digital_only,
            .include_spans = include_spans,
        } };
    }

    if (std.mem.eql(u8, cmd, "--")) {
        if (args.len < 3) return .{ .usage_error = "error: missing <pdf> path\n" };
        if (args.len > 3) return .{ .usage_error = "error: unexpected extra argument\n" };
        return .{ .info = .{ .path = args[2] } };
    }
    if (isOptionFlag(cmd)) {
        return .{ .usage_error = "error: unknown option\n" };
    }
    if (args.len > 2) {
        if (isOptionFlag(args[2])) return .{ .usage_error = "error: unknown option\n" };
        return .{ .usage_error = "error: unexpected extra argument\n" };
    }
    return .{ .info = .{ .path = cmd } };
}

pub fn classifyCliError(err: anyerror) ClassifiedError {
    return switch (err) {
        error.OutOfMemory,
        error.MemoryBudgetExceeded,
        error.StreamTooLarge,
        error.StreamTooLong,
        error.TooManyObjects,
        => .{ .code = CliExitCode.memory_budget_exceeded, .message = "memory budget exceeded" },

        error.Encrypted,
        error.InvalidPassword,
        => .{ .code = CliExitCode.encrypted, .message = "encrypted PDF (password required)" },

        error.UnsupportedEncryption,
        error.UnsupportedFilter,
        => .{ .code = CliExitCode.unsupported_feature, .message = "unsupported PDF feature" },

        error.MissingHeader,
        error.InvalidVersion,
        error.InvalidXRef,
        error.MissingRoot,
        error.MissingPages,
        error.CyclicReference,
        error.MaxDepthExceeded,
        error.TooManyPages,
        error.InvalidObjStm,
        error.ObjectNotFoundInObjStm,
        error.InvalidPdf,
        error.CorruptStream,
        error.InvalidCiphertext,
        error.InvalidDecodeParms,
        error.UnexpectedEof,
        error.UnexpectedToken,
        error.InvalidDictKey,
        error.InvalidIndirectObject,
        error.UnterminatedString,
        error.UnterminatedHexString,
        => .{ .code = CliExitCode.invalid_pdf, .message = "invalid or corrupt PDF" },

        error.FileNotFound => .{ .code = CliExitCode.io_error, .message = "file not found" },
        error.AccessDenied, error.PermissionDenied => .{ .code = CliExitCode.io_error, .message = "permission denied" },
        error.IsDir => .{ .code = CliExitCode.io_error, .message = "is a directory" },
        error.NotDir => .{ .code = CliExitCode.io_error, .message = "not a directory" },
        error.NameTooLong, error.BadPathName, error.InvalidUtf8, error.InvalidWtf8 => .{ .code = CliExitCode.io_error, .message = "invalid file path" },
        error.SymLinkLoop => .{ .code = CliExitCode.io_error, .message = "symbolic link loop" },
        error.NoSpaceLeft, error.DiskQuota => .{ .code = CliExitCode.io_error, .message = "no space left on device" },
        error.BrokenPipe => .{ .code = CliExitCode.io_error, .message = "broken pipe" },
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources, error.LockedMemoryLimitExceeded => .{
            .code = CliExitCode.io_error,
            .message = "insufficient system resources",
        },
        error.InputOutput,
        error.IoError,
        error.WriteFailed,
        error.ReadFailed,
        error.Unseekable,
        error.DeviceBusy,
        error.FileBusy,
        error.SharingViolation,
        error.PipeBusy,
        error.WouldBlock,
        error.NetworkNotFound,
        error.ConnectionResetByPeer,
        => .{ .code = CliExitCode.io_error, .message = "I/O error" },

        else => .{ .code = CliExitCode.internal_error, .message = "internal error" },
    };
}

fn reportRuntimeError(
    stderr: *Io.Writer,
    stdout_file: *const Io.File.Writer,
    path: []const u8,
    err: anyerror,
) u8 {
    if (err == error.WriteFailed) {
        const underlying: anyerror = if (stdout_file.err) |fe| fe else err;
        const classified = classifyCliError(underlying);
        stderr.print("skive: stdout: {s}\n", .{classified.message}) catch {};
        stderr.flush() catch {};
        return classified.code;
    }
    const classified = classifyCliError(err);
    stderr.print("skive: {s}: {s}\n", .{ path, classified.message }) catch {};
    stderr.flush() catch {};
    return classified.code;
}

pub fn main(init: std.process.Init) u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr = &stderr_file.interface;

    const args = init.minimal.args.toSlice(arena) catch |err| {
        return reportRuntimeError(stderr, &stdout_file, "argv", err);
    };

    switch (parseArgs(args)) {
        .help => {
            printUsage(stdout) catch |err| return reportRuntimeError(stderr, &stdout_file, "stdout", err);
            stdout.flush() catch |err| return reportRuntimeError(stderr, &stdout_file, "stdout", err);
            return CliExitCode.ok;
        },
        .version => {
            stdout.print("skive 0.1.2\n", .{}) catch |err| return reportRuntimeError(stderr, &stdout_file, "stdout", err);
            stdout.flush() catch |err| return reportRuntimeError(stderr, &stdout_file, "stdout", err);
            return CliExitCode.ok;
        },
        .usage_error => |msg| {
            stderr.writeAll(msg) catch {};
            printUsage(stderr) catch {};
            stderr.flush() catch {};
            return CliExitCode.usage_error;
        },
        .info => |info_req| {
            runInfo(gpa, io, stdout, info_req) catch |err| {
                return reportRuntimeError(stderr, &stdout_file, info_req.path, err);
            };
            stdout.flush() catch |err| return reportRuntimeError(stderr, &stdout_file, info_req.path, err);
            return CliExitCode.ok;
        },
        .extract => |req| {
            const res = switch (req.cmd) {
                .extract => runExtract(gpa, io, stdout, req),
                .markdown => runMarkdown(gpa, io, stdout, req),
                .json => runJson(gpa, io, stdout, req),
            };
            res catch |err| return reportRuntimeError(stderr, &stdout_file, req.path, err);
            stdout.flush() catch |err| return reportRuntimeError(stderr, &stdout_file, req.path, err);
            return CliExitCode.ok;
        },
    }
}

fn printUsage(w: *Io.Writer) !void {
    try w.print(
        \\skive 0.1.2 - pure Zig PDF engine
        \\
        \\Usage:
        \\  skive info [--mem-budget BYTES] <pdf|->
        \\  skive extract [--threads N] [--mem-budget BYTES] [--born-digital-only] <pdf|->
        \\  skive markdown [--threads N] [--mem-budget BYTES] [--born-digital-only] <pdf|->
        \\  skive json [--threads N] [--mem-budget BYTES] [--born-digital-only] [--no-spans] <pdf|->
        \\  skive --version
        \\
    , .{});
}

const LoadedInput = struct {
    storage: Storage,
    extractor_budget_bytes: usize,

    const MappedSlice = if (builtin.os.tag == .windows) void else []align(std.heap.page_size_min) const u8;

    const Storage = union(enum) {
        empty,
        heap: []u8,
        mapped: MappedSlice,
    };

    pub fn bytes(self: LoadedInput) []const u8 {
        return switch (self.storage) {
            .empty => &.{},
            .heap => |b| b,
            .mapped => |m| if (builtin.os.tag == .windows) unreachable else m,
        };
    }

    pub fn isMapped(self: LoadedInput) bool {
        return self.storage == .mapped;
    }

    pub fn deinit(self: *LoadedInput, gpa: std.mem.Allocator) void {
        switch (self.storage) {
            .empty => {},
            .heap => |b| if (b.len > 0) gpa.free(b),
            .mapped => |m| {
                if (builtin.os.tag != .windows) {
                    std.posix.munmap(m);
                }
            },
        }
        self.storage = .empty;
    }
};

fn readStreamBudgeted(
    gpa: std.mem.Allocator,
    io: Io,
    file: Io.File,
    mem_budget_bytes: usize,
) !LoadedInput {
    const max_bytes: usize = if (mem_budget_bytes > 0) mem_budget_bytes else default_max_input_bytes;
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(gpa);

    var chunk: [32 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        if (n > max_bytes - list.items.len) {
            return error.MemoryBudgetExceeded;
        }
        const needed = list.items.len + n;
        if (needed > list.capacity) {
            const doubled = list.capacity *| 2;
            const next_cap = @min(max_bytes, @max(needed, @max(doubled, 4096)));
            list.ensureTotalCapacityPrecise(gpa, next_cap) catch return error.MemoryBudgetExceeded;
        }
        list.appendSliceAssumeCapacity(chunk[0..n]);
    }

    if (list.items.len == 0) {
        list.deinit(gpa);
        return .{
            .storage = .empty,
            .extractor_budget_bytes = mem_budget_bytes,
        };
    }

    const owned = list.toOwnedSlice(gpa) catch return error.MemoryBudgetExceeded;
    if (mem_budget_bytes > 0) {
        if (owned.len >= mem_budget_bytes) {
            gpa.free(owned);
            return error.MemoryBudgetExceeded;
        }
        return .{
            .storage = .{ .heap = owned },
            .extractor_budget_bytes = mem_budget_bytes - owned.len,
        };
    }

    return .{
        .storage = .{ .heap = owned },
        .extractor_budget_bytes = 0,
    };
}

fn loadInput(
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    mem_budget_bytes: usize,
) !LoadedInput {
    if (std.mem.eql(u8, path, "-")) {
        return readStreamBudgeted(gpa, io, .stdin(), mem_budget_bytes);
    }

    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);

    const maybe_stat: ?Io.File.Stat = file.stat(io) catch |err| switch (err) {
        error.Streaming => null,
        else => |e| return e,
    };

    if (maybe_stat) |st| {
        if (st.kind == .directory) return error.IsDir;

        if (builtin.os.tag != .windows and st.kind == .file) {
            if (st.size == 0) {
                return .{
                    .storage = .empty,
                    .extractor_budget_bytes = mem_budget_bytes,
                };
            }
            const map_len = std.math.cast(usize, st.size) orelse return error.MemoryBudgetExceeded;
            if (std.posix.mmap(
                null,
                map_len,
                .{ .READ = true },
                .{ .TYPE = .PRIVATE },
                file.handle,
                0,
            )) |mapped| {
                return .{
                    .storage = .{ .mapped = mapped },
                    .extractor_budget_bytes = mem_budget_bytes,
                };
            } else |_| {
                // Fall back to budgeted stream read if the underlying filesystem refuses mmap.
            }
        }
    }

    return readStreamBudgeted(gpa, io, file, mem_budget_bytes);
}

fn runInfo(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, req: InfoReq) !void {
    var input = try loadInput(gpa, io, req.path, req.mem_budget_bytes);
    defer input.deinit(gpa);

    var budget = skive.BudgetAllocator.init(gpa, input.extractor_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try skive.extract.OpenedDocument.open(
        work_alloc,
        skive.ByteSource.fromMemory(input.bytes()),
        .{ .mem_budget_bytes = input.extractor_budget_bytes },
    );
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

fn runExtract(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, req: ExtractReq) !void {
    var input = try loadInput(gpa, io, req.path, req.mem_budget_bytes);
    defer input.deinit(gpa);

    var res = try skive.extractUtf8(gpa, skive.ByteSource.fromMemory(input.bytes()), .{
        .threads = @max(req.threads, 1),
        .mem_budget_bytes = input.extractor_budget_bytes,
        .born_digital_only = req.born_digital_only,
    });
    defer res.deinit(gpa);

    try stdout.writeAll(res.utf8);
}

fn runMarkdown(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, req: ExtractReq) !void {
    var input = try loadInput(gpa, io, req.path, req.mem_budget_bytes);
    defer input.deinit(gpa);

    var res = try skive.extractMarkdown(gpa, skive.ByteSource.fromMemory(input.bytes()), .{
        .threads = @max(req.threads, 1),
        .mem_budget_bytes = input.extractor_budget_bytes,
        .born_digital_only = req.born_digital_only,
    });
    defer res.deinit(gpa);

    try stdout.writeAll(res.markdown);
}

fn runJson(gpa: std.mem.Allocator, io: Io, stdout: *Io.Writer, req: ExtractReq) !void {
    var input = try loadInput(gpa, io, req.path, req.mem_budget_bytes);
    defer input.deinit(gpa);

    const json = try skive.extractJson(gpa, skive.ByteSource.fromMemory(input.bytes()), .{
        .threads = @max(req.threads, 1),
        .mem_budget_bytes = input.extractor_budget_bytes,
        .born_digital_only = req.born_digital_only,
        .include_spans = req.include_spans,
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
            try std.testing.expectEqual(@as(usize, 0), req.mem_budget_bytes);
            try std.testing.expect(!req.born_digital_only);
            try std.testing.expect(req.include_spans);
            try std.testing.expectEqualStrings("doc.pdf", req.path);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseArgs validates --mem-budget, --born-digital-only, and --no-spans" {
    const missing_budget = [_][]const u8{ "skive", "extract", "--mem-budget" };
    try std.testing.expect(parseArgs(&missing_budget) == .usage_error);

    const neg_budget = [_][]const u8{ "skive", "markdown", "--mem-budget", "-1", "doc.pdf" };
    try std.testing.expect(parseArgs(&neg_budget) == .usage_error);

    const bad_budget = [_][]const u8{ "skive", "json", "--mem-budget", "64M", "doc.pdf" };
    try std.testing.expect(parseArgs(&bad_budget) == .usage_error);

    const overflow_budget = [_][]const u8{ "skive", "extract", "--mem-budget", "999999999999999999999999999999", "doc.pdf" };
    try std.testing.expect(parseArgs(&overflow_budget) == .usage_error);

    // --no-spans is only supported for `json`.
    const no_spans_extract = [_][]const u8{ "skive", "extract", "--no-spans", "doc.pdf" };
    try std.testing.expect(parseArgs(&no_spans_extract) == .usage_error);

    const no_spans_md = [_][]const u8{ "skive", "markdown", "--no-spans", "doc.pdf" };
    try std.testing.expect(parseArgs(&no_spans_md) == .usage_error);

    const no_spans_info_after = [_][]const u8{ "skive", "info", "doc.pdf", "--no-spans" };
    try std.testing.expect(parseArgs(&no_spans_info_after) == .usage_error);

    const no_spans_info_before = [_][]const u8{ "skive", "info", "--no-spans", "doc.pdf" };
    try std.testing.expect(parseArgs(&no_spans_info_before) == .usage_error);

    const extra_arg_bare = [_][]const u8{ "skive", "doc.pdf", "--no-spans" };
    try std.testing.expect(parseArgs(&extra_arg_bare) == .usage_error);

    // --mem-budget 0 preserves unlimited default.
    const zero_budget = [_][]const u8{ "skive", "extract", "--mem-budget", "0", "--born-digital-only", "doc.pdf" };
    switch (parseArgs(&zero_budget)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.extract, req.cmd);
            try std.testing.expectEqual(@as(usize, 0), req.mem_budget_bytes);
            try std.testing.expect(req.born_digital_only);
            try std.testing.expect(req.include_spans);
            try std.testing.expectEqualStrings("doc.pdf", req.path);
        },
        else => return error.TestUnexpectedResult,
    }

    // All flags together on `json`.
    const full_json = [_][]const u8{
        "skive",
        "json",
        "--threads",
        "2",
        "--mem-budget",
        "67108864",
        "--born-digital-only",
        "--no-spans",
        "report.pdf",
    };
    switch (parseArgs(&full_json)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.json, req.cmd);
            try std.testing.expectEqual(@as(u32, 2), req.threads);
            try std.testing.expectEqual(@as(usize, 67108864), req.mem_budget_bytes);
            try std.testing.expect(req.born_digital_only);
            try std.testing.expect(!req.include_spans);
            try std.testing.expectEqualStrings("report.pdf", req.path);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseArgs accepts '-' stdin path across commands" {
    const info_stdin = [_][]const u8{ "skive", "info", "--mem-budget", "65536", "-" };
    switch (parseArgs(&info_stdin)) {
        .info => |info_req| {
            try std.testing.expectEqualStrings("-", info_req.path);
            try std.testing.expectEqual(@as(usize, 65536), info_req.mem_budget_bytes);
        },
        else => return error.TestUnexpectedResult,
    }

    const bare_stdin = [_][]const u8{ "skive", "-" };
    switch (parseArgs(&bare_stdin)) {
        .info => |info_req| try std.testing.expectEqualStrings("-", info_req.path),
        else => return error.TestUnexpectedResult,
    }

    const extract_stdin = [_][]const u8{ "skive", "extract", "-" };
    switch (parseArgs(&extract_stdin)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.extract, req.cmd);
            try std.testing.expectEqualStrings("-", req.path);
        },
        else => return error.TestUnexpectedResult,
    }

    const md_stdin = [_][]const u8{ "skive", "markdown", "--born-digital-only", "-" };
    switch (parseArgs(&md_stdin)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.markdown, req.cmd);
            try std.testing.expect(req.born_digital_only);
            try std.testing.expectEqualStrings("-", req.path);
        },
        else => return error.TestUnexpectedResult,
    }

    const json_stdin = [_][]const u8{ "skive", "json", "--mem-budget", "65536", "--born-digital-only", "--no-spans", "-" };
    switch (parseArgs(&json_stdin)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.json, req.cmd);
            try std.testing.expectEqual(@as(usize, 65536), req.mem_budget_bytes);
            try std.testing.expect(req.born_digital_only);
            try std.testing.expect(!req.include_spans);
            try std.testing.expectEqualStrings("-", req.path);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "classifyCliError distinguishes memory budget, encrypted, invalid PDF, and file I/O errors" {
    const budget = classifyCliError(error.OutOfMemory);
    try std.testing.expectEqual(CliExitCode.memory_budget_exceeded, budget.code);
    try std.testing.expectEqualStrings("memory budget exceeded", budget.message);

    const budget2 = classifyCliError(error.MemoryBudgetExceeded);
    try std.testing.expectEqual(CliExitCode.memory_budget_exceeded, budget2.code);
    try std.testing.expectEqualStrings("memory budget exceeded", budget2.message);

    const enc = classifyCliError(error.Encrypted);
    try std.testing.expectEqual(CliExitCode.encrypted, enc.code);
    try std.testing.expectEqualStrings("encrypted PDF (password required)", enc.message);

    const corrupt = classifyCliError(error.InvalidXRef);
    try std.testing.expectEqual(CliExitCode.invalid_pdf, corrupt.code);
    try std.testing.expectEqualStrings("invalid or corrupt PDF", corrupt.message);

    const missing = classifyCliError(error.FileNotFound);
    try std.testing.expectEqual(CliExitCode.io_error, missing.code);
    try std.testing.expectEqualStrings("file not found", missing.message);
}

test "loadInput handles 0-byte and regular files via mmap without heap copy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.pdf", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.pdf", .data = "%PDF-1.7\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_real_len = try tmp.dir.realPath(io, &path_buf);
    const dir_real = path_buf[0..dir_real_len];

    const empty_path = try std.fs.path.join(gpa, &.{ dir_real, "empty.pdf" });
    defer gpa.free(empty_path);
    var empty_in = try loadInput(gpa, io, empty_path, 64);
    defer empty_in.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty_in.bytes().len);
    try std.testing.expectEqual(@as(usize, 64), empty_in.extractor_budget_bytes);

    const hello_path = try std.fs.path.join(gpa, &.{ dir_real, "hello.pdf" });
    defer gpa.free(hello_path);
    var hello_in = try loadInput(gpa, io, hello_path, 64);
    defer hello_in.deinit(gpa);
    try std.testing.expectEqualStrings("%PDF-1.7\n", hello_in.bytes());
    if (builtin.os.tag != .windows) {
        try std.testing.expect(hello_in.isMapped());
        // Full 64-byte extractor budget preserved because mmap uses 0 heap bytes!
        try std.testing.expectEqual(@as(usize, 64), hello_in.extractor_budget_bytes);
    }
}

test "parseArgs supports '--' end-of-options and rejects leading '+' in numeric flags" {
    const plus_threads = [_][]const u8{ "skive", "extract", "--threads", "+4", "doc.pdf" };
    try std.testing.expect(parseArgs(&plus_threads) == .usage_error);

    const plus_budget_extract = [_][]const u8{ "skive", "extract", "--mem-budget", "+64", "doc.pdf" };
    try std.testing.expect(parseArgs(&plus_budget_extract) == .usage_error);

    const plus_budget_info = [_][]const u8{ "skive", "info", "--mem-budget", "+64", "doc.pdf" };
    try std.testing.expect(parseArgs(&plus_budget_info) == .usage_error);

    const dash_info = [_][]const u8{ "skive", "info", "--", "-leading.pdf" };
    switch (parseArgs(&dash_info)) {
        .info => |req| try std.testing.expectEqualStrings("-leading.pdf", req.path),
        else => return error.TestUnexpectedResult,
    }

    const dash_extract = [_][]const u8{ "skive", "extract", "--threads", "2", "--", "-leading.pdf" };
    switch (parseArgs(&dash_extract)) {
        .extract => |req| {
            try std.testing.expectEqual(ExtractCmd.extract, req.cmd);
            try std.testing.expectEqual(@as(u32, 2), req.threads);
            try std.testing.expectEqualStrings("-leading.pdf", req.path);
        },
        else => return error.TestUnexpectedResult,
    }

    const dash_bare = [_][]const u8{ "skive", "--", "-leading.pdf" };
    switch (parseArgs(&dash_bare)) {
        .info => |req| try std.testing.expectEqualStrings("-leading.pdf", req.path),
        else => return error.TestUnexpectedResult,
    }
}
