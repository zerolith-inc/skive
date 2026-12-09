const std = @import("std");
const skive = @import("skive");

/// Host-imported random-access reader for large PDFs (40+ MiB) via `ByteSource.paged`
/// + 2 MiB `BlockCache`, keeping Cloudflare Workers isolate memory well below 128 MB.
/// Returns number of bytes copied into `dest_ptr[0..dest_len]`, or negative on I/O error.
extern "env" fn skive_host_read_at(offset: u64, dest_ptr: [*]u8, dest_len: usize) i32;

/// Reusable 64 MiB `BudgetAllocator` wrapping `std.heap.wasm_allocator`
/// to keep Cloudflare Workers isolate memory flat and bounded across requests.
/// Core extraction functions already manage per-page `PageScratch` arenas and free
/// every allocation on exit, so passing `wasm_budget.allocator()` directly allows
/// `wasm_allocator` to recycle slabs between pages and across consecutive requests.
var wasm_budget = skive.BudgetAllocator.init(
    std.heap.wasm_allocator,
    skive.BudgetAllocator.default_wasm_limit,
);

/// Allocates `len` bytes inside the 64 MiB WASM memory budget.
export fn skive_alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = wasm_budget.allocator().alloc(u8, len) catch return null;
    return slice.ptr;
}

/// Frees a buffer previously allocated by `skive_alloc` or returned by `skive_extract_*`.
export fn skive_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    wasm_budget.allocator().free(p[0..len]);
}

/// Parses the PDF header version (`major * 10 + minor`), or `-1` on error.
export fn skive_parse_header(ptr: ?[*]const u8, len: usize) i32 {
    const bytes_ptr = ptr orelse return -1;
    const ver = skive.parseHeader(bytes_ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}

/// Transfers ownership of an already-allocated `wasm_budget` buffer directly to the caller
/// (zero extra copy), or frees it cleanly when `out_ptr == null` (size-only query).
fn transferToCaller(alloc: std.mem.Allocator, buf: *[]u8, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    if (out_len) |ol| ol.* = buf.len;
    if (out_ptr) |op| {
        if (buf.len > 0) {
            op.* = buf.ptr;
            buf.* = &.{};
        } else {
            op.* = null;
        }
    } else if (buf.len > 0) {
        alloc.free(buf.*);
        buf.* = &.{};
    }
    return 0;
}

fn wasmHostReadAt(_: *anyopaque, offset: u64, dest: []u8) anyerror!usize {
    if (dest.len == 0) return 0;
    const rc = skive_host_read_at(offset, dest.ptr, dest.len);
    if (rc < 0) return error.IoError;
    return @min(@as(usize, @intCast(rc)), dest.len);
}

fn extractUtf8FromSource(source: skive.ByteSource, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    const alloc = wasm_budget.allocator();
    var res = skive.extractUtf8(alloc, source, .{
        .threads = 1,
        .mem_budget_bytes = 0,
    }) catch |err| {
        return mapWasmError(err);
    };
    defer res.deinit(alloc);
    return transferToCaller(alloc, &res.utf8, out_ptr, out_len);
}

fn extractMarkdownFromSource(source: skive.ByteSource, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    const alloc = wasm_budget.allocator();
    var md = skive.extractMarkdownText(alloc, source, .{
        .threads = 1,
        .mem_budget_bytes = 0,
    }) catch |err| {
        return mapWasmError(err);
    };
    defer if (md.len > 0) alloc.free(md);
    return transferToCaller(alloc, &md, out_ptr, out_len);
}

fn extractJsonFromSource(source: skive.ByteSource, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    const alloc = wasm_budget.allocator();
    var json = skive.extractJson(alloc, source, .{
        .threads = 1,
        .mem_budget_bytes = 0,
    }) catch |err| {
        return mapWasmError(err);
    };
    defer if (json.len > 0) alloc.free(json);
    return transferToCaller(alloc, &json, out_ptr, out_len);
}

/// Extracts UTF-8 text from an in-memory PDF buffer inside the 64 MiB WASM budget.
export fn skive_extract_utf8(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return 1; // invalid_arg
    if (pdf_len == 0) return 2; // invalid_pdf
    return extractUtf8FromSource(skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), out_ptr, out_len);
}

/// Extracts structured GFM Markdown from an in-memory PDF buffer inside the 64 MiB WASM budget.
export fn skive_extract_markdown(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return 1; // invalid_arg
    if (pdf_len == 0) return 2; // invalid_pdf
    return extractMarkdownFromSource(skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), out_ptr, out_len);
}

/// Extracts deterministic Grounded JSON from an in-memory PDF buffer inside the 64 MiB WASM budget.
export fn skive_extract_json(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;

    const bytes_ptr = pdf_ptr orelse return 1; // invalid_arg
    if (pdf_len == 0) return 2; // invalid_pdf
    return extractJsonFromSource(skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), out_ptr, out_len);
}

const PagedMode = enum { utf8, markdown, json };

fn extractPaged(
    mode: PagedMode,
    pdf_len: u64,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;
    if (pdf_len == 0) return 2;

    const alloc = wasm_budget.allocator();
    const cache = skive.core.BlockCache.create(alloc) catch return 5;
    defer cache.destroy(alloc);

    var dummy_ctx: u8 = 0;
    const source = skive.ByteSource{
        .paged = .{
            .ctx = &dummy_ctx,
            .len = pdf_len,
            .read_at = wasmHostReadAt,
            .cache = cache,
        },
    };
    return switch (mode) {
        .utf8 => extractUtf8FromSource(source, out_ptr, out_len),
        .markdown => extractMarkdownFromSource(source, out_ptr, out_len),
        .json => extractJsonFromSource(source, out_ptr, out_len),
    };
}

/// Extracts UTF-8 text from a host-paged PDF (`skive_host_read_at`) via a 2 MiB `BlockCache`.
export fn skive_extract_paged_utf8(
    pdf_len: u64,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    return extractPaged(.utf8, pdf_len, out_ptr, out_len);
}

/// Extracts GFM Markdown from a host-paged PDF (`skive_host_read_at`) via a 2 MiB `BlockCache`.
export fn skive_extract_paged_markdown(
    pdf_len: u64,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    return extractPaged(.markdown, pdf_len, out_ptr, out_len);
}

/// Extracts Grounded JSON from a host-paged PDF (`skive_host_read_at`) via a 2 MiB `BlockCache`.
export fn skive_extract_paged_json(
    pdf_len: u64,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    return extractPaged(.json, pdf_len, out_ptr, out_len);
}

export fn skive_wasm_current_bytes() usize {
    return wasm_budget.currentBytes();
}

export fn skive_wasm_peak_bytes() usize {
    return wasm_budget.peakBytes();
}

export fn skive_budget_reset_peak() void {
    wasm_budget.resetPeak();
}

fn mapWasmError(err: anyerror) i32 {
    return switch (err) {
        error.Encrypted, error.InvalidPassword => 4,
        error.UnsupportedEncryption, error.UnsupportedFilter => 3,
        error.OutOfMemory, error.MemoryBudgetExceeded, error.StreamTooLarge, error.TooManyObjects => 5,
        error.IoError => 7,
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
        error.InvalidDecodeParms,
        error.UnexpectedEof,
        error.UnexpectedToken,
        error.InvalidDictKey,
        error.InvalidIndirectObject,
        error.UnterminatedString,
        error.UnterminatedHexString,
        => 2,
        else => 8,
    };
}
