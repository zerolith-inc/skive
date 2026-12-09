const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core/core.zig");
const crypto = @import("../crypto/crypto.zig");
const filter = @import("../filter/filter.zig");
const font = @import("../font/font.zig");
const content = @import("../content/content.zig");

pub const resources = @import("resources.zig");
pub const text = @import("text.zig");

pub const FilterStreamDecoder = resources.FilterStreamDecoder;
pub const CryptoAdapter = resources.CryptoAdapter;
pub const ResourceTable = resources.ResourceTable;
pub const ExtractSink = text.ExtractSink;
pub const PageResult = text.PageResult;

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

fn extractSinglePage(
    doc: *const core.Document,
    res_table: *const ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    page: core.PageMeta,
) anyerror!PageResult {
    var sink = try ExtractSink.init(doc, res_table, scratch, out_alloc, page);
    errdefer sink.deinit();

    if (page.contents) |contents_val| {
        const stream_bytes = try collectPageContentBytes(doc, scratch, contents_val);
        if (stream_bytes.len > 0) {
            var exec = content.Executor(ExtractSink).init(scratch.allocator(), &sink);
            defer exec.deinit();
            try exec.execute(stream_bytes);
        }
    }

    return sink.finishPage();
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
