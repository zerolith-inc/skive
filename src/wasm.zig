const std = @import("std");
const skive = @import("skive");

/// Host-imported random-access reader for large PDFs (40+ MiB) via `ByteSource.paged`
/// + 2 MiB `BlockCache`, keeping Cloudflare Workers isolate memory well below 128 MB.
/// Returns number of bytes copied into `dest_ptr[0..dest_len]`, or negative on I/O error.
extern "env" fn skive_host_read_at(offset: u64, dest_ptr: [*]u8, dest_len: usize) i32;

pub const SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY: u32 = 1 << 0;
pub const SKIVE_EXTRACT_FLAG_NO_SPANS: u32 = 1 << 1;
const valid_extract_flags_mask: u32 = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS;

/// Non-zero, 16-byte-aligned static sentinel returned when `skive_extract_*` succeeds with 0 bytes.
var empty_wasm_sentinel: [1]u8 align(16) = .{0};

fn emptySentinelPtr() [*]u8 {
    return @ptrCast(&empty_wasm_sentinel);
}

/// Reusable 64 MiB `BudgetAllocator` wrapping `std.heap.wasm_allocator`
/// to keep Cloudflare Workers isolate memory flat and bounded across requests.
var wasm_budget = skive.BudgetAllocator.init(
    std.heap.wasm_allocator,
    skive.BudgetAllocator.default_wasm_limit,
);

/// Resettable request-scoped `ArenaAllocator` backed by `wasm_budget` for small scratch
/// allocations (`<= 4 KiB`), preventing `wasm_allocator` multi-size-class slab churn while
/// large buffers (`> 4 KiB`, e.g. growing output ArrayLists and `ObjStmCache` slots) go
/// directly to `wasm_budget` so mid-request frees reclaim pages immediately and large outputs
/// transfer to the caller with zero copy. Reset via `.free_all` at the end of every request.
const arena_min_slot_log2: u5 = 4; // 16 bytes
const arena_max_slot_log2: u5 = 12; // 4096 bytes
const arena_class_count: usize = arena_max_slot_log2 - arena_min_slot_log2 + 1; // 9 classes: 16..4096
const arena_max_alloc: usize = @as(usize, 1) << arena_max_slot_log2;
const arena_max_align_log2: u8 = 4; // 16-byte alignment

var request_arena = std.heap.ArenaAllocator.init(wasm_budget.allocator());

const WasmRequestAllocator = struct {
    const FreeNode = struct {
        next: ?*FreeNode,
    };

    var instance: u8 = 0;
    var free_lists: [arena_class_count]?*FreeNode = @splat(null);

    fn reset() void {
        free_lists = @splat(null);
        _ = request_arena.reset(.free_all);
    }

    inline fn inArena(len: usize, alignment: std.mem.Alignment) bool {
        return len > 0 and len <= arena_max_alloc and @intFromEnum(alignment) <= arena_max_align_log2;
    }

    inline fn slotSize(len: usize) usize {
        return @max(@as(usize, 16), std.math.ceilPowerOfTwoAssert(usize, len));
    }

    inline fn slotClass(slot_bytes: usize) usize {
        return @ctz(slot_bytes) - arena_min_slot_log2;
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        if (inArena(len, alignment)) {
            const slot = slotSize(len);
            const cls = slotClass(slot);
            if (free_lists[cls]) |node| {
                free_lists[cls] = node.next;
                return @ptrCast(node);
            }
            return request_arena.allocator().rawAlloc(slot, .@"16", ret_addr);
        }
        return wasm_budget.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const old_in = inArena(memory.len, alignment);
        const new_in = inArena(new_len, alignment);
        if (old_in != new_in) return false;
        if (old_in) {
            return slotSize(memory.len) == slotSize(new_len);
        }
        return wasm_budget.allocator().rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        if (inArena(memory.len, alignment)) {
            const slot = slotSize(memory.len);
            const cls = slotClass(slot);
            const node: *FreeNode = @ptrCast(@alignCast(memory.ptr));
            node.next = free_lists[cls];
            free_lists[cls] = node;
            return;
        }
        wasm_budget.allocator().rawFree(memory, alignment, ret_addr);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator() std.mem.Allocator {
        return .{
            .ptr = @ptrCast(&instance),
            .vtable = &vtable,
        };
    }
};

/// Allocates `len` bytes inside the 64 MiB WASM memory budget.
export fn skive_alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = wasm_budget.allocator().alloc(u8, len) catch return null;
    return slice.ptr;
}

/// Frees a buffer previously allocated by `skive_alloc` or returned by `skive_extract_*`.
export fn skive_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0 or p == emptySentinelPtr()) return;
    wasm_budget.allocator().free(p[0..len]);
}

/// Parses the PDF header version (`major * 10 + minor`), or `-1` on error.
export fn skive_parse_header(ptr: ?[*]const u8, len: usize) i32 {
    const bytes_ptr = ptr orelse return -1;
    const ver = skive.parseHeader(bytes_ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}

/// Transfers ownership of `buf` (allocated by `WasmRequestAllocator`) to the caller so
/// `skive_free` can release it from `wasm_budget`, or frees it on size-only queries (`out_ptr == null`).
/// On `SKIVE_OK` with `buf.len == 0`, sets `*out_ptr` to `emptySentinelPtr()` (non-zero address).
fn transferToCaller(req_alloc: std.mem.Allocator, buf: *[]u8, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    const len = buf.len;
    if (out_ptr) |op| {
        if (len == 0) {
            if (out_len) |ol| ol.* = 0;
            op.* = emptySentinelPtr();
            return 0;
        }
        if (len > arena_max_alloc) {
            // Allocated directly in `wasm_budget` with byte alignment — zero-copy transfer!
            if (out_len) |ol| ol.* = len;
            op.* = buf.ptr;
            buf.* = &.{};
            return 0;
        }
        // Small slice (`<= 4 KiB`) inside `request_arena`: promote to `wasm_budget` before arena reset.
        const owned = wasm_budget.allocator().alloc(u8, len) catch {
            req_alloc.free(buf.*);
            buf.* = &.{};
            return 5; // memory_budget_exceeded
        };
        @memcpy(owned, buf.*);
        req_alloc.free(buf.*);
        buf.* = &.{};
        if (out_len) |ol| ol.* = len;
        op.* = owned.ptr;
        return 0;
    }

    if (out_len) |ol| ol.* = len;
    if (len > 0) {
        req_alloc.free(buf.*);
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

const ExtractMode = enum { utf8, markdown, json };

fn extractFromSource(
    mode: ExtractMode,
    source: skive.ByteSource,
    flags: u32,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    const opts = skive.ExtractOptions{
        .threads = 1,
        .mem_budget_bytes = 0,
        .born_digital_only = (flags & SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY) != 0,
        .include_spans = (flags & SKIVE_EXTRACT_FLAG_NO_SPANS) == 0,
    };
    defer WasmRequestAllocator.reset();
    const alloc = WasmRequestAllocator.allocator();

    switch (mode) {
        .utf8 => {
            var res = skive.extractUtf8(alloc, source, opts) catch |err| return mapWasmError(err);
            defer res.deinit(alloc);
            return transferToCaller(alloc, &res.utf8, out_ptr, out_len);
        },
        .markdown => {
            var md = skive.extractMarkdownText(alloc, source, opts) catch |err| return mapWasmError(err);
            defer if (md.len > 0) alloc.free(md);
            return transferToCaller(alloc, &md, out_ptr, out_len);
        },
        .json => {
            var json = skive.extractJson(alloc, source, opts) catch |err| return mapWasmError(err);
            defer if (json.len > 0) alloc.free(json);
            return transferToCaller(alloc, &json, out_ptr, out_len);
        },
    }
}

fn extractMemory(
    mode: ExtractMode,
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
    flags: u32,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;
    const bytes_ptr = pdf_ptr orelse return 1;
    if ((flags & ~valid_extract_flags_mask) != 0) return 1;
    if (mode != .json and (flags & SKIVE_EXTRACT_FLAG_NO_SPANS) != 0) return 1;
    if (pdf_len == 0) return 2;
    return extractFromSource(mode, skive.ByteSource.fromMemory(bytes_ptr[0..pdf_len]), flags, out_ptr, out_len);
}

fn extractPaged(
    mode: ExtractMode,
    pdf_len: u64,
    flags: u32,
    out_ptr: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    if (out_ptr) |op| op.* = null;
    if (out_len) |ol| ol.* = 0;
    if ((flags & ~valid_extract_flags_mask) != 0) return 1;
    if (mode != .json and (flags & SKIVE_EXTRACT_FLAG_NO_SPANS) != 0) return 1;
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
    return extractFromSource(mode, source, flags, out_ptr, out_len);
}

export fn skive_extract_utf8_opts(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractMemory(.utf8, pdf_ptr, pdf_len, out_ptr, out_len, flags);
}

export fn skive_extract_utf8(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractMemory(.utf8, pdf_ptr, pdf_len, out_ptr, out_len, 0);
}

export fn skive_extract_markdown_opts(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractMemory(.markdown, pdf_ptr, pdf_len, out_ptr, out_len, flags);
}

export fn skive_extract_markdown(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractMemory(.markdown, pdf_ptr, pdf_len, out_ptr, out_len, 0);
}

export fn skive_extract_json_opts(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractMemory(.json, pdf_ptr, pdf_len, out_ptr, out_len, flags);
}

export fn skive_extract_json(pdf_ptr: ?[*]const u8, pdf_len: usize, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractMemory(.json, pdf_ptr, pdf_len, out_ptr, out_len, 0);
}

export fn skive_extract_paged_utf8_opts(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractPaged(.utf8, pdf_len, flags, out_ptr, out_len);
}

export fn skive_extract_paged_utf8(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractPaged(.utf8, pdf_len, 0, out_ptr, out_len);
}

export fn skive_extract_paged_markdown_opts(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractPaged(.markdown, pdf_len, flags, out_ptr, out_len);
}

export fn skive_extract_paged_markdown(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractPaged(.markdown, pdf_len, 0, out_ptr, out_len);
}

export fn skive_extract_paged_json_opts(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize, flags: u32) i32 {
    return extractPaged(.json, pdf_len, flags, out_ptr, out_len);
}

export fn skive_extract_paged_json(pdf_len: u64, out_ptr: ?*?[*]u8, out_len: ?*usize) i32 {
    return extractPaged(.json, pdf_len, 0, out_ptr, out_len);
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
        error.OutOfMemory, error.MemoryBudgetExceeded, error.StreamTooLarge, error.StreamTooLong, error.TooManyObjects => 5,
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
        error.InvalidCiphertext,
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
