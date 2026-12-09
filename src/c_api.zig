const std = @import("std");
const skive = @import("skive");
const abi = @import("skive_abi");

/// C-ABI entry point parsing the PDF header version (`major * 10 + minor`), or `-1` on error.
pub export fn skive_parse_header(ptr: ?[*]const u8, len: usize) callconv(.c) i32 {
    const bytes_ptr = ptr orelse return -1;
    const ver = skive.parseHeader(bytes_ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}

fn extractUtf8Placeholder(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    _ = threads;
    _ = mem_budget_bytes;
    _ = out_buf;

    if (out_stats) |stats| {
        stats.* = .{};
    }

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    _ = skive.parseHeader(bytes_ptr[0..pdf_len]) catch {
        return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);
    };

    // Slice 0 placeholder: core PDF extraction arrives in Slice 1.
    return @intFromEnum(abi.SkiveErrorCode.not_implemented);
}

const placeholder_vtable = abi.SkiveEngineVTable{
    .abi_version = abi.ABI_VERSION,
    .name = "skive-slice0-placeholder",
    .extract_utf8 = extractUtf8Placeholder,
};

/// Exposes the engine VTable over C-ABI for `skive-bench` and external callers.
pub export fn skive_bench_vtable() callconv(.c) *const abi.SkiveEngineVTable {
    return &placeholder_vtable;
}

test "skive_parse_header handles valid, invalid, and null inputs" {
    const valid = "%PDF-1.7\n";
    try std.testing.expectEqual(@as(i32, 17), skive_parse_header(valid.ptr, valid.len));

    const bad = "not a pdf";
    try std.testing.expectEqual(@as(i32, -1), skive_parse_header(bad.ptr, bad.len));
    try std.testing.expectEqual(@as(i32, -1), skive_parse_header(null, 10));
}

test "skive_bench_vtable exposes valid frozen ABI placeholder" {
    const vt = skive_bench_vtable();
    try std.testing.expectEqual(abi.ABI_VERSION, vt.abi_version);
    try std.testing.expectEqualStrings("skive-slice0-placeholder", std.mem.span(vt.name));

    var sink = abi.ArrayListSink.init(std.testing.allocator);
    defer sink.deinit();
    var out_buf = sink.outBuf();
    var stats: abi.SkiveBenchStats = .{ .pages_processed = 99 };

    const valid = "%PDF-2.0\n";
    const rc_valid = vt.extract_utf8(valid.ptr, valid.len, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.not_implemented), rc_valid);
    try std.testing.expectEqual(@as(u64, 0), stats.pages_processed);

    const bad = "garbage";
    const rc_bad = vt.extract_utf8(bad.ptr, bad.len, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.invalid_pdf), rc_bad);

    const rc_null = vt.extract_utf8(null, 0, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.invalid_arg), rc_null);
}
