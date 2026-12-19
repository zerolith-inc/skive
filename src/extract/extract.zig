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
pub const layout = @import("layout.zig");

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
    /// When true, exclude pages triaged as `.garbled_encoding`, `.image_only_scan`, or
    /// `.vector_outlined_text` from emitted UTF-8 text and Markdown (keeping `.born_digital`
    /// and non-garbled `.hybrid_partial_scan` pages).
    born_digital_only: bool = false,
    /// When false, omit the `"spans"` field from `extractJson` output.
    include_spans: bool = true,
};

inline fn isExcludedByBornDigitalOnly(triage: core.PageTriage) bool {
    return switch (triage) {
        .garbled_encoding, .image_only_scan, .vector_outlined_text => true,
        .born_digital, .hybrid_partial_scan => false,
    };
}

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
        if (self.utf8.len > 0) gpa.free(self.utf8);
        self.utf8 = &.{};
    }
};

pub const MarkdownResult = struct {
    pdf_version: core.Version,
    markdown: []u8,
    spans: []core.GroundedSpan,
    pages: []layout.PageLayout,
    page_triages: []core.PageTriage,
    needs_ocr_pages: []core.PageIndex,
    stats: ExtractStats,

    pub fn deinit(self: *MarkdownResult, gpa: std.mem.Allocator) void {
        if (self.markdown.len > 0) gpa.free(self.markdown);
        if (self.spans.len > 0) gpa.free(self.spans);
        for (self.pages) |*p| p.deinit(gpa);
        if (self.pages.len > 0) gpa.free(self.pages);
        if (self.page_triages.len > 0) gpa.free(self.page_triages);
        if (self.needs_ocr_pages.len > 0) gpa.free(self.needs_ocr_pages);
        self.markdown = &.{};
        self.spans = &.{};
        self.pages = &.{};
        self.page_triages = &.{};
        self.needs_ocr_pages = &.{};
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
        errdefer {
            sdec.deinit();
            allocator.destroy(sdec);
        }
        sdec.* = .{
            .max_stream_bytes = opts.max_stream_bytes,
            .max_doc_bytes = opts.max_doc_decompressed_bytes,
        };

        var doc = try core.Document.openContainer(allocator, source, .{
            .stream_decoder = sdec.streamDecoder(),
        });
        errdefer doc.close();

        var cadapter_ptr: ?*CryptoAdapter = null;
        errdefer if (cadapter_ptr) |p| {
            p.deinit(allocator);
            allocator.destroy(p);
        };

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
        if (self.crypto_adapter) |p| {
            p.deinit(self.allocator);
            self.allocator.destroy(p);
        }
        self.stream_decoder.deinit();
        self.allocator.destroy(self.stream_decoder);
    }
};

fn effectiveThreadCount(requested: u32, page_count: usize) usize {
    if (builtin.target.cpu.arch == .wasm32) return 1;
    return @min(@max(@as(usize, requested), 1), @max(page_count, 1));
}

fn configureWorkerScratch(
    doc: *const core.Document,
    work_alloc: std.mem.Allocator,
    opts: ExtractOptions,
    num_workers: usize,
) core.PageScratch {
    var scratch = doc.createScratch(work_alloc);
    if (opts.mem_budget_bytes > 0 and num_workers > 1) {
        const per_worker_cap = opts.mem_budget_bytes / (num_workers * 4);
        scratch.retain_limit = @min(core.PageScratch.default_retain_limit, per_worker_cap);
        scratch.objstm_cache.byte_limit = @min(core.ObjStmCache.max_bytes, per_worker_cap);
    }
    return scratch;
}

/// Shared lock-free parallel page execution helper used by UTF-8, Markdown, and JSON paths.
/// Splits `0..page_count` into contiguous worker chunks, runs worker 0 on the calling thread,
/// joins all spawned workers cleanly even on error, and propagates the first error deterministically.
fn runParallelPageWork(
    comptime Item: type,
    comptime workFn: fn (
        *const core.Document,
        *const ResourceTable,
        *core.PageScratch,
        std.mem.Allocator,
        core.PageMeta,
        ExtractOptions,
    ) anyerror!Item,
    doc: *const core.Document,
    res_table: *const ResourceTable,
    work_alloc: std.mem.Allocator,
    opts: ExtractOptions,
    num_workers: usize,
    out_items: []?Item,
) anyerror!void {
    if (comptime builtin.target.cpu.arch == .wasm32) unreachable;
    const page_count = doc.pageCount();
    const WorkerCtx = struct {
        doc: *const core.Document,
        res_table: *const ResourceTable,
        work_alloc: std.mem.Allocator,
        opts: ExtractOptions,
        num_workers: usize,
        out_items: []?Item,
        start_page: usize,
        end_page: usize,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            var scratch = configureWorkerScratch(self.doc, self.work_alloc, self.opts, self.num_workers);
            defer scratch.deinit();

            var p = self.start_page;
            while (p < self.end_page) : (p += 1) {
                scratch.reset();
                const item = workFn(
                    self.doc,
                    self.res_table,
                    &scratch,
                    self.work_alloc,
                    self.doc.pages[p],
                    self.opts,
                ) catch |e| {
                    self.err = e;
                    return;
                };
                self.out_items[p] = item;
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
            .opts = opts,
            .num_workers = num_workers,
            .out_items = out_items,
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
}

/// Extracts deterministic UTF-8 text from `source` via the 3-phase lock-free pipeline:
///   1. Phase 1: Scan pages' `/Resources` chains & Form XObjects for unique font `ObjRef`s.
///   2. Phase 2: Build immutable `ResourceTable`.
///   3. Phase 3: Execute pages lock-free with worker-owned `PageScratch` reset between pages,
///      concatenating results strictly in `0..page_count` order.
///
/// All internal and output allocations honor `opts.mem_budget_bytes`; the returned
/// `ExtractResult.utf8` is backed by `gpa` and must be freed via `ExtractResult.deinit(gpa)`.
pub fn extractUtf8(
    gpa: std.mem.Allocator,
    source: core.ByteSource,
    opts: ExtractOptions,
) anyerror!ExtractResult {
    var budget = core.BudgetAllocator.init(gpa, opts.mem_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try OpenedDocument.open(work_alloc, source, opts);
    defer opened.close();

    var res_table = try ResourceTable.buildForDocument(&opened.doc, work_alloc);
    defer res_table.deinit();

    const page_count = opened.doc.pageCount();
    const effective_threads = effectiveThreadCount(opts.threads, page_count);

    var final_buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer final_buf.deinit(work_alloc);

    var stats = ExtractStats{
        .pages_processed = page_count,
    };

    if (page_count == 0) {
        stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
        stats.peak_arena_bytes = budget.peakBytes();
        return .{
            .utf8 = try final_buf.toOwnedSlice(work_alloc),
            .stats = stats,
        };
    }

    if (builtin.target.cpu.arch == .wasm32 or effective_threads <= 1) {
        var scratch = opened.doc.createScratch(work_alloc);
        defer scratch.deinit();

        for (opened.doc.pages) |page| {
            scratch.reset();
            const pr = try extractSinglePage(&opened.doc, &res_table, &scratch, work_alloc, page, opts);
            defer if (pr.text.len > 0) work_alloc.free(pr.text);
            if (pr.text.len > 0) {
                try final_buf.appendSlice(work_alloc, pr.text);
            }
            stats.glyphs_extracted += pr.glyphs_extracted;
            if (pr.needs_ocr) stats.needs_ocr_pages += 1;
        }
    } else {
        const results = try work_alloc.alloc(?PageResult, page_count);
        defer {
            for (results) |maybe_pr| {
                if (maybe_pr) |pr| {
                    if (pr.text.len > 0) work_alloc.free(pr.text);
                }
            }
            work_alloc.free(results);
        }
        @memset(results, null);

        try runParallelPageWork(
            PageResult,
            extractSinglePage,
            &opened.doc,
            &res_table,
            work_alloc,
            opts,
            effective_threads,
            results,
        );

        // Concatenate strictly in 0..page_count order for bit-exact determinism.
        var total_len: usize = 0;
        for (results) |maybe_pr| {
            if (maybe_pr) |pr| total_len += pr.text.len;
        }
        try final_buf.ensureUnusedCapacity(work_alloc, total_len);

        for (results) |maybe_pr| {
            if (maybe_pr) |pr| {
                if (pr.text.len > 0) {
                    final_buf.appendSliceAssumeCapacity(pr.text);
                }
                stats.glyphs_extracted += pr.glyphs_extracted;
                if (pr.needs_ocr) stats.needs_ocr_pages += 1;
            }
        }
    }

    const owned_utf8: []u8 = if (final_buf.items.len > 0) try final_buf.toOwnedSlice(work_alloc) else blk: {
        final_buf.deinit(work_alloc);
        break :blk &.{};
    };
    stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
    stats.peak_arena_bytes = budget.peakBytes();

    return .{
        .utf8 = owned_utf8,
        .stats = stats,
    };
}

/// Extracts deterministic document-level GFM Markdown, page-global `GroundedSpan`s,
/// structured blocks/tables, and five-class `PageTriage` via the lock-free 3-phase pipeline.
pub fn extractMarkdown(
    gpa: std.mem.Allocator,
    source: core.ByteSource,
    opts: ExtractOptions,
) anyerror!MarkdownResult {
    var budget = core.BudgetAllocator.init(gpa, opts.mem_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try OpenedDocument.open(work_alloc, source, opts);
    defer opened.close();

    var res_table = try ResourceTable.buildForDocument(&opened.doc, work_alloc);
    defer res_table.deinit();

    const page_count = opened.doc.pageCount();
    const effective_threads = effectiveThreadCount(opts.threads, page_count);

    var stats = ExtractStats{
        .pages_processed = page_count,
    };

    if (page_count == 0) {
        stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
        stats.peak_arena_bytes = budget.peakBytes();
        return .{
            .pdf_version = opened.doc.version,
            .markdown = &.{},
            .spans = &.{},
            .pages = &.{},
            .page_triages = &.{},
            .needs_ocr_pages = &.{},
            .stats = stats,
        };
    }

    const page_items = try work_alloc.alloc(?SinglePageLayoutResult, page_count);
    defer {
        for (page_items) |*maybe_item| {
            if (maybe_item.*) |*item| {
                item.page_layout.deinit(work_alloc);
                maybe_item.* = null;
            }
        }
        work_alloc.free(page_items);
    }
    @memset(page_items, null);

    if (builtin.target.cpu.arch == .wasm32 or effective_threads <= 1) {
        var scratch = opened.doc.createScratch(work_alloc);
        defer scratch.deinit();

        for (opened.doc.pages, 0..) |page, p| {
            scratch.reset();
            page_items[p] = try extractSinglePageLayout(&opened.doc, &res_table, &scratch, work_alloc, page, opts);
        }
    } else {
        try runParallelPageWork(
            SinglePageLayoutResult,
            extractSinglePageLayout,
            &opened.doc,
            &res_table,
            work_alloc,
            opts,
            effective_threads,
            page_items,
        );
    }

    // Assemble document-global Markdown, adjusted GroundedSpans, triage summary, and pages array.
    var doc_md: std.ArrayListUnmanaged(u8) = .empty;
    errdefer doc_md.deinit(work_alloc);
    var doc_spans: std.ArrayListUnmanaged(core.GroundedSpan) = .empty;
    errdefer doc_spans.deinit(work_alloc);
    var needs_ocr_list: std.ArrayListUnmanaged(core.PageIndex) = .empty;
    errdefer needs_ocr_list.deinit(work_alloc);

    const triages = try work_alloc.alloc(core.PageTriage, page_count);
    errdefer work_alloc.free(triages);

    const out_pages = try work_alloc.alloc(layout.PageLayout, page_count);
    var moved_pages: usize = 0;
    errdefer {
        for (out_pages[0..moved_pages]) |*p| p.deinit(work_alloc);
        work_alloc.free(out_pages);
    }

    for (page_items, 0..) |*maybe_item, p| {
        const item = maybe_item.*.?;
        const pl = item.page_layout;
        stats.glyphs_extracted += item.glyphs_extracted;
        triages[p] = pl.triage;
        if (pl.triage != .born_digital) {
            stats.needs_ocr_pages += 1;
            try needs_ocr_list.append(work_alloc, pl.page);
        }

        if (pl.markdown.len > 0) {
            if (doc_md.items.len > 0) {
                try doc_md.appendSlice(work_alloc, "\n\n");
            }
            const base_off: u32 = @intCast(doc_md.items.len);
            try doc_md.appendSlice(work_alloc, pl.markdown);
            for (pl.spans) |sp| {
                try doc_spans.append(work_alloc, .{
                    .page = sp.page,
                    .bbox_pt = sp.bbox_pt,
                    .utf8_offset = base_off + sp.utf8_offset,
                    .utf8_len = sp.utf8_len,
                    .source_stream = sp.source_stream,
                });
            }
        }

        // Move ownership of PageLayout from `page_items[p]` to `out_pages[p]`.
        out_pages[p] = pl;
        maybe_item.* = null;
        moved_pages += 1;
    }

    const owned_md: []u8 = if (doc_md.items.len > 0) try doc_md.toOwnedSlice(work_alloc) else blk: {
        doc_md.deinit(work_alloc);
        break :blk &.{};
    };
    errdefer if (owned_md.len > 0) work_alloc.free(owned_md);

    const owned_spans: []core.GroundedSpan = if (doc_spans.items.len > 0) try doc_spans.toOwnedSlice(work_alloc) else blk: {
        doc_spans.deinit(work_alloc);
        break :blk &.{};
    };
    errdefer if (owned_spans.len > 0) work_alloc.free(owned_spans);

    const owned_ocr: []core.PageIndex = if (needs_ocr_list.items.len > 0) try needs_ocr_list.toOwnedSlice(work_alloc) else blk: {
        needs_ocr_list.deinit(work_alloc);
        break :blk &.{};
    };

    stats.streams_decompressed_bytes = opened.stream_decoder.totalDecompressedBytes();
    stats.peak_arena_bytes = budget.peakBytes();

    return .{
        .pdf_version = opened.doc.version,
        .markdown = owned_md,
        .spans = owned_spans,
        .pages = out_pages,
        .page_triages = triages,
        .needs_ocr_pages = owned_ocr,
        .stats = stats,
    };
}

fn extractSinglePageMarkdownOnly(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
    opts: ExtractOptions,
) anyerror![]u8 {
    var item = try extractSinglePageLayoutInner(doc, res_table, scratch, out_alloc, page, opts, true);
    const md_const = item.page_layout.markdown;
    item.page_layout.markdown = &.{};
    item.page_layout.deinit(out_alloc);
    if (md_const.len == 0) return &.{};
    return @constCast(md_const);
}

/// Streams page-by-page Markdown text (without allocating `LayoutBlock` or `GroundedSpan` slices),
/// executing in parallel when `opts.threads > 1` with 100% SHA-256 bit-determinism.
pub fn extractMarkdownText(
    gpa: std.mem.Allocator,
    source: core.ByteSource,
    opts: ExtractOptions,
) anyerror![]u8 {
    var budget = core.BudgetAllocator.init(gpa, opts.mem_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try OpenedDocument.open(work_alloc, source, opts);
    defer opened.close();

    const page_count = opened.doc.pageCount();
    if (page_count == 0) return &.{};

    var res_table = try ResourceTable.buildForDocument(&opened.doc, work_alloc);
    defer res_table.deinit();

    const effective_threads = effectiveThreadCount(opts.threads, page_count);
    var doc_md: std.ArrayListUnmanaged(u8) = .empty;
    errdefer doc_md.deinit(work_alloc);

    if (builtin.target.cpu.arch == .wasm32 or effective_threads <= 1) {
        var scratch = opened.doc.createScratch(work_alloc);
        defer scratch.deinit();

        for (opened.doc.pages) |page| {
            scratch.reset();
            const pg_md = try extractSinglePageMarkdownOnly(&opened.doc, &res_table, &scratch, work_alloc, page, opts);
            defer if (pg_md.len > 0) work_alloc.free(pg_md);
            if (pg_md.len > 0) {
                if (doc_md.items.len > 0) {
                    try doc_md.appendSlice(work_alloc, "\n\n");
                }
                try doc_md.appendSlice(work_alloc, pg_md);
            }
        }
    } else {
        const page_mds = try work_alloc.alloc(?[]u8, page_count);
        defer {
            for (page_mds) |*maybe_s| {
                if (maybe_s.*) |s| {
                    if (s.len > 0) work_alloc.free(s);
                    maybe_s.* = null;
                }
            }
            work_alloc.free(page_mds);
        }
        @memset(page_mds, null);

        try runParallelPageWork(
            []u8,
            extractSinglePageMarkdownOnly,
            &opened.doc,
            &res_table,
            work_alloc,
            opts,
            effective_threads,
            page_mds,
        );

        var total_len: usize = 0;
        var non_empty: usize = 0;
        for (page_mds) |maybe_s| {
            if (maybe_s) |s| {
                if (s.len > 0) {
                    total_len += s.len;
                    non_empty += 1;
                }
            }
        }
        if (non_empty > 1) total_len += (non_empty - 1) * 2;
        if (total_len > 0) {
            try doc_md.ensureTotalCapacityPrecise(work_alloc, total_len);
        }

        for (page_mds) |*maybe_s| {
            const s = maybe_s.*.?;
            defer {
                if (s.len > 0) work_alloc.free(s);
                maybe_s.* = null;
            }
            if (s.len > 0) {
                if (doc_md.items.len > 0) {
                    try doc_md.appendSlice(work_alloc, "\n\n");
                }
                try doc_md.appendSlice(work_alloc, s);
            }
        }
    }

    if (doc_md.items.len == 0) {
        doc_md.deinit(work_alloc);
        return &.{};
    }
    return doc_md.toOwnedSlice(work_alloc);
}

const PageJsonFragment = struct {
    prefix_json: []u8,
    spans: []const core.GroundedSpan,
    md_len: usize,
    page_num: u32,
    needs_ocr: bool,

    fn deinit(self: *PageJsonFragment, alloc: std.mem.Allocator) void {
        if (self.prefix_json.len > 0) alloc.free(self.prefix_json);
        if (self.spans.len > 0) alloc.free(self.spans);
        self.prefix_json = &.{};
        self.spans = &.{};
    }
};

fn extractSinglePageJsonFragment(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
    opts: ExtractOptions,
) anyerror!PageJsonFragment {
    var res_item = try extractSinglePageLayout(doc, res_table, scratch, out_alloc, page, opts);
    defer res_item.page_layout.deinit(out_alloc);

    var prefix: std.ArrayListUnmanaged(u8) = .empty;
    errdefer prefix.deinit(out_alloc);
    try appendPagePrefixJson(out_alloc, &prefix, &res_item.page_layout);

    const owned_prefix = try prefix.toOwnedSlice(out_alloc);
    errdefer out_alloc.free(owned_prefix);

    // Transfer ownership of `spans` out of `PageLayout` only when spans are requested so
    // blocks/tables/markdown (and spans under `--no-spans`) are freed immediately in the worker.
    const owned_spans: []const core.GroundedSpan = if (opts.include_spans) blk: {
        const s = res_item.page_layout.spans;
        res_item.page_layout.spans = &.{};
        break :blk s;
    } else &.{};

    return .{
        .prefix_json = owned_prefix,
        .spans = owned_spans,
        .md_len = res_item.page_layout.markdown.len,
        .page_num = res_item.page_layout.page.toInt(),
        .needs_ocr = res_item.page_layout.triage != .born_digital,
    };
}

/// Extracts deterministic, hand-escaped, zero-dependency Grounded JSON containing
/// document metadata, per-page `PageTriage` / `needs_ocr`, Markdown, structured blocks,
/// tables, and `GroundedSpan`s (with both per-page `utf8_offset` and document-global
/// `doc_utf8_offset` matching `extractMarkdown`).
///
/// Single-thread and WASM stream strictly one page at a time, immediately freeing each
/// `PageLayout` and resetting `PageScratch` before moving to the next page. Multi-threaded
/// execution serializes each page inside its worker and frees `PageLayout` before joining,
/// producing 100% SHA-256 bit-identical output across `threads=1`, `threads=N`, and `wasm32`.
pub fn extractJson(
    gpa: std.mem.Allocator,
    source: core.ByteSource,
    opts: ExtractOptions,
) anyerror![]u8 {
    var budget = core.BudgetAllocator.init(gpa, opts.mem_budget_bytes);
    const work_alloc = budget.allocator();

    var opened = try OpenedDocument.open(work_alloc, source, opts);
    defer opened.close();

    var res_table = try ResourceTable.buildForDocument(&opened.doc, work_alloc);
    defer res_table.deinit();

    const page_count = opened.doc.pageCount();
    const effective_threads = effectiveThreadCount(opts.threads, page_count);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(work_alloc);

    try appendJsonHeader(work_alloc, &out, opened.doc.version, page_count);

    var needs_ocr_pages: std.ArrayListUnmanaged(u32) = .empty;
    defer needs_ocr_pages.deinit(work_alloc);

    var doc_md_len: u64 = 0;

    if (builtin.target.cpu.arch == .wasm32 or effective_threads <= 1) {
        var scratch = opened.doc.createScratch(work_alloc);
        defer scratch.deinit();

        for (opened.doc.pages, 0..) |page, p| {
            scratch.reset();
            var res_item = try extractSinglePageLayout(&opened.doc, &res_table, &scratch, work_alloc, page, opts);
            defer res_item.page_layout.deinit(work_alloc);

            const pl = &res_item.page_layout;
            if (pl.triage != .born_digital) {
                try needs_ocr_pages.append(work_alloc, pl.page.toInt());
            }

            const page_doc_base = advanceDocMdOffset(&doc_md_len, pl.markdown.len);
            if (p > 0) try out.append(work_alloc, ',');
            try appendPageJson(work_alloc, &out, pl, page_doc_base, opts.include_spans);
        }
    } else if (page_count > 0) {
        const frags = try work_alloc.alloc(?PageJsonFragment, page_count);
        defer {
            for (frags) |*maybe_f| {
                if (maybe_f.*) |*f| {
                    f.deinit(work_alloc);
                    maybe_f.* = null;
                }
            }
            work_alloc.free(frags);
        }
        @memset(frags, null);

        try runParallelPageWork(
            PageJsonFragment,
            extractSinglePageJsonFragment,
            &opened.doc,
            &res_table,
            work_alloc,
            opts,
            effective_threads,
            frags,
        );

        var est_len: usize = out.items.len + 64;
        for (frags) |maybe_f| {
            if (maybe_f) |f| {
                est_len += f.prefix_json.len + (if (opts.include_spans) f.spans.len * 140 + 16 else 4);
            }
        }
        out.ensureTotalCapacityPrecise(work_alloc, est_len) catch {};

        for (frags, 0..) |*maybe_f, p| {
            var frag = maybe_f.*.?;
            defer {
                frag.deinit(work_alloc);
                maybe_f.* = null;
            }
            if (frag.needs_ocr) {
                try needs_ocr_pages.append(work_alloc, frag.page_num);
            }
            const page_doc_base = advanceDocMdOffset(&doc_md_len, frag.md_len);
            if (p > 0) try out.append(work_alloc, ',');
            try out.appendSlice(work_alloc, frag.prefix_json);
            if (opts.include_spans) {
                try out.appendSlice(work_alloc, ",\"spans\":[");
                try appendPageSpansJson(work_alloc, &out, frag.spans, page_doc_base);
                try out.appendSlice(work_alloc, "]}");
            } else {
                try out.append(work_alloc, '}');
            }
        }
    }

    try appendJsonFooter(work_alloc, &out, needs_ocr_pages.items);
    return try out.toOwnedSlice(work_alloc);
}

inline fn advanceDocMdOffset(doc_md_len: *u64, page_md_len: usize) u64 {
    if (page_md_len == 0) return doc_md_len.*;
    if (doc_md_len.* > 0) doc_md_len.* += 2; // "\n\n" between non-empty pages in `extractMarkdown`
    const base = doc_md_len.*;
    doc_md_len.* += page_md_len;
    return base;
}

const SinglePageLayoutResult = struct {
    page_layout: layout.PageLayout,
    glyphs_extracted: u64,
};

fn extractSinglePageLayout(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
    opts: ExtractOptions,
) anyerror!SinglePageLayoutResult {
    return extractSinglePageLayoutInner(doc, res_table, scratch, out_alloc, page, opts, false);
}

fn extractSinglePageLayoutInner(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
    opts: ExtractOptions,
    markdown_only: bool,
) anyerror!SinglePageLayoutResult {
    var resolver = try PageResolver.init(doc, res_table, scratch, page);
    const vbox = text.visiblePageBox(page);
    var builder = TapeBuilder.initRotated(scratch.allocator(), &resolver, vbox, page.rotate);
    try runPageIntoBuilder(doc, res_table, scratch, page, &builder);
    const tape = try builder.finish();
    const triage = tape.computeTriage();
    if (opts.born_digital_only and isExcludedByBornDigitalOnly(triage)) {
        return .{
            .page_layout = .{
                .page = page.index,
                .triage = triage,
                .blocks = &.{},
                .markdown = &.{},
                .spans = &.{},
            },
            .glyphs_extracted = tape.glyphCount(),
        };
    }
    const page_box = tape.crop_box.toF32Array();
    const pl = try layout.analyzePageWithScratch(out_alloc, page.index, page_box, &tape, markdown_only);
    return .{
        .page_layout = pl,
        .glyphs_extracted = tape.glyphCount(),
    };
}

fn appendJsonHeader(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    pdf_version: core.Version,
    page_count: usize,
) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, "{\"version\":\"0.1.2\",\"pdf_version\":\"");
    try appendU64(gpa, out, pdf_version.major);
    try out.append(gpa, '.');
    try appendU64(gpa, out, pdf_version.minor);
    try out.appendSlice(gpa, "\",\"page_count\":");
    try appendU64(gpa, out, page_count);
    try out.appendSlice(gpa, ",\"pages\":[");
}

fn appendJsonFooter(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    needs_ocr_pages: []const u32,
) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, "],\"needs_ocr_pages\":[");
    for (needs_ocr_pages, 0..) |pnum, i| {
        if (i > 0) try out.append(gpa, ',');
        try appendU64(gpa, out, pnum);
    }
    try out.appendSlice(gpa, "]}\n");
}

fn appendPagePrefixJson(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    pg: *const layout.PageLayout,
) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, "{\"index\":");
    try appendU64(gpa, out, pg.page.toInt());
    try out.appendSlice(gpa, ",\"triage\":\"");
    try out.appendSlice(gpa, @tagName(pg.triage));
    try out.appendSlice(gpa, "\",\"needs_ocr\":");
    try out.appendSlice(gpa, if (pg.triage != .born_digital) "true" else "false");
    try out.appendSlice(gpa, ",\"markdown\":");
    try appendJsonString(gpa, out, pg.markdown);

    // Structured blocks array.
    try out.appendSlice(gpa, ",\"blocks\":[");
    for (pg.blocks, 0..) |blk, bi| {
        if (bi > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"kind\":\"");
        try out.appendSlice(gpa, @tagName(blk.kind));
        try out.appendSlice(gpa, "\",\"heading_level\":");
        try appendU64(gpa, out, blk.heading_level);
        try out.appendSlice(gpa, ",\"bbox_pt\":");
        try appendJsonBbox(gpa, out, blk.bbox);
        try out.appendSlice(gpa, ",\"text\":");
        try appendJsonString(gpa, out, blk.text);
        try out.appendSlice(gpa, ",\"source_stream\":");
        try appendJsonObjRef(gpa, out, blk.source_stream);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"tables\":[");

    // Structured tables array (extracted from table blocks).
    var tbl_count: usize = 0;
    for (pg.blocks) |blk| {
        const tbl = blk.table orelse continue;
        if (tbl_count > 0) try out.append(gpa, ',');
        tbl_count += 1;
        try out.appendSlice(gpa, "{\"bbox_pt\":");
        try appendJsonBbox(gpa, out, tbl.bbox);
        try out.appendSlice(gpa, ",\"rows\":");
        try appendU64(gpa, out, tbl.rows);
        try out.appendSlice(gpa, ",\"cols\":");
        try appendU64(gpa, out, tbl.cols);
        try out.appendSlice(gpa, ",\"cells\":[");
        for (tbl.cells, 0..) |cell, ci| {
            if (ci > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, "{\"row\":");
            try appendU64(gpa, out, cell.row);
            try out.appendSlice(gpa, ",\"col\":");
            try appendU64(gpa, out, cell.col);
            try out.appendSlice(gpa, ",\"row_span\":");
            try appendU64(gpa, out, cell.row_span);
            try out.appendSlice(gpa, ",\"col_span\":");
            try appendU64(gpa, out, cell.col_span);
            try out.appendSlice(gpa, ",\"bbox_pt\":");
            try appendJsonBbox(gpa, out, cell.bbox);
            try out.appendSlice(gpa, ",\"text\":");
            try appendJsonString(gpa, out, cell.text);
            try out.append(gpa, '}');
        }
        try out.appendSlice(gpa, "]}");
    }
    try out.append(gpa, ']');
}

fn appendPageSpansJson(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    spans: []const core.GroundedSpan,
    page_doc_base: u64,
) std.mem.Allocator.Error!void {
    for (spans, 0..) |sp, si| {
        if (si > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"page\":");
        try appendU64(gpa, out, sp.page.toInt());
        try out.appendSlice(gpa, ",\"bbox_pt\":");
        try appendJsonBbox(gpa, out, sp.bbox_pt);
        try out.appendSlice(gpa, ",\"utf8_offset\":");
        try appendU64(gpa, out, sp.utf8_offset);
        try out.appendSlice(gpa, ",\"doc_utf8_offset\":");
        try appendU64(gpa, out, page_doc_base + sp.utf8_offset);
        try out.appendSlice(gpa, ",\"utf8_len\":");
        try appendU64(gpa, out, sp.utf8_len);
        try out.appendSlice(gpa, ",\"source_stream\":");
        try appendJsonObjRef(gpa, out, sp.source_stream);
        try out.append(gpa, '}');
    }
}

fn appendPageJson(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    pg: *const layout.PageLayout,
    page_doc_base: u64,
    include_spans: bool,
) std.mem.Allocator.Error!void {
    try appendPagePrefixJson(gpa, out, pg);
    if (include_spans) {
        try out.appendSlice(gpa, ",\"spans\":[");
        try appendPageSpansJson(gpa, out, pg.spans, page_doc_base);
        try out.appendSlice(gpa, "]}");
    } else {
        try out.append(gpa, '}');
    }
}

/// Zero-dependency, `std.fmt`-free deterministic JSON serializer (keeps wasm32 small).
pub fn serializeMarkdownResultJson(
    gpa: std.mem.Allocator,
    res: *const MarkdownResult,
) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);

    try appendJsonHeader(gpa, &out, res.pdf_version, res.pages.len);

    var doc_md_len: u64 = 0;
    for (res.pages, 0..) |*pg, pi| {
        if (pi > 0) try out.append(gpa, ',');
        const page_doc_base = advanceDocMdOffset(&doc_md_len, pg.markdown.len);
        try appendPageJson(gpa, &out, pg, page_doc_base, true);
    }

    try out.appendSlice(gpa, "],\"needs_ocr_pages\":[");
    for (res.needs_ocr_pages, 0..) |pidx, i| {
        if (i > 0) try out.append(gpa, ',');
        try appendU64(gpa, &out, pidx.toInt());
    }
    try out.appendSlice(gpa, "]}\n");
    return try out.toOwnedSlice(gpa);
}

fn appendU64(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v_in: u64) std.mem.Allocator.Error!void {
    var buf: [24]u8 = undefined;
    var n: usize = 0;
    var v = v_in;
    if (v == 0) {
        try out.append(gpa, '0');
        return;
    }
    while (v > 0) {
        buf[n] = @as(u8, @intCast(v % 10)) + '0';
        v /= 10;
        n += 1;
    }
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        try out.append(gpa, buf[i]);
    }
}

/// Formats `f32` as deterministic 2-decimal fixed-point without `std.fmt` float tables.
fn appendFixed2(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v_in: f32) std.mem.Allocator.Error!void {
    if (!std.math.isFinite(v_in)) {
        try out.appendSlice(gpa, "0.00");
        return;
    }
    const clamped = std.math.clamp(@as(f64, v_in), -1e9, 1e9);
    const scaled: i64 = @intFromFloat(@round(clamped * 100.0));
    if (scaled < 0) try out.append(gpa, '-');
    const abs_scaled: u64 = @intCast(if (scaled < 0) -scaled else scaled);
    const int_part = abs_scaled / 100;
    const frac_part = abs_scaled % 100;
    try appendU64(gpa, out, int_part);
    try out.append(gpa, '.');
    try out.append(gpa, @as(u8, @intCast(frac_part / 10)) + '0');
    try out.append(gpa, @as(u8, @intCast(frac_part % 10)) + '0');
}

fn appendJsonBbox(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), b: [4]f32) std.mem.Allocator.Error!void {
    try out.append(gpa, '[');
    for (b, 0..) |coord, i| {
        if (i > 0) try out.append(gpa, ',');
        try appendFixed2(gpa, out, coord);
    }
    try out.append(gpa, ']');
}

fn appendJsonObjRef(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), ref: core.ObjRef) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, "{\"num\":");
    try appendU64(gpa, out, ref.num);
    try out.appendSlice(gpa, ",\"gen\":");
    try appendU64(gpa, out, ref.gen);
    try out.append(gpa, '}');
}

fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) std.mem.Allocator.Error!void {
    const hex = "0123456789abcdef";
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0C => try out.appendSlice(gpa, "\\f"),
            else => {
                if (ch < 0x20) {
                    const esc = [6]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F] };
                    try out.appendSlice(gpa, &esc);
                } else {
                    try out.append(gpa, ch);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

/// Executes page `page_idx` into a flat arena-backed `PageTape` allocated from `scratch.allocator()`.
/// Returned slices live in `scratch.allocator()` and remain valid until the caller resets `scratch`.
fn extractPageTape(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    page_idx: usize,
) anyerror!PageTape {
    if (page_idx >= doc.pages.len) return error.InvalidPageIndex;
    const page = doc.pages[page_idx];
    var resolver = try PageResolver.init(doc, res_table, scratch, page);
    var builder = TapeBuilder.initRotated(scratch.allocator(), &resolver, text.visiblePageBox(page), page.rotate);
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
        try executePageContents(doc, scratch, contents_val, page.ref, builder);
    }

    if (page.ref.num != 0 and res_table.pageHasTextAnnots(page.index.toInt())) {
        try executePageAnnotations(doc, scratch, builder, page.ref);
    }
    if (builder.resolver.oom) return error.OutOfMemory;
}

const ResolvedWithRef = struct {
    value: core.Value,
    ref: core.ObjRef,
};

fn resolveWithFinalRef(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    val: core.Value,
    fallback: core.ObjRef,
) anyerror!ResolvedWithRef {
    var cur = val;
    var last_ref = fallback;
    var depth: usize = 0;
    while (cur == .indirect and depth < 16) : (depth += 1) {
        last_ref = cur.indirect;
        cur = try doc.resolveObject(scratch, cur.indirect);
    }
    return .{ .value = cur, .ref = last_ref };
}

/// Resolves a page's `/Contents` (single stream, direct array, or indirect array of streams)
/// and executes each stream sequentially through a single continuous `content.Executor`,
/// updating `builder.setSourceStream(stream_ref)` before every stream so `GroundedSpan`
/// records the exact originating content stream `ObjRef`.
fn executePageContents(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    contents_val: core.Value,
    page_ref: core.ObjRef,
    builder: *TapeBuilder,
) anyerror!void {
    const resolved = resolveWithFinalRef(doc, scratch, contents_val, page_ref) catch |err| switch (err) {
        error.OutOfMemory, error.StreamTooLarge => return err,
        else => return,
    };

    switch (resolved.value) {
        .stream => |st| {
            const decoded = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
                error.OutOfMemory, error.StreamTooLarge => return err,
                else => return,
            };
            defer scratch.backing_allocator.free(decoded);
            if (decoded.len == 0) return;
            builder.setSourceStream(resolved.ref);
            var exec = content.Executor(TapeBuilder).init(scratch.allocator(), builder);
            defer exec.deinit();
            try exec.execute(decoded);
            if (builder.resolver.oom) return error.OutOfMemory;
        },
        .array => |arr| {
            if (arr.len == 0) return;
            const arena = scratch.allocator();

            // Concatenate `/Contents` array streams separated by `\n` (ISO 32000-1 §7.7.3.3)
            // so operands/arrays/strings spanning stream boundaries tokenize continuously,
            // while tracking per-stream byte boundaries for exact `GroundedSpan.source_stream`.
            var combined: std.ArrayListUnmanaged(u8) = .empty;
            defer combined.deinit(scratch.backing_allocator);
            var boundaries: std.ArrayListUnmanaged(content.StreamBoundary) = .empty;

            for (arr) |item| {
                const elem = resolveWithFinalRef(doc, scratch, item, page_ref) catch |err| switch (err) {
                    error.OutOfMemory, error.StreamTooLarge => return err,
                    else => continue,
                };
                const st = elem.value.asStream() orelse continue;
                const decoded = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
                    error.OutOfMemory, error.StreamTooLarge => return err,
                    else => continue,
                };
                defer scratch.backing_allocator.free(decoded);
                if (decoded.len == 0) continue;
                if (combined.items.len > 0 and !endsInsideLiteralString(combined.items)) {
                    try combined.append(scratch.backing_allocator, '\n');
                }
                try combined.appendSlice(scratch.backing_allocator, decoded);
                try boundaries.append(arena, .{
                    .end_offset = combined.items.len,
                    .ref = elem.ref,
                });
            }
            if (combined.items.len == 0) return;

            var exec = content.Executor(TapeBuilder).init(arena, builder);
            defer exec.deinit();
            try exec.executeWithBoundaries(combined.items, boundaries.items);
            if (builder.resolver.oom) return error.OutOfMemory;
        },
        else => {},
    }
}

fn endsInsideLiteralString(bytes: []const u8) bool {
    var paren_depth: usize = 0;
    var in_comment = false;
    var escaped = false;
    for (bytes) |b| {
        if (in_comment) {
            if (b == '\n' or b == '\r') in_comment = false;
            continue;
        }
        if (paren_depth > 0) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (b == '\\') {
                escaped = true;
            } else if (b == '(') {
                paren_depth += 1;
            } else if (b == ')') {
                paren_depth -= 1;
            }
        } else {
            if (b == '%') {
                in_comment = true;
            } else if (b == '(') {
                paren_depth = 1;
            }
        }
    }
    return paren_depth > 0;
}

fn extractSinglePage(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
    opts: ExtractOptions,
) anyerror!PageResult {
    var resolver = try PageResolver.init(doc, res_table, scratch, page);
    resolver.skip_vector_forms = true;
    var builder = TapeBuilder.initRotated(scratch.allocator(), &resolver, text.visiblePageBox(page), page.rotate);
    try runPageIntoBuilder(doc, res_table, scratch, page, &builder);

    // If a page has fewer than 50 non-whitespace glyphs and skipped vector-only Form XObjects,
    // re-run with full vector/image collection so `PageTriage` stays 100% exact.
    if (resolver.skipped_vector_forms and builder.non_ws_glyph_count < 50) {
        scratch.reset();
        resolver = try PageResolver.init(doc, res_table, scratch, page);
        builder = TapeBuilder.initRotated(scratch.allocator(), &resolver, text.visiblePageBox(page), page.rotate);
        try runPageIntoBuilder(doc, res_table, scratch, page, &builder);
    }

    const tape = try builder.finish();
    const triage = tape.computeTriage();
    if (opts.born_digital_only and isExcludedByBornDigitalOnly(triage)) {
        return .{
            .text = &.{},
            .glyphs_extracted = tape.glyphCount(),
            .triage = triage,
            .needs_ocr = triage != .born_digital,
        };
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(out_alloc);
    try tape.emitText(out_alloc, &out);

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
    const annots_val = try text.resolveIndirectNonFatal(doc, scratch, annots_entry);
    const annots_arr = annots_val.asArray() orelse return;
    if (annots_arr.len == 0) return;

    // Lazily resolved `/Catalog -> /AcroForm` (`/DR` fallback + `/NeedAppearances` flag).
    var acro_checked = false;
    var acro_dr_dict: ?core.DictView = null;
    var need_appearances = false;

    for (annots_arr) |annot_item| {
        if (annot_item == .indirect and try doc.isLinkAnnotWithoutApChecked(scratch, annot_item.indirect)) {
            continue;
        }
        const annot_val = try text.resolveIndirectNonFatal(doc, scratch, annot_item);
        const annot_dict = annot_val.asDict() orelse continue;

        const ap_entry_opt = annot_dict.get(.AP);
        const is_widget = annot_dict.getName(.Subtype) == .Widget;
        if (ap_entry_opt == null and !is_widget) continue;

        // Skip Hidden (bit 2 = 0x02) and NoView (bit 6 = 0x20) annotations.
        if (annot_dict.get(.F)) |f_val| {
            const f_direct = try text.resolveIndirectNonFatal(doc, scratch, f_val);
            if (f_direct.asInt()) |flags| {
                if ((flags & 0x22) != 0) continue;
            }
        }

        const rect_entry = annot_dict.get(.Rect) orelse continue;
        const rect = (try parseRectValue(doc, scratch, rect_entry)) orelse continue;
        if (rect.isEmpty()) continue;

        const glyphs_before = builder.glyphs_extracted;
        var has_ap_stream = false;

        if (ap_entry_opt) |ap_entry| ap_blk: {
            const ap_val = try text.resolveIndirectNonFatal(doc, scratch, ap_entry);
            const ap_dict = ap_val.asDict() orelse break :ap_blk;
            const n_entry = ap_dict.get(.N) orelse break :ap_blk;

            var target_entry: core.Value = n_entry;
            const n_val = try text.resolveIndirectNonFatal(doc, scratch, n_entry);
            const ap_stream: core.StreamRef = switch (n_val) {
                .stream => |s| s,
                .dict => |state_dict| blk: {
                    const as_val = annot_dict.get(.AS) orelse break :ap_blk;
                    const as_direct = try text.resolveIndirectNonFatal(doc, scratch, as_val);
                    const as_nid = as_direct.asName() orelse break :ap_blk;
                    const chosen = state_dict.get(as_nid) orelse break :ap_blk;
                    target_entry = chosen;
                    const chosen_val = try text.resolveIndirectNonFatal(doc, scratch, chosen);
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
                (try parseMatrixValue(doc, scratch, m_val)) orelse content.Matrix.identity
            else
                content.Matrix.identity;
            const form_bbox = if (ap_stream.dict.get(.BBox)) |b_val|
                try parseRectValue(doc, scratch, b_val)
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
                const fres_direct = try text.resolveIndirectNonFatal(doc, scratch, fres_val);
                if (fres_direct.asDict()) |d| {
                    scope_dicts_buf[scope_dicts_len] = d;
                    scope_dicts_len += 1;
                }
            }
            if (!acro_checked) {
                acro_checked = true;
                const info = try resolveAcroFormInfo(doc, scratch);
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
            if (builder.resolver.oom) return error.OutOfMemory;
        }

        // ISO 32000-1 §12.7.2: For visible /Widget annotations with no /AP (or empty /AP when
        // /AcroForm /NeedAppearances is true), synthesize text from pushbutton /MK /CA or text field /V.
        if (annot_dict.getName(.Subtype) == .Widget) {
            if (!acro_checked) {
                acro_checked = true;
                const info = try resolveAcroFormInfo(doc, scratch);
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

fn resolveAcroFormInfo(doc: *const core.Document, scratch: *core.PageScratch) std.mem.Allocator.Error!AcroFormInfo {
    const root_entry = doc.trailer.get(.Root) orelse return .{};
    const root_val = try text.resolveIndirectNonFatal(doc, scratch, root_entry);
    const root_dict = root_val.asDict() orelse return .{};
    const af_entry = root_dict.get(.AcroForm) orelse return .{};
    const af_val = try text.resolveIndirectNonFatal(doc, scratch, af_entry);
    const af_dict = af_val.asDict() orelse return .{};

    var info = AcroFormInfo{};
    if (af_dict.get(.DR)) |dr_entry| {
        const dr_val = try text.resolveIndirectNonFatal(doc, scratch, dr_entry);
        info.dr = dr_val.asDict();
    }
    if (af_dict.get(.NeedAppearances)) |na_entry| {
        const na_val = try text.resolveIndirectNonFatal(doc, scratch, na_entry);
        info.need_appearances = na_val.asBool() orelse false;
    }
    return info;
}

fn lookupInheritedFieldEntry(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    annot_dict: core.DictView,
    key_name: []const u8,
) std.mem.Allocator.Error!?core.Value {
    var cur = annot_dict;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        if (scratch.local_names.lookup(key_name)) |nid| {
            if (cur.get(nid)) |v| return v;
        }
        const p_entry = cur.get(.Parent) orelse return null;
        const p_val = try text.resolveIndirectNonFatal(doc, scratch, p_entry);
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
    const ft_val = (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "FT")) orelse return;
    const ft_direct = try text.resolveIndirectNonFatal(doc, scratch, ft_val);
    const ft_nid = ft_direct.asName() orelse return;
    const ft_str = scratch.local_names.resolve(ft_nid) orelse return;

    var raw_bytes: ?[]const u8 = null;
    var utf8_override: ?[]const u8 = null;
    if (std.mem.eql(u8, ft_str, "Btn")) {
        const ff_i64: i64 = blk: {
            const ff_v = (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "Ff")) orelse break :blk 0;
            const ff_d = try text.resolveIndirectNonFatal(doc, scratch, ff_v);
            break :blk ff_d.asInt() orelse 0;
        };
        // Bit 17 (0x10000) = Pushbutton; caption lives in /MK -> /CA.
        if ((ff_i64 & 0x10000) != 0) {
            if (scratch.local_names.lookup("MK")) |mk_nid| {
                if (annot_dict.get(mk_nid)) |mk_entry| {
                    const mk_val = try text.resolveIndirectNonFatal(doc, scratch, mk_entry);
                    if (mk_val.asDict()) |mk_dict| {
                        if (scratch.local_names.lookup("CA")) |ca_nid| {
                            if (mk_dict.get(ca_nid)) |ca_entry| {
                                const ca_val = try text.resolveIndirectNonFatal(doc, scratch, ca_entry);
                                if (ca_val.asString()) |s| raw_bytes = s.bytes;
                            }
                        }
                    }
                }
            }
        } else {
            const is_radio = (ff_i64 & (1 << 15)) != 0;
            var matched_state: ?[]const u8 = null;
            var has_as = false;
            if (scratch.local_names.lookup("AS")) |as_nid| {
                if (annot_dict.get(as_nid)) |as_entry| {
                    has_as = true;
                    const sv = try text.resolveIndirectNonFatal(doc, scratch, as_entry);
                    if (sv.asName()) |snid| {
                        if (scratch.local_names.resolve(snid)) |sname| {
                            if (!std.mem.eql(u8, sname, "Off") and sname.len > 0) {
                                matched_state = sname;
                            }
                        }
                    }
                }
            }
            if (has_as) {
                // Explicit /AS governs this widget's own checked state.
            } else if (!is_radio) {
                // Checkboxes may inherit /V directly when /AS is omitted.
                if (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "V")) |v_entry| {
                    const sv = try text.resolveIndirectNonFatal(doc, scratch, v_entry);
                    if (sv.asName()) |snid| {
                        if (scratch.local_names.resolve(snid)) |sname| {
                            if (!std.mem.eql(u8, sname, "Off") and sname.len > 0) {
                                matched_state = sname;
                            }
                        }
                    }
                }
            } else {
                // Radio button without /AS: only match inherited /V if this widget's /AP /N
                // sub-dictionary contains that exact state name key.
                if (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "V")) |v_entry| {
                    const sv = try text.resolveIndirectNonFatal(doc, scratch, v_entry);
                    if (sv.asName()) |snid| {
                        if (scratch.local_names.resolve(snid)) |sname| {
                            if (!std.mem.eql(u8, sname, "Off") and sname.len > 0) {
                                if (scratch.local_names.lookup("AP")) |ap_nid| {
                                    if (annot_dict.get(ap_nid)) |ap_entry| {
                                        const ap_val = try text.resolveIndirectNonFatal(doc, scratch, ap_entry);
                                        if (ap_val.asDict()) |ap_dict| {
                                            if (scratch.local_names.lookup("N")) |n_nid| {
                                                if (ap_dict.get(n_nid)) |n_entry| {
                                                    const n_val = try text.resolveIndirectNonFatal(doc, scratch, n_entry);
                                                    if (n_val.asDict()) |n_dict| {
                                                        if (n_dict.get(snid) != null) matched_state = sname;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if (matched_state != null) utf8_override = "✓";
        }
    } else if (std.mem.eql(u8, ft_str, "Tx")) {
        if (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "V")) |v_entry| {
            const v_val = try text.resolveIndirectNonFatal(doc, scratch, v_entry);
            if (v_val.asString()) |s| raw_bytes = s.bytes;
        }
    } else if (std.mem.eql(u8, ft_str, "Ch")) {
        if (try lookupInheritedFieldEntry(doc, scratch, annot_dict, "V")) |v_entry| {
            const v_val = try text.resolveIndirectNonFatal(doc, scratch, v_entry);
            if (v_val.asString()) |s| {
                raw_bytes = s.bytes;
            } else if (v_val.asArray()) |arr| {
                var joined: std.ArrayListUnmanaged(u8) = .empty;
                for (arr) |item| {
                    const iv = try text.resolveIndirectNonFatal(doc, scratch, item);
                    if (iv.asString()) |s| {
                        const part = try content.decodePdfTextString(scratch.allocator(), s.bytes);
                        if (part.len > 0) {
                            if (joined.items.len > 0) try joined.append(scratch.allocator(), ' ');
                            try joined.appendSlice(scratch.allocator(), part);
                        }
                    }
                }
                if (joined.items.len > 0) utf8_override = joined.items;
            }
        }
    }

    const utf8: []const u8 = if (utf8_override) |ov|
        ov
    else blk: {
        const raw = raw_bytes orelse return;
        if (raw.len == 0) return;
        break :blk try content.decodePdfTextString(scratch.allocator(), raw);
    };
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

fn parseRectValue(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    val: core.Value,
) std.mem.Allocator.Error!?content.Rect {
    const direct = try text.resolveIndirectNonFatal(doc, scratch, val);
    const arr = direct.asArray() orelse return null;
    if (arr.len < 4) return null;
    var vals: [4]f64 = undefined;
    for (0..4) |k| {
        const elem = try text.resolveIndirectNonFatal(doc, scratch, arr[k]);
        vals[k] = elem.asNumber() orelse return null;
    }
    return content.Rect.fromArray(vals);
}

fn parseMatrixValue(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    val: core.Value,
) std.mem.Allocator.Error!?content.Matrix {
    const direct = try text.resolveIndirectNonFatal(doc, scratch, val);
    const arr = direct.asArray() orelse return null;
    if (arr.len < 6) return null;
    var vals: [6]f64 = undefined;
    for (0..6) |k| {
        const elem = try text.resolveIndirectNonFatal(doc, scratch, arr[k]);
        vals[k] = elem.asNumber() orelse return null;
    }
    return .{ .m = vals };
}

comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(resources);
    std.testing.refAllDecls(text);
    std.testing.refAllDecls(layout);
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
    try w.writeAll("16 0 obj\n<< /Type /XObject /Subtype /Image /Width 256 /Height 256 /Length 1 >>\nstream\nX\nendstream\nendobj\n");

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

test "radio button without /AS only matches inherited /V via its /AP /N keys" {
    const gpa = std.testing.allocator;
    const empty_ap = "";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 7 0 R] >> >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 300 300] >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Annots [5 0 R 6 0 R 7 0 R] >> endobj\n");
    // 4: Radio parent with /V /OptA and /Ff 32768 (1 << 15)
    try w.writeAll("4 0 obj << /FT /Btn /Ff 32768 /V /OptA /Kids [5 0 R 6 0 R] >> endobj\n");
    // 5: Selected child radio (no /AS, /AP /N has /OptA)
    try w.writeAll("5 0 obj << /Type /Annot /Subtype /Widget /F 4 /Parent 4 0 R /Rect [20 100 40 120] /AP << /N << /OptA 8 0 R /Off 8 0 R >> >> >> endobj\n");
    // 6: Unselected child radio (no /AS, /AP /N has /OptB only)
    try w.writeAll("6 0 obj << /Type /Annot /Subtype /Widget /F 4 /Parent 4 0 R /Rect [20 140 40 160] /AP << /N << /OptB 8 0 R /Off 8 0 R >> >> >> endobj\n");
    // 7: Checkbox without /AS inheriting /V /Yes (Ff 0)
    try w.writeAll("7 0 obj << /Type /Annot /Subtype /Widget /F 4 /FT /Btn /Ff 0 /V /Yes /Rect [20 180 40 200] >> endobj\n");
    try w.print("8 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ empty_ap.len, empty_ap });
    try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    const check_count = std.mem.count(u8, res.utf8, "✓");
    try std.testing.expectEqual(@as(usize, 2), check_count);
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
        // Verify raw 128 KiB SFNT binary is NOT retained inside ResourceTable.arena even when loaded for partial-ToUnicode fallback.
        var opened_rt = try OpenedDocument.open(gpa, core.ByteSource.fromMemory(aw.written()), .{});
        defer opened_rt.close();
        var rt = try ResourceTable.buildForDocument(&opened_rt.doc, gpa);
        defer rt.deinit();
        try std.testing.expect(rt.arena.queryCapacity() < 64 * 1024);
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

test "extractMarkdown and extractJson are byte-deterministic across threads=1 and threads=4 with valid global GroundedSpans" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    var m1 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer m1.deinit(gpa);
    var m4 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4 });
    defer m4.deinit(gpa);

    try std.testing.expectEqualStrings(m1.markdown, m4.markdown);
    try std.testing.expectEqual(m1.spans.len, m4.spans.len);
    try std.testing.expectEqual(@as(usize, 4), m1.pages.len);
    try std.testing.expectEqual(@as(usize, 4), m1.page_triages.len);
    try std.testing.expectEqual(@as(usize, 1), m1.needs_ocr_pages.len);
    try std.testing.expectEqual(core.PageIndex.fromInt(3), m1.needs_ocr_pages[0]);
    try std.testing.expectEqual(core.PageTriage.image_only_scan, m1.page_triages[3]);

    // Verify every document-global GroundedSpan slices valid non-empty UTF-8 inside `m1.markdown`.
    try std.testing.expect(m1.spans.len >= 3);
    for (m1.spans, m4.spans) |s1, s4| {
        try std.testing.expectEqual(s1.page, s4.page);
        try std.testing.expectEqual(s1.utf8_offset, s4.utf8_offset);
        try std.testing.expectEqual(s1.utf8_len, s4.utf8_len);
        try std.testing.expectEqual(s1.source_stream, s4.source_stream);
        const start: usize = s1.utf8_offset;
        const end: usize = start + s1.utf8_len;
        try std.testing.expect(end <= m1.markdown.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(m1.markdown[start..end]));
    }
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "Hello World") != null);
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "日本") != null);

    const j1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer gpa.free(j1);
    const j4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4 });
    defer gpa.free(j4);

    try std.testing.expectEqualStrings(j1, j4);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"version\":\"0.1.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"page_count\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"triage\":\"image_only_scan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"needs_ocr\":true") != null);

    // Parse with std.json to guarantee strict RFC 8259 validity.
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, j1, .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 4), root_obj.get("page_count").?.integer);
    try std.testing.expectEqual(@as(usize, 4), root_obj.get("pages").?.array.items.len);
}

test "Audit #5: multi-stream and indirect-array /Contents record exact per-stream source_stream and doc_utf8_offset" {
    const gpa = std.testing.allocator;
    const s5 = "BT /F1 12 Tf 72 700 Td (Hello) Tj ET";
    const s6 = "BT /F1 12 Tf 72 680 Td (World) Tj ET";
    const s7 = "BT /F1 12 Tf 72 700 Td (Alpha) Tj ET";
    const s8 = "BT /F1 12 Tf 72 680 Td (Beta) Tj ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Resources << /Font << /F1 10 0 R >> >> >> endobj\n");
    // Page 0: direct array /Contents [5 0 R 6 0 R]
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents [5 0 R 6 0 R] >> endobj\n");
    // Page 1: indirect array /Contents 9 0 R -> [7 0 R 8 0 R]
    try w.writeAll("4 0 obj << /Type /Page /Parent 2 0 R /Contents 9 0 R >> endobj\n");
    try w.print("5 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s5.len, s5 });
    try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s6.len, s6 });
    try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s7.len, s7 });
    try w.print("8 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s8.len, s8 });
    try w.writeAll("9 0 obj [7 0 R 8 0 R] endobj\n");
    try w.writeAll("10 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    try w.writeAll("trailer << /Size 11 /Root 1 0 R >>\n%%EOF\n");

    const pdf = aw.written();

    var md_res = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer md_res.deinit(gpa);

    const j1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer gpa.free(j1);
    const j4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4 });
    defer gpa.free(j4);
    try std.testing.expectEqualStrings(j1, j4);

    // Check PageTape glyphs directly have distinct source_stream refs (5 vs 6 on p0, 7 vs 8 on p1).
    var opened = try OpenedDocument.open(gpa, core.ByteSource.fromMemory(pdf), .{});
    defer opened.close();
    var res_table = try ResourceTable.buildForDocument(&opened.doc, gpa);
    defer res_table.deinit();
    var scratch = opened.doc.createScratch(gpa);
    defer scratch.deinit();

    const tape0 = try extractPageTape(&opened.doc, &res_table, &scratch, 0);
    try std.testing.expectEqual(core.ObjRef.init(5, 0), tape0.glyphs[0].source_stream);
    try std.testing.expectEqual(core.ObjRef.init(6, 0), tape0.glyphs[tape0.glyphs.len - 1].source_stream);

    scratch.reset();
    const tape1 = try extractPageTape(&opened.doc, &res_table, &scratch, 1);
    try std.testing.expectEqual(core.ObjRef.init(7, 0), tape1.glyphs[0].source_stream);
    try std.testing.expectEqual(core.ObjRef.init(8, 0), tape1.glyphs[tape1.glyphs.len - 1].source_stream);

    // Check JSON spans carry exact per-stream source_stream and cumulative doc_utf8_offset.
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, j1, .{});
    defer parsed.deinit();
    const pages = parsed.value.object.get("pages").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), pages.len);

    // Every span in JSON must include `doc_utf8_offset` slicing exact matching text in `md_res.markdown`.
    var found_world_stream6 = false;
    var found_alpha_stream7 = false;
    var found_beta_stream8 = false;
    for (pages) |pg| {
        const pg_md = pg.object.get("markdown").?.string;
        for (pg.object.get("spans").?.array.items) |sp_val| {
            const sp = sp_val.object;
            const off: usize = @intCast(sp.get("utf8_offset").?.integer);
            const len: usize = @intCast(sp.get("utf8_len").?.integer);
            const doc_off: usize = @intCast(sp.get("doc_utf8_offset").?.integer);
            const snum = sp.get("source_stream").?.object.get("num").?.integer;
            const page_slice = pg_md[off .. off + len];
            const doc_slice = md_res.markdown[doc_off .. doc_off + len];
            try std.testing.expectEqualStrings(page_slice, doc_slice);
            if (std.mem.eql(u8, page_slice, "World") and snum == 6) found_world_stream6 = true;
            if (std.mem.eql(u8, page_slice, "Alpha") and snum == 7) found_alpha_stream7 = true;
            if (std.mem.eql(u8, page_slice, "Beta") and snum == 8) found_beta_stream8 = true;
        }
    }
    try std.testing.expect(found_world_stream6);
    try std.testing.expect(found_alpha_stream7);
    try std.testing.expect(found_beta_stream8);
}

test "Audit #3 & #4: tight mem_budget_bytes never swallows OOM or returns silently corrupted text" {
    const gpa = std.testing.allocator;
    const tounicode_plain =
        "/CIDInit /ProcSet findresource begin\n" ++
        "12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<0001> <65E5>\nendbfchar\n" ++
        "endcmap end end\n";
    const tu_flate = try testCompressZlib(gpa, tounicode_plain);
    defer gpa.free(tu_flate);

    const cs = "BT /FInline 12 Tf 72 720 Td <0001> Tj ET";

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 /MediaBox [0 0 612 792] >> endobj\n");
    for (0..4) |p| {
        // Inline (direct) font dictionary so Phase 3 decodes it lazily via PageResolver.decodeInlineFont.
        try w.print(
            "{d} 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /FInline << /Type /Font /Subtype /Type0 /BaseFont /InlineCJK /Encoding /Identity-H /ToUnicode 8 0 R /DescendantFonts [9 0 R] >> >> >> /Contents 7 0 R >> endobj\n",
            .{3 + p},
        );
    }
    try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs.len, cs });
    try w.print("8 0 obj << /Filter /FlateDecode /Length {d} >>\nstream\n", .{tu_flate.len});
    try w.writeAll(tu_flate);
    try w.writeAll("\nendstream\nendobj\n");
    try w.writeAll("9 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /InlineCJK /DW 1000 >> endobj\n");
    try w.writeAll("trailer << /Size 10 /Root 1 0 R >>\n%%EOF\n");

    const pdf = aw.written();
    const expected_utf8 = "日\x0C日\x0C日\x0C日\x0C";
    const ref_json = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer gpa.free(ref_json);

    // Sweep budgets across the OOM boundary: every call must either fail with OutOfMemory
    // or succeed with the EXACT reference output (zero silent corruption!).
    var oom_seen_utf8 = false;
    var ok_seen_utf8 = false;
    var limit: usize = 8 * 1024;
    while (limit <= 192 * 1024) : (limit += 2048) {
        if (extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .mem_budget_bytes = limit })) |*r1| {
            var owned = r1.*;
            defer owned.deinit(gpa);
            try std.testing.expectEqualStrings(expected_utf8, owned.utf8);
            ok_seen_utf8 = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            oom_seen_utf8 = true;
        }

        if (extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .mem_budget_bytes = limit })) |*r4| {
            var owned = r4.*;
            defer owned.deinit(gpa);
            try std.testing.expectEqualStrings(expected_utf8, owned.utf8);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(oom_seen_utf8 and ok_seen_utf8);

    // `extractJson` must also strictly enforce `mem_budget_bytes` (no bypass on JSON output buffer).
    var json_oom = false;
    if (extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .mem_budget_bytes = ref_json.len })) |j| {
        gpa.free(j);
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        json_oom = true;
    }
    try std.testing.expect(json_oom);
}

test "Audit #1: extractJson streams one page at a time with bounded peak memory and matches serializeMarkdownResultJson" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    var md_res = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer md_res.deinit(gpa);
    const j_from_md = try serializeMarkdownResultJson(gpa, &md_res);
    defer gpa.free(j_from_md);

    const j1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer gpa.free(j1);
    const j4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4 });
    defer gpa.free(j4);

    try std.testing.expectEqualStrings(j_from_md, j1);
    try std.testing.expectEqualStrings(j1, j4);

    // Build a 120-page synthetic PDF with multi-line paragraphs and verify streaming
    // `extractJson(threads=1)` has strictly lower peak live allocation than holding all
    // PageLayouts + doc_md + doc_spans via `extractMarkdown` + `serializeMarkdownResultJson`.
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    const page_count: usize = 120;
    const stream_body =
        "BT /F1 10 Tf " ++
        "72 740 Td (Quarterly Financial Summary Paragraph One With Multiple Words) Tj " ++
        "0 -24 Td (Operating Margin Analysis Paragraph Two With Steady Growth) Tj " ++
        "0 -24 Td (Cash Flow Statement Summary Paragraph Three With Details) Tj " ++
        "0 -24 Td (Balance Sheet Highlights Paragraph Four Across Regions) Tj " ++
        "0 -24 Td (Capital Allocation Policy Paragraph Five For Long Term Value) Tj " ++
        "0 -24 Td (Segment Revenue Breakdown Paragraph Six Across Geographies) Tj " ++
        "0 -24 Td (Research And Development Paragraph Seven Investment Roadmap) Tj " ++
        "0 -24 Td (Risk Factors Disclosure Paragraph Eight Regulatory Overview) Tj ET";
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [");
    for (0..page_count) |p| {
        if (p > 0) try w.writeByte(' ');
        try w.print("{d} 0 R", .{5 + p});
    }
    try w.print("] /Count {d} /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> >> endobj\n", .{page_count});
    try w.writeAll("3 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ stream_body.len, stream_body });
    for (0..page_count) |p| {
        try w.print("{d} 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n", .{5 + p});
    }
    try w.print("trailer << /Size {d} /Root 1 0 R >>\n%%EOF\n", .{5 + page_count});

    var b_stream = core.BudgetAllocator.init(gpa, 0);
    const j_stream = try extractJson(b_stream.allocator(), core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer b_stream.allocator().free(j_stream);
    const stream_peak = b_stream.peakBytes();

    var b_md = core.BudgetAllocator.init(gpa, 0);
    var m_all = try extractMarkdown(b_md.allocator(), core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer m_all.deinit(b_md.allocator());
    const j_all = try serializeMarkdownResultJson(b_md.allocator(), &m_all);
    defer b_md.allocator().free(j_all);
    const md_peak = b_md.peakBytes();

    try std.testing.expectEqualStrings(j_all, j_stream);
    try std.testing.expect(stream_peak < md_peak);
}

test "Round 2 review: multi-stream /Contents preserves operands spanning stream boundaries" {
    const gpa = std.testing.allocator;
    const s1 = "BT /F1 12 Tf 72 700 Td [(4- ORDINARIA ->Junio, )";
    const s2 = "(EXTRAORDINARIA->SEPTIEMBRE)] TJ ET";
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> >> endobj\n");
    try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents [5 0 R 6 0 R] >> endobj\n");
    try w.writeAll("4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    try w.print("5 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s1.len, s1 });
    try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ s2.len, s2 });
    try w.writeAll("trailer << /Size 7 /Root 1 0 R >>\n%%EOF\n");

    var res = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer res.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "ORDINARIA") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.utf8, "EXTRAORDINARIA->SEPTIEMBRE") != null);

    const md_text = try extractMarkdownText(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer gpa.free(md_text);
    var md_full = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
    defer md_full.deinit(gpa);
    try std.testing.expectEqualStrings(md_full.markdown, md_text);
}

fn buildTriageSyntheticPdf(allocator: std.mem.Allocator, include_valid_pages: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    // >= 300 small closed subpaths -> .vector_outlined_text
    var vec_cs: std.Io.Writer.Allocating = .init(allocator);
    defer vec_cs.deinit();
    for (0..310) |idx| {
        const x = 20 + (idx % 30) * 15;
        const y = 700 - (idx / 30) * 15;
        try vec_cs.writer.print("{d} {d} 8 8 re f\n", .{ x, y });
    }

    const five_streams = [_][]const u8{
        // Page 0: .born_digital
        "BT /F1 12 Tf 72 720 Td (BornDigitalAlpha) Tj ET\n",
        // Page 1: .garbled_encoding (12 PUA glyphs + 4 ASCII "LEAK" => 75% PUA > 30%)
        "BT /F2 12 Tf 72 720 Td <000100010001000100010001000100010001000100010001> Tj /F1 12 Tf 200 0 Td (LEAK) Tj ET\n",
        // Page 2: .image_only_scan (0 glyphs + large image >= 35% page coverage)
        "q 500 0 0 700 50 50 cm /Im1 Do Q\n",
        // Page 3: .vector_outlined_text (0 glyphs + 310 small closed subpaths)
        vec_cs.written(),
        // Page 4: .hybrid_partial_scan (large image >= 50% coverage + 12 valid ASCII glyphs < 50)
        "q 550 0 0 750 20 20 cm /Im1 Do Q\nBT /F1 12 Tf 72 720 Td (HybridKeepMe) Tj ET\n",
    };
    const excluded_streams = [_][]const u8{
        "BT /F2 12 Tf 72 720 Td <000100010001000100010001000100010001000100010001> Tj /F1 12 Tf 200 0 Td (NOLEAK) Tj ET\n",
        "q 500 0 0 700 50 50 cm /Im1 Do Q\n",
        vec_cs.written(),
    };
    const page_streams: []const []const u8 = if (include_valid_pages) &five_streams else &excluded_streams;
    const count = page_streams.len;
    const f1_obj = 3 + 2 * count;
    const f2_obj = f1_obj + 1;
    const cmap_obj = f1_obj + 2;
    const cid_obj = f1_obj + 3;
    const img_obj = f1_obj + 4;

    const pua_tounicode_cmap =
        "/CIDInit /ProcSet findresource begin\n" ++
        "12 dict begin begincmap\n" ++
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n" ++
        "1 beginbfchar\n<0001> <E001>\nendbfchar\n" ++
        "endcmap end end\n";

    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    try w.writeAll("2 0 obj << /Type /Pages /Kids [");
    for (0..count) |p| {
        if (p > 0) try w.writeByte(' ');
        try w.print("{d} 0 R", .{3 + p});
    }
    try w.print(
        "] /Count {d} /MediaBox [0 0 612 792] /Resources << /Font << /F1 {d} 0 R /F2 {d} 0 R >> /XObject << /Im1 {d} 0 R >> >> >> endobj\n",
        .{ count, f1_obj, f2_obj, img_obj },
    );
    for (0..count) |p| {
        try w.print("{d} 0 obj << /Type /Page /Parent 2 0 R /Contents {d} 0 R >> endobj\n", .{ 3 + p, 3 + count + p });
    }
    for (page_streams, 0..) |ps, p| {
        try w.print("{d} 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ 3 + count + p, ps.len, ps });
    }
    try w.print("{d} 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n", .{f1_obj});
    try w.print("{d} 0 obj << /Type /Font /Subtype /Type0 /BaseFont /PuaFont /Encoding /Identity-H /ToUnicode {d} 0 R /DescendantFonts [{d} 0 R] >> endobj\n", .{ f2_obj, cmap_obj, cid_obj });
    try w.print("{d} 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cmap_obj, pua_tounicode_cmap.len, pua_tounicode_cmap });
    try w.print("{d} 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /PuaFont /DW 1000 >> endobj\n", .{cid_obj});
    try w.print("{d} 0 obj << /Type /XObject /Subtype /Image /Width 256 /Height 256 /Length 1 >>\nstream\nX\nendstream\nendobj\n", .{img_obj});
    try w.print("trailer << /Size {d} /Root 1 0 R >>\n%%EOF\n", .{img_obj + 1});

    var list = aw.toArrayList();
    return list.toOwnedSlice(allocator);
}

test "v0.1.1: born_digital_only excludes garbled/scan/vector pages while keeping born_digital and hybrid_partial_scan" {
    const gpa = std.testing.allocator;
    const pdf = try buildTriageSyntheticPdf(gpa, true);
    defer gpa.free(pdf);

    // Baseline (default) includes garbled page text ("LEAK" and U+E001 = EF 80 81).
    var md_default = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer md_default.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 5), md_default.page_triages.len);
    try std.testing.expectEqual(core.PageTriage.born_digital, md_default.page_triages[0]);
    try std.testing.expectEqual(core.PageTriage.garbled_encoding, md_default.page_triages[1]);
    try std.testing.expectEqual(core.PageTriage.image_only_scan, md_default.page_triages[2]);
    try std.testing.expectEqual(core.PageTriage.vector_outlined_text, md_default.page_triages[3]);
    try std.testing.expectEqual(core.PageTriage.hybrid_partial_scan, md_default.page_triages[4]);
    try std.testing.expect(std.mem.indexOf(u8, md_default.markdown, "LEAK") != null);
    try std.testing.expect(std.mem.indexOf(u8, md_default.markdown, "\xEE\x80\x81") != null);

    // UTF-8 with born_digital_only=true across threads=1 and threads=4.
    var utf8_1 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer utf8_1.deinit(gpa);
    var utf8_4 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer utf8_4.deinit(gpa);
    try std.testing.expectEqualStrings(utf8_1.utf8, utf8_4.utf8);
    try std.testing.expect(std.mem.indexOf(u8, utf8_1.utf8, "BornDigitalAlpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, utf8_1.utf8, "HybridKeepMe") != null);
    try std.testing.expect(std.mem.indexOf(u8, utf8_1.utf8, "LEAK") == null);
    try std.testing.expect(std.mem.indexOf(u8, utf8_1.utf8, "\xEE\x80\x81") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, utf8_1.utf8, "\x0C"));

    // Markdown + MarkdownText with born_digital_only=true across threads=1 and threads=4.
    var m1 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer m1.deinit(gpa);
    var m4 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer m4.deinit(gpa);
    const mt = try extractMarkdownText(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer gpa.free(mt);
    try std.testing.expectEqualStrings(m1.markdown, m4.markdown);
    try std.testing.expectEqualStrings(m1.markdown, mt);
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "BornDigitalAlpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "HybridKeepMe") != null);
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "LEAK") == null);
    try std.testing.expect(std.mem.indexOf(u8, m1.markdown, "\xEE\x80\x81") == null);
    try std.testing.expectEqual(@as(usize, 4), m1.needs_ocr_pages.len);
    for (m1.spans) |sp| {
        try std.testing.expect(sp.page.toInt() == 0 or sp.page.toInt() == 4);
        const start: usize = sp.utf8_offset;
        const end: usize = start + sp.utf8_len;
        try std.testing.expect(end <= m1.markdown.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(m1.markdown[start..end]));
    }

    // JSON with born_digital_only=true across threads=1 and threads=4 matches serializeMarkdownResultJson.
    const j1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer gpa.free(j1);
    const j4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer gpa.free(j4);
    const j_from_md = try serializeMarkdownResultJson(gpa, &m1);
    defer gpa.free(j_from_md);
    try std.testing.expectEqualStrings(j1, j4);
    try std.testing.expectEqualStrings(j_from_md, j1);
    try std.testing.expect(std.mem.indexOf(u8, j1, "LEAK") == null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\xEE\x80\x81") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, j1, .{});
    defer parsed.deinit();
    const pages = parsed.value.object.get("pages").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), pages.len);
    try std.testing.expectEqualStrings("garbled_encoding", pages[1].object.get("triage").?.string);
    try std.testing.expect(pages[1].object.get("needs_ocr").?.bool);
    try std.testing.expectEqualStrings("", pages[1].object.get("markdown").?.string);
    try std.testing.expectEqual(@as(usize, 0), pages[1].object.get("blocks").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), pages[1].object.get("spans").?.array.items.len);
    try std.testing.expectEqualStrings("hybrid_partial_scan", pages[4].object.get("triage").?.string);
    try std.testing.expect(std.mem.indexOf(u8, pages[4].object.get("markdown").?.string, "HybridKeepMe") != null);

    // Verify page 4 doc_utf8_offset slices exact text inside m1.markdown.
    for (pages[4].object.get("spans").?.array.items) |sp_val| {
        const sp = sp_val.object;
        const off: usize = @intCast(sp.get("utf8_offset").?.integer);
        const len: usize = @intCast(sp.get("utf8_len").?.integer);
        const doc_off: usize = @intCast(sp.get("doc_utf8_offset").?.integer);
        const pg_md = pages[4].object.get("markdown").?.string;
        try std.testing.expectEqualStrings(pg_md[off .. off + len], m1.markdown[doc_off .. doc_off + len]);
    }
}

test "v0.1.1: born_digital_only returns empty text/markdown cleanly when 0 valid pages remain" {
    const gpa = std.testing.allocator;
    const pdf = try buildTriageSyntheticPdf(gpa, false);
    defer gpa.free(pdf);

    var utf8_1 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer utf8_1.deinit(gpa);
    var utf8_4 = try extractUtf8(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer utf8_4.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), utf8_1.utf8.len);
    try std.testing.expectEqual(@as(usize, 0), utf8_4.utf8.len);
    try std.testing.expectEqual(@as(u64, 3), utf8_1.stats.pages_processed);
    try std.testing.expectEqual(@as(u64, 3), utf8_1.stats.needs_ocr_pages);

    var m1 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer m1.deinit(gpa);
    var m4 = try extractMarkdown(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer m4.deinit(gpa);
    const mt = try extractMarkdownText(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer if (mt.len > 0) gpa.free(mt);
    try std.testing.expectEqual(@as(usize, 0), m1.markdown.len);
    try std.testing.expectEqual(@as(usize, 0), m4.markdown.len);
    try std.testing.expectEqual(@as(usize, 0), mt.len);
    try std.testing.expectEqual(@as(usize, 0), m1.spans.len);
    try std.testing.expectEqual(@as(usize, 3), m1.needs_ocr_pages.len);

    const j1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .born_digital_only = true });
    defer gpa.free(j1);
    const j4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .born_digital_only = true });
    defer gpa.free(j4);
    try std.testing.expectEqualStrings(j1, j4);
    try std.testing.expect(std.mem.indexOf(u8, j1, "NOLEAK") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, j1, .{});
    defer parsed.deinit();
    const pages = parsed.value.object.get("pages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), pages.len);
    for (pages) |pg| {
        try std.testing.expectEqualStrings("", pg.object.get("markdown").?.string);
        try std.testing.expect(pg.object.get("needs_ocr").?.bool);
    }
}

test "v0.1.1: extractJson with include_spans=false omits spans deterministically across threads" {
    const gpa = std.testing.allocator;
    const pdf = try buildMultiPageSyntheticPdf(gpa);
    defer gpa.free(pdf);

    const full_json = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1 });
    defer gpa.free(full_json);

    const ns1 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 1, .include_spans = false });
    defer gpa.free(ns1);
    const ns4 = try extractJson(gpa, core.ByteSource.fromMemory(pdf), .{ .threads = 4, .include_spans = false });
    defer gpa.free(ns4);
    try std.testing.expectEqualStrings(ns1, ns4);
    try std.testing.expect(ns1.len < full_json.len);
    try std.testing.expect(std.mem.indexOf(u8, ns1, "\"spans\"") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, ns1, .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 4), root_obj.get("page_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), root_obj.get("needs_ocr_pages").?.array.items.len);
    const pages = root_obj.get("pages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), pages.len);
    for (pages) |pg| {
        try std.testing.expect(pg.object.get("triage") != null);
        try std.testing.expect(pg.object.get("needs_ocr") != null);
        try std.testing.expect(pg.object.get("markdown") != null);
        try std.testing.expect(pg.object.get("blocks") != null);
        try std.testing.expect(pg.object.get("tables") != null);
        try std.testing.expect(pg.object.get("spans") == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, pages[0].object.get("markdown").?.string, "Hello World") != null);

    // Combining born_digital_only=true with include_spans=false is deterministic across threads
    // and strips both garbled content and spans.
    const triage_pdf = try buildTriageSyntheticPdf(gpa, true);
    defer gpa.free(triage_pdf);
    const comb1 = try extractJson(gpa, core.ByteSource.fromMemory(triage_pdf), .{
        .threads = 1,
        .born_digital_only = true,
        .include_spans = false,
    });
    defer gpa.free(comb1);
    const comb4 = try extractJson(gpa, core.ByteSource.fromMemory(triage_pdf), .{
        .threads = 4,
        .born_digital_only = true,
        .include_spans = false,
    });
    defer gpa.free(comb4);
    try std.testing.expectEqualStrings(comb1, comb4);
    try std.testing.expect(std.mem.indexOf(u8, comb1, "\"spans\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, comb1, "LEAK") == null);
    try std.testing.expect(std.mem.indexOf(u8, comb1, "BornDigitalAlpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, comb1, "HybridKeepMe") != null);
}

test "Regression: Rotate 90/180/270, subset CID space_width, skip_vector_forms inherited font, inline font scopes, partial ToUnicode, UseCMap, StructParents MCID ActualText, PageTriage image grid, and JSON v0.1.2" {
    const gpa = std.testing.allocator;

    // 1. /Rotate 90 page with horizontal visual text ("Rot90Left" -> "Rot90Right") and JSON v0.1.2.
    {
        const cs_rot = "BT /F1 12 Tf 0 1 -1 0 100 80 Tm (Rot90Left) Tj 0 1 -1 0 100 138 Tm (Rot90Right) Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Rotate 90 /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_rot.len, cs_rot });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.writeAll("trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqualStrings("Rot90Left Rot90Right", md.markdown);
        try std.testing.expect(md.spans.len >= 1);
        // Upright X0 is y - by0 = 80, upright Y0 is bx1 - x = 612 - 100 = 512.
        try std.testing.expect(md.spans[0].bbox_pt[0] >= 75.0 and md.spans[0].bbox_pt[0] <= 85.0);
        try std.testing.expect(md.spans[0].bbox_pt[1] >= 500.0 and md.spans[0].bbox_pt[1] <= 530.0);

        const js = try extractJson(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer gpa.free(js);
        try std.testing.expect(std.mem.indexOf(u8, js, "\"version\":\"0.1.2\"") != null);
    }

    // 2. Subset Type0 CIDFont where CID 0x07 -> ' ' (W=348) and CID 0x20 -> 'T' (W=682) with tight TJ space.
    {
        const tu_cid =
            "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n" ++
            "3 beginbfchar\n<0007> <0020>\n<0020> <0054>\n<0021> <0061>\nendbfchar\n";
        const cs_cid = "BT /F1 14 Tf 72 720 Td [<0020>0<0007>170<0021>] TJ ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_cid.len, cs_cid });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /SubBold /Encoding /Identity-H /ToUnicode 6 0 R /DescendantFonts [7 0 R] >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ tu_cid.len, tu_cid });
        try w.writeAll("7 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /SubBold /DW 1000 /W [7 [348] 32 [682] 33 [600]] >> endobj\n");
        try w.writeAll("trailer << /Size 8 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqualStrings("T a", md.markdown);
    }

    // 3. skip_vector_forms preserves Form XObject text inheriting /Font from parent Page (repro1).
    {
        const body55 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        const cs_p = "BT /F1 12 Tf 72 720 Td (" ++ body55 ++ ") Tj ET\n/Fm1 Do";
        const cs_f = "BT /F1 12 Tf 72 680 Td (InheritedFormText) Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F1 5 0 R >> /XObject << /Fm1 6 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_p.len, cs_p });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.print("6 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /ProcSet [/PDF /Text] >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_f.len, cs_f });
        try w.writeAll("trailer << /Size 7 /Root 1 0 R >>\n%%EOF\n");

        var ext = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer ext.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, ext.utf8, "InheritedFormText") != null);
    }

    // 4. Scope-keyed inline_fonts across two Form XObjects with distinct inline /F1 fonts (repro2).
    {
        const tu_a = "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n1 beginbfchar\n<01> <0041>\nendbfchar\n";
        const tu_b = "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n1 beginbfchar\n<01> <0042>\nendbfchar\n";
        const fm_a = "BT /F1 12 Tf 72 720 Td <01> Tj ET";
        const fm_b = "BT /F1 12 Tf 90 720 Td <01> Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /XObject << /Fm1 5 0 R /Fm2 6 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.writeAll("4 0 obj << /Length 15 >>\nstream\n/Fm1 Do\n/Fm2 Do\nendstream\nendobj\n");
        try w.print("5 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /CustomA /ToUnicode 7 0 R >> >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ fm_a.len, fm_a });
        try w.print("6 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /CustomB /ToUnicode 8 0 R >> >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ fm_b.len, fm_b });
        try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ tu_a.len, tu_a });
        try w.print("8 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ tu_b.len, tu_b });
        try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

        var ext = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer ext.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, ext.utf8, "A") != null);
        try std.testing.expect(std.mem.indexOf(u8, ext.utf8, "B") != null);
    }

    // 5. Partial /ToUnicode falls through to embedded FontFile2 TrueType cmap (repro3).
    {
        const sfnt = try font.truetype.buildSyntheticTestSfnt(gpa);
        defer gpa.free(sfnt);
        // Synthetic SFNT maps GID 1 -> 'A', GID 2 -> 'B', GID 3 -> 'あ'. Partial ToUnicode maps only <0002> -> "fi".
        const partial_tu = "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n1 beginbfchar\n<0002> <00660069>\nendbfchar\n";
        const cs_part = "BT /F1 12 Tf 72 720 Td <000200010003> Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_part.len, cs_part });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /PartSub /Encoding /Identity-H /ToUnicode 6 0 R /DescendantFonts [7 0 R] >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ partial_tu.len, partial_tu });
        try w.writeAll("7 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /PartSub /DW 600 /CIDToGIDMap /Identity /FontDescriptor 8 0 R >> endobj\n");
        try w.writeAll("8 0 obj << /Type /FontDescriptor /FontName /PartSub /Flags 4 /FontFile2 9 0 R >> endobj\n");
        try w.print("9 0 obj << /Length {d} >>\nstream\n", .{sfnt.len});
        try w.writeAll(sfnt);
        try w.writeAll("\nendstream\nendobj\n");
        try w.writeAll("trailer << /Size 10 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqualStrings("fiAあ", md.markdown);
        try std.testing.expectEqual(core.PageTriage.born_digital, md.page_triages[0]);
    }

    // 6. StructTreeRoot /ParentTree + page /StructParents resolves /MCID BDC /ActualText (pdf20-utf8-test).
    {
        const cs_mcid = "/Span << /MCID 0 >> BDC q 180 0 0 90 72 590 cm /Im0 Do Q EMC";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-2.0\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R /StructTreeRoot 6 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /StructParents 0 /Resources << /XObject << /Im0 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_mcid.len, cs_mcid });
        try w.writeAll("5 0 obj << /Type /XObject /Subtype /Image /Width 64 /Height 64 /Length 1 >>\nstream\nX\nendstream\nendobj\n");
        try w.writeAll("6 0 obj << /Type /StructTreeRoot /ParentTree 7 0 R >> endobj\n");
        try w.writeAll("7 0 obj << /Nums [0 [8 0 R]] >> endobj\n");
        try w.writeAll("8 0 obj << /Type /StructElem /S /Span /ActualText <EFBBBF504446205554462D38204C6F676F> >> endobj\n");
        try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqualStrings("PDF UTF-8 Logo", md.markdown);
    }
}

test "Regression: Rotate 180/-90, UseCMap stream, PageTriage image grid/pixel dims, and multi-thread extractMarkdownText" {
    const gpa = std.testing.allocator;

    // 1. /Rotate 180 and /Rotate -90 upright normalization + multi-thread extractMarkdownText determinism.
    {
        const cs_180 = "BT /F1 12 Tf -1 0 0 -1 500 100 Tm (Rot180First) Tj -1 0 0 -1 428 100 Tm (Rot180Second) Tj ET";
        const cs_270 = "BT /F1 12 Tf 0 -1 1 0 100 700 Tm (Rot270First) Tj 0 -1 1 0 100 628 Tm (Rot270Second) Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Rotate 180 /Contents 5 0 R >> endobj\n");
        try w.writeAll("4 0 obj << /Type /Page /Parent 2 0 R /Rotate -90 /Contents 6 0 R >> endobj\n");
        try w.print("5 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_180.len, cs_180 });
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_270.len, cs_270 });
        try w.writeAll("7 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.writeAll("trailer << /Size 8 /Root 1 0 R >>\n%%EOF\n");

        const mt1 = try extractMarkdownText(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer gpa.free(mt1);
        const mt4 = try extractMarkdownText(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 4 });
        defer gpa.free(mt4);
        try std.testing.expectEqualStrings(mt1, mt4);
        try std.testing.expectEqualStrings("Rot180First Rot180Second\n\nRot270First Rot270Second", mt1);
    }

    // 2. Embedded /Encoding CMap using `/UseCMap /Identity-V` (repro7).
    {
        const tu_v = "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n3 beginbfchar\n<0001> <4EE4>\n<0002> <548C>\n<0003> <5E74>\nendbfchar\n";
        const enc_v = "/CIDInit /ProcSet findresource begin\n12 dict begin begincmap\n/Identity-V usecmap\n/CMapName /CustomVert-V def\nendcmap\n";
        const cs_v = "BT /FV 12 Tf 200 260 Td <00010002> Tj -30 0 Td <0003> Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 300 300] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /FV 5 0 R >> >> /Contents 4 0 R >> endobj\n");
        try w.print("4 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_v.len, cs_v });
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type0 /BaseFont /TestUseCMap /Encoding 8 0 R /ToUnicode 6 0 R /DescendantFonts [7 0 R] >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ tu_v.len, tu_v });
        try w.writeAll("7 0 obj << /Type /Font /Subtype /CIDFontType2 /BaseFont /TestUseCMap /DW 1000 /DW2 [880 -1000] >> endobj\n");
        try w.print("8 0 obj << /Type /CMap /CMapName /CustomVert-V /UseCMap /Identity-V /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ enc_v.len, enc_v });
        try w.writeAll("trailer << /Size 9 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqualStrings("令和\n年", md.markdown);
    }

    // 3. PageTriage: 1x1 decorative fill ignored (.born_digital), 20% 256x256 scan (.image_only_scan),
    //    and full-page background image overlaid with body text (.born_digital, NOT .hybrid_partial_scan).
    {
        const cs_p0 = "q 500 0 0 700 50 50 cm /ImTiny Do Q";
        const cs_p1 = "q 300 0 0 330 50 400 cm /ImReal Do Q";
        const cs_p2 =
            "q 500 0 0 700 50 50 cm /ImReal Do Q\n" ++
            "BT /F1 18 Tf 80 680 Td (OverlayTitleLine) Tj " ++
            "0 -140 Td (OverlayMiddleOne) Tj " ++
            "0 -140 Td (OverlayBottomTwo) Tj ET";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /MediaBox [0 0 612 792] /Resources << /Font << /F1 9 0 R >> /XObject << /ImTiny 10 0 R /ImReal 11 0 R >> >> >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Contents 6 0 R >> endobj\n");
        try w.writeAll("4 0 obj << /Type /Page /Parent 2 0 R /Contents 7 0 R >> endobj\n");
        try w.writeAll("5 0 obj << /Type /Page /Parent 2 0 R /Contents 8 0 R >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_p0.len, cs_p0 });
        try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_p1.len, cs_p1 });
        try w.print("8 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ cs_p2.len, cs_p2 });
        try w.writeAll("9 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.writeAll("10 0 obj << /Type /XObject /Subtype /Image /Width 1 /Height 1 /Length 1 >>\nstream\nX\nendstream\nendobj\n");
        try w.writeAll("11 0 obj << /Type /XObject /Subtype /Image /Width 256 /Height 256 /Length 1 >>\nstream\nX\nendstream\nendobj\n");
        try w.writeAll("trailer << /Size 12 /Root 1 0 R >>\n%%EOF\n");

        var md = try extractMarkdown(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer md.deinit(gpa);
        try std.testing.expectEqual(core.PageTriage.born_digital, md.page_triages[0]);
        try std.testing.expectEqual(core.PageTriage.image_only_scan, md.page_triages[1]);
        try std.testing.expectEqual(core.PageTriage.born_digital, md.page_triages[2]);
    }

    // 4. Form XObject with non-empty /Resources (/ExtGState only, no /ProcSet) inheriting /Font from /Page
    //    when skip_vector_forms is active (>50 page glyphs).
    {
        const form_cs = "/GS0 gs BT /F1 12 Tf 72 680 Td (InheritedFormTextModernPDF) Tj ET";
        const page_cs = "BT /F1 12 Tf 72 720 Td (BodyParagraphWithMoreThanFiftyCharacters0123456789ABCDEF) Tj ET\n/Fm1 Do";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /Resources << /Font << /F1 4 0 R >> /XObject << /Fm1 5 0 R >> >> /Contents 7 0 R >> endobj\n");
        try w.writeAll("4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.print("5 0 obj << /Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /ExtGState << /GS0 6 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ form_cs.len, form_cs });
        try w.writeAll("6 0 obj << /Type /ExtGState /ca 1.0 >> endobj\n");
        try w.print("7 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ page_cs.len, page_cs });
        try w.writeAll("trailer << /Size 8 /Root 1 0 R >>\n%%EOF\n");

        const src = core.ByteSource.fromMemory(aw.written());
        var txt = try extractUtf8(gpa, src, .{ .threads = 1 });
        defer txt.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "InheritedFormTextModernPDF") != null);

        var md_res = try extractMarkdown(gpa, src, .{ .threads = 1 });
        defer md_res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, md_res.markdown, "InheritedFormTextModernPDF") != null);

        const js_res = try extractJson(gpa, src, .{ .threads = 1 });
        defer gpa.free(js_res);
        try std.testing.expect(std.mem.indexOf(u8, js_res, "InheritedFormTextModernPDF") != null);
    }

    // 5. Eager BDC << /MCID N >> StructElem /ActualText replacement for both PUA ligature glyphs
    //    (/Span) and vector-only non-whitelisted tags (/H1).
    {
        const pua_tu =
            "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n" ++
            "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n" ++
            "/CMapName /PuaTU def /CMapType 2 def\n" ++
            "1 begincodespacerange <00> <FF> endcodespacerange\n" ++
            "1 beginbfchar <01> <E001> endbfchar\n" ++
            "endcmap CMapName currentdict /CMap defineresource pop end end\n";
        const mcid_cs =
            "BT /F1 12 Tf 72 720 Td (Prefix ) Tj /F2 12 Tf /Span << /MCID 0 >> BDC <01> Tj EMC /F1 12 Tf ( Suffix) Tj ET\n" ++
            "/H1 << /MCID 1 >> BDC 72 650 100 20 re f EMC";
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Type /Catalog /Pages 2 0 R /StructTreeRoot 7 0 R >> endobj\n");
        try w.writeAll("2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
        try w.writeAll("3 0 obj << /Type /Page /Parent 2 0 R /StructParents 0 /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 11 0 R >> endobj\n");
        try w.writeAll("4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
        try w.writeAll("5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /CustomLiga /FirstChar 1 /LastChar 1 /Widths [600] /ToUnicode 6 0 R >> endobj\n");
        try w.print("6 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ pua_tu.len, pua_tu });
        try w.writeAll("7 0 obj << /Type /StructTreeRoot /K [9 0 R 10 0 R] /ParentTree 8 0 R >> endobj\n");
        try w.writeAll("8 0 obj << /Nums [0 [9 0 R 10 0 R]] >> endobj\n");
        try w.writeAll("9 0 obj << /Type /StructElem /S /Span /P 7 0 R /Pg 3 0 R /K 0 /ActualText (ffi) >> endobj\n");
        try w.writeAll("10 0 obj << /Type /StructElem /S /H1 /P 7 0 R /Pg 3 0 R /K 1 /ActualText (VectorHeading) >> endobj\n");
        try w.print("11 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ mcid_cs.len, mcid_cs });
        try w.writeAll("trailer << /Size 12 /Root 1 0 R >>\n%%EOF\n");

        const src = core.ByteSource.fromMemory(aw.written());
        var txt = try extractUtf8(gpa, src, .{ .threads = 1 });
        defer txt.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "Prefix ffi Suffix") != null);
        try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "VectorHeading") != null);
        try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "\xEE\x80\x81") == null);
    }

    // 6. V=4 /CF /StdCF /Length 16 (128-bit AESV2) takes precedence over legacy top-level /Length 40.
    {
        const raw_enc_stream = [80]u8{ 0x8f, 0x8b, 0x66, 0x6d, 0xf7, 0xaa, 0x58, 0x3b, 0xf6, 0xe3, 0xc4, 0x87, 0x86, 0x37, 0x37, 0x0a, 0x56, 0xb1, 0x5b, 0xef, 0x8b, 0x1a, 0xd8, 0x8b, 0xc4, 0x1a, 0xdf, 0xbd, 0x0c, 0xfb, 0xbd, 0xdd, 0x90, 0xbb, 0x9a, 0x20, 0x57, 0x67, 0xc7, 0xdc, 0x0f, 0x13, 0x50, 0x31, 0x27, 0x21, 0x7d, 0xf6, 0x4f, 0xb5, 0x20, 0x1e, 0x05, 0x9e, 0xac, 0x65, 0x86, 0xac, 0x38, 0x53, 0x58, 0xba, 0xf7, 0xa9, 0x46, 0x0b, 0xad, 0xda, 0x36, 0xfe, 0x94, 0xa6, 0xcc, 0xcb, 0xdd, 0x3c, 0x4d, 0xb9, 0x8c, 0xe1 };
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("%PDF-1.7\n");
        try w.writeAll("1 0 obj << /Pages 2 0 R /Type /Catalog >> endobj\n");
        try w.writeAll("2 0 obj << /Count 1 /Kids [ 3 0 R ] /MediaBox [ 0 0 612 792 ] /Type /Pages >> endobj\n");
        try w.writeAll("3 0 obj << /Contents 4 0 R /Parent 2 0 R /Resources << /Font << /F1 5 0 R >> >> /Type /Page >> endobj\n");
        try w.writeAll("4 0 obj << /Length 80 /Filter /FlateDecode >>\nstream\n");
        try w.writeAll(&raw_enc_stream);
        try w.writeAll("\nendstream\nendobj\n");
        try w.writeAll("5 0 obj << /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Subtype /Type1 /Type /Font >> endobj\n");
        try w.writeAll("6 0 obj << /CF << /StdCF << /AuthEvent /DocOpen /CFM /AESV2 /Length 16 >> >> /Filter /Standard /Length 40 /O <566fa873ee33c797cd3b904fdadf814afa34df9a38f6ed41b984e2c6da2aa6f5> /OE <> /P -4 /R 4 /StmF /StdCF /StrF /StdCF /U <04a3228ac21fe92a21c504178ad4265c0021446990b9e4114071a4d9104984c1> /UE <> /V 4 >> endobj\n");
        try w.writeAll("trailer << /Root 1 0 R /Size 7 /ID [<75589e5a40e47681fb2b7648be429bb0><75589e5a40e47681fb2b7648be429bb0>] /Encrypt 6 0 R >>\n%%EOF\n");

        var txt = try extractUtf8(gpa, core.ByteSource.fromMemory(aw.written()), .{ .threads = 1 });
        defer txt.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "HelloV4Aes128WithTopLen40") != null);
    }
}

test "StructParents ParentTree resolves sparse non-index /K MCID via elem_scratch local_names" {
    const gpa = std.testing.allocator;
    const mcid_cs =
        "BT /F1 12 Tf 72 720 Td (Body ) Tj ET\n" ++
        "/H1 << /MCID 7 >> BDC 72 650 100 20 re f EMC";
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "%PDF-1.7\n");

    var offs: [10]usize = @splat(0);
    offs[1] = buf.items.len;
    try buf.appendSlice(gpa, "1 0 obj << /Type /Catalog /Pages 2 0 R /StructTreeRoot 5 0 R >> endobj\n");
    offs[2] = buf.items.len;
    try buf.appendSlice(gpa, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    offs[3] = buf.items.len;
    try buf.appendSlice(gpa, "3 0 obj << /Type /Page /Parent 2 0 R /StructParents 0 /Resources << /Font << /F1 4 0 R >> >> /Contents 8 0 R >> endobj\n");
    offs[4] = buf.items.len;
    try buf.appendSlice(gpa, "4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n");
    offs[5] = buf.items.len;
    try buf.appendSlice(gpa, "5 0 obj << /Type /StructTreeRoot /ParentTree 6 0 R >> endobj\n");
    offs[6] = buf.items.len;
    try buf.appendSlice(gpa, "6 0 obj << /Nums [0 [7 0 R]] >> endobj\n");
    offs[7] = buf.items.len;
    try buf.appendSlice(gpa, "7 0 obj << /Type /StructElem /S /H1 /P 5 0 R /Pg 3 0 R /K 7 /ActualText (SparseMcidHeading) >> endobj\n");
    offs[8] = buf.items.len;
    try buf.print(gpa, "8 0 obj << /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ mcid_cs.len, mcid_cs });

    const xref_off = buf.items.len;
    try buf.appendSlice(gpa, "xref\n0 9\n0000000000 65535 f \n");
    for (1..9) |i| {
        try buf.print(gpa, "{d:0>10} 00000 n \n", .{offs[i]});
    }
    try buf.print(gpa, "trailer << /Size 9 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});

    var txt = try extractUtf8(gpa, core.ByteSource.fromMemory(buf.items), .{ .threads = 1 });
    defer txt.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, txt.utf8, "SparseMcidHeading") != null);
}
