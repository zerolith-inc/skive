const std = @import("std");
const skive = @import("skive");

/// Reusable 64 MiB `BudgetAllocator` wrapping `std.heap.wasm_allocator`
/// to keep Cloudflare Workers isolate memory flat and bounded across requests.
var wasm_budget = skive.BudgetAllocator.init(
    std.heap.wasm_allocator,
    skive.BudgetAllocator.default_wasm_limit,
);

/// Allocates `len` 8-byte aligned bytes inside the 64 MiB WASM memory budget.
export fn skive_alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = wasm_budget.allocator().alignedAlloc(u8, .@"8", len) catch return null;
    return slice.ptr;
}

/// Frees a buffer previously allocated by `skive_alloc` or returned by `skive_extract_utf8`.
export fn skive_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    const aligned: [*]align(8) u8 = @alignCast(p);
    wasm_budget.allocator().free(aligned[0..len]);
}

/// Parses the PDF header version (`major * 10 + minor`), or `-1` on error.
export fn skive_parse_header(ptr: ?[*]const u8, len: usize) i32 {
    const bytes_ptr = ptr orelse return -1;
    const ver = skive.parseHeader(bytes_ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}

/// Extracts UTF-8 text from an in-memory PDF buffer inside the 64 MiB WASM budget.
/// On success (returns `0`), writes an allocated output buffer pointer and byte length
/// to `out_ptr` / `out_len` (caller frees via `skive_free`), and resets all internal
/// extraction allocations before returning.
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

    const alloc = wasm_budget.allocator();
    const remaining_budget = wasm_budget.limit_bytes -| wasm_budget.current_bytes;

    var res = skive.extractUtf8(alloc, skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), .{
        .threads = 1,
        .mem_budget_bytes = remaining_budget,
    }) catch |err| {
        return mapWasmError(err);
    };
    defer res.deinit(alloc);

    if (res.utf8.len > 0) {
        const out_buf = alloc.alignedAlloc(u8, .@"8", res.utf8.len) catch return 5; // memory_budget_exceeded
        @memcpy(out_buf, res.utf8);
        if (out_ptr) |op| op.* = out_buf.ptr;
        if (out_len) |ol| ol.* = out_buf.len;
    }

    return 0;
}

export fn skive_budget_current_bytes() usize {
    return wasm_budget.current_bytes;
}

export fn skive_budget_peak_bytes() usize {
    return wasm_budget.peak_bytes;
}

export fn skive_budget_reset_peak() void {
    wasm_budget.resetPeak();
}

fn mapWasmError(err: anyerror) i32 {
    return switch (err) {
        error.Encrypted, error.InvalidPassword => 4,
        error.UnsupportedEncryption, error.UnsupportedFilter => 3,
        error.OutOfMemory, error.MemoryBudgetExceeded, error.StreamTooLarge => 5,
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
