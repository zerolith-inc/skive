const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core/core.zig");
const crypto = @import("../crypto/crypto.zig");
const filter = @import("../filter/filter.zig");
const font = @import("../font/font.zig");
const content = @import("../content/content.zig");
const tape_mod = @import("../content/tape.zig");

pub const resources = @import("resources.zig");
pub const text = @import("text.zig");

pub const FilterStreamDecoder = resources.FilterStreamDecoder;
pub const CryptoAdapter = resources.CryptoAdapter;
pub const ResourceTable = resources.ResourceTable;
pub const PageResolver = text.PageResolver;
pub const PageResult = text.PageResult;
pub const PageTape = tape_mod.PageTape;

const TapeBuilder = tape_mod.PageTapeBuilder(*PageResolver);

pub const ExtractOptions = struct {
    /// Worker thread count on native targets (`wasm32` always runs single-threaded).
    threads: u32 = 1,
    /// Hard memory ceiling in bytes (`0` = unbounded).
    mem_budget_bytes: usize = 0,
    /// Optional password for encrypted PDFs (empty string unlocks R2-R6 permission-locked PDFs).
    password: []const u8 = "",
    /// Maximum decompressed bytes per individual stream.
    max_stream_bytes: usize = 64 * 1024 * 1024,
    /// Maximum cumulative decompressed bytes across the document.
    max_doc_decompressed_bytes: usize = 512 * 1024 * 1024,
};

pub const ExtractStats = struct {
    pages_processed: u64 = 0,
    glyphs_extracted: u64 = 0,
    streams_decompressed_bytes: u64 = 0,
    needs_ocr_pages: u64 = 0,
    peak_arena_bytes: u64 = 0,
};

pub const ExtractResult = struct {
    utf8: []u8,
    stats: ExtractStats,

    pub fn deinit(self: *ExtractResult, gpa: std.mem.Allocator) void {
        gpa.free(self.utf8);
        self.utf8 = &.{};
    }
};

/// Lock-free thread-safe budget allocator for multi-threaded Phase 3 page workers.
/// Tracks global `current_bytes` and `peak_bytes` using atomics with zero locks.
const AtomicBudgetAllocator = struct {
    backing: std.mem.Allocator,
    limit_bytes: usize,
    current_bytes: std.atomic.Value(usize),
    peak_bytes: std.atomic.Value(usize),

    fn init(backing: std.mem.Allocator, limit_bytes: usize) AtomicBudgetAllocator {
        return .{
            .backing = backing,
            .limit_bytes = limit_bytes,
            .current_bytes = std.atomic.Value(usize).init(0),
            .peak_bytes = std.atomic.Value(usize).init(0),
        };
    }

    fn allocator(self: *AtomicBudgetAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn peakBytes(self: *const AtomicBudgetAllocator) usize {
        return self.peak_bytes.load(.monotonic);
    }

    fn tryReserve(self: *AtomicBudgetAllocator, delta: usize) bool {
        var cur = self.current_bytes.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, cur, delta) catch return false;
            if (self.limit_bytes > 0 and next > self.limit_bytes) return false;
            if (self.current_bytes.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                var peak = self.peak_bytes.load(.monotonic);
                while (next > peak) {
                    if (self.peak_bytes.cmpxchgWeak(peak, next, .monotonic, .monotonic)) |actual_peak| {
                        peak = actual_peak;
                    } else {
                        break;
                    }
                }
                return true;
            }
        }
    }

    fn release(self: *AtomicBudgetAllocator, delta: usize) void {
        var cur = self.current_bytes.load(.monotonic);
        while (true) {
            const next = cur -| delta;
            if (self.current_bytes.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                return;
            }
        }
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *AtomicBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (!self.tryReserve(len)) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse {
            self.release(len);
            return null;
        };
        return ptr;
    }

    fn resizeFn(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *AtomicBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (!self.tryReserve(delta)) return false;
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) {
                self.release(delta);
                return false;
            }
            return true;
        } else {
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.release(memory.len - new_len);
            return true;
        }
    }

    fn remapFn(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *AtomicBudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (!self.tryReserve(delta)) return null;
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse {
                self.release(delta);
                return null;
            };
            return ptr;
        } else {
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.release(memory.len - new_len);
            return ptr;
        }
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *AtomicBudgetAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.release(memory.len);
    }
};

/// Opens a PDF document with `src/filter` stream decompression and `src/crypto`
/// empty-password (R2-R6) decryption, then builds the flat page tree.
pub const OpenedDocument = struct {
    doc: core.Document,
    stream_decoder: *FilterStreamDecoder,
    crypto_adapter: ?*CryptoAdapter,
    allocator: std.mem.Allocator,

    pub fn open(
        allocator: std.mem.Allocator,
        source: core.ByteSource,
        opts: ExtractOptions,
    ) anyerror!OpenedDocument {
        const sdec = try allocator.create(FilterStreamDecoder);
        errdefer allocator.destroy(sdec);
        sdec.* = .{
            .max_stream_bytes = opts.max_stream_bytes,
            .max_doc_bytes = opts.max_doc_decompressed_bytes,
        };

        var doc = try core.Document.openContainer(allocator, source, .{
            .stream_decoder = sdec.streamDecoder(),
        });
        errdefer doc.close();

        var cadapter_ptr: ?*CryptoAdapter = null;
        errdefer if (cadapter_ptr) |p| allocator.destroy(p);

        if (try CryptoAdapter.initFromDocument(&doc, allocator, opts.password)) |cadapter| {
            const ptr = try allocator.create(CryptoAdapter);
            ptr.* = cadapter;
            cadapter_ptr = ptr;
            doc.setDecryptor(ptr.decryptor());
        }

        try doc.buildPageTree();

        return .{
            .doc = doc,
            .stream_decoder = sdec,
            .crypto_adapter = cadapter_ptr,
            .allocator = allocator,
        };
    }

    pub fn close(self: *OpenedDocument) void {
        self.doc.close();
        if (self.crypto_adapter) |p| self.allocator.destroy(p);
        self.allocator.destroy(self.stream_decoder);
    }
};

/// Extracts deterministic UTF-8 text from `source` via the 3-phase lock-free pipeline:
///   1. Phase 1: Scan pages' `/Resources` chains & Form XObjects for unique font `ObjRef`s.
///   2. Phase 2: Build immutable `ResourceTable`.
///   3. Phase 3: Execute pages lock-free with worker-owned `PageScratch` reset between pages,
///      concatenating results strictly in `0..page_count` order.
///
/// The returned `ExtractResult.utf8` is allocated from `gpa`; internal work honors `opts.mem_budget_bytes`.
pub fn extractUtf8(
    gpa: std.mem.Allocator,
    source: core.ByteSource,
    opts: ExtractOptions,
) anyerror!ExtractResult {
    var budget = AtomicBudgetAllocator.init(gpa, opts.mem_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try OpenedDocument.open(work_alloc, source, opts);
    defer opened.close();

    var res_table = try ResourceTable.buildForDocument(&opened.doc, work_alloc);
    defer res_table.deinit();

    const page_count = opened.doc.pageCount();
    const effective_threads: usize = if (builtin.target.cpu.arch == .wasm32)
        1
    else
        @min(@max(@as(usize, opts.threads), 1), @max(page_count, 1));

    var final_buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer final_buf.deinit(gpa);

    var stats = ExtractStats{
        .pages_processed = page_count,
    };

    if (page_count == 0) {
        stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
        stats.peak_arena_bytes = budget.peakBytes();
        return .{
            .utf8 = try final_buf.toOwnedSlice(gpa),
            .stats = stats,
        };
    }

    if (effective_threads <= 1 or builtin.target.cpu.arch == .wasm32) {
        var scratch = opened.doc.createScratch(work_alloc);
        defer scratch.deinit();

        for (opened.doc.pages) |page| {
            scratch.reset();
            const pr = try extractSinglePage(&opened.doc, &res_table, &scratch, work_alloc, page);
            defer work_alloc.free(pr.text);
            try final_buf.appendSlice(gpa, pr.text);
            stats.glyphs_extracted += pr.glyphs_extracted;
            if (pr.needs_ocr) stats.needs_ocr_pages += 1;
        }
    } else {
        try runParallelPages(
            &opened.doc,
            &res_table,
            work_alloc,
            gpa,
            effective_threads,
            &final_buf,
            &stats,
        );
    }

    stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
    stats.peak_arena_bytes = budget.peakBytes();

    return .{
        .utf8 = try final_buf.toOwnedSlice(gpa),
        .stats = stats,
    };
}

fn runParallelPages(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    work_alloc: std.mem.Allocator,
    out_gpa: std.mem.Allocator,
    num_workers: usize,
    final_buf: *std.ArrayListUnmanaged(u8),
    stats: *ExtractStats,
) anyerror!void {
    const page_count = doc.pageCount();
    const results = try work_alloc.alloc(?PageResult, page_count);
    defer {
        for (results) |maybe_pr| {
            if (maybe_pr) |pr| work_alloc.free(pr.text);
        }
        work_alloc.free(results);
    }
    @memset(results, null);

    const WorkerCtx = struct {
        doc: *const core.Document,
        res_table: *const ResourceTable,
        work_alloc: std.mem.Allocator,
        results: []?PageResult,
        start_page: usize,
        end_page: usize,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            var scratch = self.doc.createScratch(self.work_alloc);
            defer scratch.deinit();

            var p = self.start_page;
            while (p < self.end_page) : (p += 1) {
                scratch.reset();
                const pr = extractSinglePage(
                    self.doc,
                    self.res_table,
                    &scratch,
                    self.work_alloc,
                    self.doc.pages[p],
                ) catch |e| {
                    self.err = e;
                    return;
                };
                self.results[p] = pr;
            }
        }
    };

    const workers = try work_alloc.alloc(WorkerCtx, num_workers);
    defer work_alloc.free(workers);

    const threads_buf = try work_alloc.alloc(?std.Thread, num_workers - 1);
    defer work_alloc.free(threads_buf);
    @memset(threads_buf, null);

    const chunk = (page_count + num_workers - 1) / num_workers;
    for (0..num_workers) |w| {
        const start = @min(w * chunk, page_count);
        const end = @min(start + chunk, page_count);
        workers[w] = .{
            .doc = doc,
            .res_table = res_table,
            .work_alloc = work_alloc,
            .results = results,
            .start_page = start,
            .end_page = end,
        };
    }

    var spawned: usize = 0;
    errdefer {
        for (threads_buf[0..spawned]) |*maybe_t| {
            if (maybe_t.*) |t| {
                t.join();
                maybe_t.* = null;
            }
        }
    }

    for (1..num_workers) |w| {
        if (workers[w].start_page >= workers[w].end_page) continue;
        threads_buf[w - 1] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&workers[w]});
        spawned = w;
    }

    // Run worker 0 on the calling thread.
    workers[0].run();

    for (threads_buf) |*maybe_t| {
        if (maybe_t.*) |t| {
            t.join();
            maybe_t.* = null;
        }
    }
    spawned = 0;

    // Propagate first worker error deterministically.
    for (workers) |w| {
        if (w.err) |e| return e;
    }

    // Concatenate strictly in 0..page_count order for bit-exact determinism.
    var total_len: usize = 0;
    for (results) |maybe_pr| {
        if (maybe_pr) |pr| total_len += pr.text.len;
    }
    try final_buf.ensureUnusedCapacity(out_gpa, total_len);

    for (results) |maybe_pr| {
        if (maybe_pr) |pr| {
            final_buf.appendSliceAssumeCapacity(pr.text);
            stats.glyphs_extracted += pr.glyphs_extracted;
            if (pr.needs_ocr) stats.needs_ocr_pages += 1;
        }
    }
}

/// Executes page `page_idx` into a flat arena-backed `PageTape` allocated from `scratch.allocator()`.
/// Returned slices live in `scratch.allocator()` and remain valid until the caller resets `scratch`.
pub fn extractPageTape(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    page_idx: usize,
) anyerror!PageTape {
    if (page_idx >= doc.pages.len) return error.InvalidPageIndex;
    const page = doc.pages[page_idx];
    var resolver = try PageResolver.init(doc, res_table, scratch, page);
    var builder = TapeBuilder.init(scratch.allocator(), &resolver, text.visiblePageBox(page));
    try runPageIntoBuilder(doc, res_table, scratch, page, &builder);
    return builder.finish();
}

fn runPageIntoBuilder(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    page: core.PageMeta,
    builder: *TapeBuilder,
) anyerror!void {
    if (page.contents) |contents_val| {
        builder.setSourceStream(primaryContentStreamRef(contents_val, page.ref));
        const stream_bytes = try collectPageContentBytes(doc, scratch, contents_val);
        if (stream_bytes.len > 0) {
            var exec = content.Executor(TapeBuilder).init(scratch.allocator(), builder);
            defer exec.deinit();
            try exec.execute(stream_bytes);
        }
    }

    if (page.ref.num != 0 and res_table.pageHasTextAnnots(page.index.toInt())) {
        try executePageAnnotations(doc, scratch, builder, page.ref);
    }
}

fn primaryContentStreamRef(contents_val: core.Value, fallback: core.ObjRef) core.ObjRef {
    return switch (contents_val) {
        .indirect => |ref| ref,
        .array => |arr| if (arr.len > 0 and arr[0] == .indirect) arr[0].indirect else fallback,
        else => fallback,
    };
}

fn extractSinglePage(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
) anyerror!PageResult {
    var resolver = try PageResolver.init(doc, res_table, scratch, page);
    resolver.skip_vector_forms = true;
    var builder = TapeBuilder.init(scratch.allocator(), &resolver, text.visiblePageBox(page));
    try runPageIntoBuilder(doc, res_table, scratch, page, &builder);

    // If a page has fewer than 50 non-whitespace glyphs and skipped vector-only Form XObjects,
    // re-run with full vector/image collection so `PageTriage` stays 100% exact.
    if (resolver.skipped_vector_forms and builder.non_ws_glyph_count < 50) {
        scratch.reset();
        resolver = try PageResolver.init(doc, res_table, scratch, page);
        builder = TapeBuilder.init(scratch.allocator(), &resolver, text.visiblePageBox(page));
        try runPageIntoBuilder(doc, res_table, scratch, page, &builder);
    }

    const tape = try builder.finish();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(out_alloc);
    try tape.emitText(out_alloc, &out);

    const triage = tape.computeTriage();
    return .{
        .text = try out.toOwnedSlice(out_alloc),
        .glyphs_extracted = tape.glyphCount(),
        .triage = triage,
        .needs_ocr = triage != .born_digital,
    };
}

/// Walks visible page `/Annots` and executes each annotation's normal appearance (`/AP -> /N`)
/// Form XObject stream positioned into `/Rect` per ISO 32000-1 §12.5.5.
fn executePageAnnotations(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    builder: *TapeBuilder,
    page_ref: core.ObjRef,
) anyerror!void {
    const page_val = doc.resolveObject(scratch, page_ref) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    const page_dict = page_val.asDict() orelse return;
    const annots_entry = page_dict.get(.Annots) orelse return;
    const annots_val = doc.resolveIndirect(scratch, annots_entry) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    const annots_arr = annots_val.asArray() orelse return;
    if (annots_arr.len == 0) return;

    // Lazily resolved `/Catalog -> /AcroForm` (`/DR` fallback + `/NeedAppearances` flag).
    var acro_checked = false;
    var acro_dr_dict: ?core.DictView = null;
    var need_appearances = false;

    for (annots_arr) |annot_item| {
        if (annot_item == .indirect and doc.isLinkAnnotWithoutAp(scratch, annot_item.indirect)) {
            continue;
        }
        const annot_val = doc.resolveIndirect(scratch, annot_item) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const annot_dict = annot_val.asDict() orelse continue;

        const ap_entry_opt = annot_dict.get(.AP);
        const is_widget = annot_dict.getName(.Subtype) == .Widget;
        if (ap_entry_opt == null and !is_widget) continue;

        // Skip Hidden (bit 2 = 0x02) and NoView (bit 6 = 0x20) annotations.
        if (annot_dict.get(.F)) |f_val| {
            const f_direct = doc.resolveIndirect(scratch, f_val) catch .null_val;
            if (f_direct.asInt()) |flags| {
                if ((flags & 0x22) != 0) continue;
            }
        }

        const rect_entry = annot_dict.get(.Rect) orelse continue;
        const rect = parseRectValue(doc, scratch, rect_entry) orelse continue;
        if (rect.isEmpty()) continue;

        const glyphs_before = builder.glyphs_extracted;
        var has_ap_stream = false;

        if (ap_entry_opt) |ap_entry| ap_blk: {
            const ap_val = doc.resolveIndirect(scratch, ap_entry) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => break :ap_blk,
            };
            const ap_dict = ap_val.asDict() orelse break :ap_blk;
            const n_entry = ap_dict.get(.N) orelse break :ap_blk;

            var target_entry: core.Value = n_entry;
            const n_val = doc.resolveIndirect(scratch, n_entry) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => break :ap_blk,
            };
            const ap_stream: core.StreamRef = switch (n_val) {
                .stream => |s| s,
                .dict => |state_dict| blk: {
                    const as_val = annot_dict.get(.AS) orelse break :ap_blk;
                    const as_direct = doc.resolveIndirect(scratch, as_val) catch break :ap_blk;
                    const as_nid = as_direct.asName() orelse break :ap_blk;
                    const chosen = state_dict.get(as_nid) orelse break :ap_blk;
                    target_entry = chosen;
                    const chosen_val = doc.resolveIndirect(scratch, chosen) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => break :ap_blk,
                    };
                    break :blk chosen_val.asStream() orelse break :ap_blk;
                },
                else => break :ap_blk,
            };

            has_ap_stream = true;
            const ap_obj_key: u64 = if (target_entry == .indirect) target_entry.indirect.toKey() else 0;
            const stream_bytes = builder.resolver.decodeCachedFormStream(ap_obj_key, ap_stream) catch |err| switch (err) {
                error.OutOfMemory, error.StreamTooLarge => return err,
                else => break :ap_blk,
            };
            if (stream_bytes.len == 0) break :ap_blk;

            const form_matrix = if (ap_stream.dict.get(.Matrix)) |m_val|
                parseMatrixValue(doc, scratch, m_val) orelse content.Matrix.identity
            else
                content.Matrix.identity;
            const form_bbox = if (ap_stream.dict.get(.BBox)) |b_val|
                parseRectValue(doc, scratch, b_val)
            else
                null;

            // ISO 32000-1 §12.5.5: transform Form /BBox by /Matrix, then scale & translate into /Rect.
            const placement_matrix: content.Matrix = blk: {
                if (form_bbox) |bbox| {
                    if (!bbox.isEmpty()) {
                        const tbox = form_matrix.transformRect(bbox);
                        if (!tbox.isEmpty()) {
                            const sx = rect.width() / tbox.width();
                            const sy = rect.height() / tbox.height();
                            const tx = rect.x0 - sx * tbox.x0;
                            const ty = rect.y0 - sy * tbox.y0;
                            const fit = content.Matrix.init(sx, 0.0, 0.0, sy, tx, ty);
                            break :blk content.Matrix.multiply(form_matrix, fit);
                        }
                    }
                }
                break :blk content.Matrix.multiply(form_matrix, content.Matrix.translation(rect.x0, rect.y0));
            };

            var scope_dicts_buf: [2]core.DictView = undefined;
            var scope_dicts_len: usize = 0;
            if (ap_stream.dict.get(.Resources)) |fres_val| {
                const fres_direct = doc.resolveIndirect(scratch, fres_val) catch .null_val;
                if (fres_direct.asDict()) |d| {
                    scope_dicts_buf[scope_dicts_len] = d;
                    scope_dicts_len += 1;
                }
            }
            if (!acro_checked) {
                acro_checked = true;
                const info = resolveAcroFormInfo(doc, scratch);
                acro_dr_dict = info.dr;
                need_appearances = info.need_appearances;
            }
            if (acro_dr_dict) |dr| {
                scope_dicts_buf[scope_dicts_len] = dr;
                scope_dicts_len += 1;
            }

            const scope_token = if (scope_dicts_len > 0)
                try builder.resolver.registerScopeDicts(scope_dicts_buf[0..scope_dicts_len])
            else
                0;

            if (target_entry == .indirect) {
                builder.pending_form_ref = target_entry.indirect;
            }
            builder.pushResourceScope(scope_token);
            defer builder.popResourceScope();

            var exec = content.Executor(TapeBuilder).init(scratch.allocator(), builder);
            defer exec.deinit();
            exec.states.current.ctm = placement_matrix;
            exec.states.current.clip.intersectRect(rect);
            try exec.execute(stream_bytes);
        }

        // ISO 32000-1 §12.7.2: For visible /Widget annotations with no /AP (or empty /AP when
        // /AcroForm /NeedAppearances is true), synthesize text from pushbutton /MK /CA or text field /V.
        if (annot_dict.getName(.Subtype) == .Widget) {
            if (!acro_checked) {
                acro_checked = true;
                const info = resolveAcroFormInfo(doc, scratch);
                acro_dr_dict = info.dr;
                need_appearances = info.need_appearances;
            }
            if (!has_ap_stream or (need_appearances and builder.glyphs_extracted == glyphs_before)) {
                try emitWidgetFallbackText(doc, scratch, builder, annot_dict, rect);
            }
        }
    }
}

const AcroFormInfo = struct {
    dr: ?core.DictView = null,
    need_appearances: bool = false,
};

fn resolveAcroFormInfo(doc: *const core.Document, scratch: *core.PageScratch) AcroFormInfo {
    const root_entry = doc.trailer.get(.Root) orelse return .{};
    const root_val = doc.resolveIndirect(scratch, root_entry) catch return .{};
    const root_dict = root_val.asDict() orelse return .{};
    const af_entry = root_dict.get(.AcroForm) orelse return .{};
    const af_val = doc.resolveIndirect(scratch, af_entry) catch return .{};
    const af_dict = af_val.asDict() orelse return .{};

    var info = AcroFormInfo{};
    if (af_dict.get(.DR)) |dr_entry| {
        const dr_val = doc.resolveIndirect(scratch, dr_entry) catch .null_val;
        info.dr = dr_val.asDict();
    }
    if (af_dict.get(.NeedAppearances)) |na_entry| {
        const na_val = doc.resolveIndirect(scratch, na_entry) catch .null_val;
        info.need_appearances = na_val.asBool() orelse false;
    }
    return info;
}

fn lookupInheritedFieldEntry(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    annot_dict: core.DictView,
    key_name: []const u8,
) ?core.Value {
    var cur = annot_dict;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        if (scratch.local_names.lookup(key_name)) |nid| {
            if (cur.get(nid)) |v| return v;
        }
        const p_entry = cur.get(.Parent) orelse return null;
        const p_val = doc.resolveIndirect(scratch, p_entry) catch return null;
        cur = p_val.asDict() orelse return null;
    }
    return null;
}

fn emitWidgetFallbackText(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    builder: *TapeBuilder,
    annot_dict: core.DictView,
    rect: content.Rect,
) anyerror!void {
    const ft_val = lookupInheritedFieldEntry(doc, scratch, annot_dict, "FT") orelse return;
    const ft_direct = doc.resolveIndirect(scratch, ft_val) catch return;
    const ft_nid = ft_direct.asName() orelse return;
    const ft_str = scratch.local_names.resolve(ft_nid) orelse return;

    var raw_bytes: ?[]const u8 = null;
    if (std.mem.eql(u8, ft_str, "Btn")) {
        const ff_i64: i64 = blk: {
            const ff_v = lookupInheritedFieldEntry(doc, scratch, annot_dict, "Ff") orelse break :blk 0;
            const ff_d = doc.resolveIndirect(scratch, ff_v) catch break :blk 0;
            break :blk ff_d.asInt() orelse 0;
        };
        // Bit 17 (0x10000) = Pushbutton; caption lives in /MK -> /CA.
        if ((ff_i64 & 0x10000) != 0) {
            if (scratch.local_names.lookup("MK")) |mk_nid| {
                if (annot_dict.get(mk_nid)) |mk_entry| {
                    const mk_val = doc.resolveIndirect(scratch, mk_entry) catch .null_val;
                    if (mk_val.asDict()) |mk_dict| {
                        if (scratch.local_names.lookup("CA")) |ca_nid| {
                            if (mk_dict.get(ca_nid)) |ca_entry| {
                                const ca_val = doc.resolveIndirect(scratch, ca_entry) catch .null_val;
                                if (ca_val.asString()) |s| raw_bytes = s.bytes;
                            }
                        }
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, ft_str, "Tx")) {
        if (lookupInheritedFieldEntry(doc, scratch, annot_dict, "V")) |v_entry| {
            const v_val = doc.resolveIndirect(scratch, v_entry) catch .null_val;
            if (v_val.asString()) |s| raw_bytes = s.bytes;
        }
    }

    const raw = raw_bytes orelse return;
    if (raw.len == 0) return;
    const utf8 = try content.decodePdfTextString(scratch.allocator(), raw);
    if (utf8.len == 0) return;

    const fs: f32 = @floatCast(@min(@max(rect.height() * 0.6, 8.0), 14.0));
    try builder.onGlyph(.{
        .utf8 = utf8,
        .code = 0,
        .cid = 0,
        .bbox = rect.toF32Array(),
        .origin_x = @floatCast(rect.x0),
        .origin_y = @floatCast(rect.y0),
        .end_x = @floatCast(rect.x1),
        .end_y = @floatCast(rect.y0),
        .font_size = fs,
        .space_width = fs * 0.25,
        .writing_mode = .horizontal,
        .unmapped = false,
        .render_mode = 0,
        .clipped = false,
        .is_actual_text = true,
    });
}

fn parseRectValue(doc: *const core.Document, scratch: *core.PageScratch, val: core.Value) ?content.Rect {
    const direct = doc.resolveIndirect(scratch, val) catch return null;
    const arr = direct.asArray() orelse return null;
    if (arr.len < 4) return null;
    var vals: [4]f64 = undefined;
    for (0..4) |k| {
        const elem = doc.resolveIndirect(scratch, arr[k]) catch return null;
        vals[k] = elem.asNumber() orelse return null;
    }
    return content.Rect.fromArray(vals);
}

fn parseMatrixValue(doc: *const core.Document, scratch: *core.PageScratch, val: core.Value) ?content.Matrix {
    const direct = doc.resolveIndirect(scratch, val) catch return null;
    const arr = direct.asArray() orelse return null;
    if (arr.len < 6) return null;
    var vals: [6]f64 = undefined;
    for (0..6) |k| {
        const elem = doc.resolveIndirect(scratch, arr[k]) catch return null;
        vals[k] = elem.asNumber() orelse return null;
    }
    return .{ .m = vals };
}

/// Resolves a page's `/Contents` (single stream or array of streams) into a contiguous
/// slice in `scratch.allocator()`, inserting `\n` between concatenated array streams.
fn collectPageContentBytes(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    contents_val: core.Value,
) anyerror![]const u8 {
    const resolved = doc.resolveIndirect(scratch, contents_val) catch |err| switch (err) {
        error.OutOfMemory, error.StreamTooLarge => return err,
        else => return &.{},
    };

    switch (resolved) {
        .stream => |st| {
            return doc.decodeStream(scratch, st) catch |err| switch (err) {
                error.OutOfMemory, error.StreamTooLarge => return err,
                else => return &.{},
            };
        },
        .array => |arr| {
            if (arr.len == 0) return &.{};
            if (arr.len == 1) {
                const elem = doc.resolveIndirect(scratch, arr[0]) catch |err| switch (err) {
                    error.OutOfMemory, error.StreamTooLarge => return err,
                    else => return &.{},
                };
                if (elem.asStream()) |st| {
                    return doc.decodeStream(scratch, st) catch |err| switch (err) {
                        error.OutOfMemory, error.StreamTooLarge => return err,
                        else => return &.{},
                    };
                }
                return &.{};
            }

            var combined: std.ArrayListUnmanaged(u8) = .empty;
            const a = scratch.allocator();
            for (arr) |item| {
                const elem = doc.resolveIndirect(scratch, item) catch |err| switch (err) {
                    error.OutOfMemory, error.StreamTooLarge => return err,
                    else => continue,
                };
                const st = elem.asStream() orelse continue;
                const decoded = doc.decodeStream(scratch, st) catch |err| switch (err) {
                    error.OutOfMemory, error.StreamTooLarge => return err,
                    else => continue,
                };
                if (combined.items.len > 0) {
                    try combined.append(a, '\n');
                }
                try combined.appendSlice(a, decoded);
            }
            return combined.items;
        },
        else => return &.{},
    }
}

comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(resources);
    std.testing.refAllDecls(text);
    std.testing.refAllDecls(tape_mod);
}

// =============================================================================
// Unit tests
// =============================================================================

fn buildMultiPageSyntheticPdf(allocator: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();

    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");

    const page_streams = [_][]const u8{
        // Page 1: word gap, line break, pseudo-bold duplicate ("H" drawn twice 0.2pt apart), and clip culling.
        "BT /F1 12 Tf 72 720 Td (Hello) Tj 0.2 0 Td (H) Tj 40 0 Td (World) Tj 0 -18 Td (Line2) Tj ET\n" ++
            "q 0 0 100 100 re W n BT /F1 12 Tf 10 10 Td (Vis) Tj 300 300 Td (Hid) Tj ET Q\n",
        // Page 2: Form XObject + ActualText.
        "BT /F1 12 Tf 72 720 Td /Span << /ActualText (fi) >> BDC (X) Tj EMC ET\n/Fm1 Do\n",
        // Page 3: ToUnicode CJK Japanese text.
        "BT /F2 12 Tf 72 720 Td <00010002> Tj ET\n",
        // Page 4: Image-only scan (needs_ocr_pages += 1).
        "q 500 0 0 700 50 50 cm /Im1 Do Q\n",
    };

    const tounicode_cmap =
        "/CIDInit /ProcSet findresource begin\n" ++
        "12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n" ++
        "2 beginbfchar\n<0001> <65E5>\n<0002> <672C>\nendbfchar\n" ++
        "endcmap end end\n";

    const form_stream = "BT /F1 12 Tf 72 680 Td (FromForm) Tj ET";

    // Objects:
    // 1: Catalog
    // 2: Pages
    // 3..6: Page 1..4
    // 7..10: Contents 1..4
    // 11: Font F1 (Type1 Helvetica)
    // 12: Font F2 (Type0 CIDFont + ToUnicode 13 + Descendant 14)
    // 13: ToUnicode stream
    // 14: CIDFontType2 descendant
    // 15: Form XObject Fm1
    // 16: Image XObject Im1
    var offsets: [17]usize = .{0} ** 17;

    offsets[1] = aw.written().len;
    try w.writeAll("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");

    offsets[2] = aw.written().len;
    try w.writeAll(
        "2 0 obj\n<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 " ++
            "/MediaBox [0 0 612 792] /Resources << /Font << /F1 11 0 R /F2 12 0 R >> " ++
            "/XObject << /Fm1 15 0 R /Im1 16 0 R >> >> >>\nendobj\n",
    );

    for (0..4) |p| {
        const page_obj = 3 + p;
        const cont_obj = 7 + p;
        offsets[page_obj] = aw.written().len;
        try w.print(
            "{d} 0 obj\n<< /Type /Page /Parent 2 0 R /Contents {d} 0 R >>\nendobj\n",
            .{ page_obj, cont_obj },
        );
    }

    for (page_streams, 0..) |ps, p| {
        const cont_obj = 7 + p;
        offsets[cont_obj] = aw.written().len;
        try w.print("{d} 0 obj\n<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{
            cont_obj,
            ps.len,
            ps,
        });
    }

    offsets[11] = aw.written().len;
    try w.writeAll("11 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>\nendobj\n");

    offsets[12] = aw.written().len;
    try w.writeAll("12 0 obj\n<< /Type /Font /Subtype /Type0 /BaseFont /TestCJK /Encoding /Identity-H /ToUnicode 13 0 R /DescendantFonts [14 0 R] >>\nendobj\n");

    offsets[13] = aw.written().len;
    try w.print("13 0 obj\n<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{
        tounicode_cmap.len,
        tounicode_cmap,
    });

    offsets[14] = aw.written().len;
    try w.writeAll("14 0 obj\n<< /Type /Font /Subtype /CIDFontType2 /BaseFont /TestCJK /DW 1000 >>\nendobj\n");

    offsets[15] = aw.written().len;
    try w.print(
        "15 0 obj\n<< /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Length {d} >>\nstream\n{s}\nendstream\nendobj\n",
        .{ form_stream.len, form_stream },
    );

    offsets[16] = aw.written().len;
    try w.writeAll("16 0 obj\n<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /Length 1 >>\nstream\nX\nendstream\nendobj\n");

    const xref_off = aw.written().len;
    try w.writeAll("xref\n0 17\n0000000000 65535 f \n");
    for (1..17) |idx| {
        try w.print("{d:0>10} 00000 n \n", .{offsets[idx]});
    }
    try w.print("trailer\n<< /Size 17 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});

    var list = aw.toArrayList();
    return list.toOwnedSlice(allocator);
}

test "3-phase extraction handles pseudo-bold dedup, clip culling, ActualText, Form XObject, CJK, and triage" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{
        .threads = 1,
        .mem_budget_bytes = 64 * 1024 * 1024,
    });
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(u64, 4), res.stats.pages_processed);
    try std.testing.expectEqual(@as(u64, 1), res.stats.needs_ocr_pages);
    try std.testing.expect(res.stats.glyphs_extracted > 0);
    try std.testing.expect(res.stats.peak_arena_bytes > 0);

    // Verify expected text fragments and absence of clipped text ("Hid") and duplicate "H"
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Hello World") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Line2") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Vis") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Hid") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "fi") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "FromForm") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "日本") != null);
}

test "extractUtf8 produces 100% identical SHA-256 across threads=1 and threads=4" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    var r1 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer r1.deinit(gpa);

    var r4 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4 });
    defer r4.deinit(gpa);

    var h1: [32]u8 = undefined;
    var h4: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(r1.utf8, &h1, .{});
    std.crypto.hash.sha2.Sha256.hash(r4.utf8, &h4, .{});

    try std.testing.expectEqualSlices(u8, &h1, &h4);
    try std.testing.expectEqualStrings(r1.utf8, r4.utf8);
    try std.testing.expectEqual(r1.stats.pages_processed, r4.stats.pages_processed);
    try std.testing.expectEqual(r1.stats.glyphs_extracted, r4.stats.glyphs_extracted);
    try std.testing.expectEqual(r1.stats.needs_ocr_pages, r4.stats.needs_ocr_pages);
}

test "pseudo-bold duplicate removal collapses <0.15 em overlap without dropping genuine double letters" {
    const gpa = std.testing.allocator;
    const pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj
        \\4 0 obj << /Length 79 >>
        \\stream
        \\BT /F1 12 Tf 72 720 Td (Ball) Tj 1 0 0 1 72.3 720 Tm (Ball) Tj ET
        \\endstream
        \\endobj
        \\5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj
        \\trailer << /Size 6 /Root 1 0 R >>
        \\%%EOF
    ;

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer res.deinit(gpa);

    // Genuine double 'l' in "Ball" is preserved; 0.3pt shifted duplicate "Ball" is collapsed!
    try std.testing.expectEqualStrings("Ball\x0C", res.utf8);
}

test "parallel extraction cleans up threads cleanly when a worker hits memory budget" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    // Tight budget forces OOM during parallel page execution without double-join crash or leaks.
    var budget_hit = false;
    var limit: usize = 512;
    while (limit <= 64 * 1024) : (limit *= 2) {
        if (extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{
            .threads = 4,
            .mem_budget_bytes = limit,
        })) |*res| {
            var owned = res.*;
            owned.deinit(gpa);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            budget_hit = true;
        }
    }
    try std.testing.expect(budget_hit);
}

test "Cluster 1: indirect /Font dictionary inside /Resources resolves dynamic font names" {
    const gpa = std.testing.allocator;
    const tounicode_cmap =
        "/CIDInit /ProcSet findresource begin\n" ++
        "12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<01> <3042>\nendbfchar\n" ++
        "endcmap end end\n";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    var offsets: [8]usize = .{0} ** 8;
    try w.writeAll("%PDF-1.7\n");
    offsets[1] = aw.written().len;
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    offsets[2] = aw.written().len;
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    offsets[3] = aw.written().len;
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font 4 0 R >> /Contents 5 0 R >> endobj\n");
    // Indirect /Font dict containing a dynamic (non-static) font name /MyIndirectFont1.
    offsets[4] = aw.written().len;
    try w.writeAll("4 0 obj << /MyIndirectFont1 6 0 R >> endobj\n");
    const cs = "BT /MyIndirectFont1 12 Tf 72 720 Td <01> Tj ET";
    offsets[5] = aw.written().len;
    try w.print("5 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
    offsets[6] = aw.written().len;
    try w.writeAll("6 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Custom /ToUnicode 7 0 R >> endobj\n");
    offsets[7] = aw.written().len;
    try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ tounicode_cmap.len, tounicode_cmap });
    const xref_off = aw.written().len;
    try w.writeAll("xref\n0 8\n0000000000 65535 f \n");
    for (1..8) |idx| {
        try w.print("{d:0>10} 00000 n \n", .{offsets[idx]});
    }
    try w.print("trailer << /Size 8 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("あ\x0C", res.utf8);
}

test "Root Cause 0: repeated Form XObject is cached and raw SFNT is not retained in ResourceTable" {
    const gpa = std.testing.allocator;

    // Build a synthetic SFNT padded with 128 KiB trailing dummy data (simulating large glyf table).
    const base_sfnt = try font.truetype.buildSyntheticTestSfnt(gpa);
    defer gpa.free(base_sfnt);
    const padded_len = base_sfnt.len + 128 * 1024;
    const padded_sfnt = try gpa.alloc(u8, padded_len);
    defer gpa.free(padded_sfnt);
    @memcpy(padded_sfnt[0..base_sfnt.len], base_sfnt);
    @memset(padded_sfnt[base_sfnt.len..], 0);

    // Flate-compress a Form XObject stream and invoke it 100 times on a single page.
    const form_plain = "BT /F1 12 Tf 72 700 Td (A) Tj ET";
    const form_flate = try testCompressZlib(gpa, form_plain);
    defer gpa.free(form_flate);

    var page_cs: std.Io.Writer.Allocating = .init(gpa);
    defer page_cs.deinit();
    for (0..100) |i| {
        try page_cs.writer.print("q 1 0 0 1 0 -{d} cm /Logo Do Q\n", .{i * 5});
    }

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F1 6 0 R >> /XObject << /Logo 5 0 R >> >> /Contents 4 0 R >> endobj\n");
    try w.print("4 0 obj << /Length {d} >>\nstream\n", .{page_cs.written().len});
    try w.writeAll(page_cs.written());
    try w.writeAll("\nendstream\nendobj\n");
    try w.print("5 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Filter /FlateDecode /Length {d} >>\nstream\n", .{form_flate.len});
    try w.writeAll(form_flate);
    try w.writeAll("\nendstream\nendobj\n");
    try w.writeAll("6 0 obj << /Type /Font /Subtype /TrueType /BaseFont /PaddedTT /FirstChar 0 /LastChar 1 /Widths [500 600] /FontDescriptor 7 0 R >> endobj\n");
    try w.writeAll("7 0 obj << /Type /FontDescriptor /FontName /PaddedTT /Flags 4 /FontFile2 8 0 R >> endobj\n");
    try w.print("8 0 obj << /Length {d} >>\nstream\n", .{padded_sfnt.len});
    try w.writeAll(padded_sfnt);
    try w.writeAll("\nendstream\nendobj\n");
    try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

    const pdf = aw.written();

    // 1. Verify Form XObject cache avoids decompressing `/Logo` 100 times.
    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(res.stats.streams_decompressed_bytes <= form_plain.len * 4);

    // 2. Verify raw 128 KiB SFNT binary is NOT retained inside ResourceTable.arena.
    var opened = try OpenedDocument.open(gpa, core.ByteSource.fromMemory(pdf), .{});
    defer opened.close();
    var table = try ResourceTable.buildForDocument(&opened.doc, gpa);
    defer table.deinit();
    try std.testing.expect(table.arena.queryCapacity() < 64 * 1024);
}

fn testCompressZlib(gpa: std.mem.Allocator, plain: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
    errdefer aw.deinit();
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const comp = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try std.compress.flate.Compress.init(&aw.writer, window, .zlib, .default);
    try comp.writer.writeAll(plain);
    try comp.finish();
    var list = aw.toArrayList();
    return list.toOwnedSlice(gpa);
}

test "Cluster 2: page /Annots extracts visible /AP /N direct and /AS sub-dict streams while skipping Hidden/NoView" {
    const gpa = std.testing.allocator;
    const ap_direct = "BT /F1 12 Tf 2 4 Td (VisibleWidget) Tj ET";
    const ap_on = "BT /F1 12 Tf 2 4 Td (StateOn) Tj ET";
    const ap_off = "BT /F1 12 Tf 2 4 Td (StateOff) Tj ET";
    const ap_hidden = "BT /F1 12 Tf 2 4 Td (HiddenText) Tj ET";
    const ap_noview = "BT /F1 12 Tf 2 4 Td (NoViewText) Tj ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Annots [4 0 R 5 0 R 6 0 R 7 0 R] >> endobj\n");
    // 4: visible direct AP /N
    try w.writeAll("4 0 obj << /Type /Annot /Subtype /Widget /F 4 /Rect [50 700 200 720] /AP << /N 8 0 R >> >> endobj\n");
    // 5: visible sub-dict AP /N selected by /AS /On
    try w.writeAll("5 0 obj << /Type /Annot /Subtype /Widget /F 4 /Rect [50 650 200 670] /AS /On /AP << /N << /On 9 0 R /Off 10 0 R >> >> >> endobj\n");
    // 6: Hidden (/F 2)
    try w.writeAll("6 0 obj << /Type /Annot /Subtype /Widget /F 2 /Rect [50 600 200 620] /AP << /N 11 0 R >> >> endobj\n");
    // 7: NoView (/F 32)
    try w.writeAll("7 0 obj << /Type /Annot /Subtype /Widget /F 32 /Rect [50 550 200 570] /AP << /N 12 0 R >> >> endobj\n");

    try w.print("8 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 150 20] /Resources << /Font << /F1 13 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ ap_direct.len, ap_direct });
    try w.print("9 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 150 20] /Resources << /Font << /F1 13 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ ap_on.len, ap_on });
    try w.print("10 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 150 20] /Resources << /Font << /F1 13 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ ap_off.len, ap_off });
    try w.print("11 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 150 20] /Resources << /Font << /F1 13 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ ap_hidden.len, ap_hidden });
    try w.print("12 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 150 20] /Resources << /Font << /F1 13 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ ap_noview.len, ap_noview });
    try w.writeAll("13 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    try w.writeAll("trailer << /Size 14 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "VisibleWidget") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "StateOn") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "StateOff") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "HiddenText") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "NoViewText") == null);
}

test "Cluster 2b: /Widget without /AP or with /NeedAppearances true falls back to /MK /CA and /V" {
    const gpa = std.testing.allocator;
    const empty_ap = "/Tx BMC\nEMC";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /NeedAppearances true /Fields [4 0 R 5 0 R] >> >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 300 300] >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Annots [4 0 R 5 0 R] >> endobj\n");
    // 4: Pushbutton without /AP, caption in /MK /CA
    try w.writeAll("4 0 obj << /Type /Annot /Subtype /Widget /F 4 /FT /Btn /Ff 65536 /Rect [20 140 90 170] /MK << /CA (Reset a) >> >> endobj\n");
    // 5: Text widget with empty /AP /N and /NeedAppearances true, value in /V (UTF-16BE)
    try w.writeAll("5 0 obj << /Type /Annot /Subtype /Widget /F 4 /FT /Tx /Rect [20 200 180 220] /AP << /N 6 0 R >> /V <FEFF00730061006C00610064> >> endobj\n");
    try w.print("6 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 160 20] /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ empty_ap.len, empty_ap });
    try w.writeAll("trailer << /Size 7 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Reset a") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "salad") != null);
}

test "Cluster 3: glyphs outside visible page box (CropBox intersected with MediaBox) are clipped" {
    const gpa = std.testing.allocator;
    const cs =
        "BT /F1 12 Tf " ++
        "1 0 0 1 100 700 Tm (InsidePage) Tj " ++
        "1 0 0 1 40 12 Tm (SlugOutside) Tj " ++
        "1 0 0 1 640 700 Tm (RightOutside) Tj " ++
        "ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 650 900] /CropBox [36.85 36.85 632.13 878.74] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n");
    try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
    try w.writeAll("5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    try w.writeAll("trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "InsidePage") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "SlugOutside") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "RightOutside") == null);
}

test "Clusters 4, 5, 6: CJK ROS, GBK-EUC-H, CIDToGIDMap, empty ToUnicode TrueType, and embedded Type 1 encoding" {
    const gpa = std.testing.allocator;
    const sfnt = try font.truetype.buildSyntheticTestSfnt(gpa);
    defer gpa.free(sfnt);

    // CIDToGIDMap: CID 0 -> GID 0, CID 1 -> GID 3 ('あ'), CID 2 -> GID 1 ('A')
    const cgm_bytes = [_]u8{ 0x00, 0x00, 0x00, 0x03, 0x00, 0x01 };
    const empty_tu =
        "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\nendcmap end end\n";
    const partial_tu =
        "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<01> <0058>\nendbfchar\nendcmap end end\n";
    const type1_pfa =
        "%!PS-AdobeFont-1.0: TestT1 001.000\n" ++
        "11 dict begin\n" ++
        "/FontName /TestT1 def\n" ++
        "/Encoding 256 array\n" ++
        "0 1 255 {1 index exch /.notdef put} for\n" ++
        "dup 2 /fi put\n" ++
        "dup 3 /minus put\n" ++
        "readonly def\n" ++
        "currentdict end currentfile eexec\n";

    const cs =
        "BT /F_JP 12 Tf 1 0 0 1 72 720 Tm <034B034D> Tj " ++
        "/F_GBK 12 Tf 1 0 0 1 72 690 Tm <B4AD55> Tj " ++
        "/F_CGM 12 Tf 1 0 0 1 72 660 Tm <00010002> Tj " ++
        "/F_EMPTYTU 12 Tf 1 0 0 1 72 630 Tm <01> Tj " ++
        "/F_T1 12 Tf 1 0 0 1 72 600 Tm <010203> Tj ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F_JP 5 0 R /F_GBK 7 0 R /F_CGM 9 0 R /F_EMPTYTU 13 0 R /F_T1 16 0 R >> >> /Contents 4 0 R >> endobj\n");
    try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
    // F_JP: Type0 Identity-V + Adobe-Japan1 ROS, no ToUnicode
    try w.writeAll("5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /ShinGo /Encoding /Identity-V /DescendantFonts [6 0 R] >> endobj\n");
    try w.writeAll("6 0 obj << /Type /Font /Subtype /CIDFontType0 /BaseFont /ShinGo /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> /DW 1000 >> endobj\n");
    // F_GBK: Type0 GBK-EUC-H + Adobe-GB1 ROS, no ToUnicode
    try w.writeAll("7 0 obj << /Type /Font /Subtype /Type0 /BaseFont /SimSun /Encoding /GBK-EUC-H /DescendantFonts [8 0 R] >> endobj\n");
    try w.writeAll("8 0 obj << /Type /Font /Subtype /CIDFontType0 /BaseFont /SimSun /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 4 >> /DW 1000 >> endobj\n");
    // F_CGM: Type0 Identity-H + CIDToGIDMap + FontFile2, no ToUnicode
    try w.writeAll("9 0 obj << /Type /Font /Subtype /Type0 /BaseFont /ArialUni /Encoding /Identity-H /DescendantFonts [10 0 R] >> endobj\n");
    try w.writeAll("10 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialUni /CIDToGIDMap 11 0 R /FontDescriptor 12 0 R /DW 1000 >> endobj\n");
    try w.print("11 0 obj << /Length {d} >>\nstream\n", .{cgm_bytes.len});
    try w.writeAll(&cgm_bytes);
    try w.writeAll("\nendstream\nendobj\n");
    try w.writeAll("12 0 obj << /Type /FontDescriptor /FontName /ArialUni /Flags 4 /FontFile2 14 0 R >> endobj\n");
    // F_EMPTYTU: Symbolic TrueType + empty ToUnicode + FontFile2
    try w.writeAll("13 0 obj << /Type /Font /Subtype /TrueType /BaseFont /CalibriSub /ToUnicode 15 0 R /FontDescriptor 12 0 R >> endobj\n");
    try w.print("14 0 obj << /Length {d} >>\nstream\n", .{sfnt.len});
    try w.writeAll(sfnt);
    try w.writeAll("\nendstream\nendobj\n");
    try w.print("15 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ empty_tu.len, empty_tu });
    // F_T1: Type1 with partial ToUnicode + embedded Type1 FontFile encoding, no /Encoding
    try w.writeAll("16 0 obj << /Type /Font /Subtype /Type1 /BaseFont /TestT1 /ToUnicode 17 0 R /FontDescriptor 18 0 R >> endobj\n");
    try w.print("17 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ partial_tu.len, partial_tu });
    try w.writeAll("18 0 obj << /Type /FontDescriptor /FontName /TestT1 /Flags 4 /FontFile 19 0 R >> endobj\n");
    try w.print("19 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ type1_pfa.len, type1_pfa });
    try w.writeAll("trailer << /Size 20 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "あい") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "喘U") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "あA") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "X\u{FB01}\u{2212}") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "\xEF\xBF\xBD") == null);
}

test "Attachment-only /Encrypt (/StmF /Identity, /StrF /Identity, /EFF /StdCF) opens without password" {
    const gpa = std.testing.allocator;
    const cs = "BT /F1 12 Tf 72 720 Td (AttachmentOnlyDoc) Tj ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n");
    try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
    try w.writeAll("5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    // /Encrypt with /V 5 /R 6 and non-empty password hashes, but /StmF /Identity and /StrF /Identity!
    try w.writeAll(
        "6 0 obj << /Filter /Standard /V 5 /R 6 /Length 256 /P -4 " ++
            "/CF << /StdCF << /AuthEvent /EFOpen /CFM /AESV3 /Length 32 >> >> " ++
            "/StmF /Identity /StrF /Identity /EFF /StdCF " ++
            "/O <0102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F30> " ++
            "/U <1112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F40> " ++
            "/OE <0000000000000000000000000000000000000000000000000000000000000000> " ++
            "/UE <0000000000000000000000000000000000000000000000000000000000000000> " ++
            "/Perms <00000000000000000000000000000000> >> endobj\n",
    );
    try w.writeAll("trailer << /Size 7 /Root 1 0 R /Encrypt 6 0 R /ID [<0123456789ABCDEF><0123456789ABCDEF>] >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("AttachmentOnlyDoc\x0C", res.utf8);
}

test "Track 3D-2: FontFile2 is skipped when ToUnicode and widths are present, but decoded when ToUnicode is empty" {
    const gpa = std.testing.allocator;

    const base_sfnt = try font.truetype.buildSyntheticTestSfnt(gpa);
    defer gpa.free(base_sfnt);
    const padded_sfnt = try gpa.alloc(u8, base_sfnt.len + 128 * 1024);
    defer gpa.free(padded_sfnt);
    @memcpy(padded_sfnt[0..base_sfnt.len], base_sfnt);
    @memset(padded_sfnt[base_sfnt.len..], 0);

    const sfnt_flate = try testCompressZlib(gpa, padded_sfnt);
    defer gpa.free(sfnt_flate);

    const cgm_bytes = [_]u8{ 0x00, 0x00, 0x00, 0x03, 0x00, 0x01 };
    const cgm_flate = try testCompressZlib(gpa, &cgm_bytes);
    defer gpa.free(cgm_flate);

    const cid_tu =
        "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<0001> <65E5>\nendbfchar\nendcmap end end\n";
    const simple_tu =
        "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<01> <0042>\nendbfchar\nendcmap end end\n";
    const empty_tu =
        "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\nendcmap end end\n";

    // Case 1: Non-empty /ToUnicode + explicit /W or /Widths => must NOT decompress FontFile2.
    {
        const cs = "BT /F_CID 12 Tf 72 720 Td <0001> Tj /F_TT 12 Tf 0 -30 Td <01> Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F_CID 5 0 R /F_TT 11 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /HugeCJK /Encoding /Identity-H /ToUnicode 6 0 R /DescendantFonts [7 0 R] >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cid_tu.len, cid_tu });
        try w.writeAll("7 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /HugeCJK /DW 1000 /W [1 [1000]] /CIDToGIDMap 8 0 R /FontDescriptor 9 0 R >> endobj\n");
        try w.print("8 0 obj << /Filter /FlateDecode /Length {d} >>\nstream\n", .{cgm_flate.len});
        try w.writeAll(cgm_flate);
        try w.writeAll("\nendstream\nendobj\n");
        try w.writeAll("9 0 obj << /Type /FontDescriptor /FontName /HugeCJK /Flags 4 /FontFile2 10 0 R >> endobj\n");
        try w.print("10 0 obj << /Filter /FlateDecode /Length {d} >>\nstream\n", .{sfnt_flate.len});
        try w.writeAll(sfnt_flate);
        try w.writeAll("\nendstream\nendobj\n");
        try w.writeAll("11 0 obj << /Type /Font /Subtype /TrueType /BaseFont /SymTT /FirstChar 1 /LastChar 1 /Widths [600] /ToUnicode 12 0 R /FontDescriptor 9 0 R >> endobj\n");
        try w.print("12 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ simple_tu.len, simple_tu });
        try w.writeAll("trailer << /Size 13 /Root 1 0 R >>\n%%EOF\n");

        var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, res.utf8, "日") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.utf8, "B") != null);
        try std.testing.expect(res.stats.streams_decompressed_bytes < 4096);
    }

    // Case 2: Empty /ToUnicode + explicit /Widths => MUST decode FontFile2 to map glyphs.
    {
        const cs = "BT /F_EMPTY 12 Tf 72 720 Td <0103> Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F_EMPTY 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /TrueType /BaseFont /EmptyTuTT /FirstChar 0 /LastChar 3 /Widths [500 600 600 1000] /ToUnicode 6 0 R /FontDescriptor 7 0 R >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ empty_tu.len, empty_tu });
        try w.writeAll("7 0 obj << /Type /FontDescriptor /FontName /EmptyTuTT /Flags 4 /FontFile2 8 0 R >> endobj\n");
        try w.print("8 0 obj << /Filter /FlateDecode /Length {d} >>\nstream\n", .{sfnt_flate.len});
        try w.writeAll(sfnt_flate);
        try w.writeAll("\nendstream\nendobj\n");
        try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

        var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, res.utf8, "Aあ") != null);
        try std.testing.expect(res.stats.streams_decompressed_bytes >= padded_sfnt.len);
    }
}

test "extractPageTape exposes flat PageTape with SourceSpan, ImageBox ObjRef, and triage" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    var opened = try OpenedDocument.open(gpa, core.ByteSource.fromMemory(pdf), .{});
    defer opened.close();

    var res_table = try ResourceTable.buildForDocument(&opened.doc, gpa);
    defer res_table.deinit();

    var scratch = opened.doc.createScratch(gpa);
    defer scratch.deinit();

    // Out-of-range page index returns InvalidPageIndex.
    try std.testing.expectError(error.InvalidPageIndex, extractPageTape(&opened.doc, &res_table, &scratch, 4));

    // Page 2 (index 1): ActualText "fi" on stream 8 0 R + Form XObject "FromForm" on 15 0 R.
    scratch.reset();
    const tape1 = try extractPageTape(&opened.doc, &res_table, &scratch, 1);
    try std.testing.expectEqual(core.PageTriage.born_digital, tape1.computeTriage());
    try std.testing.expect(tape1.glyphs.len > 1);
    try std.testing.expectEqual(core.ObjRef.init(8, 0), tape1.glyphs[0].source_stream);
    try std.testing.expectEqual(core.ObjRef.init(15, 0), tape1.glyphs[tape1.glyphs.len - 1].source_stream);

    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(gpa);
    try tape1.emitTextBody(gpa, &body);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "fi") != null);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "FromForm") != null);

    // Page 4 (index 3): Image-only scan with Image XObject 16 0 R recorded in tape.images.
    scratch.reset();
    const tape3 = try extractPageTape(&opened.doc, &res_table, &scratch, 3);
    try std.testing.expectEqual(@as(usize, 0), tape3.glyphs.len);
    try std.testing.expectEqual(@as(usize, 1), tape3.images.len);
    try std.testing.expectEqual(core.ObjRef.init(16, 0), tape3.images[0].xobj_ref.?);
    try std.testing.expectEqual(core.PageTriage.image_only_scan, tape3.computeTriage());
}
