const std = @import("std");
const builtin = @import("builtin");
const skive = @import("skive");
const abi = @import("skive_abi");

pub const SKIVE_EXTRACT_FLAG_NONE: u32 = 0;
pub const SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY: u32 = 1 << 0;
pub const SKIVE_EXTRACT_FLAG_NO_SPANS: u32 = 1 << 1;
const valid_extract_flags_mask: u32 = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS;

pub const SkiveExtractOptions = extern struct {
    threads: u32 = 1,
    flags: u32 = 0,
    mem_budget_bytes: usize = 0,
};

/// Non-null, 16-byte-aligned static sentinel returned when `skive_extract_*` succeeds with 0 bytes,
/// preventing null-pointer UB in Rust FFI callers (`std::slice::from_raw_parts(ptr, 0)`).
var empty_buf_sentinel: [1]u8 align(16) = .{0};

fn emptySentinelPtr() [*]u8 {
    return @ptrCast(&empty_buf_sentinel);
}

/// C-ABI entry point parsing the PDF header version (`major * 10 + minor`), or `-1` on error.
pub export fn skive_parse_header(ptr: ?[*]const u8, len: usize) callconv(.c) i32 {
    const bytes_ptr = ptr orelse return -1;
    const ver = skive.parseHeader(bytes_ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}

fn backingAllocator() std.mem.Allocator {
    if (builtin.is_test) return std.testing.allocator;
    return std.heap.smp_allocator;
}

fn mapErrorCode(err: anyerror) abi.SkiveErrorCode {
    return switch (err) {
        error.Encrypted, error.InvalidPassword => .encrypted,
        error.UnsupportedEncryption, error.UnsupportedFilter => .unsupported_feature,
        error.OutOfMemory, error.MemoryBudgetExceeded, error.StreamTooLarge, error.StreamTooLong, error.TooManyObjects => .memory_budget_exceeded,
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
        => .invalid_pdf,
        else => .internal_error,
    };
}

fn resolveExtractOptions(options: ?*const SkiveExtractOptions, allow_no_spans: bool) ?skive.ExtractOptions {
    const raw = if (options) |o| o.* else SkiveExtractOptions{};
    if ((raw.flags & ~valid_extract_flags_mask) != 0) return null;
    if (!allow_no_spans and (raw.flags & SKIVE_EXTRACT_FLAG_NO_SPANS) != 0) return null;
    return .{
        .threads = if (raw.threads == 0) 1 else raw.threads,
        .mem_budget_bytes = raw.mem_budget_bytes,
        .born_digital_only = (raw.flags & SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY) != 0,
        .include_spans = (raw.flags & SKIVE_EXTRACT_FLAG_NO_SPANS) == 0,
    };
}

fn deliverOwnedBuffer(
    gpa: std.mem.Allocator,
    buf: *[]u8,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) void {
    if (out_len) |ol| ol.* = buf.len;
    if (buf.len > 0) {
        if (out_ptr) |op| {
            op.* = buf.ptr;
            buf.* = &.{};
        } else {
            gpa.free(buf.*);
            buf.* = &.{};
        }
    } else {
        if (out_ptr) |op| {
            op.* = emptySentinelPtr();
        }
    }
}

/// Frees a buffer previously allocated by `skive_extract_*_alloc` or `skive_extract_*_with_options`.
pub export fn skive_free_buffer(ptr: ?[*]u8, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    if (len == 0 or p == emptySentinelPtr()) return;
    backingAllocator().free(p[0..len]);
}

/// Extracts deterministic UTF-8 text with explicit `SkiveExtractOptions`.
pub export fn skive_extract_utf8_with_options(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    options: ?*const SkiveExtractOptions,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const opts = resolveExtractOptions(options, false) orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    var res = skive.extractUtf8(gpa, skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), opts) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer res.deinit(gpa);

    deliverOwnedBuffer(gpa, &res.utf8, out_ptr, out_len);
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

/// Extracts deterministic UTF-8 text into a newly allocated buffer owned by the caller.
pub export fn skive_extract_utf8_alloc(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    const opts = SkiveExtractOptions{
        .threads = threads,
        .flags = 0,
        .mem_budget_bytes = mem_budget_bytes,
    };
    return skive_extract_utf8_with_options(pdf_ptr, pdf_len, &opts, out_ptr, out_len);
}

/// Extracts deterministic GFM Markdown with explicit `SkiveExtractOptions`.
pub export fn skive_extract_markdown_with_options(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    options: ?*const SkiveExtractOptions,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const opts = resolveExtractOptions(options, false) orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    var res = skive.extractMarkdown(gpa, skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), opts) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer res.deinit(gpa);

    deliverOwnedBuffer(gpa, &res.markdown, out_ptr, out_len);
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

/// Extracts deterministic GFM Markdown into a newly allocated buffer owned by the caller.
pub export fn skive_extract_markdown_alloc(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    const opts = SkiveExtractOptions{
        .threads = threads,
        .flags = 0,
        .mem_budget_bytes = mem_budget_bytes,
    };
    return skive_extract_markdown_with_options(pdf_ptr, pdf_len, &opts, out_ptr, out_len);
}

/// Extracts deterministic Grounded JSON with explicit `SkiveExtractOptions`.
pub export fn skive_extract_json_with_options(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    options: ?*const SkiveExtractOptions,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const opts = resolveExtractOptions(options, true) orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    var json = skive.extractJson(gpa, skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), opts) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer if (json.len > 0) gpa.free(json);

    deliverOwnedBuffer(gpa, &json, out_ptr, out_len);
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

/// Extracts deterministic Grounded JSON into a newly allocated buffer owned by the caller.
pub export fn skive_extract_json_alloc(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) callconv(.c) i32 {
    const opts = SkiveExtractOptions{
        .threads = threads,
        .flags = 0,
        .mem_budget_bytes = mem_budget_bytes,
    };
    return skive_extract_json_with_options(pdf_ptr, pdf_len, &opts, out_ptr, out_len);
}

fn extractUtf8Slice1(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    if (out_stats) |stats| {
        stats.* = .{};
    }

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    const source = skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]);
    const effective_budget = if (mem_budget_bytes == 0)
        skive.BudgetAllocator.default_wasm_limit
    else
        mem_budget_bytes;

    var res = skive.extractUtf8(gpa, source, .{
        .threads = if (threads == 0) 1 else threads,
        .mem_budget_bytes = effective_budget,
    }) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer res.deinit(gpa);

    if (out_stats) |stats| {
        stats.* = .{
            .pages_processed = res.stats.pages_processed,
            .glyphs_extracted = res.stats.glyphs_extracted,
            .streams_decompressed_bytes = res.stats.streams_decompressed_bytes,
            .needs_ocr_pages = res.stats.needs_ocr_pages,
            .peak_arena_bytes = res.stats.peak_arena_bytes,
        };
    }

    if (out_buf) |buf| {
        const write_rc = buf.writeSlice(res.utf8);
        if (write_rc != .ok) return @intFromEnum(write_rc);
    }

    return @intFromEnum(abi.SkiveErrorCode.ok);
}

fn extractMarkdownSlice1(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    if (out_stats) |stats| {
        stats.* = .{};
    }

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    const source = skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]);
    const effective_budget = if (mem_budget_bytes == 0)
        skive.BudgetAllocator.default_wasm_limit
    else
        mem_budget_bytes;

    const md = skive.extractMarkdownText(gpa, source, .{
        .threads = if (threads == 0) 1 else threads,
        .mem_budget_bytes = effective_budget,
    }) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer if (md.len > 0) gpa.free(md);

    if (out_buf) |buf| {
        const write_rc = buf.writeSlice(md);
        if (write_rc != .ok) return @intFromEnum(write_rc);
    }

    return @intFromEnum(abi.SkiveErrorCode.ok);
}

fn extractJsonSlice1(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    if (out_stats) |stats| {
        stats.* = .{};
    }

    const bytes_ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    if (pdf_len == 0) return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const gpa = backingAllocator();
    const source = skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]);
    const effective_budget = if (mem_budget_bytes == 0)
        skive.BudgetAllocator.default_wasm_limit
    else
        mem_budget_bytes;

    const json = skive.extractJson(gpa, source, .{
        .threads = if (threads == 0) 1 else threads,
        .mem_budget_bytes = effective_budget,
    }) catch |err| {
        return @intFromEnum(mapErrorCode(err));
    };
    defer if (json.len > 0) gpa.free(json);

    if (out_buf) |buf| {
        const write_rc = buf.writeSlice(json);
        if (write_rc != .ok) return @intFromEnum(write_rc);
    }

    return @intFromEnum(abi.SkiveErrorCode.ok);
}

const slice1_vtable = abi.SkiveEngineVTable{
    .abi_version = abi.ABI_VERSION,
    .name = "skive-slice1",
    .extract_utf8 = extractUtf8Slice1,
    .extract_markdown = extractMarkdownSlice1,
    .extract_json = extractJsonSlice1,
};

/// Exposes the engine VTable over C-ABI for `skive-bench` and external callers.
pub export fn skive_bench_vtable() callconv(.c) *const abi.SkiveEngineVTable {
    return &slice1_vtable;
}

test "skive_parse_header handles valid, invalid, and null inputs" {
    const valid = "%PDF-1.7\n";
    try std.testing.expectEqual(@as(i32, 17), skive_parse_header(valid.ptr, valid.len));

    const bad = "not a pdf";
    try std.testing.expectEqual(@as(i32, -1), skive_parse_header(bad.ptr, bad.len));
    try std.testing.expectEqual(@as(i32, -1), skive_parse_header(null, 10));
}

test "skive_bench_vtable extracts UTF-8, reports stats, and classifies errors" {
    const vt = skive_bench_vtable();
    try std.testing.expectEqual(abi.ABI_VERSION, vt.abi_version);
    try std.testing.expectEqualStrings("skive-slice1", std.mem.span(vt.name));

    var sink = abi.ArrayListSink.init(std.testing.allocator);
    defer sink.deinit();
    var out_buf = sink.outBuf();
    var stats: abi.SkiveBenchStats = .{};

    const minimal_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 38 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td (Hello ABI) Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj
        \\trailer << /Size 6 /Root 1 0 R >>
        \\%%EOF
    ;
    const rc_ok = vt.extract_utf8(minimal_pdf.ptr, minimal_pdf.len, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.ok), rc_ok);
    try std.testing.expectEqual(@as(u64, 1), stats.pages_processed);
    try std.testing.expectEqual(@as(u64, 9), stats.glyphs_extracted);
    try std.testing.expect(stats.peak_arena_bytes > 0);
    try std.testing.expectEqualStrings("Hello ABI\x0C", sink.items());

    const bad = "garbage";
    const rc_bad = vt.extract_utf8(bad.ptr, bad.len, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.invalid_pdf), rc_bad);

    const rc_null = vt.extract_utf8(null, 0, 1, 64 * 1024 * 1024, &out_buf, &stats);
    try std.testing.expectEqual(@intFromEnum(abi.SkiveErrorCode.invalid_arg), rc_null);
}

test "C-ABI alloc exports extract utf8, markdown, and json without leaks" {
    const minimal_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 38 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td (Hello FFI) Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj
        \\trailer << /Size 6 /Root 1 0 R >>
        \\%%EOF
    ;

    var ptr: ?[*]u8 = null;
    var len: usize = 0;

    try std.testing.expectEqual(@as(i32, 0), skive_extract_utf8_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 0, &ptr, &len));
    defer skive_free_buffer(ptr, len);
    try std.testing.expectEqualStrings("Hello FFI\x0C", ptr.?[0..len]);

    var md_ptr: ?[*]u8 = null;
    var md_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_markdown_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 0, &md_ptr, &md_len));
    defer skive_free_buffer(md_ptr, md_len);
    try std.testing.expectEqualStrings("Hello FFI", md_ptr.?[0..md_len]);

    var js_ptr: ?[*]u8 = null;
    var js_len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_json_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 0, &js_ptr, &js_len));
    defer skive_free_buffer(js_ptr, js_len);
    const json_slice = js_ptr.?[0..js_len];
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"version\":\"0.1.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_slice, "\"Hello FFI\"") != null);
}

test "C-ABI maps TooManyObjects to memory_budget_exceeded and enforces mem_budget_bytes" {
    try std.testing.expectEqual(abi.SkiveErrorCode.memory_budget_exceeded, mapErrorCode(error.TooManyObjects));
    try std.testing.expectEqual(abi.SkiveErrorCode.memory_budget_exceeded, mapErrorCode(error.StreamTooLong));

    const minimal_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 38 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td (Hello FFI) Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj
        \\trailer << /Size 6 /Root 1 0 R >>
        \\%%EOF
    ;

    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.memory_budget_exceeded),
        skive_extract_utf8_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 64, &out_ptr, &out_len),
    );
    try std.testing.expectEqual(@as(?[*]u8, null), out_ptr);
    try std.testing.expectEqual(@as(usize, 0), out_len);

    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.memory_budget_exceeded),
        skive_extract_markdown_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 64, &out_ptr, &out_len),
    );
    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.memory_budget_exceeded),
        skive_extract_json_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 64, &out_ptr, &out_len),
    );

    // Size-only query (`out_ptr == null`) reports length without leaking.
    var size_only_len: usize = 0;
    try std.testing.expectEqual(
        @as(i32, 0),
        skive_extract_markdown_alloc(minimal_pdf.ptr, minimal_pdf.len, 1, 0, null, &size_only_len),
    );
    try std.testing.expectEqual(@as(usize, "Hello FFI".len), size_only_len);
}

test "C-ABI returns non-null aligned sentinel pointer on 0-byte extraction and parses >1KiB offset headers" {
    const offset_hdr = (" " ** 2048) ++ "%PDF-2.0\n";
    try std.testing.expectEqual(@as(i32, 20), skive_parse_header(offset_hdr.ptr, offset_hdr.len));

    const blank_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R >> endobj
        \\trailer << /Size 4 /Root 1 0 R >>
        \\%%EOF
    ;
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 999;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_markdown_alloc(blank_pdf.ptr, blank_pdf.len, 1, 0, &out_ptr, &out_len));
    try std.testing.expectEqual(@as(usize, 0), out_len);
    try std.testing.expect(out_ptr != null);
    skive_free_buffer(out_ptr, out_len);

    const zero_page_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [] /Count 0 /MediaBox [0 0 612 792] >> endobj
        \\trailer << /Size 3 /Root 1 0 R >>
        \\%%EOF
    ;
    out_ptr = null;
    out_len = 999;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_utf8_alloc(zero_page_pdf.ptr, zero_page_pdf.len, 1, 0, &out_ptr, &out_len));
    try std.testing.expectEqual(@as(usize, 0), out_len);
    try std.testing.expect(out_ptr != null);
    skive_free_buffer(out_ptr, out_len);
}

test "C-ABI with_options supports born_digital_only, no_spans, null defaults, and rejects unknown flags" {
    const minimal_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 38 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td (Hello Opt) Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj
        \\trailer << /Size 6 /Root 1 0 R >>
        \\%%EOF
    ;

    // 1. Null options uses defaults (`include_spans = true`).
    var ptr_def: ?[*]u8 = null;
    var len_def: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_json_with_options(minimal_pdf.ptr, minimal_pdf.len, null, &ptr_def, &len_def));
    defer skive_free_buffer(ptr_def, len_def);
    try std.testing.expect(std.mem.indexOf(u8, ptr_def.?[0..len_def], "\"spans\":") != null);

    // 2. SKIVE_EXTRACT_FLAG_NO_SPANS omits `"spans"` field.
    const opts_no_spans = SkiveExtractOptions{
        .threads = 2,
        .flags = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS,
        .mem_budget_bytes = 0,
    };
    var ptr_ns: ?[*]u8 = null;
    var len_ns: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_json_with_options(minimal_pdf.ptr, minimal_pdf.len, &opts_no_spans, &ptr_ns, &len_ns));
    defer skive_free_buffer(ptr_ns, len_ns);
    try std.testing.expect(std.mem.indexOf(u8, ptr_ns.?[0..len_ns], "\"spans\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, ptr_ns.?[0..len_ns], "\"Hello Opt\"") != null);

    // 3. Garbled PUA-only page excluded under SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY returns 0-byte non-null buffer.
    const garbled_pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 51 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td <01020102010201020102> Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Custom /ToUnicode 6 0 R >> endobj
        \\6 0 obj << /Length 157 >>
        \\stream
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\1 begincodespacerange <00> <FF> endcodespacerange
        \\2 beginbfchar <01> <E001> <02> <E002> endbfchar
        \\endcmap
        \\endstream
        \\endobj
        \\trailer << /Size 7 /Root 1 0 R >>
        \\%%EOF
    ;
    const opts_bd = SkiveExtractOptions{
        .threads = 1,
        .flags = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY,
        .mem_budget_bytes = 0,
    };
    var ptr_bd_u8: ?[*]u8 = null;
    var len_bd_u8: usize = 99;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_utf8_with_options(garbled_pdf.ptr, garbled_pdf.len, &opts_bd, &ptr_bd_u8, &len_bd_u8));
    defer skive_free_buffer(ptr_bd_u8, len_bd_u8);
    try std.testing.expectEqual(@as(usize, 0), len_bd_u8);
    try std.testing.expect(ptr_bd_u8 != null);

    var ptr_bd_md: ?[*]u8 = null;
    var len_bd_md: usize = 99;
    try std.testing.expectEqual(@as(i32, 0), skive_extract_markdown_with_options(garbled_pdf.ptr, garbled_pdf.len, &opts_bd, &ptr_bd_md, &len_bd_md));
    defer skive_free_buffer(ptr_bd_md, len_bd_md);
    try std.testing.expectEqual(@as(usize, 0), len_bd_md);
    try std.testing.expect(ptr_bd_md != null);

    // 4. Unknown reserved flag bits return SKIVE_ERR_INVALID_ARG.
    const opts_bad = SkiveExtractOptions{ .threads = 1, .flags = 1 << 31, .mem_budget_bytes = 0 };
    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.invalid_arg),
        skive_extract_utf8_with_options(minimal_pdf.ptr, minimal_pdf.len, &opts_bad, &ptr_bd_u8, &len_bd_u8),
    );

    // 5. SKIVE_EXTRACT_FLAG_NO_SPANS is rejected on non-JSON calls (`utf8` and `markdown`).
    const opts_ns_only = SkiveExtractOptions{ .threads = 1, .flags = SKIVE_EXTRACT_FLAG_NO_SPANS, .mem_budget_bytes = 0 };
    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.invalid_arg),
        skive_extract_utf8_with_options(minimal_pdf.ptr, minimal_pdf.len, &opts_ns_only, &ptr_bd_u8, &len_bd_u8),
    );
    try std.testing.expectEqual(
        @intFromEnum(abi.SkiveErrorCode.invalid_arg),
        skive_extract_markdown_with_options(minimal_pdf.ptr, minimal_pdf.len, &opts_ns_only, &ptr_bd_md, &len_bd_md),
    );
}
