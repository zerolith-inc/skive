const std = @import("std");

/// Frozen ABI version for engine-swap benchmarks and C/Rust integrations.
pub const ABI_VERSION: u32 = 1;

/// Classified C-ABI error codes returned by engine functions.
/// 0 = ok, >0 = classified failure.
pub const SkiveErrorCode = enum(i32) {
    ok = 0,
    invalid_arg = 1,
    invalid_pdf = 2,
    unsupported_feature = 3,
    encrypted = 4,
    memory_budget_exceeded = 5,
    timeout = 6,
    io_error = 7,
    internal_error = 8,
    not_implemented = 9,

    pub fn fromCode(code: i32) SkiveErrorCode {
        return std.enums.fromInt(SkiveErrorCode, code) orelse .internal_error;
    }

    pub fn isOk(code: i32) bool {
        return code == @intFromEnum(SkiveErrorCode.ok);
    }
};

/// Mandatory work counters reported on every benchmarked extraction call.
/// Prevents silent-skip or lazy-evaluation "speedups" from passing verification.
pub const SkiveBenchStats = extern struct {
    pages_processed: u64 = 0,
    glyphs_extracted: u64 = 0,
    streams_decompressed_bytes: u64 = 0,
    needs_ocr_pages: u64 = 0,
    peak_arena_bytes: u64 = 0,
};

/// C-ABI output sink backed by a reusable buffer owned by the harness.
pub const AppendFn = *const fn (
    ctx: ?*anyopaque,
    data_ptr: [*]const u8,
    data_len: usize,
) callconv(.c) i32;

pub const SkiveOutBuf = extern struct {
    ctx: ?*anyopaque,
    append: AppendFn,

    pub fn writeSlice(self: *SkiveOutBuf, data: []const u8) SkiveErrorCode {
        if (data.len == 0) return .ok;
        return SkiveErrorCode.fromCode(self.append(self.ctx, data.ptr, data.len));
    }
};

/// Signature for in-process UTF-8 text extraction across swappable engines.
pub const ExtractUtf8Fn = *const fn (
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*SkiveOutBuf,
    out_stats: ?*SkiveBenchStats,
) callconv(.c) i32;

/// Frozen C-ABI engine VTable. All Arena worktrees and external C/Rust wrappers
/// plug into `skive-bench` exclusively through this struct.
pub const SkiveEngineVTable = extern struct {
    abi_version: u32 = ABI_VERSION,
    name: [*:0]const u8,
    extract_utf8: ExtractUtf8Fn,
    extract_markdown: ?ExtractUtf8Fn = null,
    extract_json: ?ExtractUtf8Fn = null,
};

/// Reusable Zig ArrayList adapter for `SkiveOutBuf`.
/// Owns no allocations beyond its backing `list`; call `reset()` between files
/// to reuse capacity without per-file heap churn.
pub const ArrayListSink = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) ArrayListSink {
        return .{ .gpa = gpa, .list = .empty };
    }

    pub fn deinit(self: *ArrayListSink) void {
        self.list.deinit(self.gpa);
    }

    pub fn reset(self: *ArrayListSink) void {
        self.list.clearRetainingCapacity();
    }

    pub fn items(self: *const ArrayListSink) []const u8 {
        return self.list.items;
    }

    pub fn outBuf(self: *ArrayListSink) SkiveOutBuf {
        return .{
            .ctx = @ptrCast(self),
            .append = appendCallback,
        };
    }

    fn appendCallback(ctx: ?*anyopaque, data_ptr: [*]const u8, data_len: usize) callconv(.c) i32 {
        const self: *ArrayListSink = @ptrCast(@alignCast(ctx orelse return @intFromEnum(SkiveErrorCode.invalid_arg)));
        self.list.appendSlice(self.gpa, data_ptr[0..data_len]) catch {
            return @intFromEnum(SkiveErrorCode.memory_budget_exceeded);
        };
        return @intFromEnum(SkiveErrorCode.ok);
    }
};

test "SkiveBenchStats has stable C-ABI layout" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(SkiveBenchStats));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(SkiveBenchStats, "pages_processed"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SkiveBenchStats, "glyphs_extracted"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(SkiveBenchStats, "streams_decompressed_bytes"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(SkiveBenchStats, "needs_ocr_pages"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(SkiveBenchStats, "peak_arena_bytes"));
}

test "SkiveErrorCode maps known and unknown codes" {
    try std.testing.expect(SkiveErrorCode.isOk(0));
    try std.testing.expect(!SkiveErrorCode.isOk(2));
    try std.testing.expectEqual(SkiveErrorCode.invalid_pdf, SkiveErrorCode.fromCode(2));
    try std.testing.expectEqual(SkiveErrorCode.internal_error, SkiveErrorCode.fromCode(9999));
}

test "ArrayListSink appends and reuses capacity across resets" {
    var sink = ArrayListSink.init(std.testing.allocator);
    defer sink.deinit();

    var buf = sink.outBuf();
    try std.testing.expectEqual(SkiveErrorCode.ok, buf.writeSlice("hello "));
    try std.testing.expectEqual(SkiveErrorCode.ok, buf.writeSlice("world"));
    try std.testing.expectEqualStrings("hello world", sink.items());

    const cap_before = sink.list.capacity;
    sink.reset();
    try std.testing.expectEqual(@as(usize, 0), sink.items().len);
    try std.testing.expectEqual(cap_before, sink.list.capacity);

    try std.testing.expectEqual(SkiveErrorCode.ok, buf.writeSlice("reused"));
    try std.testing.expectEqualStrings("reused", sink.items());
}
