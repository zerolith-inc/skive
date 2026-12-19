const std = @import("std");
const core = @import("../core/core.zig");
const tape_mod = @import("../content/tape.zig");

pub const PageTape = tape_mod.PageTape;
pub const GlyphQuad = tape_mod.GlyphQuad;
pub const GlyphFlags = tape_mod.GlyphFlags;
pub const RuleSeg = tape_mod.RuleSeg;

pub const BlockKind = enum(u8) {
    heading,
    paragraph,
    table,
    list_item,
};

pub const TableCell = struct {
    row: u16,
    col: u16,
    row_span: u16 = 1,
    col_span: u16 = 1,
    text: []const u8,
    bbox: [4]f32,
};

pub const Table = struct {
    bbox: [4]f32,
    rows: u16,
    cols: u16,
    cells: []const TableCell,
};

pub const LayoutBlock = struct {
    kind: BlockKind,
    heading_level: u8 = 0,
    bbox: [4]f32,
    text: []const u8,
    table: ?Table = null,
    source_stream: core.ObjRef,
};

pub const PageLayout = struct {
    page: core.PageIndex,
    triage: core.PageTriage,
    blocks: []const LayoutBlock,
    markdown: []const u8,
    spans: []const core.GroundedSpan,

    pub fn deinit(self: *PageLayout, gpa: std.mem.Allocator) void {
        for (self.blocks) |b| {
            if (b.text.len > 0) gpa.free(b.text);
            if (b.table) |tbl| {
                for (tbl.cells) |cell| {
                    if (cell.text.len > 0) gpa.free(cell.text);
                }
                if (tbl.cells.len > 0) gpa.free(tbl.cells);
            }
        }
        if (self.blocks.len > 0) gpa.free(self.blocks);
        if (self.markdown.len > 0) gpa.free(self.markdown);
        if (self.spans.len > 0) gpa.free(self.spans);
        self.blocks = &.{};
        self.markdown = &.{};
        self.spans = &.{};
    }
};

// =============================================================================
// Internal representation & deterministic geometry helpers
// =============================================================================

const max_xycut_depth: u8 = 32;
const max_ruled_segments: usize = 2048;
const max_table_grid_cells: usize = 10000;

const GlyphItem = struct {
    glyph_idx: u32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    origin_x: f32,
    origin_y: f32,
    end_x: f32,
    end_y: f32,
    font_size: f32,
    space_width: f32,
    utf8_offset: u32,
    utf8_len: u16,
    writing_mode: u8,
    rotated: bool,
    ws_before: bool = false,
    source_stream: core.ObjRef,
};

const TextRun = struct {
    bbox: [4]f32,
    baseline: f32,
    font_size: f32,
    glyph_count: u32,
    writing_mode: u8,
    is_rotated_margin: bool = false,
    min_glyph_idx: u32,
    source_stream: core.ObjRef,
    text: []u8,
};

const InternalCell = struct {
    cell: TableCell,
    source_stream: core.ObjRef,
};

const InternalTable = struct {
    bbox: [4]f32,
    rows: u16,
    cols: u16,
    cells: []InternalCell,
    source_stream: core.ObjRef,
    tie_key: u32,
};

const ElementKind = enum(u8) {
    text_run,
    table,
};

const LayoutElement = struct {
    kind: ElementKind,
    index: u32,
    bbox: [4]f32,
    writing_mode: u8,
    is_rotated_margin: bool = false,
    font_size: f32,
    tie_key: u32,
};

const VisualLine = struct {
    bbox: [4]f32,
    baseline: f32,
    font_size: f32,
    source_stream: core.ObjRef,
    text: []u8,
};

const PendingBlock = struct {
    kind: BlockKind,
    heading_level: u8 = 0,
    bbox: [4]f32,
    text: []u8 = &.{},
    table_idx: ?u32 = null,
    source_stream: core.ObjRef,
};

const MergedHSeg = struct {
    x0: f32,
    x1: f32,
    y: f32,
    idx: u32,
};

const MergedVSeg = struct {
    x: f32,
    y0: f32,
    y1: f32,
    idx: u32,
};

const Interval = struct {
    lo: f32,
    hi: f32,
};

inline fn isFiniteF32(v: f32) bool {
    return std.math.isFinite(v);
}

inline fn isFiniteBbox(b: [4]f32) bool {
    return isFiniteF32(b[0]) and isFiniteF32(b[1]) and isFiniteF32(b[2]) and isFiniteF32(b[3]);
}

inline fn roundFixedF32(v: f32) f32 {
    if (!isFiniteF32(v)) return 0.0;
    const r = @round(v * 100.0) / 100.0;
    return if (r == 0.0) 0.0 else r;
}

inline fn unionBbox(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @min(a[0], b[0]),
        @min(a[1], b[1]),
        @max(a[2], b[2]),
        @max(a[3], b[3]),
    };
}

fn resolveCropBox(page_box: [4]f32, tape: *const PageTape) [4]f32 {
    if (isFiniteBbox(page_box) and page_box[2] > page_box[0] and page_box[3] > page_box[1]) {
        return page_box;
    }
    if (!tape.crop_box.isEmpty()) {
        const cb: [4]f32 = .{
            @floatCast(tape.crop_box.x0),
            @floatCast(tape.crop_box.y0),
            @floatCast(tape.crop_box.x1),
            @floatCast(tape.crop_box.y1),
        };
        if (isFiniteBbox(cb) and cb[2] > cb[0] and cb[3] > cb[1]) {
            return cb;
        }
    }
    return .{ 0.0, 0.0, 612.0, 792.0 };
}

fn normalizeBbox(bbox: [4]f32, crop_box: [4]f32) [4]f32 {
    const ox = crop_box[0];
    const oy = crop_box[1];
    const w = @max(0.0, crop_box[2] - crop_box[0]);
    const h = @max(0.0, crop_box[3] - crop_box[1]);
    const x0 = std.math.clamp(@min(bbox[0], bbox[2]) - ox, 0.0, w);
    const y0 = std.math.clamp(@min(bbox[1], bbox[3]) - oy, 0.0, h);
    const x1 = std.math.clamp(@max(bbox[0], bbox[2]) - ox, 0.0, w);
    const y1 = std.math.clamp(@max(bbox[1], bbox[3]) - oy, 0.0, h);
    return .{
        roundFixedF32(x0),
        roundFixedF32(y0),
        roundFixedF32(@max(x0, x1)),
        roundFixedF32(@max(y0, y1)),
    };
}

fn isCjkCodepoint(cp: u21) bool {
    return (cp >= 0x3000 and cp <= 0x30FF) or // CJK punctuation, Hiragana, Katakana
        (cp >= 0x3400 and cp <= 0x4DBF) or // CJK Extension A
        (cp >= 0x4E00 and cp <= 0x9FFF) or // CJK Unified Ideographs
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK Compatibility Ideographs
        (cp >= 0xFF00 and cp <= 0xFFEF); // Halfwidth and Fullwidth Forms
}

fn firstCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    return std.unicode.utf8Decode(s[0..n]) catch null;
}

fn lastCodepoint(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    var i: usize = s.len - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
    if (i + n > s.len) return null;
    return std.unicode.utf8Decode(s[i .. i + n]) catch null;
}

fn isCjkSliceStart(s: []const u8) bool {
    const cp = firstCodepoint(s) orelse return false;
    return isCjkCodepoint(cp);
}

fn isCjkSliceEnd(s: []const u8) bool {
    const cp = lastCodepoint(s) orelse return false;
    return isCjkCodepoint(cp);
}

fn containsCjk(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > s.len) break;
        if (std.unicode.utf8Decode(s[i .. i + n])) |cp| {
            if (isCjkCodepoint(cp)) return true;
        } else |_| {}
        i += n;
    }
    return false;
}

fn startsWithCjkOpeningBracket(s: []const u8) bool {
    const cp = firstCodepoint(s) orelse return false;
    return switch (cp) {
        '(', '[', '{', 0xFF08, 0x300C, 0x300E, 0x3010, 0x3014, 0x3008, 0x300A => true,
        else => false,
    };
}

fn endsWithCjkSentenceStop(s: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, s, " \t\r\n");
    const cp = lastCodepoint(trimmed) orelse return false;
    return switch (cp) {
        '.', '!', '?', 0x3002, 0xFF0E, 0xFF01, 0xFF1F, 0x300D, 0x300F, 0xFF09 => true,
        else => false,
    };
}

/// Compact in-place O(N log N) heapsort to avoid duplicating Zig's heavy block-sort
/// across 15+ comparators in wasm32 ReleaseSmall builds.
fn compactSort(comptime T: type, slice: []T, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), T, T) bool) void {
    const n = slice.len;
    if (n <= 1) return;
    if (n <= 16) {
        for (1..n) |i| {
            const key = slice[i];
            var j = i;
            while (j > 0 and lessThan(ctx, key, slice[j - 1])) : (j -= 1) {
                slice[j] = slice[j - 1];
            }
            slice[j] = key;
        }
        return;
    }

    var start = n / 2;
    while (start > 0) {
        start -= 1;
        siftDown(T, slice, start, n, ctx, lessThan);
    }
    var end = n;
    while (end > 1) {
        end -= 1;
        const tmp = slice[0];
        slice[0] = slice[end];
        slice[end] = tmp;
        siftDown(T, slice, 0, end, ctx, lessThan);
    }
}

fn siftDown(comptime T: type, slice: []T, start: usize, end: usize, ctx: anytype, comptime lessThan: fn (@TypeOf(ctx), T, T) bool) void {
    var root = start;
    while (true) {
        const left = root * 2 + 1;
        if (left >= end) break;
        var swap = root;
        if (lessThan(ctx, slice[swap], slice[left])) swap = left;
        const right = left + 1;
        if (right < end and lessThan(ctx, slice[swap], slice[right])) swap = right;
        if (swap == root) break;
        const tmp = slice[root];
        slice[root] = slice[swap];
        slice[swap] = tmp;
        root = swap;
    }
}

fn cmpF32Asc(_: void, a: f32, b: f32) bool {
    return a < b;
}

fn cmpF32Desc(_: void, a: f32, b: f32) bool {
    return a > b;
}

// =============================================================================
// Top-level entry point
// =============================================================================

pub fn analyzePage(
    gpa: std.mem.Allocator,
    page_idx: core.PageIndex,
    page_box: [4]f32,
    tape: *const PageTape,
) std.mem.Allocator.Error!PageLayout {
    return analyzePageWithScratch(gpa, page_idx, page_box, tape, false);
}

pub fn analyzePageWithScratch(
    gpa: std.mem.Allocator,
    page_idx: core.PageIndex,
    page_box: [4]f32,
    tape: *const PageTape,
    markdown_only: bool,
) std.mem.Allocator.Error!PageLayout {
    const triage = tape.computeTriage();
    const crop_box = resolveCropBox(page_box, tape);

    if (tape.glyphs.len == 0) {
        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = &.{},
            .markdown = &.{},
            .spans = &.{},
        };
    }

    // 1. Collect valid non-whitespace glyphs and compute body median font size,
    //    recording explicit whitespace glyphs (`ws_before`) along horizontal baselines.
    var items: std.ArrayListUnmanaged(GlyphItem) = .empty;
    defer items.deinit(gpa);
    try items.ensureTotalCapacity(gpa, tape.glyphs.len);

    var font_sizes: std.ArrayListUnmanaged(f32) = .empty;
    defer font_sizes.deinit(gpa);
    try font_sizes.ensureTotalCapacity(gpa, tape.glyphs.len);

    var fallback_font_sizes: std.ArrayListUnmanaged(f32) = .empty;
    defer fallback_font_sizes.deinit(gpa);

    var pending_ws = false;
    var pending_ws_y: f32 = 0.0;
    var pending_ws_x: f32 = 0.0;
    var pending_ws_fs: f32 = 12.0;

    for (tape.glyphs, 0..) |q, idx| {
        if ((q.flags & GlyphFlags.bit_whitespace) != 0) {
            if (isFiniteF32(q.origin_x) and isFiniteF32(q.origin_y)) {
                pending_ws = true;
                pending_ws_y = q.origin_y;
                pending_ws_x = q.origin_x;
                pending_ws_fs = if (isFiniteF32(q.font_size) and q.font_size > 0.1) q.font_size else 12.0;
            }
            continue;
        }
        if (q.utf8_len == 0) continue;
        const start: usize = q.utf8_offset;
        const end: usize = start + q.utf8_len;
        if (end > tape.utf8_bytes.len) continue;
        if (!isFiniteBbox(q.bbox) or !isFiniteF32(q.origin_x) or !isFiniteF32(q.origin_y)) continue;

        const x0 = @min(q.bbox[0], q.bbox[2]);
        const y0 = @min(q.bbox[1], q.bbox[3]);
        const x1 = @max(q.bbox[0], q.bbox[2]);
        const y1 = @max(q.bbox[1], q.bbox[3]);

        const fallback_fs: f32 = if (q.writing_mode == 1) @max(x1 - x0, 1.0) else @max(y1 - y0, 1.0);
        const fs: f32 = if (isFiniteF32(q.font_size) and q.font_size > 0.1)
            q.font_size
        else if (fallback_fs > 0.5)
            fallback_fs
        else
            12.0;

        const sw: f32 = if (isFiniteF32(q.space_width) and q.space_width > 0.0)
            q.space_width
        else
            fs * 0.30;

        const end_x: f32 = if (isFiniteF32(q.end_x)) q.end_x else x1;
        const end_y: f32 = if (isFiniteF32(q.end_y)) q.end_y else y0;
        const wm: u8 = if (q.writing_mode == 1) 1 else 0;
        const dx_adv = @abs(end_x - q.origin_x);
        const dy_adv = @abs(end_y - q.origin_y);
        const is_rotated = (wm == 0) and (dy_adv > 0.5) and (dy_adv > dx_adv * 0.40);

        const has_ws_before = pending_ws and wm == 0 and !is_rotated and
            (@abs(q.origin_y - pending_ws_y) <= 0.45 * @max(fs, pending_ws_fs)) and
            (q.origin_x >= pending_ws_x - 0.15 * fs);
        pending_ws = false;

        items.appendAssumeCapacity(.{
            .glyph_idx = @intCast(idx),
            .x0 = x0,
            .y0 = y0,
            .x1 = x1,
            .y1 = y1,
            .origin_x = q.origin_x,
            .origin_y = q.origin_y,
            .end_x = end_x,
            .end_y = end_y,
            .font_size = fs,
            .space_width = sw,
            .utf8_offset = q.utf8_offset,
            .utf8_len = q.utf8_len,
            .writing_mode = wm,
            .rotated = is_rotated,
            .ws_before = has_ws_before,
            .source_stream = q.source_stream,
        });
        if (!is_rotated) {
            font_sizes.appendAssumeCapacity(fs);
        } else {
            try fallback_font_sizes.append(gpa, fs);
        }
    }

    if (items.items.len == 0) {
        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = &.{},
            .markdown = &.{},
            .spans = &.{},
        };
    }

    const fs_slice = if (font_sizes.items.len > 0) font_sizes.items else fallback_font_sizes.items;
    compactSort(f32, fs_slice, {}, cmpF32Asc);
    const median_fs: f32 = fs_slice[fs_slice.len / 2];

    // Track which glyphs have been claimed by ruled tables.
    const consumed = try gpa.alloc(bool, items.items.len);
    defer gpa.free(consumed);
    @memset(consumed, false);

    // Owned analysis workspace (tables, text runs, elements, pending blocks).
    var ctx = AnalyzerCtx{
        .gpa = gpa,
        .utf8_bytes = tape.utf8_bytes,
        .items = items.items,
        .median_fs = median_fs,
        .crop_box = crop_box,
    };
    defer ctx.deinit();

    // 2. Detect ruled tables from vector RuleSeg intersections first, then horizontal-ruled
    //    (booktabs) tables defined by stacked full-width horizontal separators.
    if (tape.rules.len >= 4 and tape.rules.len <= max_ruled_segments) {
        try ctx.detectRuledTables(tape.rules, consumed);
    }
    if (tape.rules.len >= 3 and tape.rules.len <= max_ruled_segments) {
        try ctx.detectHorizontalRuledTables(tape.rules, consumed);
    }

    // 3. Assemble remaining glyphs into visual TextRuns (horizontal, vertical & rotated).
    try ctx.assembleTextRuns(consumed);

    // 4. Build initial LayoutElement list, isolating narrow rotated margin stamps (e.g. arXiv stamps)
    //    so they never trigger fake borderless tables or disrupt multi-column XY-Cut++.
    var init_elems: std.ArrayListUnmanaged(u32) = .empty;
    defer init_elems.deinit(gpa);
    try init_elems.ensureTotalCapacity(gpa, ctx.runs.items.len + ctx.tables.items.len);

    var margin_stamps: std.ArrayListUnmanaged(u32) = .empty;
    defer margin_stamps.deinit(gpa);

    for (ctx.tables.items, 0..) |tbl, i| {
        const elem_idx: u32 = @intCast(ctx.elements.items.len);
        try ctx.elements.append(gpa, .{
            .kind = .table,
            .index = @intCast(i),
            .bbox = tbl.bbox,
            .writing_mode = 0,
            .is_rotated_margin = false,
            .font_size = median_fs,
            .tie_key = tbl.tie_key,
        });
        init_elems.appendAssumeCapacity(elem_idx);
    }

    for (ctx.runs.items, 0..) |run, i| {
        const elem_idx: u32 = @intCast(ctx.elements.items.len);
        try ctx.elements.append(gpa, .{
            .kind = .text_run,
            .index = @intCast(i),
            .bbox = run.bbox,
            .writing_mode = run.writing_mode,
            .is_rotated_margin = run.is_rotated_margin,
            .font_size = run.font_size,
            .tie_key = run.min_glyph_idx,
        });
        if (run.is_rotated_margin) {
            try margin_stamps.append(gpa, elem_idx);
        } else {
            init_elems.appendAssumeCapacity(elem_idx);
        }
    }

    try ctx.xyCutRegion(init_elems.items, 0);

    // Emit any isolated rotated margin stamps cleanly at the end as plain paragraphs
    // to preserve text fidelity without polluting headings or tables.
    for (margin_stamps.items) |ei| {
        const run = &ctx.runs.items[ctx.elements.items[ei].index];
        if (run.text.len == 0) continue;
        const owned = try gpa.dupe(u8, run.text);
        errdefer gpa.free(owned);
        try ctx.pending_blocks.append(gpa, .{
            .kind = .paragraph,
            .heading_level = 0,
            .bbox = run.bbox,
            .text = owned,
            .table_idx = null,
            .source_stream = run.source_stream,
        });
    }

    // 5. Materialize final PageLayout (LayoutBlocks, GFM Markdown, exact GroundedSpans).
    return try ctx.finalizeLayout(markdown_only, page_idx, triage, crop_box);
}

// =============================================================================
// Analyzer context & stages
// =============================================================================

const RuledWord = struct {
    bbox: [4]f32,
    glyph_start: u32,
    glyph_end: u32,
};

const AnalyzerCtx = struct {
    gpa: std.mem.Allocator,
    utf8_bytes: []const u8,
    items: []GlyphItem,
    median_fs: f32,
    crop_box: [4]f32,

    extra_utf8: std.ArrayListUnmanaged(u8) = .empty,
    runs: std.ArrayListUnmanaged(TextRun) = .empty,
    tables: std.ArrayListUnmanaged(InternalTable) = .empty,
    elements: std.ArrayListUnmanaged(LayoutElement) = .empty,
    pending_blocks: std.ArrayListUnmanaged(PendingBlock) = .empty,

    fn glyphSlice(self: *const AnalyzerCtx, g: GlyphItem) []const u8 {
        const start: usize = g.utf8_offset;
        if (start >= self.utf8_bytes.len) {
            const rel = start - self.utf8_bytes.len;
            return self.extra_utf8.items[rel .. rel + g.utf8_len];
        }
        return self.utf8_bytes[start .. start + g.utf8_len];
    }

    fn deinit(self: *AnalyzerCtx) void {
        self.extra_utf8.deinit(self.gpa);
        for (self.runs.items) |r| {
            if (r.text.len > 0) self.gpa.free(r.text);
        }
        self.runs.deinit(self.gpa);

        for (self.tables.items) |t| {
            for (t.cells) |ic| {
                if (ic.cell.text.len > 0) self.gpa.free(ic.cell.text);
            }
            if (t.cells.len > 0) self.gpa.free(t.cells);
        }
        self.tables.deinit(self.gpa);

        self.elements.deinit(self.gpa);

        for (self.pending_blocks.items) |pb| {
            if (pb.text.len > 0) self.gpa.free(pb.text);
        }
        self.pending_blocks.deinit(self.gpa);
    }

    // -------------------------------------------------------------------------
    // Stage 1: Ruled table detection (planar rule intersection + merged cells)
    // -------------------------------------------------------------------------

    fn detectRuledTables(
        self: *AnalyzerCtx,
        rules: []const RuleSeg,
        consumed: []bool,
    ) std.mem.Allocator.Error!void {
        const snap_tol: f32 = std.math.clamp(0.20 * self.median_fs, 1.5, 4.0);

        var raw_h: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer raw_h.deinit(self.gpa);
        var raw_v: std.ArrayListUnmanaged(MergedVSeg) = .empty;
        defer raw_v.deinit(self.gpa);

        for (rules, 0..) |r, idx| {
            if (!isFiniteF32(r.x0) or !isFiniteF32(r.y0) or !isFiniteF32(r.x1) or !isFiniteF32(r.y1)) continue;
            const x0 = @min(r.x0, r.x1);
            const x1 = @max(r.x0, r.x1);
            const y0 = @min(r.y0, r.y1);
            const y1 = @max(r.y0, r.y1);
            if (r.is_horizontal) {
                if (x1 - x0 < 4.0) continue;
                try raw_h.append(self.gpa, .{
                    .x0 = x0,
                    .x1 = x1,
                    .y = 0.5 * (y0 + y1),
                    .idx = @intCast(idx),
                });
            } else {
                if (y1 - y0 < 4.0) continue;
                try raw_v.append(self.gpa, .{
                    .x = 0.5 * (x0 + x1),
                    .y0 = y0,
                    .y1 = y1,
                    .idx = @intCast(idx),
                });
            }
        }

        if (raw_h.items.len < 2 or raw_v.items.len < 2) return;

        // Sort & merge collinear horizontal segments.
        compactSort(MergedHSeg, raw_h.items, {}, struct {
            fn lt(_: void, a: MergedHSeg, b: MergedHSeg) bool {
                if (a.y != b.y) return a.y < b.y;
                if (a.x0 != b.x0) return a.x0 < b.x0;
                if (a.x1 != b.x1) return a.x1 < b.x1;
                return a.idx < b.idx;
            }
        }.lt);

        var h_segs: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer h_segs.deinit(self.gpa);
        for (raw_h.items) |seg| {
            var merged = false;
            var back = h_segs.items.len;
            while (back > 0) {
                back -= 1;
                const prev = &h_segs.items[back];
                if (seg.y - prev.y > snap_tol) break;
                if (seg.x0 <= prev.x1 + snap_tol and seg.x1 >= prev.x0 - snap_tol) {
                    prev.x0 = @min(prev.x0, seg.x0);
                    prev.x1 = @max(prev.x1, seg.x1);
                    prev.y = 0.5 * (prev.y + seg.y);
                    merged = true;
                    break;
                }
            }
            if (!merged) try h_segs.append(self.gpa, seg);
        }

        // Sort & merge collinear vertical segments.
        compactSort(MergedVSeg, raw_v.items, {}, struct {
            fn lt(_: void, a: MergedVSeg, b: MergedVSeg) bool {
                if (a.x != b.x) return a.x < b.x;
                if (a.y0 != b.y0) return a.y0 < b.y0;
                if (a.y1 != b.y1) return a.y1 < b.y1;
                return a.idx < b.idx;
            }
        }.lt);

        var v_segs: std.ArrayListUnmanaged(MergedVSeg) = .empty;
        defer v_segs.deinit(self.gpa);
        for (raw_v.items) |seg| {
            var merged = false;
            var back = v_segs.items.len;
            while (back > 0) {
                back -= 1;
                const prev = &v_segs.items[back];
                if (seg.x - prev.x > snap_tol) break;
                if (seg.y0 <= prev.y1 + snap_tol and seg.y1 >= prev.y0 - snap_tol) {
                    prev.y0 = @min(prev.y0, seg.y0);
                    prev.y1 = @max(prev.y1, seg.y1);
                    prev.x = 0.5 * (prev.x + seg.x);
                    merged = true;
                    break;
                }
            }
            if (!merged) try v_segs.append(self.gpa, seg);
        }

        const n_h = h_segs.items.len;
        const n_v = v_segs.items.len;
        if (n_h < 2 or n_v < 2) return;

        // Union-Find over H (0..n_h) and V (n_h..n_h+n_v) segments.
        // `v_segs` is sorted by ascending `x`, so narrow the inner scan via binary search.
        const total = n_h + n_v;
        const parent = try self.gpa.alloc(u32, total);
        defer self.gpa.free(parent);
        for (0..total) |i| parent[i] = @intCast(i);

        for (h_segs.items, 0..) |h, hi| {
            const min_x = h.x0 - snap_tol;
            const max_x = h.x1 + snap_tol;
            var lo: usize = 0;
            var hi_idx: usize = n_v;
            while (lo < hi_idx) {
                const mid = lo + (hi_idx - lo) / 2;
                if (v_segs.items[mid].x < min_x) {
                    lo = mid + 1;
                } else {
                    hi_idx = mid;
                }
            }
            var vi = lo;
            while (vi < n_v and v_segs.items[vi].x <= max_x) : (vi += 1) {
                const v = v_segs.items[vi];
                if (h.y >= v.y0 - snap_tol and h.y <= v.y1 + snap_tol) {
                    ufUnion(parent, @intCast(hi), @intCast(n_h + vi));
                }
            }
        }

        // Collect unique roots deterministically.
        var roots: std.ArrayListUnmanaged(u32) = .empty;
        defer roots.deinit(self.gpa);
        for (0..total) |i| {
            const r = ufFind(parent, @intCast(i));
            if (r == @as(u32, @intCast(i))) {
                try roots.append(self.gpa, r);
            }
        }

        var comp_h: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer comp_h.deinit(self.gpa);
        var comp_v: std.ArrayListUnmanaged(MergedVSeg) = .empty;
        defer comp_v.deinit(self.gpa);

        // Graft 2: Pre-group glyphs into atomic words so ruled-table cell assignment
        // never chops a word straddling a rule boundary mid-word.
        var ruled_words: std.ArrayListUnmanaged(RuledWord) = .empty;
        defer ruled_words.deinit(self.gpa);
        var word_glyphs: std.ArrayListUnmanaged(u32) = .empty;
        defer word_glyphs.deinit(self.gpa);
        var words_built = false;

        for (roots.items) |root| {
            comp_h.clearRetainingCapacity();
            comp_v.clearRetainingCapacity();
            for (h_segs.items, 0..) |h, hi| {
                if (ufFind(parent, @intCast(hi)) == root) try comp_h.append(self.gpa, h);
            }
            for (v_segs.items, 0..) |v, vi| {
                if (ufFind(parent, @intCast(n_h + vi)) == root) try comp_v.append(self.gpa, v);
            }
            if (comp_h.items.len < 2 or comp_v.items.len < 2) continue;

            if (!words_built) {
                try self.buildRuledWords(&ruled_words, &word_glyphs);
                words_built = true;
            }
            try self.buildRuledTableFromComponent(comp_h.items, comp_v.items, snap_tol, ruled_words.items, word_glyphs.items, consumed);
        }
    }

    fn buildRuledWords(
        self: *const AnalyzerCtx,
        out_words: *std.ArrayListUnmanaged(RuledWord),
        out_glyphs: *std.ArrayListUnmanaged(u32),
    ) std.mem.Allocator.Error!void {
        var horiz_idx: std.ArrayListUnmanaged(u32) = .empty;
        defer horiz_idx.deinit(self.gpa);
        try horiz_idx.ensureTotalCapacity(self.gpa, self.items.len);
        try out_glyphs.ensureTotalCapacity(self.gpa, self.items.len);

        for (self.items, 0..) |g, i| {
            if (g.writing_mode == 0 and !g.rotated) {
                horiz_idx.appendAssumeCapacity(@intCast(i));
            } else {
                const start: u32 = @intCast(out_glyphs.items.len);
                out_glyphs.appendAssumeCapacity(@intCast(i));
                try out_words.append(self.gpa, .{
                    .bbox = .{ g.x0, g.y0, g.x1, g.y1 },
                    .glyph_start = start,
                    .glyph_end = start + 1,
                });
            }
        }

        if (horiz_idx.items.len == 0) return;
        const items = self.items;
        compactSort(u32, horiz_idx.items, items, cmpGlyphYDescXAsc);

        var i: usize = 0;
        while (i < horiz_idx.items.len) {
            const band_start = i;
            var band_y = items[horiz_idx.items[i]].origin_y;
            var band_max_fs = items[horiz_idx.items[i]].font_size;
            i += 1;
            while (i < horiz_idx.items.len) {
                const g = items[horiz_idx.items[i]];
                const mfs = @max(band_max_fs, g.font_size);
                if (@abs(g.origin_y - band_y) > 0.45 * mfs) break;
                band_max_fs = mfs;
                band_y = (band_y * @as(f32, @floatFromInt(i - band_start)) + g.origin_y) /
                    @as(f32, @floatFromInt(i - band_start + 1));
                i += 1;
            }
            const band = horiz_idx.items[band_start..i];
            compactSort(u32, band, items, cmpGlyphXAscYDesc);

            var w_start: usize = 0;
            while (w_start < band.len) {
                const g0 = items[band[w_start]];
                var w_bbox: [4]f32 = .{ g0.x0, g0.y0, g0.x1, g0.y1 };
                var w_end: usize = w_start + 1;
                while (w_end < band.len) {
                    const prev = items[band[w_end - 1]];
                    const cur = items[band[w_end]];
                    const mfs = @max(prev.font_size, cur.font_size);
                    const min_fs = @min(prev.font_size, cur.font_size);
                    if (mfs > 1.35 * @max(min_fs, 0.1)) break;
                    const gap = cur.origin_x - prev.end_x;
                    const ref_sw = @max(prev.space_width, cur.space_width);
                    const prev_s = self.utf8_bytes[prev.utf8_offset .. prev.utf8_offset + prev.utf8_len];
                    const cur_s = self.utf8_bytes[cur.utf8_offset .. cur.utf8_offset + cur.utf8_len];
                    const both_cjk = isCjkSliceEnd(prev_s) and isCjkSliceStart(cur_s);
                    const max_gap: f32 = if (both_cjk)
                        0.15 * mfs
                    else
                        @min(@max(0.18 * mfs, 0.32 * ref_sw), 2.5);
                    const explicit_ws = cur.ws_before and cur.glyph_idx > prev.glyph_idx and gap > 0.02 * mfs;
                    if (explicit_ws or gap < -0.35 * mfs or gap > max_gap) break;
                    w_bbox = unionBbox(w_bbox, .{ cur.x0, cur.y0, cur.x1, cur.y1 });
                    w_end += 1;
                }
                const pool_start: u32 = @intCast(out_glyphs.items.len);
                out_glyphs.appendSliceAssumeCapacity(band[w_start..w_end]);
                try out_words.append(self.gpa, .{
                    .bbox = w_bbox,
                    .glyph_start = pool_start,
                    .glyph_end = @intCast(out_glyphs.items.len),
                });
                w_start = w_end;
            }
        }
    }

    fn buildRuledTableFromComponent(
        self: *AnalyzerCtx,
        comp_h: []const MergedHSeg,
        comp_v: []const MergedVSeg,
        snap_tol: f32,
        ruled_words: []const RuledWord,
        word_glyphs: []const u32,
        consumed: []bool,
    ) std.mem.Allocator.Error!void {
        // Cluster X coordinates (ascending) and Y coordinates (descending: top -> bottom).
        var raw_xs: std.ArrayListUnmanaged(f32) = .empty;
        defer raw_xs.deinit(self.gpa);
        for (comp_v) |v| try raw_xs.append(self.gpa, v.x);
        compactSort(f32, raw_xs.items, {}, cmpF32Asc);

        var xs: std.ArrayListUnmanaged(f32) = .empty;
        defer xs.deinit(self.gpa);
        try clusterCoordsAsc(self.gpa, raw_xs.items, @max(snap_tol, 3.0), &xs);

        var raw_ys: std.ArrayListUnmanaged(f32) = .empty;
        defer raw_ys.deinit(self.gpa);
        for (comp_h) |h| try raw_ys.append(self.gpa, h.y);
        compactSort(f32, raw_ys.items, {}, cmpF32Desc);

        var ys: std.ArrayListUnmanaged(f32) = .empty;
        defer ys.deinit(self.gpa);
        try clusterCoordsDesc(self.gpa, raw_ys.items, @max(snap_tol, 3.0), &ys);

        if (xs.items.len < 3 or ys.items.len < 3) return;
        const cols: usize = xs.items.len - 1;
        const rows: usize = ys.items.len - 1;
        if (rows * cols > max_table_grid_cells) return;

        const tbl_bbox: [4]f32 = .{
            xs.items[0],
            ys.items[rows],
            xs.items[cols],
            ys.items[0],
        };

        // Pre-scan whole words whose centers fall inside outer bbox (prevents mid-word chopping).
        var table_words: std.ArrayListUnmanaged(u32) = .empty;
        defer table_words.deinit(self.gpa);
        for (ruled_words, 0..) |w, wi| {
            if (consumed[word_glyphs[w.glyph_start]]) continue;
            const cx = 0.5 * (w.bbox[0] + w.bbox[2]);
            const cy = 0.5 * (w.bbox[1] + w.bbox[3]);
            if (cx >= tbl_bbox[0] - 1.5 and cx <= tbl_bbox[2] + 1.5 and
                cy >= tbl_bbox[1] - 1.5 and cy <= tbl_bbox[3] + 1.5)
            {
                try table_words.append(self.gpa, @intCast(wi));
            }
        }
        if (table_words.items.len == 0) return;

        // Build wall presence bitmaps.
        const v_wall = try self.gpa.alloc(bool, rows * (cols + 1));
        defer self.gpa.free(v_wall);
        @memset(v_wall, false);

        const h_wall = try self.gpa.alloc(bool, (rows + 1) * cols);
        defer self.gpa.free(h_wall);
        @memset(h_wall, false);

        var scratch_iv: std.ArrayListUnmanaged(Interval) = .empty;
        defer scratch_iv.deinit(self.gpa);

        const coord_tol = @max(snap_tol, 3.0);

        for (0..rows) |r| {
            const ry_top = ys.items[r];
            const ry_bot = ys.items[r + 1];
            const rh = ry_top - ry_bot;
            if (rh <= 0.0) continue;
            for (0..cols + 1) |c| {
                const gx = xs.items[c];
                scratch_iv.clearRetainingCapacity();
                for (comp_v) |v| {
                    if (@abs(v.x - gx) <= coord_tol) {
                        const lo = @max(v.y0, ry_bot);
                        const hi = @min(v.y1, ry_top);
                        if (hi > lo) try scratch_iv.append(self.gpa, .{ .lo = lo, .hi = hi });
                    }
                }
                if (mergedIntervalCoverage(scratch_iv.items) >= 0.55 * rh) {
                    v_wall[r * (cols + 1) + c] = true;
                }
            }
        }

        for (0..rows + 1) |r| {
            const gy = ys.items[r];
            for (0..cols) |c| {
                const cx0 = xs.items[c];
                const cx1 = xs.items[c + 1];
                const cw = cx1 - cx0;
                if (cw <= 0.0) continue;
                scratch_iv.clearRetainingCapacity();
                for (comp_h) |h| {
                    if (@abs(h.y - gy) <= coord_tol) {
                        const lo = @max(h.x0, cx0);
                        const hi = @min(h.x1, cx1);
                        if (hi > lo) try scratch_iv.append(self.gpa, .{ .lo = lo, .hi = hi });
                    }
                }
                if (mergedIntervalCoverage(scratch_iv.items) >= 0.55 * cw) {
                    h_wall[r * cols + c] = true;
                }
            }
        }

        // Recover rectangular cells including merged spans (row_span / col_span).
        const visited = try self.gpa.alloc(bool, rows * cols);
        defer self.gpa.free(visited);
        @memset(visited, false);

        const grid_to_cell = try self.gpa.alloc(u32, rows * cols);
        defer self.gpa.free(grid_to_cell);
        @memset(grid_to_cell, std.math.maxInt(u32));

        const CellMeta = struct {
            row: u16,
            col: u16,
            row_span: u16,
            col_span: u16,
            bbox: [4]f32,
        };
        var cell_metas: std.ArrayListUnmanaged(CellMeta) = .empty;
        defer cell_metas.deinit(self.gpa);

        for (0..rows) |r| {
            for (0..cols) |c| {
                if (visited[r * cols + c]) continue;

                var cspan: usize = 1;
                while (c + cspan < cols and
                    !v_wall[r * (cols + 1) + (c + cspan)] and
                    !visited[r * cols + (c + cspan)])
                {
                    cspan += 1;
                }

                var rspan: usize = 1;
                while (r + rspan < rows) {
                    var can_expand = true;
                    for (0..cspan) |dc| {
                        if (h_wall[(r + rspan) * cols + (c + dc)] or visited[(r + rspan) * cols + (c + dc)]) {
                            can_expand = false;
                            break;
                        }
                    }
                    if (can_expand) {
                        // Ensure internal vertical dividers in the next row do not break rectangularity.
                        for (1..cspan) |dc| {
                            if (v_wall[(r + rspan) * (cols + 1) + (c + dc)]) {
                                can_expand = false;
                                break;
                            }
                        }
                    }
                    if (!can_expand) break;
                    rspan += 1;
                }

                const cell_idx: u32 = @intCast(cell_metas.items.len);
                for (0..rspan) |dr| {
                    for (0..cspan) |dc| {
                        visited[(r + dr) * cols + (c + dc)] = true;
                        grid_to_cell[(r + dr) * cols + (c + dc)] = cell_idx;
                    }
                }

                try cell_metas.append(self.gpa, .{
                    .row = @intCast(r),
                    .col = @intCast(c),
                    .row_span = @intCast(rspan),
                    .col_span = @intCast(cspan),
                    .bbox = .{
                        xs.items[c],
                        ys.items[r + rspan],
                        xs.items[c + cspan],
                        ys.items[r],
                    },
                });
            }
        }

        // Reject degenerate single-cell framed boxes.
        if (cell_metas.items.len < 2) return;

        // Assign whole words to cells by word center so straddling words stay intact.
        const cell_glyphs = try self.gpa.alloc(std.ArrayListUnmanaged(u32), cell_metas.items.len);
        defer {
            for (cell_glyphs) |*lst| lst.deinit(self.gpa);
            self.gpa.free(cell_glyphs);
        }
        for (cell_glyphs) |*lst| lst.* = .empty;

        for (table_words.items) |wi| {
            const w = ruled_words[wi];
            const cx = 0.5 * (w.bbox[0] + w.bbox[2]);
            const cy = 0.5 * (w.bbox[1] + w.bbox[3]);
            const c = findGridCol(xs.items, cx);
            const r = findGridRow(ys.items, cy);
            const cell_idx = grid_to_cell[r * cols + c];
            if (cell_idx < cell_glyphs.len) {
                try cell_glyphs[cell_idx].appendSlice(self.gpa, word_glyphs[w.glyph_start..w.glyph_end]);
            }
        }

        // Assemble cell texts.
        var built_cells = try self.gpa.alloc(InternalCell, cell_metas.items.len);
        var built_count: usize = 0;
        errdefer {
            for (built_cells[0..built_count]) |bc| {
                if (bc.cell.text.len > 0) self.gpa.free(bc.cell.text);
            }
            self.gpa.free(built_cells);
        }

        const row_has_text = try self.gpa.alloc(bool, rows);
        defer self.gpa.free(row_has_text);
        @memset(row_has_text, false);
        const col_has_text = try self.gpa.alloc(bool, cols);
        defer self.gpa.free(col_has_text);
        @memset(col_has_text, false);

        var table_stream = core.ObjRef.init(0, 0);
        var min_tie: u32 = std.math.maxInt(u32);
        var non_empty_cells: usize = 0;

        for (cell_metas.items, 0..) |cm, ci| {
            const g_list = cell_glyphs[ci].items;
            var cell_stream = core.ObjRef.init(0, 0);
            var cell_text: []u8 = &.{};
            if (g_list.len > 0) {
                cell_stream = self.items[g_list[0]].source_stream;
                if (table_stream.num == 0 and table_stream.gen == 0) table_stream = cell_stream;
                for (g_list) |gi| {
                    if (self.items[gi].glyph_idx < min_tie) min_tie = self.items[gi].glyph_idx;
                }
                cell_text = try self.assembleCellGlyphsText(g_list);
                if (cell_text.len > 0) {
                    non_empty_cells += 1;
                    if (cm.row < rows) row_has_text[cm.row] = true;
                    if (cm.col < cols) col_has_text[cm.col] = true;
                }
            }
            built_cells[ci] = .{
                .cell = .{
                    .row = cm.row,
                    .col = cm.col,
                    .row_span = cm.row_span,
                    .col_span = cm.col_span,
                    .text = cell_text,
                    .bbox = cm.bbox,
                },
                .source_stream = cell_stream,
            };
            built_count += 1;
        }

        var pop_rows: usize = 0;
        for (row_has_text) |v| if (v) {
            pop_rows += 1;
        };
        var pop_cols: usize = 0;
        for (col_has_text) |v| if (v) {
            pop_cols += 1;
        };
        const total_cells = built_cells.len;
        const reject_table = (non_empty_cells < 2) or
            (pop_cols < 2) or
            (total_cells >= 10 and non_empty_cells * 10 < total_cells) or
            (cols >= 4 and rows >= 4 and pop_cols * 2 < cols and non_empty_cells * 4 < total_cells);

        if (reject_table) {
            for (built_cells) |bc| {
                if (bc.cell.text.len > 0) self.gpa.free(bc.cell.text);
            }
            self.gpa.free(built_cells);
            return;
        }

        // Mark all glyphs belonging to words inside this ruled table as consumed.
        for (table_words.items) |wi| {
            const w = ruled_words[wi];
            for (word_glyphs[w.glyph_start..w.glyph_end]) |gi| {
                consumed[gi] = true;
            }
        }

        try self.tables.append(self.gpa, .{
            .bbox = tbl_bbox,
            .rows = @intCast(rows),
            .cols = @intCast(cols),
            .cells = built_cells,
            .source_stream = table_stream,
            .tie_key = min_tie,
        });
    }

    // -------------------------------------------------------------------------
    // Stage 1B: Horizontal-ruled (booktabs) table detection (H-rules + X-projection)
    // -------------------------------------------------------------------------

    fn detectHorizontalRuledTables(
        self: *AnalyzerCtx,
        rules: []const RuleSeg,
        consumed: []bool,
    ) std.mem.Allocator.Error!void {
        const snap_tol: f32 = std.math.clamp(0.20 * self.median_fs, 1.5, 4.0);

        var raw_h: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer raw_h.deinit(self.gpa);

        for (rules, 0..) |r, idx| {
            if (!r.is_horizontal) continue;
            if (!isFiniteF32(r.x0) or !isFiniteF32(r.y0) or !isFiniteF32(r.x1) or !isFiniteF32(r.y1)) continue;
            const x0 = @min(r.x0, r.x1);
            const x1 = @max(r.x0, r.x1);
            const y0 = @min(r.y0, r.y1);
            const y1 = @max(r.y0, r.y1);
            if (x1 - x0 < 40.0) continue;
            const cy = 0.5 * (y0 + y1);
            const cx = 0.5 * (x0 + x1);

            // Skip rules already covered by a fully ruled table from Stage 1.
            var inside_existing = false;
            for (self.tables.items) |tbl| {
                if (cx >= tbl.bbox[0] - snap_tol and cx <= tbl.bbox[2] + snap_tol and
                    cy >= tbl.bbox[1] - snap_tol and cy <= tbl.bbox[3] + snap_tol)
                {
                    inside_existing = true;
                    break;
                }
            }
            if (inside_existing) continue;

            try raw_h.append(self.gpa, .{
                .x0 = x0,
                .x1 = x1,
                .y = cy,
                .idx = @intCast(idx),
            });
        }
        if (raw_h.items.len < 3) return;

        // Sort & merge collinear horizontal segments (same as Stage 1).
        compactSort(MergedHSeg, raw_h.items, {}, struct {
            fn lt(_: void, a: MergedHSeg, b: MergedHSeg) bool {
                if (a.y != b.y) return a.y < b.y;
                if (a.x0 != b.x0) return a.x0 < b.x0;
                if (a.x1 != b.x1) return a.x1 < b.x1;
                return a.idx < b.idx;
            }
        }.lt);

        var h_segs: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer h_segs.deinit(self.gpa);
        for (raw_h.items) |seg| {
            var merged = false;
            var back = h_segs.items.len;
            while (back > 0) {
                back -= 1;
                const prev = &h_segs.items[back];
                if (seg.y - prev.y > snap_tol) break;
                if (seg.x0 <= prev.x1 + snap_tol and seg.x1 >= prev.x0 - snap_tol) {
                    prev.x0 = @min(prev.x0, seg.x0);
                    prev.x1 = @max(prev.x1, seg.x1);
                    prev.y = 0.5 * (prev.y + seg.y);
                    merged = true;
                    break;
                }
            }
            if (!merged) try h_segs.append(self.gpa, seg);
        }
        if (h_segs.items.len < 3) return;

        // Sort descending by Y (top-to-bottom) for stack grouping.
        compactSort(MergedHSeg, h_segs.items, {}, struct {
            fn lt(_: void, a: MergedHSeg, b: MergedHSeg) bool {
                if (a.y != b.y) return a.y > b.y;
                if (a.x0 != b.x0) return a.x0 < b.x0;
                return a.idx < b.idx;
            }
        }.lt);

        const used_seg = try self.gpa.alloc(bool, h_segs.items.len);
        defer self.gpa.free(used_seg);
        @memset(used_seg, false);

        var stack: std.ArrayListUnmanaged(MergedHSeg) = .empty;
        defer stack.deinit(self.gpa);

        const min_row_h: f32 = @max(0.75 * self.median_fs, 6.0);
        const max_row_h: f32 = @max(20.0 * self.median_fs, 180.0);

        for (0..h_segs.items.len) |i| {
            if (used_seg[i]) continue;
            const seed = h_segs.items[i];
            const seed_w = seed.x1 - seed.x0;
            const x_tol = @max(12.0, 0.08 * seed_w);

            stack.clearRetainingCapacity();
            try stack.append(self.gpa, seed);
            var last_y = seed.y;

            for (i + 1..h_segs.items.len) |j| {
                if (used_seg[j]) continue;
                const cand = h_segs.items[j];
                if (@abs(cand.x0 - seed.x0) > x_tol or @abs(cand.x1 - seed.x1) > x_tol) continue;
                const dy = last_y - cand.y;
                if (dy < min_row_h) {
                    // Collapse double rules (e.g. thick header divider) into the same row separator.
                    used_seg[j] = true;
                    continue;
                }
                if (dy > max_row_h) break;
                try stack.append(self.gpa, cand);
                used_seg[j] = true;
                last_y = cand.y;
            }
            used_seg[i] = true;

            if (stack.items.len >= 3) {
                try self.buildHorizontalRuledTableFromStack(stack.items, consumed);
            }
        }
    }

    fn buildHorizontalRuledTableFromStack(
        self: *AnalyzerCtx,
        stack: []const MergedHSeg,
        consumed: []bool,
    ) std.mem.Allocator.Error!void {
        var grp_x0 = stack[0].x0;
        var grp_x1 = stack[0].x1;
        for (stack[1..]) |seg| {
            if (seg.x0 < grp_x0) grp_x0 = seg.x0;
            if (seg.x1 > grp_x1) grp_x1 = seg.x1;
        }
        const top_rule_y = stack[0].y;
        const bot_rule_y = stack[stack.len - 1].y;

        // Check for an optional header row immediately above `top_rule_y`.
        const header_max_above: f32 = @max(2.4 * self.median_fs, 26.0);
        var has_header = false;
        var header_top_y: f32 = top_rule_y;
        for (self.items, 0..) |g, gi| {
            if (consumed[gi] or g.writing_mode != 0 or g.rotated) continue;
            const cx = 0.5 * (g.x0 + g.x1);
            const cy = 0.5 * (g.y0 + g.y1);
            if (cx < grp_x0 - 4.0 or cx > grp_x1 + 4.0) continue;
            if (cy > top_rule_y and g.origin_y <= top_rule_y + header_max_above) {
                has_header = true;
                if (g.y1 > header_top_y) header_top_y = g.y1;
            }
        }
        // Reject the optional header band if continuous prose sits directly above it.
        if (has_header) {
            const guard_gap: f32 = 0.9 * self.median_fs;
            for (self.items, 0..) |g, gi| {
                if (consumed[gi] or g.writing_mode != 0 or g.rotated) continue;
                const cx = 0.5 * (g.x0 + g.x1);
                if (cx < grp_x0 - 4.0 or cx > grp_x1 + 4.0) continue;
                if (g.y0 > header_top_y and g.y0 <= header_top_y + guard_gap) {
                    has_header = false;
                    break;
                }
            }
        }

        // Build row Y-bands (descending top -> bottom).
        var raw_bands: std.ArrayListUnmanaged(Interval) = .empty;
        defer raw_bands.deinit(self.gpa);
        if (has_header) {
            try raw_bands.append(self.gpa, .{ .lo = top_rule_y, .hi = header_top_y + 1.5 });
        }
        for (0..stack.len - 1) |k| {
            try raw_bands.append(self.gpa, .{ .lo = stack[k + 1].y, .hi = stack[k].y });
        }
        if (raw_bands.items.len < 2) return;

        const y_top = raw_bands.items[0].hi;
        const y_bot = bot_rule_y;

        // Collect all unconsumed horizontal glyphs inside the stack's bounding box, partitioned by row band.
        const band_glyphs = try self.gpa.alloc(std.ArrayListUnmanaged(u32), raw_bands.items.len);
        defer {
            for (band_glyphs) |*lst| lst.deinit(self.gpa);
            self.gpa.free(band_glyphs);
        }
        for (band_glyphs) |*lst| lst.* = .empty;

        for (self.items, 0..) |g, gi| {
            if (consumed[gi] or g.writing_mode != 0 or g.rotated) continue;
            const cx = 0.5 * (g.x0 + g.x1);
            const cy = 0.5 * (g.y0 + g.y1);
            if (cx < grp_x0 - 4.0 or cx > grp_x1 + 4.0) continue;
            if (cy < y_bot - 1.5 or cy > y_top + 1.5) continue;

            var chosen: ?usize = null;
            for (raw_bands.items, 0..) |rb, bi| {
                if (cy >= rb.lo and cy <= rb.hi) {
                    chosen = bi;
                    break;
                }
            }
            if (chosen == null) {
                var best_d: f32 = std.math.inf(f32);
                for (raw_bands.items, 0..) |rb, bi| {
                    const d = if (cy < rb.lo) rb.lo - cy else cy - rb.hi;
                    if (d < best_d and d <= 2.0) {
                        best_d = d;
                        chosen = bi;
                    }
                }
            }
            if (chosen) |bi| {
                try band_glyphs[bi].append(self.gpa, @intCast(gi));
            }
        }

        // Keep only non-empty row bands.
        var active_band_indices: std.ArrayListUnmanaged(usize) = .empty;
        defer active_band_indices.deinit(self.gpa);
        for (band_glyphs, 0..) |lst, bi| {
            if (lst.items.len > 0) try active_band_indices.append(self.gpa, bi);
        }
        const num_rows = active_band_indices.items.len;
        if (num_rows < 2) return;

        // Group glyphs in each row band into tight horizontal runs (splitting on gaps wider than
        // normal word spaces) so narrow column gutters (e.g. 9pt between a long wrapped cell and
        // the next column) stay cleanly separated during X-interval projection.
        const TightRun = struct {
            row: usize,
            x0: f32,
            x1: f32,
            glyph_start: usize,
            glyph_end: usize,
        };
        var tight_runs: std.ArrayListUnmanaged(TightRun) = .empty;
        defer tight_runs.deinit(self.gpa);
        var run_glyph_pool: std.ArrayListUnmanaged(u32) = .empty;
        defer run_glyph_pool.deinit(self.gpa);
        var col_intervals: std.ArrayListUnmanaged(Interval) = .empty;
        defer col_intervals.deinit(self.gpa);

        const items = self.items;
        for (active_band_indices.items, 0..) |bi, row_i| {
            const g_slice = band_glyphs[bi].items;
            compactSort(u32, g_slice, items, cmpGlyphYDescXAsc);

            var i: usize = 0;
            while (i < g_slice.len) {
                const line_start = i;
                var line_y = items[g_slice[i]].origin_y;
                var line_max_fs = items[g_slice[i]].font_size;
                i += 1;
                while (i < g_slice.len) {
                    const g = items[g_slice[i]];
                    const mfs = @max(line_max_fs, g.font_size);
                    if (@abs(g.origin_y - line_y) > 0.45 * mfs) break;
                    line_max_fs = mfs;
                    line_y = (line_y * @as(f32, @floatFromInt(i - line_start)) + g.origin_y) /
                        @as(f32, @floatFromInt(i - line_start + 1));
                    i += 1;
                }
                const line = g_slice[line_start..i];
                compactSort(u32, line, items, cmpGlyphXAscYDesc);

                var rs: usize = 0;
                while (rs < line.len) {
                    const g0 = items[line[rs]];
                    var rx0 = g0.x0;
                    var rx1 = g0.x1;
                    var re: usize = rs + 1;
                    while (re < line.len) {
                        const prev = items[line[re - 1]];
                        const cur = items[line[re]];
                        const mfs = @max(prev.font_size, cur.font_size);
                        const ref_sw = @max(prev.space_width, cur.space_width);
                        const split_gap = @max(0.45 * mfs, 1.8 * ref_sw);
                        const gap = cur.origin_x - prev.end_x;
                        if (gap > split_gap) break;
                        if (cur.x0 < rx0) rx0 = cur.x0;
                        if (cur.x1 > rx1) rx1 = cur.x1;
                        re += 1;
                    }
                    const pool_start = run_glyph_pool.items.len;
                    try run_glyph_pool.appendSlice(self.gpa, line[rs..re]);
                    try tight_runs.append(self.gpa, .{
                        .row = row_i,
                        .x0 = rx0,
                        .x1 = rx1,
                        .glyph_start = pool_start,
                        .glyph_end = run_glyph_pool.items.len,
                    });
                    try col_intervals.append(self.gpa, .{ .lo = rx0, .hi = rx1 });
                    rs = re;
                }
            }
        }

        const min_gutter = std.math.clamp(0.45 * self.median_fs, 3.0, 5.5);
        mergeIntervalsInPlace(&col_intervals, min_gutter);
        const num_cols = col_intervals.items.len;
        if (num_cols < 2 or num_rows * num_cols > max_table_grid_cells) return;

        // Assign tight runs to `(row, col)` cells and check multi-column occupancy.
        const cell_glyphs = try self.gpa.alloc(std.ArrayListUnmanaged(u32), num_rows * num_cols);
        defer {
            for (cell_glyphs) |*lst| lst.deinit(self.gpa);
            self.gpa.free(cell_glyphs);
        }
        for (cell_glyphs) |*lst| lst.* = .empty;

        const row_col_seen = try self.gpa.alloc(bool, num_rows * num_cols);
        defer self.gpa.free(row_col_seen);
        @memset(row_col_seen, false);

        for (tight_runs.items) |tr| {
            const col_i = findIntervalIndex(col_intervals.items, 0.5 * (tr.x0 + tr.x1));
            const slot = tr.row * num_cols + col_i;
            row_col_seen[slot] = true;
            try cell_glyphs[slot].appendSlice(self.gpa, run_glyph_pool.items[tr.glyph_start..tr.glyph_end]);
        }

        var multi_col_rows: usize = 0;
        for (0..num_rows) |r| {
            var pop: usize = 0;
            for (0..num_cols) |c| {
                if (row_col_seen[r * num_cols + c]) pop += 1;
            }
            if (pop >= 2) multi_col_rows += 1;
        }
        if (multi_col_rows < 2 or multi_col_rows * 5 < num_rows * 3) return;

        // Assemble cell texts and verify this is not 2-column wrapped prose.
        var built_cells = try self.gpa.alloc(InternalCell, num_rows * num_cols);
        var built_count: usize = 0;
        errdefer {
            for (built_cells[0..built_count]) |bc| {
                if (bc.cell.text.len > 0) self.gpa.free(bc.cell.text);
            }
            self.gpa.free(built_cells);
        }

        var table_stream = core.ObjRef.init(0, 0);
        var min_tie: u32 = std.math.maxInt(u32);
        var non_empty_cells: usize = 0;
        var col_words = [_]usize{0} ** 16;
        var col_cells = [_]usize{0} ** 16;
        var col_numeric = [_]usize{0} ** 16;

        for (0..num_rows) |r| {
            const rb = raw_bands.items[active_band_indices.items[r]];
            for (0..num_cols) |c| {
                const slot = r * num_cols + c;
                const g_list = cell_glyphs[slot].items;
                var cell_stream = core.ObjRef.init(0, 0);
                var cell_text: []u8 = &.{};
                var cell_bbox: [4]f32 = .{ col_intervals.items[c].lo, rb.lo, col_intervals.items[c].hi, rb.hi };

                if (g_list.len > 0) {
                    cell_stream = items[g_list[0]].source_stream;
                    if (table_stream.num == 0 and table_stream.gen == 0) table_stream = cell_stream;
                    var has_b = false;
                    for (g_list) |gi| {
                        const g = items[gi];
                        if (g.glyph_idx < min_tie) min_tie = g.glyph_idx;
                        if (!has_b) {
                            cell_bbox = .{ g.x0, g.y0, g.x1, g.y1 };
                            has_b = true;
                        } else {
                            cell_bbox = unionBbox(cell_bbox, .{ g.x0, g.y0, g.x1, g.y1 });
                        }
                    }
                    cell_text = try self.assembleCellGlyphsText(g_list);
                    if (cell_text.len > 0) {
                        non_empty_cells += 1;
                        if (c < 16) {
                            col_cells[c] += 1;
                            col_words[c] += countWords(cell_text);
                            if (r > 0 and isNumericOrFinancialToken(cell_text)) {
                                col_numeric[c] += 1;
                            }
                        }
                    }
                }

                built_cells[slot] = .{
                    .cell = .{
                        .row = @intCast(r),
                        .col = @intCast(c),
                        .row_span = 1,
                        .col_span = 1,
                        .text = cell_text,
                        .bbox = cell_bbox,
                    },
                    .source_stream = cell_stream,
                };
                built_count += 1;
            }
        }

        // Guard against 2-column wrapped prose separated by decorative horizontal rules.
        var accept = non_empty_cells > 0;
        if (accept and num_cols == 2 and col_cells[0] >= 2 and col_cells[1] >= 2) {
            const c0_avg = @as(f32, @floatFromInt(col_words[0])) / @as(f32, @floatFromInt(col_cells[0]));
            const c1_avg = @as(f32, @floatFromInt(col_words[1])) / @as(f32, @floatFromInt(col_cells[1]));
            const has_num_col = (col_numeric[0] * 2 >= col_cells[0]) or (col_numeric[1] * 2 >= col_cells[1]);
            if (!has_num_col and c0_avg >= 6.0 and c1_avg >= 6.0) {
                accept = false;
            }
        }

        if (!accept) {
            for (built_cells) |bc| {
                if (bc.cell.text.len > 0) self.gpa.free(bc.cell.text);
            }
            self.gpa.free(built_cells);
            return;
        }

        for (run_glyph_pool.items) |gi| {
            consumed[gi] = true;
        }

        try self.tables.append(self.gpa, .{
            .bbox = .{ grp_x0, y_bot, grp_x1, y_top },
            .rows = @intCast(num_rows),
            .cols = @intCast(num_cols),
            .cells = built_cells,
            .source_stream = table_stream,
            .tie_key = min_tie,
        });
    }

    fn assembleCellGlyphsText(self: *AnalyzerCtx, glyph_indices: []u32) std.mem.Allocator.Error![]u8 {
        if (glyph_indices.len == 0) return &.{};
        // Sort into visual lines top-to-bottom, left-to-right.
        const items = self.items;
        compactSort(u32, glyph_indices, items, cmpGlyphYDescXAsc);

        // Cluster into baseline lines within the cell.
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.gpa);

        var i: usize = 0;
        while (i < glyph_indices.len) {
            const band_start = i;
            var band_y = items[glyph_indices[i]].origin_y;
            var band_max_fs = items[glyph_indices[i]].font_size;
            i += 1;
            while (i < glyph_indices.len) {
                const g = items[glyph_indices[i]];
                const mfs = @max(band_max_fs, g.font_size);
                if (@abs(g.origin_y - band_y) > 0.45 * mfs) break;
                band_max_fs = mfs;
                band_y = (band_y * @as(f32, @floatFromInt(i - band_start)) + g.origin_y) /
                    @as(f32, @floatFromInt(i - band_start + 1));
                i += 1;
            }
            const band = glyph_indices[band_start..i];
            compactSort(u32, band, items, cmpGlyphXAscYDesc);

            if (out.items.len > 0) {
                try out.append(self.gpa, ' ');
            }
            try self.appendGlyphSliceText(&out, band, 0);
        }

        const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
        if (trimmed.len == 0) {
            out.deinit(self.gpa);
            return &.{};
        }
        if (trimmed.len == out.items.len) {
            return try out.toOwnedSlice(self.gpa);
        }
        const duped = try self.gpa.dupe(u8, trimmed);
        out.deinit(self.gpa);
        return duped;
    }

    // -------------------------------------------------------------------------
    // Stage 2: Visual TextRun assembly (horizontal, vertical & rotated modes)
    // -------------------------------------------------------------------------

    fn isPseudoVertCjkGlyph(self: *const AnalyzerCtx, g: GlyphItem) bool {
        const s = self.glyphSlice(g);
        if (s.len == 0 or s[0] < 0x80) return false;
        const slen = std.unicode.utf8ByteSequenceLength(s[0]) catch return false;
        if (slen != s.len) return false;
        const cp = std.unicode.utf8Decode(s) catch return false;
        return (cp >= 0x3000 and cp <= 0x30FF) or
            (cp >= 0x3400 and cp <= 0x4DBF) or
            (cp >= 0x4E00 and cp <= 0x9FFF) or
            (cp >= 0xF900 and cp <= 0xFAFF) or
            (cp >= 0xFF00 and cp <= 0xFF65);
    }

    fn promotePseudoVerticalCjkColumns(self: *AnalyzerCtx, consumed: []const bool) std.mem.Allocator.Error!void {
        const items = self.items;
        if (items.len < 3) return;
        var i: usize = 0;
        while (i < items.len) {
            if (consumed[i] or items[i].rotated or items[i].writing_mode != 0 or !self.isPseudoVertCjkGlyph(items[i])) {
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < items.len) : (j += 1) {
                if (consumed[j] or items[j].rotated or items[j].writing_mode != 0) break;
                const prev = items[j - 1];
                const cur = items[j];
                if (prev.source_stream.num != cur.source_stream.num or prev.source_stream.gen != cur.source_stream.gen) break;
                if (!self.isPseudoVertCjkGlyph(cur)) break;
                const max_fs = @max(prev.font_size, cur.font_size);
                const min_fs = @min(prev.font_size, cur.font_size);
                const dy = prev.origin_y - cur.origin_y;
                if (@abs(cur.origin_x - prev.origin_x) > 0.30 * max_fs) break;
                if (dy < 0.60 * min_fs or dy > 2.20 * max_fs) break;
            }
            if (j - i >= 3) {
                for (i..j) |k| self.items[k].writing_mode = 1;
            }
            i = j;
        }
    }

    fn assembleTextRuns(self: *AnalyzerCtx, consumed: []const bool) std.mem.Allocator.Error!void {
        var horiz_idx: std.ArrayListUnmanaged(u32) = .empty;
        defer horiz_idx.deinit(self.gpa);
        var vert_idx: std.ArrayListUnmanaged(u32) = .empty;
        defer vert_idx.deinit(self.gpa);
        var rot_idx: std.ArrayListUnmanaged(u32) = .empty;
        defer rot_idx.deinit(self.gpa);

        // Promote stream-consecutive pseudo-vertical CJK columns (/WMode 0 glyphs stepping downward).
        try self.promotePseudoVerticalCjkColumns(consumed);

        for (self.items, 0..) |g, i| {
            if (consumed[i]) continue;
            if (g.rotated) {
                try rot_idx.append(self.gpa, @intCast(i));
            } else if (g.writing_mode == 1) {
                try vert_idx.append(self.gpa, @intCast(i));
            } else {
                try horiz_idx.append(self.gpa, @intCast(i));
            }
        }

        // Absorb inline horizontal tate-chu-yoko (`縦中横`, e.g. `7` in `令和7年`) into vertical columns
        // BEFORE vertical column chaining so surrounding vertical glyphs never fuse across them.
        if (vert_idx.items.len > 0 and horiz_idx.items.len > 0) {
            try self.absorbTateChuYoko(&horiz_idx, &vert_idx);
        }

        if (horiz_idx.items.len > 0) {
            try self.assembleHorizontalRuns(horiz_idx.items);
        }
        if (vert_idx.items.len > 0) {
            try self.assembleVerticalRuns(vert_idx.items);
        }
        if (rot_idx.items.len > 0) {
            try self.assembleRotatedRuns(rot_idx.items);
        }
    }

    fn absorbTateChuYoko(
        self: *AnalyzerCtx,
        horiz_idx: *std.ArrayListUnmanaged(u32),
        vert_idx: *std.ArrayListUnmanaged(u32),
    ) std.mem.Allocator.Error!void {
        const items = self.items;
        compactSort(u32, horiz_idx.items, items, cmpGlyphYDescXAsc);

        const absorbed = try self.gpa.alloc(bool, horiz_idx.items.len);
        defer self.gpa.free(absorbed);
        @memset(absorbed, false);

        const orig_vert_len = vert_idx.items.len;

        var i: usize = 0;
        while (i < horiz_idx.items.len) {
            const band_start = i;
            var band_y = items[horiz_idx.items[i]].origin_y;
            var band_max_fs = items[horiz_idx.items[i]].font_size;
            i += 1;
            while (i < horiz_idx.items.len) {
                const g = items[horiz_idx.items[i]];
                const mfs = @max(band_max_fs, g.font_size);
                if (@abs(g.origin_y - band_y) > 0.45 * mfs) break;
                band_max_fs = mfs;
                band_y = (band_y * @as(f32, @floatFromInt(i - band_start)) + g.origin_y) /
                    @as(f32, @floatFromInt(i - band_start + 1));
                i += 1;
            }

            const band = horiz_idx.items[band_start..i];
            compactSort(u32, band, items, cmpGlyphXAscYDesc);

            var r_start: usize = 0;
            while (r_start < band.len) {
                var r_end: usize = r_start + 1;
                while (r_end < band.len) {
                    const prev = items[band[r_end - 1]];
                    const cur = items[band[r_end]];
                    const mfs = @max(prev.font_size, cur.font_size);
                    if (cur.origin_x - prev.end_x > 0.80 * mfs) break;
                    r_end += 1;
                }

                const count = r_end - r_start;
                if (count >= 1 and count <= 4) {
                    const first = items[band[r_start]];
                    var hx0 = first.x0;
                    var hy0 = first.y0;
                    var hx1 = first.x1;
                    var hy1 = first.y1;
                    var hfs = first.font_size;
                    var min_glyph_idx = first.glyph_idx;
                    for (band[r_start + 1 .. r_end]) |gi| {
                        const g = items[gi];
                        hx0 = @min(hx0, g.x0);
                        hy0 = @min(hy0, g.y0);
                        hx1 = @max(hx1, g.x1);
                        hy1 = @max(hy1, g.y1);
                        hfs = @max(hfs, g.font_size);
                        if (g.glyph_idx < min_glyph_idx) min_glyph_idx = g.glyph_idx;
                    }
                    const run_w = hx1 - hx0;
                    if (run_w <= 2.4 * hfs) {
                        const h_cx = 0.5 * (hx0 + hx1);
                        const h_cy = 0.5 * (hy0 + hy1);
                        var above_end_y: ?f32 = null;
                        var best_above_orig: f32 = std.math.inf(f32);
                        var below_origin_y: ?f32 = null;
                        var best_below_orig: f32 = -std.math.inf(f32);

                        // Re-slice `vert_idx.items[0..orig_vert_len]` on every cluster so
                        // `vert_idx.append` reallocations never dangle.
                        for (vert_idx.items[0..orig_vert_len]) |vi| {
                            const vg = items[vi];
                            const mfs = @max(vg.font_size, hfs);
                            if (@abs(vg.origin_x - h_cx) > 0.85 * mfs) continue;
                            const above_gap = vg.end_y - hy1;
                            const below_gap = hy0 - vg.origin_y;
                            if (vg.origin_y > h_cy and above_gap >= -0.90 * mfs and above_gap <= 1.50 * mfs) {
                                if (vg.origin_y < best_above_orig) {
                                    best_above_orig = vg.origin_y;
                                    above_end_y = vg.end_y;
                                }
                            }
                            if (vg.end_y < h_cy and vg.origin_y < hy1 and below_gap >= -0.60 * mfs and below_gap <= 1.50 * mfs) {
                                if (vg.origin_y > best_below_orig) {
                                    best_below_orig = vg.origin_y;
                                    below_origin_y = vg.origin_y;
                                }
                            }
                        }

                        if (above_end_y != null or below_origin_y != null) {
                            const slot_top: f32 = if (above_end_y) |a_end| @min(hy1, a_end) else hy1;
                            var slot_bot: f32 = if (above_end_y != null) @min(hy0, slot_top - hfs) else hy0;
                            if (below_origin_y) |b_orig| {
                                if (slot_bot < b_orig) slot_bot = b_orig;
                            }
                            if (slot_bot > slot_top - 0.5) slot_bot = slot_top - 0.5;

                            const lead_gi = band[r_start];
                            if (count > 1) {
                                var contiguous = true;
                                var total_utf8: usize = first.utf8_len;
                                var expected_next: usize = @as(usize, first.utf8_offset) + first.utf8_len;
                                for (band[r_start + 1 .. r_end]) |gi| {
                                    const g = items[gi];
                                    if (@as(usize, g.utf8_offset) != expected_next or expected_next >= self.utf8_bytes.len) {
                                        contiguous = false;
                                    }
                                    total_utf8 += g.utf8_len;
                                    expected_next = @as(usize, g.utf8_offset) + g.utf8_len;
                                }
                                if (total_utf8 <= std.math.maxInt(u16)) {
                                    if (contiguous and @as(usize, first.utf8_offset) + total_utf8 <= self.utf8_bytes.len) {
                                        self.items[lead_gi].utf8_len = @intCast(total_utf8);
                                    } else {
                                        const extra_start = self.extra_utf8.items.len;
                                        try self.extra_utf8.ensureUnusedCapacity(self.gpa, total_utf8);
                                        for (band[r_start..r_end]) |gi| {
                                            self.extra_utf8.appendSliceAssumeCapacity(self.glyphSlice(items[gi]));
                                        }
                                        self.items[lead_gi].utf8_offset = @intCast(self.utf8_bytes.len + extra_start);
                                        self.items[lead_gi].utf8_len = @intCast(total_utf8);
                                    }
                                    for (0..count) |k| {
                                        absorbed[band_start + r_start + k] = true;
                                    }
                                } else {
                                    continue;
                                }
                            } else {
                                absorbed[band_start + r_start] = true;
                            }
                            self.items[lead_gi].glyph_idx = min_glyph_idx;
                            self.items[lead_gi].x0 = hx0;
                            self.items[lead_gi].y0 = hy0;
                            self.items[lead_gi].x1 = hx1;
                            self.items[lead_gi].y1 = hy1;
                            self.items[lead_gi].font_size = hfs;
                            self.items[lead_gi].writing_mode = 1;
                            self.items[lead_gi].origin_x = h_cx;
                            self.items[lead_gi].end_x = h_cx;
                            self.items[lead_gi].origin_y = slot_top;
                            self.items[lead_gi].end_y = slot_bot;
                            try vert_idx.append(self.gpa, lead_gi);
                        }
                    }
                }
                r_start = r_end;
            }
        }

        var write: usize = 0;
        for (horiz_idx.items, 0..) |gi, idx| {
            if (!absorbed[idx]) {
                horiz_idx.items[write] = gi;
                write += 1;
            }
        }
        horiz_idx.items.len = write;
    }

    fn assembleHorizontalRuns(self: *AnalyzerCtx, indices: []u32) std.mem.Allocator.Error!void {
        const items = self.items;
        compactSort(u32, indices, items, cmpGlyphYDescXAsc);

        var i: usize = 0;
        while (i < indices.len) {
            const band_start = i;
            var band_y = items[indices[i]].origin_y;
            var band_max_fs = items[indices[i]].font_size;
            i += 1;
            while (i < indices.len) {
                const g = items[indices[i]];
                const mfs = @max(band_max_fs, g.font_size);
                if (@abs(g.origin_y - band_y) > 0.45 * mfs) break;
                band_max_fs = mfs;
                band_y = (band_y * @as(f32, @floatFromInt(i - band_start)) + g.origin_y) /
                    @as(f32, @floatFromInt(i - band_start + 1));
                i += 1;
            }

            const band = indices[band_start..i];

            // Partition band by source_stream when multiple distinct streams (e.g. page stream
            // vs /Link /AP annotation stream) share the same Y baseline so overlapping layers
            // emit as separate sequential runs instead of character-interleaved gibberish.
            var distinct_streams: [8]core.ObjRef = undefined;
            var stream_count: usize = 0;
            var overflow_streams = false;
            for (band) |gi| {
                const st = items[gi].source_stream;
                var found = false;
                for (distinct_streams[0..stream_count]) |ds| {
                    if (ds.num == st.num and ds.gen == st.gen) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    if (stream_count < distinct_streams.len) {
                        distinct_streams[stream_count] = st;
                        stream_count += 1;
                    } else {
                        overflow_streams = true;
                        break;
                    }
                }
            }

            if (stream_count <= 1 or overflow_streams) {
                try self.assembleHorizontalBandSlice(band);
            } else {
                var layer_buf: std.ArrayListUnmanaged(u32) = .empty;
                defer layer_buf.deinit(self.gpa);
                for (distinct_streams[0..stream_count]) |ds| {
                    layer_buf.clearRetainingCapacity();
                    for (band) |gi| {
                        const st = items[gi].source_stream;
                        if (st.num == ds.num and st.gen == ds.gen) {
                            try layer_buf.append(self.gpa, gi);
                        }
                    }
                    if (layer_buf.items.len > 0) {
                        try self.assembleHorizontalBandSlice(layer_buf.items);
                    }
                }
            }
        }
    }

    fn isNegXBand(self: *const AnalyzerCtx, band: []const u32) bool {
        if (band.len < 2) return false;
        var neg_count: usize = 0;
        var pos_count: usize = 0;
        for (band) |gi| {
            const g = self.items[gi];
            const dx = g.end_x - g.origin_x;
            if (dx < -0.01 * @max(g.font_size, 1.0)) {
                neg_count += 1;
            } else if (dx > 0.01 * @max(g.font_size, 1.0)) {
                pos_count += 1;
            }
        }
        return neg_count > 0 and neg_count > pos_count;
    }

    fn assembleHorizontalBandSlice(self: *AnalyzerCtx, band: []u32) std.mem.Allocator.Error!void {
        const items = self.items;
        const neg_x = self.isNegXBand(band);
        if (neg_x) {
            compactSort(u32, band, items, cmpGlyphXDescYDesc);
        } else {
            compactSort(u32, band, items, cmpGlyphXAscYDesc);
        }

        // Split baseline band into atomic TextRuns across column/table gaps.
        var run_start: usize = 0;
        while (run_start < band.len) {
            var run_end: usize = run_start + 1;
            while (run_end < band.len) {
                const prev = items[band[run_end - 1]];
                const cur = items[band[run_end]];
                const mfs = @max(prev.font_size, cur.font_size);
                const ref_sw = @max(prev.space_width, cur.space_width);
                const split_thresh = @max(1.10 * mfs, 2.5 * ref_sw);
                const gap = if (neg_x) (prev.end_x - cur.origin_x) else (cur.origin_x - prev.end_x);
                if (gap > split_thresh) break;
                run_end += 1;
            }
            try self.emitTextRun(band[run_start..run_end], 0, false);
            run_start = run_end;
        }
    }

    fn assembleVerticalRuns(self: *AnalyzerCtx, indices: []u32) std.mem.Allocator.Error!void {
        const items = self.items;
        // Sort top-to-bottom (`origin_y` descending), then right-to-left (`origin_x` descending),
        // and chain each column tracking the running `cur.origin_x` so slanted vertical columns stay unified.
        compactSort(u32, indices, items, cmpGlyphYDescXDesc);

        const used = try self.gpa.alloc(bool, indices.len);
        defer self.gpa.free(used);
        @memset(used, false);

        var col_buf: std.ArrayListUnmanaged(u32) = .empty;
        defer col_buf.deinit(self.gpa);

        for (0..indices.len) |seed| {
            if (used[seed]) continue;
            used[seed] = true;
            col_buf.clearRetainingCapacity();
            try col_buf.append(self.gpa, indices[seed]);

            var cur = items[indices[seed]];
            var scan_from = seed + 1;
            while (scan_from < indices.len) {
                var best_j: ?usize = null;
                var best_dx: f32 = std.math.inf(f32);
                var best_y: f32 = -std.math.inf(f32);

                var j = scan_from;
                while (j < indices.len) : (j += 1) {
                    if (used[j]) continue;
                    const cand = items[indices[j]];
                    if (cand.source_stream.num != cur.source_stream.num or cand.source_stream.gen != cur.source_stream.gen) continue;
                    const mfs = @max(cur.font_size, cand.font_size);
                    const v_gap = cur.end_y - cand.origin_y;
                    if (v_gap > 1.60 * mfs) break;
                    if (v_gap < -0.45 * mfs) continue;
                    const dx = @abs(cand.origin_x - cur.origin_x);
                    if (dx > 0.55 * mfs) continue;

                    if (best_j == null) {
                        best_j = j;
                        best_dx = dx;
                        best_y = cand.origin_y;
                    } else if (best_y - cand.origin_y <= 0.35 * mfs) {
                        if (dx < best_dx) {
                            best_j = j;
                            best_dx = dx;
                        }
                    } else {
                        break;
                    }
                }

                if (best_j) |bj| {
                    used[bj] = true;
                    try col_buf.append(self.gpa, indices[bj]);
                    cur = items[indices[bj]];
                    scan_from = bj + 1;
                } else {
                    break;
                }
            }

            try self.emitTextRun(col_buf.items, 1, false);
        }
    }

    /// Graft 1: Assemble 90-degree rotated glyphs (e.g. vertical arXiv margin stamps) along
    /// their advance axis and flag narrow outer-margin stamps so they never pollute tables.
    fn assembleRotatedRuns(self: *AnalyzerCtx, indices: []u32) std.mem.Allocator.Error!void {
        const items = self.items;
        var distinct_streams: [8]core.ObjRef = undefined;
        var stream_count: usize = 0;
        var overflow = false;
        for (indices) |gi| {
            const st = items[gi].source_stream;
            var found = false;
            for (distinct_streams[0..stream_count]) |ds| {
                if (ds.num == st.num and ds.gen == st.gen) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (stream_count < distinct_streams.len) {
                    distinct_streams[stream_count] = st;
                    stream_count += 1;
                } else {
                    overflow = true;
                    break;
                }
            }
        }
        if (stream_count > 1 and !overflow) {
            var layer_buf: std.ArrayListUnmanaged(u32) = .empty;
            defer layer_buf.deinit(self.gpa);
            for (distinct_streams[0..stream_count]) |ds| {
                layer_buf.clearRetainingCapacity();
                for (indices) |gi| {
                    const st = items[gi].source_stream;
                    if (st.num == ds.num and st.gen == ds.gen) try layer_buf.append(self.gpa, gi);
                }
                if (layer_buf.items.len > 0) try self.assembleRotatedStreamRuns(layer_buf.items);
            }
            return;
        }
        try self.assembleRotatedStreamRuns(indices);
    }

    fn assembleRotatedStreamRuns(self: *AnalyzerCtx, indices: []u32) std.mem.Allocator.Error!void {
        const items = self.items;
        const page_w = @max(self.crop_box[2] - self.crop_box[0], 1.0);

        // If the stream contains diagonal glyphs (e.g. 45-degree watermarks), cluster by
        // perpendicular distance to each line's advance normal first so parallel lines
        // sharing the same X range never interleave during sorting.
        var has_diagonal = false;
        for (indices) |gi| {
            const g = items[gi];
            const adx = g.end_x - g.origin_x;
            const ady = g.end_y - g.origin_y;
            const alen = @sqrt(adx * adx + ady * ady);
            if (alen > 0.1 and @abs(adx) > 0.15 * alen and @abs(ady) > 0.15 * alen) {
                has_diagonal = true;
                break;
            }
        }
        if (has_diagonal) {
            const used = try self.gpa.alloc(bool, indices.len);
            defer self.gpa.free(used);
            @memset(used, false);
            var line_buf: std.ArrayListUnmanaged(u32) = .empty;
            defer line_buf.deinit(self.gpa);

            for (indices, 0..) |seed_gi, si| {
                if (used[si]) continue;
                used[si] = true;
                line_buf.clearRetainingCapacity();
                try line_buf.append(self.gpa, seed_gi);
                const g0 = items[seed_gi];
                const adx = g0.end_x - g0.origin_x;
                const ady = g0.end_y - g0.origin_y;
                const alen = @max(@sqrt(adx * adx + ady * ady), 1e-4);
                const ux = adx / alen;
                const uy = ady / alen;
                const nx = -uy;
                const ny = ux;
                for (indices, 0..) |cand_gi, ci| {
                    if (used[ci]) continue;
                    const gc = items[cand_gi];
                    const mfs = @max(g0.font_size, gc.font_size);
                    const perp = @abs((gc.origin_x - g0.origin_x) * nx + (gc.origin_y - g0.origin_y) * ny);
                    if (perp <= 0.65 * mfs) {
                        used[ci] = true;
                        try line_buf.append(self.gpa, cand_gi);
                    }
                }
                const ProjCtx = struct {
                    its: []const GlyphItem,
                    ox: f32,
                    oy: f32,
                    ux: f32,
                    uy: f32,
                };
                const cmpProj = struct {
                    fn less(ctx: ProjCtx, a: u32, b: u32) bool {
                        const ga = ctx.its[a];
                        const gb = ctx.its[b];
                        const pa = (ga.origin_x - ctx.ox) * ctx.ux + (ga.origin_y - ctx.oy) * ctx.uy;
                        const pb = (gb.origin_x - ctx.ox) * ctx.ux + (gb.origin_y - ctx.oy) * ctx.uy;
                        if (pa != pb) return pa < pb;
                        return ga.glyph_idx < gb.glyph_idx;
                    }
                }.less;
                compactSort(u32, line_buf.items, ProjCtx{ .its = items, .ox = g0.origin_x, .oy = g0.origin_y, .ux = ux, .uy = uy }, cmpProj);
                try self.emitTextRun(line_buf.items, 0, true);
            }
            return;
        }

        compactSort(u32, indices, items, cmpGlyphXAscYDesc);

        var i: usize = 0;
        while (i < indices.len) {
            const band_start = i;
            var band_x = items[indices[i]].origin_x;
            var band_max_fs = items[indices[i]].font_size;
            i += 1;
            while (i < indices.len) {
                const g = items[indices[i]];
                const mfs = @max(band_max_fs, g.font_size);
                if (@abs(g.origin_x - band_x) > 0.65 * mfs) break;
                band_max_fs = mfs;
                band_x = (band_x * @as(f32, @floatFromInt(i - band_start)) + g.origin_x) /
                    @as(f32, @floatFromInt(i - band_start + 1));
                i += 1;
            }

            const band = indices[band_start..i];
            var ccw_count: usize = 0;
            for (band) |gi| {
                if (items[gi].end_y >= items[gi].origin_y) ccw_count += 1;
            }
            const is_ccw = ccw_count * 2 >= band.len;
            if (is_ccw) {
                compactSort(u32, band, items, cmpGlyphYAscXAsc);
            } else {
                compactSort(u32, band, items, cmpGlyphYDescXAsc);
            }

            var run_start: usize = 0;
            while (run_start < band.len) {
                var run_end: usize = run_start + 1;
                while (run_end < band.len) {
                    const prev = items[band[run_end - 1]];
                    const cur = items[band[run_end]];
                    const mfs = @max(prev.font_size, cur.font_size);
                    const gap = if (is_ccw) cur.origin_y - prev.end_y else prev.end_y - cur.origin_y;
                    if (gap > 2.5 * mfs) break;
                    run_end += 1;
                }

                const slice = band[run_start..run_end];
                var buf: std.ArrayListUnmanaged(u8) = .empty;
                errdefer buf.deinit(self.gpa);
                var prev_g: ?GlyphItem = null;
                for (slice) |gi| {
                    const g = items[gi];
                    if (prev_g) |p| {
                        const gap = if (is_ccw) g.origin_y - p.end_y else p.end_y - g.origin_y;
                        const ref_sw = @max(g.space_width, p.space_width);
                        if (gap > @max(0.20 * g.font_size, 0.35 * ref_sw)) {
                            if (buf.items.len > 0 and buf.items[buf.items.len - 1] != ' ') {
                                try buf.append(self.gpa, ' ');
                            }
                        }
                    }
                    try buf.appendSlice(self.gpa, self.utf8_bytes[g.utf8_offset .. g.utf8_offset + g.utf8_len]);
                    prev_g = g;
                }

                const trimmed = std.mem.trim(u8, buf.items, " \t\r\n");
                if (trimmed.len > 0) {
                    const owned: []u8 = if (trimmed.len == buf.items.len)
                        try buf.toOwnedSlice(self.gpa)
                    else blk: {
                        const d = try self.gpa.dupe(u8, trimmed);
                        buf.deinit(self.gpa);
                        break :blk d;
                    };
                    errdefer self.gpa.free(owned);

                    const first = items[slice[0]];
                    var bbox: [4]f32 = .{ first.x0, first.y0, first.x1, first.y1 };
                    var fs_sum: f32 = 0.0;
                    var min_idx: u32 = first.glyph_idx;
                    for (slice) |gi| {
                        const g = items[gi];
                        bbox = unionBbox(bbox, .{ g.x0, g.y0, g.x1, g.y1 });
                        fs_sum += g.font_size;
                        if (g.glyph_idx < min_idx) min_idx = g.glyph_idx;
                    }
                    const run_w = bbox[2] - bbox[0];
                    const is_margin = (run_w <= 0.14 * page_w) and
                        (bbox[2] <= self.crop_box[0] + 0.14 * page_w or bbox[0] >= self.crop_box[2] - 0.14 * page_w);

                    try self.runs.append(self.gpa, .{
                        .bbox = bbox,
                        .baseline = 0.5 * (bbox[1] + bbox[3]),
                        .font_size = fs_sum / @as(f32, @floatFromInt(slice.len)),
                        .glyph_count = @intCast(slice.len),
                        .writing_mode = 0,
                        .is_rotated_margin = is_margin,
                        .min_glyph_idx = min_idx,
                        .source_stream = first.source_stream,
                        .text = owned,
                    });
                } else {
                    buf.deinit(self.gpa);
                }

                run_start = run_end;
            }
        }
    }

    fn emitTextRun(
        self: *AnalyzerCtx,
        glyph_indices: []const u32,
        writing_mode: u8,
        is_rotated_margin: bool,
    ) std.mem.Allocator.Error!void {
        if (glyph_indices.len == 0) return;

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        try self.appendGlyphSliceText(&buf, glyph_indices, writing_mode);

        const trimmed = std.mem.trim(u8, buf.items, " \t\r\n");
        if (trimmed.len == 0) {
            buf.deinit(self.gpa);
            return;
        }
        const text: []u8 = if (trimmed.len == buf.items.len)
            try buf.toOwnedSlice(self.gpa)
        else blk: {
            const duped = try self.gpa.dupe(u8, trimmed);
            buf.deinit(self.gpa);
            break :blk duped;
        };
        errdefer self.gpa.free(text);

        const first = self.items[glyph_indices[0]];
        var bbox: [4]f32 = .{ first.x0, first.y0, first.x1, first.y1 };
        var fs_sum: f32 = 0.0;
        var base_sum: f32 = 0.0;
        var min_idx: u32 = first.glyph_idx;

        for (glyph_indices) |gi| {
            const g = self.items[gi];
            bbox = unionBbox(bbox, .{ g.x0, g.y0, g.x1, g.y1 });
            fs_sum += g.font_size;
            base_sum += if (writing_mode == 1) g.origin_x else g.origin_y;
            if (g.glyph_idx < min_idx) min_idx = g.glyph_idx;
        }

        const n_f: f32 = @floatFromInt(glyph_indices.len);
        try self.runs.append(self.gpa, .{
            .bbox = bbox,
            .baseline = base_sum / n_f,
            .font_size = fs_sum / n_f,
            .glyph_count = @intCast(glyph_indices.len),
            .writing_mode = writing_mode,
            .is_rotated_margin = is_rotated_margin,
            .min_glyph_idx = min_idx,
            .source_stream = first.source_stream,
            .text = text,
        });
    }

    fn isStrongRtlCodepoint(cp: u21) bool {
        return (cp >= 0x0590 and cp <= 0x05FF) or // Hebrew
            (cp >= 0x0600 and cp <= 0x06FF) or // Arabic
            (cp >= 0x0750 and cp <= 0x077F) or // Arabic Supplement
            (cp >= 0x08A0 and cp <= 0x08FF) or // Arabic Extended-A
            (cp >= 0xFB50 and cp <= 0xFDFF) or // Arabic Presentation Forms-A
            (cp >= 0xFE70 and cp <= 0xFEFF); // Arabic Presentation Forms-B
    }

    fn sliceIsStrongRtl(slice: []const u8) bool {
        var view = std.unicode.Utf8View.initUnchecked(slice);
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (isStrongRtlCodepoint(cp)) return true;
        }
        return false;
    }

    fn appendGlyphSliceText(
        self: *const AnalyzerCtx,
        out: *std.ArrayListUnmanaged(u8),
        glyph_indices: []const u32,
        writing_mode: u8,
    ) std.mem.Allocator.Error!void {
        const neg_x = (writing_mode == 0) and self.isNegXBand(glyph_indices);

        // Visual-order BiDi reordering using tape_mod.reorderVisualBidiUtf8.
        if (writing_mode == 0 and !neg_x and glyph_indices.len >= 2) {
            var has_rtl = false;
            for (glyph_indices) |gi| {
                if (sliceIsStrongRtl(self.glyphSlice(self.items[gi]))) {
                    has_rtl = true;
                    break;
                }
            }
            if (has_rtl) {
                const start_len = out.items.len;
                var prev: ?GlyphItem = null;
                var prev_slice: []const u8 = &.{};
                for (glyph_indices) |gi| {
                    const g = self.items[gi];
                    const slice = self.glyphSlice(g);
                    if (prev) |p| {
                        const mfs = @max(p.font_size, g.font_size);
                        const gap = g.origin_x - p.end_x;
                        const ref_sw = @max(g.space_width, p.space_width);
                        const both_cjk = isCjkSliceEnd(prev_slice) and isCjkSliceStart(slice);
                        const thresh: f32 = if (both_cjk) 0.45 * g.font_size else @max(0.20 * g.font_size, 0.35 * ref_sw);
                        const explicit_ws = g.ws_before and g.glyph_idx > p.glyph_idx and gap > 0.02 * mfs;
                        if (explicit_ws or gap > thresh or gap < -0.5 * mfs) {
                            if (out.items.len > start_len and out.items[out.items.len - 1] != ' ') {
                                try out.append(self.gpa, ' ');
                            }
                        }
                    }
                    try out.appendSlice(self.gpa, slice);
                    prev = g;
                    prev_slice = slice;
                }
                try tape_mod.reorderVisualBidiUtf8(self.gpa, out, start_len);
                return;
            }
        }

        var prev: ?GlyphItem = null;
        var prev_slice: []const u8 = &.{};

        for (glyph_indices) |gi| {
            const g = self.items[gi];
            const slice = self.glyphSlice(g);
            if (prev) |p| {
                const mfs = @max(p.font_size, g.font_size);
                if (writing_mode == 0) {
                    const gap = if (neg_x) (p.end_x - g.origin_x) else (g.origin_x - p.end_x);
                    const ref_sw = @max(g.space_width, p.space_width);
                    const both_cjk = isCjkSliceEnd(prev_slice) and isCjkSliceStart(slice);
                    const thresh: f32 = if (both_cjk) 0.45 * g.font_size else @max(0.20 * g.font_size, 0.35 * ref_sw);
                    const explicit_ws = g.ws_before and g.glyph_idx > p.glyph_idx and gap > 0.02 * mfs;
                    if (explicit_ws or gap > thresh or gap < -0.5 * mfs) {
                        if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                            try out.append(self.gpa, ' ');
                        }
                    }
                } else {
                    const v_gap = p.end_y - g.origin_y;
                    if (v_gap > 0.35 * g.font_size or v_gap < -0.5 * mfs) {
                        if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
                            try out.append(self.gpa, ' ');
                        }
                    }
                }
            }
            try out.appendSlice(self.gpa, slice);
            prev = g;
            prev_slice = slice;
        }
    }

    // -------------------------------------------------------------------------
    // Stage 3: Top-Down Recursive XY-Cut++ & Borderless Table Detection
    // -------------------------------------------------------------------------

    fn xyCutRegion(
        self: *AnalyzerCtx,
        elem_indices: []const u32,
        depth: u8,
    ) std.mem.Allocator.Error!void {
        if (elem_indices.len == 0) return;
        if (elem_indices.len == 1 or depth >= max_xycut_depth) {
            try self.emitLeaf(elem_indices);
            return;
        }

        // Compute region bounds and dominant writing mode.
        var reg_bbox = self.elements.items[elem_indices[0]].bbox;
        var vert_weight: u64 = 0;
        var horiz_weight: u64 = 0;
        var fs_sum: f32 = 0.0;
        var has_table = false;

        for (elem_indices) |ei| {
            const el = self.elements.items[ei];
            reg_bbox = unionBbox(reg_bbox, el.bbox);
            fs_sum += el.font_size;
            if (el.kind == .table) {
                has_table = true;
                horiz_weight += 1;
            } else {
                const run = self.runs.items[el.index];
                if (run.writing_mode == 1) {
                    vert_weight += run.glyph_count;
                } else {
                    horiz_weight += run.glyph_count;
                }
            }
        }
        const region_fs = fs_sum / @as(f32, @floatFromInt(elem_indices.len));
        const region_w = reg_bbox[2] - reg_bbox[0];
        const is_vertical = vert_weight > horiz_weight;

        // Step A (XY-Cut++ spanning peel): peel full-width spanning headers/footers/tables
        // that straddle a multi-column gutter among narrow elements.
        if (!is_vertical and region_w > 40.0) {
            if (try self.trySpanningPeel(elem_indices, reg_bbox, region_fs, depth)) {
                return;
            }
        }

        // Step B: Detect borderless tables in horizontal regions BEFORE vertical column cutting.
        if (!is_vertical) {
            if (try self.tryExtractBorderlessTables(elem_indices, region_fs, depth)) {
                return;
            }
        }

        // Step C: Evaluate best horizontal and vertical XY projection cuts.
        const best_h = try self.findBestHorizontalCut(elem_indices);
        const best_v = try self.findBestVerticalCut(elem_indices);

        if (is_vertical) {
            const h_thresh = @max(2.0 * region_fs, 16.0);
            const v_thresh = @max(2.2 * region_fs, 18.0);
            if (best_h) |hc| {
                if (hc.gap >= h_thresh) {
                    try self.splitAndRecurseHorizontal(elem_indices, hc.coord, depth);
                    return;
                }
            }
            if (best_v) |vc| {
                if (vc.gap >= v_thresh) {
                    // Right-to-left column block order for Japanese vertical writing!
                    try self.splitAndRecurseVertical(elem_indices, vc.coord, true, depth);
                    return;
                }
            }
            try self.emitLeaf(elem_indices);
            return;
        }

        // Horizontal writing mode cut selection.
        const col_gutter_thresh = @max(1.30 * region_fs, 10.0);
        const section_h_thresh = @max(2.50 * region_fs, 20.0);
        const normal_h_thresh = @max(1.80 * region_fs, 14.0);

        if (best_v) |vc| {
            if (vc.gap >= col_gutter_thresh and vc.y_overlap) {
                var left_count: usize = 0;
                var right_count: usize = 0;
                for (elem_indices) |ei| {
                    const eb = self.elements.items[ei].bbox;
                    if (0.5 * (eb[0] + eb[2]) < vc.coord) left_count += 1 else right_count += 1;
                }
                // Avoid column-first transposition of 1-2 line wide-TJ rows
                // (e.g. "[(A) -1000 (B) -5000 (C)] TJ" / "[(Hello) -20000 (World)] TJ").
                const is_sparse_row = (left_count <= 2 and right_count <= 2);
                if (best_h) |hc| {
                    if ((hc.gap >= section_h_thresh and hc.gap > vc.gap * 1.4) or
                        (is_sparse_row and hc.gap > 0.0))
                    {
                        try self.splitAndRecurseHorizontal(elem_indices, hc.coord, depth);
                        return;
                    }
                }
                if (!is_sparse_row) {
                    try self.splitAndRecurseVertical(elem_indices, vc.coord, false, depth);
                    return;
                }
            }
        }

        if (best_h) |hc| {
            if (hc.gap >= normal_h_thresh or (has_table and hc.gap >= 0.0)) {
                try self.splitAndRecurseHorizontal(elem_indices, hc.coord, depth);
                return;
            }
        }

        try self.emitLeaf(elem_indices);
    }

    const CutCandidate = struct {
        coord: f32,
        gap: f32,
        y_overlap: bool = false,
    };

    /// XY-Cut++ spanning peel: if narrow elements form clean multi-column gutters while
    /// wide spanning elements straddle that gutter, peel horizontally around spanning elements.
    fn trySpanningPeel(
        self: *AnalyzerCtx,
        elem_indices: []const u32,
        reg_bbox: [4]f32,
        region_fs: f32,
        depth: u8,
    ) std.mem.Allocator.Error!bool {
        const region_w = reg_bbox[2] - reg_bbox[0];
        var narrow: std.ArrayListUnmanaged(u32) = .empty;
        defer narrow.deinit(self.gpa);

        for (elem_indices) |ei| {
            const el = self.elements.items[ei];
            if (el.bbox[2] - el.bbox[0] < 0.62 * region_w) {
                try narrow.append(self.gpa, ei);
            }
        }
        if (narrow.items.len < 2 or narrow.items.len == elem_indices.len) return false;

        const narrow_v = try self.findBestVerticalCut(narrow.items) orelse return false;
        const col_thresh = @max(1.30 * region_fs, 10.0);
        if (narrow_v.gap < col_thresh or !narrow_v.y_overlap) return false;

        const gutter_x = narrow_v.coord;
        // Verify at least one element in elem_indices actually straddles gutter_x.
        var has_straddler = false;
        for (elem_indices) |ei| {
            const b = self.elements.items[ei].bbox;
            if (b[0] < gutter_x and b[2] > gutter_x) {
                has_straddler = true;
                break;
            }
        }
        if (!has_straddler) return false;

        // Sort elements by descending y1 (top -> bottom) to find a clean horizontal peel cut
        // that separates straddlers from non-straddlers without slicing any element.
        const sorted = try self.gpa.dupe(u32, elem_indices);
        defer self.gpa.free(sorted);
        compactSort(u32, sorted, self.elements.items, cmpElemY1Desc);

        // Precompute suffix straddler counts and suffix max y1 for O(N) peel cut search.
        const n = sorted.len;
        var suffix_max_y1 = try self.gpa.alloc(f32, n);
        defer self.gpa.free(suffix_max_y1);
        var suffix_straddlers = try self.gpa.alloc(u32, n);
        defer self.gpa.free(suffix_straddlers);

        var cur_max_y1: f32 = -std.math.inf(f32);
        var cur_strad: u32 = 0;
        var idx = n;
        while (idx > 0) {
            idx -= 1;
            const b = self.elements.items[sorted[idx]].bbox;
            if (b[3] > cur_max_y1) cur_max_y1 = b[3];
            if (b[0] < gutter_x and b[2] > gutter_x) cur_strad += 1;
            suffix_max_y1[idx] = cur_max_y1;
            suffix_straddlers[idx] = cur_strad;
        }

        var prefix_min_y0: f32 = std.math.inf(f32);
        var prefix_strad: u32 = 0;
        var best_cut_y: ?f32 = null;
        var best_score: f32 = -std.math.inf(f32);

        for (0..n - 1) |k| {
            const b = self.elements.items[sorted[k]].bbox;
            if (b[1] < prefix_min_y0) prefix_min_y0 = b[1];
            if (b[0] < gutter_x and b[2] > gutter_x) prefix_strad += 1;

            const below_max_y1 = suffix_max_y1[k + 1];
            const gap_y = prefix_min_y0 - below_max_y1;
            if (gap_y < -0.5) continue; // Elements overlap vertically; cannot cut here.

            const below_strad = suffix_straddlers[k + 1];
            const prefix_len: u32 = @intCast(k + 1);
            const below_len: u32 = @intCast(n - (k + 1));

            // Valid spanning peels:
            // 1. One side has zero straddlers (immediately exposes multi-column region), OR
            // 2. Top side is purely straddlers (peels spanning header even when footer also straddles), OR
            // 3. Bottom side is purely straddlers (peels spanning footer).
            const pure_columns_exposed = (prefix_strad == 0 and below_strad > 0) or (prefix_strad > 0 and below_strad == 0);
            const pure_header_peel = (prefix_strad == prefix_len and below_strad < below_len);
            const pure_footer_peel = (below_strad == below_len and prefix_strad < prefix_len);
            if (!pure_columns_exposed and !pure_header_peel and !pure_footer_peel) continue;

            const bonus: f32 = if (pure_columns_exposed)
                (if (prefix_strad > 0) @as(f32, 120.0) else @as(f32, 80.0))
            else if (pure_header_peel)
                @as(f32, 60.0)
            else
                @as(f32, 40.0);
            const score = gap_y + bonus;
            if (score > best_score) {
                best_score = score;
                best_cut_y = 0.5 * (prefix_min_y0 + below_max_y1);
            }
        }

        if (best_cut_y) |cut_y| {
            try self.splitAndRecurseHorizontal(elem_indices, cut_y, depth);
            return true;
        }
        return false;
    }

    fn findBestHorizontalCut(
        self: *const AnalyzerCtx,
        elem_indices: []const u32,
    ) std.mem.Allocator.Error!?CutCandidate {
        if (elem_indices.len < 2) return null;

        const sorted = try self.gpa.dupe(u32, elem_indices);
        defer self.gpa.free(sorted);
        compactSort(u32, sorted, self.elements.items, cmpElemY1Desc);

        var running_min_y0 = self.elements.items[sorted[0]].bbox[1];
        var best: ?CutCandidate = null;

        for (1..sorted.len) |i| {
            const b = self.elements.items[sorted[i]].bbox;
            const gap = running_min_y0 - b[3];
            if (gap >= 0.0) {
                if (best == null or gap > best.?.gap) {
                    best = .{
                        .coord = 0.5 * (running_min_y0 + b[3]),
                        .gap = gap,
                    };
                }
            }
            if (b[1] < running_min_y0) running_min_y0 = b[1];
        }
        return best;
    }

    fn findBestVerticalCut(
        self: *const AnalyzerCtx,
        elem_indices: []const u32,
    ) std.mem.Allocator.Error!?CutCandidate {
        if (elem_indices.len < 2) return null;

        const sorted = try self.gpa.dupe(u32, elem_indices);
        defer self.gpa.free(sorted);
        compactSort(u32, sorted, self.elements.items, cmpElemX0Asc);

        const n = sorted.len;
        const suffix_y0 = try self.gpa.alloc(f32, n);
        defer self.gpa.free(suffix_y0);
        const suffix_y1 = try self.gpa.alloc(f32, n);
        defer self.gpa.free(suffix_y1);

        var sy0: f32 = std.math.inf(f32);
        var sy1: f32 = -std.math.inf(f32);
        var k = n;
        while (k > 0) {
            k -= 1;
            const b = self.elements.items[sorted[k]].bbox;
            if (b[1] < sy0) sy0 = b[1];
            if (b[3] > sy1) sy1 = b[3];
            suffix_y0[k] = sy0;
            suffix_y1[k] = sy1;
        }

        var running_max_x1 = self.elements.items[sorted[0]].bbox[2];
        var prefix_y0 = self.elements.items[sorted[0]].bbox[1];
        var prefix_y1 = self.elements.items[sorted[0]].bbox[3];
        var best: ?CutCandidate = null;

        for (1..n) |i| {
            const b = self.elements.items[sorted[i]].bbox;
            const gap = b[0] - running_max_x1;
            if (gap > 0.0) {
                const overlap = @min(prefix_y1, suffix_y1[i]) > @max(prefix_y0, suffix_y0[i]);
                if (best == null or
                    (overlap and !best.?.y_overlap) or
                    (overlap == best.?.y_overlap and gap > best.?.gap))
                {
                    best = .{
                        .coord = 0.5 * (running_max_x1 + b[0]),
                        .gap = gap,
                        .y_overlap = overlap,
                    };
                }
            }
            if (b[2] > running_max_x1) running_max_x1 = b[2];
            if (b[1] < prefix_y0) prefix_y0 = b[1];
            if (b[3] > prefix_y1) prefix_y1 = b[3];
        }
        return best;
    }

    fn splitAndRecurseHorizontal(
        self: *AnalyzerCtx,
        elem_indices: []const u32,
        cut_y: f32,
        depth: u8,
    ) std.mem.Allocator.Error!void {
        var top: std.ArrayListUnmanaged(u32) = .empty;
        defer top.deinit(self.gpa);
        var bot: std.ArrayListUnmanaged(u32) = .empty;
        defer bot.deinit(self.gpa);

        for (elem_indices) |ei| {
            const b = self.elements.items[ei].bbox;
            const cy = 0.5 * (b[1] + b[3]);
            if (cy >= cut_y) {
                try top.append(self.gpa, ei);
            } else {
                try bot.append(self.gpa, ei);
            }
        }

        if (top.items.len == 0 or bot.items.len == 0) {
            try self.emitLeaf(elem_indices);
            return;
        }
        try self.xyCutRegion(top.items, depth + 1);
        try self.xyCutRegion(bot.items, depth + 1);
    }

    fn splitAndRecurseVertical(
        self: *AnalyzerCtx,
        elem_indices: []const u32,
        cut_x: f32,
        rtl: bool,
        depth: u8,
    ) std.mem.Allocator.Error!void {
        var left: std.ArrayListUnmanaged(u32) = .empty;
        defer left.deinit(self.gpa);
        var right: std.ArrayListUnmanaged(u32) = .empty;
        defer right.deinit(self.gpa);

        for (elem_indices) |ei| {
            const b = self.elements.items[ei].bbox;
            const cx = 0.5 * (b[0] + b[2]);
            if (cx <= cut_x) {
                try left.append(self.gpa, ei);
            } else {
                try right.append(self.gpa, ei);
            }
        }

        if (left.items.len == 0 or right.items.len == 0) {
            try self.emitLeaf(elem_indices);
            return;
        }
        if (rtl) {
            try self.xyCutRegion(right.items, depth + 1);
            try self.xyCutRegion(left.items, depth + 1);
        } else {
            try self.xyCutRegion(left.items, depth + 1);
            try self.xyCutRegion(right.items, depth + 1);
        }
    }

    // -------------------------------------------------------------------------
    // Stage 3B: Borderless table detection (stream-mode column interval projection)
    // -------------------------------------------------------------------------

    const RowBand = struct {
        y_center: f32,
        y0: f32,
        y1: f32,
        max_fs: f32,
        elem_start: usize,
        elem_end: usize,
    };

    fn tryExtractBorderlessTables(
        self: *AnalyzerCtx,
        elem_indices: []const u32,
        region_fs: f32,
        depth: u8,
    ) std.mem.Allocator.Error!bool {
        // Collect horizontal text_run elements in this region.
        var h_runs: std.ArrayListUnmanaged(u32) = .empty;
        defer h_runs.deinit(self.gpa);
        var existing_tables: std.ArrayListUnmanaged(u32) = .empty;
        defer existing_tables.deinit(self.gpa);

        for (elem_indices) |ei| {
            const el = self.elements.items[ei];
            if (el.is_rotated_margin) continue;
            if (el.kind == .table) {
                try existing_tables.append(self.gpa, ei);
            } else if (el.writing_mode == 0) {
                try h_runs.append(self.gpa, ei);
            }
        }

        if (h_runs.items.len < 6) return false; // Need >= 3 rows * >= 2 cols.

        // Sort horizontal runs top-to-bottom by baseline, then left-to-right.
        compactSort(u32, h_runs.items, RunSortCtx{ .els = self.elements.items, .runs = self.runs.items }, cmpRunBaselineDesc);

        // Group into baseline rows.
        var rows: std.ArrayListUnmanaged(RowBand) = .empty;
        defer rows.deinit(self.gpa);

        var i: usize = 0;
        while (i < h_runs.items.len) {
            const start = i;
            const r0 = self.runs.items[self.elements.items[h_runs.items[i]].index];
            var base_y = r0.baseline;
            var y0 = r0.bbox[1];
            var y1 = r0.bbox[3];
            var mfs = r0.font_size;
            i += 1;
            while (i < h_runs.items.len) {
                const rc = self.runs.items[self.elements.items[h_runs.items[i]].index];
                const next_mfs = @max(mfs, rc.font_size);
                if (@abs(rc.baseline - base_y) > 0.45 * next_mfs) break;
                mfs = next_mfs;
                y0 = @min(y0, rc.bbox[1]);
                y1 = @max(y1, rc.bbox[3]);
                base_y = (base_y * @as(f32, @floatFromInt(i - start)) + rc.baseline) /
                    @as(f32, @floatFromInt(i - start + 1));
                i += 1;
            }
            // Sort runs within row left-to-right.
            compactSort(u32, h_runs.items[start..i], self.elements.items, cmpElemX0Asc);

            try rows.append(self.gpa, .{
                .y_center = base_y,
                .y0 = y0,
                .y1 = y1,
                .max_fs = mfs,
                .elem_start = start,
                .elem_end = i,
            });
        }

        if (rows.items.len < 3) return false;

        // Graft 3: ColTrack narrow-gap font-scaled clustering so tight multi-column numeric tables
        // (e.g. MultiColumn.pdf 6-column tables) separate cleanly instead of merging adjacent columns.
        const min_gutter = std.math.clamp(0.25 * region_fs, 2.0, 4.0);
        var consumed_elem = try self.gpa.alloc(bool, elem_indices.len);
        defer self.gpa.free(consumed_elem);
        @memset(consumed_elem, false);

        var new_table_elems: std.ArrayListUnmanaged(u32) = .empty;
        defer new_table_elems.deinit(self.gpa);

        var col_intervals: std.ArrayListUnmanaged(Interval) = .empty;
        defer col_intervals.deinit(self.gpa);
        var trial_intervals: std.ArrayListUnmanaged(Interval) = .empty;
        defer trial_intervals.deinit(self.gpa);

        var r_idx: usize = 0;
        while (r_idx < rows.items.len) {
            const first_row = rows.items[r_idx];
            if (first_row.elem_end - first_row.elem_start < 2) {
                r_idx += 1;
                continue;
            }

            // Initialize projected X-column intervals from first_row.
            col_intervals.clearRetainingCapacity();
            for (h_runs.items[first_row.elem_start..first_row.elem_end]) |ei| {
                const b = self.elements.items[ei].bbox;
                try col_intervals.append(self.gpa, .{ .lo = b[0], .hi = b[2] });
            }
            mergeIntervalsInPlace(&col_intervals, min_gutter);
            if (col_intervals.items.len < 2) {
                r_idx += 1;
                continue;
            }

            var end_r = r_idx + 1;
            while (end_r < rows.items.len) {
                const prev_row = rows.items[end_r - 1];
                const cur_row = rows.items[end_r];
                const row_gap = prev_row.y0 - cur_row.y1;
                const max_row_gap = @max(3.2 * @max(prev_row.max_fs, cur_row.max_fs), 24.0);
                if (row_gap > max_row_gap) break;

                // Do not cross an existing ruled table.
                var overlaps_existing = false;
                for (existing_tables.items) |tei| {
                    const tb = self.elements.items[tei].bbox;
                    if (tb[1] < prev_row.y1 and tb[3] > cur_row.y0) {
                        overlaps_existing = true;
                        break;
                    }
                }
                if (overlaps_existing) break;

                // Test whether merging cur_row's X-intervals preserves >= 2 disjoint columns.
                trial_intervals.clearRetainingCapacity();
                try trial_intervals.appendSlice(self.gpa, col_intervals.items);
                for (h_runs.items[cur_row.elem_start..cur_row.elem_end]) |ei| {
                    const b = self.elements.items[ei].bbox;
                    try trial_intervals.append(self.gpa, .{ .lo = b[0], .hi = b[2] });
                }
                mergeIntervalsInPlace(&trial_intervals, min_gutter);
                if (trial_intervals.items.len < 2) break;

                // Also reject a single-run row if it spans wider than 1.5x any existing column
                // (likely a paragraph line below the table).
                if (cur_row.elem_end - cur_row.elem_start == 1) {
                    const only_b = self.elements.items[h_runs.items[cur_row.elem_start]].bbox;
                    var fits_one_col = false;
                    for (col_intervals.items) |ci| {
                        if (only_b[0] >= ci.lo - min_gutter * 0.5 and only_b[2] <= ci.hi + min_gutter * 0.5) {
                            fits_one_col = true;
                            break;
                        }
                    }
                    if (!fits_one_col) break;
                }

                col_intervals.clearRetainingCapacity();
                try col_intervals.appendSlice(self.gpa, trial_intervals.items);
                end_r += 1;
            }

            // Trim trailing single-run rows (e.g. a narrow footnote below a table).
            while (end_r > r_idx and (rows.items[end_r - 1].elem_end - rows.items[end_r - 1].elem_start) < 2) {
                end_r -= 1;
            }

            const band_rows = end_r - r_idx;
            const num_cols = col_intervals.items.len;
            if (band_rows >= 3 and num_cols >= 2 and
                self.isTabularBand(h_runs.items, rows.items[r_idx..end_r], col_intervals.items))
            {
                const tbl_elem = try self.buildBorderlessTable(
                    h_runs.items,
                    rows.items[r_idx..end_r],
                    col_intervals.items,
                );
                try new_table_elems.append(self.gpa, tbl_elem);

                // Mark consumed elements in elem_indices.
                for (rows.items[r_idx..end_r]) |rb| {
                    for (h_runs.items[rb.elem_start..rb.elem_end]) |used_ei| {
                        for (elem_indices, 0..) |orig_ei, pos| {
                            if (orig_ei == used_ei) {
                                consumed_elem[pos] = true;
                                break;
                            }
                        }
                    }
                }
                r_idx = end_r;
            } else {
                r_idx += 1;
            }
        }

        if (new_table_elems.items.len == 0) return false;

        // Rebuild element list with borderless tables replacing their constituent TextRuns.
        var next_elems: std.ArrayListUnmanaged(u32) = .empty;
        defer next_elems.deinit(self.gpa);
        for (elem_indices, 0..) |ei, pos| {
            if (!consumed_elem[pos]) try next_elems.append(self.gpa, ei);
        }
        try next_elems.appendSlice(self.gpa, new_table_elems.items);

        try self.xyCutRegion(next_elems.items, depth + 1);
        return true;
    }

    /// Distinguishes genuine borderless tables from 2-column or 3-column wrapped prose.
    fn isTabularBand(
        self: *const AnalyzerCtx,
        h_runs: []const u32,
        band: []const RowBand,
        cols: []const Interval,
    ) bool {
        const num_rows = band.len;
        const num_cols = cols.len;
        if (num_rows < 3 or num_cols < 2) return false;

        var multi_run_rows: usize = 0;
        var total_cells: usize = 0;
        var total_words: usize = 0;
        var total_chars: usize = 0;
        var numeric_cells: usize = 0;
        var max_cell_words: usize = 0;

        // Per-column stats for 2-column discrimination (stack-backed for up to 16 cols).
        var col_data_cells = [_]usize{0} ** 16;
        var col_numeric_cells = [_]usize{0} ** 16;
        var col_all_words = [_]usize{0} ** 16;
        var col_all_cells = [_]usize{0} ** 16;
        var col_left_min = [_]f32{std.math.inf(f32)} ** 16;
        var col_left_max = [_]f32{-std.math.inf(f32)} ** 16;
        var col_right_min = [_]f32{std.math.inf(f32)} ** 16;
        var col_right_max = [_]f32{-std.math.inf(f32)} ** 16;

        for (band, 0..) |rb, ri| {
            if (rb.elem_end - rb.elem_start >= 2) multi_run_rows += 1;
            for (h_runs[rb.elem_start..rb.elem_end]) |ei| {
                const run = self.runs.items[self.elements.items[ei].index];
                const wc = countWords(run.text);
                total_cells += 1;
                total_words += wc;
                if (wc > max_cell_words) max_cell_words = wc;
                total_chars += run.text.len;
                const is_num = isNumericOrFinancialToken(run.text);
                if (is_num) numeric_cells += 1;

                const col_idx = findIntervalIndex(cols, 0.5 * (run.bbox[0] + run.bbox[2]));
                if (col_idx < 16) {
                    col_all_cells[col_idx] += 1;
                    col_all_words[col_idx] += wc;
                    if (ri > 0) {
                        col_data_cells[col_idx] += 1;
                        if (is_num) col_numeric_cells[col_idx] += 1;
                        if (run.bbox[0] < col_left_min[col_idx]) col_left_min[col_idx] = run.bbox[0];
                        if (run.bbox[0] > col_left_max[col_idx]) col_left_max[col_idx] = run.bbox[0];
                        if (run.bbox[2] < col_right_min[col_idx]) col_right_min[col_idx] = run.bbox[2];
                        if (run.bbox[2] > col_right_max[col_idx]) col_right_max[col_idx] = run.bbox[2];
                    }
                }
            }
        }

        // At least 60% of rows must have >= 2 columns populated.
        if (multi_run_rows * 5 < num_rows * 3) return false;
        if (total_cells == 0) return false;

        const avg_words = @as(f32, @floatFromInt(total_words)) / @as(f32, @floatFromInt(total_cells));
        const avg_chars = @as(f32, @floatFromInt(total_chars)) / @as(f32, @floatFromInt(total_cells));
        const num_ratio = @as(f32, @floatFromInt(numeric_cells)) / @as(f32, @floatFromInt(total_cells));

        if (num_cols >= 3) {
            // 3+ aligned columns: accept unless it looks like 3 wide columns of wrapped prose.
            if (avg_words <= 5.5) return true;
            if (num_ratio >= 0.20 and avg_words <= 7.0) return true;
            if (avg_chars <= 35.0 and avg_words <= 6.5) return true;
            return false;
        }

        // Graft 1: Strict multi-column prose guard for 2-column candidates so 2-column prose
        // (e.g. us-007.pdf p1 where one wrapped line ends with a date like "31, 2011.") is
        // split cleanly by XY-Cut++ instead of turned into a fake 2-column GFM table.
        if (avg_words > 4.5 or avg_chars > 34.0) return false;
        if (col_all_cells[0] >= 2 and col_all_cells[1] >= 2) {
            const c0_avg = @as(f32, @floatFromInt(col_all_words[0])) / @as(f32, @floatFromInt(col_all_cells[0]));
            const c1_avg = @as(f32, @floatFromInt(col_all_words[1])) / @as(f32, @floatFromInt(col_all_cells[1]));
            if (c0_avg >= 4.5 and c1_avg >= 4.5) return false;
        }

        for (0..@min(num_cols, 16)) |c| {
            if (col_data_cells[c] >= 2 and col_numeric_cells[c] >= 2 and col_numeric_cells[c] * 2 >= col_data_cells[c]) {
                return true;
            }
        }
        // Check genuinely right-aligned value column (right edge tight, left edge varies)
        // so two left-aligned equal-width prose columns ("Left Line 1..3" / "Right Line 1..3")
        // stay prose instead of becoming a 2-column GFM table.
        if (col_data_cells[1] >= 2 and
            (col_right_max[1] - col_right_min[1]) <= 3.0 and
            (col_left_max[1] - col_left_min[1]) > 3.0 and
            avg_words <= 3.0 and avg_chars <= 22.0 and max_cell_words <= 5)
        {
            return true;
        }
        return false;
    }

    fn buildBorderlessTable(
        self: *AnalyzerCtx,
        h_runs: []const u32,
        band: []const RowBand,
        cols: []const Interval,
    ) std.mem.Allocator.Error!u32 {
        const num_rows = band.len;
        const num_cols = cols.len;

        var tbl_bbox = self.elements.items[h_runs[band[0].elem_start]].bbox;
        var tbl_stream = core.ObjRef.init(0, 0);
        var min_tie: u32 = std.math.maxInt(u32);

        const cells = try self.gpa.alloc(InternalCell, num_rows * num_cols);
        var initialized: usize = 0;
        errdefer {
            for (cells[0..initialized]) |ic| {
                if (ic.cell.text.len > 0) self.gpa.free(ic.cell.text);
            }
            self.gpa.free(cells);
        }

        for (band, 0..) |rb, r| {
            for (cols, 0..) |ci, c| {
                var cell_buf: std.ArrayListUnmanaged(u8) = .empty;
                defer cell_buf.deinit(self.gpa);
                var cell_bbox: [4]f32 = .{ ci.lo, rb.y0, ci.hi, rb.y1 };
                var has_run = false;
                var cell_stream = core.ObjRef.init(0, 0);

                for (h_runs[rb.elem_start..rb.elem_end]) |ei| {
                    const el = self.elements.items[ei];
                    const run = self.runs.items[el.index];
                    const col_idx = findIntervalIndex(cols, 0.5 * (run.bbox[0] + run.bbox[2]));
                    if (col_idx != c) continue;

                    if (cell_buf.items.len > 0) try cell_buf.append(self.gpa, ' ');
                    try cell_buf.appendSlice(self.gpa, run.text);
                    if (!has_run) {
                        cell_bbox = run.bbox;
                        cell_stream = run.source_stream;
                        has_run = true;
                    } else {
                        cell_bbox = unionBbox(cell_bbox, run.bbox);
                    }
                    tbl_bbox = unionBbox(tbl_bbox, run.bbox);
                    if (tbl_stream.num == 0 and tbl_stream.gen == 0) tbl_stream = run.source_stream;
                    if (run.min_glyph_idx < min_tie) min_tie = run.min_glyph_idx;
                }

                const owned_text: []u8 = if (cell_buf.items.len > 0)
                    try self.gpa.dupe(u8, cell_buf.items)
                else
                    &.{};

                cells[r * num_cols + c] = .{
                    .cell = .{
                        .row = @intCast(r),
                        .col = @intCast(c),
                        .row_span = 1,
                        .col_span = 1,
                        .text = owned_text,
                        .bbox = cell_bbox,
                    },
                    .source_stream = cell_stream,
                };
                initialized += 1;
            }
        }

        const tbl_idx: u32 = @intCast(self.tables.items.len);
        try self.tables.append(self.gpa, .{
            .bbox = tbl_bbox,
            .rows = @intCast(num_rows),
            .cols = @intCast(num_cols),
            .cells = cells,
            .source_stream = tbl_stream,
            .tie_key = min_tie,
        });

        const elem_idx: u32 = @intCast(self.elements.items.len);
        try self.elements.append(self.gpa, .{
            .kind = .table,
            .index = tbl_idx,
            .bbox = tbl_bbox,
            .writing_mode = 0,
            .font_size = self.median_fs,
            .tie_key = min_tie,
        });
        return elem_idx;
    }

    // -------------------------------------------------------------------------
    // Stage 4: Leaf emission -> VisualLines -> Headings / Lists / Paragraphs / Tables
    // -------------------------------------------------------------------------

    fn emitLeaf(self: *AnalyzerCtx, elem_indices: []const u32) std.mem.Allocator.Error!void {
        if (elem_indices.len == 0) return;

        // Partition tables, horizontal text runs, and vertical text runs.
        var table_els: std.ArrayListUnmanaged(u32) = .empty;
        defer table_els.deinit(self.gpa);
        var horiz_runs: std.ArrayListUnmanaged(u32) = .empty;
        defer horiz_runs.deinit(self.gpa);
        var vert_runs: std.ArrayListUnmanaged(u32) = .empty;
        defer vert_runs.deinit(self.gpa);

        for (elem_indices) |ei| {
            const el = self.elements.items[ei];
            switch (el.kind) {
                .table => try table_els.append(self.gpa, ei),
                .text_run => {
                    if (el.writing_mode == 1) {
                        try vert_runs.append(self.gpa, ei);
                    } else {
                        try horiz_runs.append(self.gpa, ei);
                    }
                },
            }
        }

        // If tables and text coexist in a leaf (e.g. depth cap), order top-to-bottom.
        if (table_els.items.len > 0 and (horiz_runs.items.len > 0 or vert_runs.items.len > 0)) {
            const sorted = try self.gpa.dupe(u32, elem_indices);
            defer self.gpa.free(sorted);
            compactSort(u32, sorted, self.elements.items, cmpElemY1Desc);
            for (sorted) |ei| {
                const single = [_]u32{ei};
                try self.emitLeaf(&single);
            }
            return;
        }

        // Emit pure tables.
        if (table_els.items.len > 0) {
            compactSort(u32, table_els.items, self.elements.items, cmpElemY1Desc);
            for (table_els.items) |ei| {
                const el = self.elements.items[ei];
                const tbl = self.tables.items[el.index];
                try self.pending_blocks.append(self.gpa, .{
                    .kind = .table,
                    .heading_level = 0,
                    .bbox = tbl.bbox,
                    .text = &.{},
                    .table_idx = el.index,
                    .source_stream = tbl.source_stream,
                });
            }
            return;
        }

        if (horiz_runs.items.len > 0) {
            try self.emitHorizontalLeaf(horiz_runs.items);
        }
        if (vert_runs.items.len > 0) {
            try self.emitVerticalLeaf(vert_runs.items);
        }
    }

    fn emitHorizontalLeaf(self: *AnalyzerCtx, run_elem_indices: []u32) std.mem.Allocator.Error!void {
        compactSort(u32, run_elem_indices, RunSortCtx{ .els = self.elements.items, .runs = self.runs.items }, cmpRunBaselineDesc);

        // Re-merge runs on the same baseline into complete VisualLines.
        var lines: std.ArrayListUnmanaged(VisualLine) = .empty;
        defer {
            for (lines.items) |ln| {
                if (ln.text.len > 0) self.gpa.free(ln.text);
            }
            lines.deinit(self.gpa);
        }

        var i: usize = 0;
        while (i < run_elem_indices.len) {
            const start = i;
            const r0 = self.runs.items[self.elements.items[run_elem_indices[i]].index];
            var base_y = r0.baseline;
            var mfs = r0.font_size;
            i += 1;
            while (i < run_elem_indices.len) {
                const rc = self.runs.items[self.elements.items[run_elem_indices[i]].index];
                const nmfs = @max(mfs, rc.font_size);
                if (@abs(rc.baseline - base_y) > 0.45 * nmfs) break;
                mfs = nmfs;
                base_y = (base_y * @as(f32, @floatFromInt(i - start)) + rc.baseline) /
                    @as(f32, @floatFromInt(i - start + 1));
                i += 1;
            }

            const slice = run_elem_indices[start..i];
            compactSort(u32, slice, self.elements.items, cmpElemX0Asc);

            var line_buf: std.ArrayListUnmanaged(u8) = .empty;
            errdefer line_buf.deinit(self.gpa);
            const first_run = self.runs.items[self.elements.items[slice[0]].index];
            var line_bbox = first_run.bbox;
            var weighted_fs: f32 = 0.0;
            var total_glyphs: u64 = 0;

            for (slice, 0..) |ei, j| {
                const run = self.runs.items[self.elements.items[ei].index];
                if (j > 0 and line_buf.items.len > 0) {
                    try line_buf.append(self.gpa, ' ');
                }
                try line_buf.appendSlice(self.gpa, run.text);
                line_bbox = unionBbox(line_bbox, run.bbox);
                weighted_fs += run.font_size * @as(f32, @floatFromInt(run.glyph_count));
                total_glyphs += run.glyph_count;
            }

            const owned_line = try line_buf.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(owned_line);
            const avg_fs = if (total_glyphs > 0)
                weighted_fs / @as(f32, @floatFromInt(total_glyphs))
            else
                first_run.font_size;

            try lines.append(self.gpa, .{
                .bbox = line_bbox,
                .baseline = base_y,
                .font_size = avg_fs,
                .source_stream = first_run.source_stream,
                .text = owned_line,
            });
        }

        if (lines.items.len == 0) return;

        // Group VisualLines into semantic LayoutBlocks (heading, list_item, paragraph).
        var cur_kind: BlockKind = undefined;
        var cur_heading_level: u8 = 0;
        var cur_bbox: [4]f32 = undefined;
        var cur_stream = core.ObjRef.init(0, 0);
        var cur_text: std.ArrayListUnmanaged(u8) = .empty;
        defer cur_text.deinit(self.gpa);
        var has_cur = false;
        var para_body_x0: f32 = 0.0;

        for (lines.items, 0..) |ln, li| {
            const h_level = classifyHeadingLevel(ln.text, ln.font_size, self.median_fs);
            const is_list = h_level == 0 and isListItemStart(ln.text);
            const ln_kind: BlockKind = if (h_level > 0) .heading else if (is_list) .list_item else .paragraph;
            const eff_x0: f32 = if (startsWithCjkOpeningBracket(ln.text)) ln.bbox[0] + 0.5 * ln.font_size else ln.bbox[0];

            var start_new = !has_cur;
            if (has_cur) {
                const prev_ln = lines.items[li - 1];
                const mfs = @max(prev_ln.font_size, ln.font_size);
                const same_fs = @abs(prev_ln.font_size - ln.font_size) <= 0.15 * mfs;
                const cjk_flow = isCjkSliceEnd(prev_ln.text) or isCjkSliceStart(ln.text) or
                    containsCjk(prev_ln.text) or containsCjk(ln.text);
                const edge_gap = prev_ln.bbox[1] - ln.bbox[3];
                const base_gap = prev_ln.baseline - ln.baseline;
                const max_edge_gap: f32 = if (cjk_flow and same_fs) 1.05 * mfs else 0.65 * mfs;
                const max_base_gap: f32 = if (cjk_flow and same_fs) 2.05 * mfs else 1.65 * mfs;
                const max_heading_edge: f32 = if (cjk_flow and same_fs) 0.90 * mfs else 0.65 * mfs;

                if (cur_kind == .heading) {
                    if (ln_kind != .heading or h_level != cur_heading_level or edge_gap > max_heading_edge) {
                        start_new = true;
                    }
                } else if (ln_kind == .heading or ln_kind == .list_item) {
                    start_new = true;
                } else if (edge_gap > max_edge_gap or base_gap > max_base_gap or !same_fs) {
                    start_new = true;
                } else if (cjk_flow) {
                    const prev_ended_sentence = endsWithCjkSentenceStop(prev_ln.text);
                    const prev_short_tail = (cur_bbox[2] - prev_ln.bbox[2]) > 1.8 * ln.font_size;
                    if (eff_x0 - para_body_x0 >= 0.85 * ln.font_size and (prev_ended_sentence or prev_short_tail)) {
                        start_new = true;
                    } else if (prev_ended_sentence and
                        (cur_bbox[2] - cur_bbox[0] > 15.0 * ln.font_size) and
                        (cur_bbox[2] - prev_ln.bbox[2] > 4.0 * ln.font_size))
                    {
                        start_new = true;
                    }
                } else if (ln.bbox[0] - prev_ln.bbox[0] > 1.2 * ln.font_size and li >= 2) {
                    start_new = true;
                }
            }

            if (start_new and has_cur) {
                const owned = try cur_text.toOwnedSlice(self.gpa);
                errdefer self.gpa.free(owned);
                try self.pending_blocks.append(self.gpa, .{
                    .kind = cur_kind,
                    .heading_level = cur_heading_level,
                    .bbox = cur_bbox,
                    .text = owned,
                    .table_idx = null,
                    .source_stream = cur_stream,
                });
                cur_text = .empty;
                has_cur = false;
            }

            if (!has_cur) {
                cur_kind = ln_kind;
                cur_heading_level = h_level;
                cur_bbox = ln.bbox;
                cur_stream = ln.source_stream;
                para_body_x0 = eff_x0;
                try cur_text.appendSlice(self.gpa, ln.text);
                has_cur = true;
            } else {
                // Join wrapped line onto current block (omit space between CJK characters).
                if (cur_text.items.len > 0 and !(isCjkSliceEnd(cur_text.items) and isCjkSliceStart(ln.text))) {
                    try cur_text.append(self.gpa, ' ');
                }
                try cur_text.appendSlice(self.gpa, ln.text);
                cur_bbox = unionBbox(cur_bbox, ln.bbox);
                if (eff_x0 < para_body_x0) para_body_x0 = eff_x0;
            }
        }

        if (has_cur and cur_text.items.len > 0) {
            const owned = try cur_text.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(owned);
            try self.pending_blocks.append(self.gpa, .{
                .kind = cur_kind,
                .heading_level = cur_heading_level,
                .bbox = cur_bbox,
                .text = owned,
                .table_idx = null,
                .source_stream = cur_stream,
            });
        }
    }

    fn emitVerticalLeaf(self: *AnalyzerCtx, run_elem_indices: []u32) std.mem.Allocator.Error!void {
        // Right-to-left columns (baseline X descending), top-to-bottom within column (y1 descending).
        compactSort(u32, run_elem_indices, RunSortCtx{ .els = self.elements.items, .runs = self.runs.items }, cmpRunVertBaselineDesc);

        var cur_kind: BlockKind = .paragraph;
        var cur_heading_level: u8 = 0;
        var cur_bbox: [4]f32 = undefined;
        var cur_stream = core.ObjRef.init(0, 0);
        var cur_text: std.ArrayListUnmanaged(u8) = .empty;
        defer cur_text.deinit(self.gpa);
        var has_cur = false;

        for (run_elem_indices, 0..) |ei, i| {
            const run = self.runs.items[self.elements.items[ei].index];
            const h_level = classifyHeadingLevel(run.text, run.font_size, self.median_fs);
            const r_kind: BlockKind = if (h_level > 0) .heading else .paragraph;

            var start_new = !has_cur;
            if (has_cur) {
                const prev_run = self.runs.items[self.elements.items[run_elem_indices[i - 1]].index];
                const mfs = @max(prev_run.font_size, run.font_size);
                const col_gap = prev_run.bbox[0] - run.bbox[2];
                if (cur_kind == .heading or r_kind == .heading or col_gap > 1.8 * mfs) {
                    start_new = true;
                }
            }

            if (start_new and has_cur) {
                const owned = try cur_text.toOwnedSlice(self.gpa);
                errdefer self.gpa.free(owned);
                try self.pending_blocks.append(self.gpa, .{
                    .kind = cur_kind,
                    .heading_level = cur_heading_level,
                    .bbox = cur_bbox,
                    .text = owned,
                    .table_idx = null,
                    .source_stream = cur_stream,
                });
                cur_text = .empty;
                has_cur = false;
            }

            if (!has_cur) {
                cur_kind = r_kind;
                cur_heading_level = h_level;
                cur_bbox = run.bbox;
                cur_stream = run.source_stream;
                try cur_text.appendSlice(self.gpa, run.text);
                has_cur = true;
            } else {
                try cur_text.append(self.gpa, '\n');
                try cur_text.appendSlice(self.gpa, run.text);
                cur_bbox = unionBbox(cur_bbox, run.bbox);
            }
        }

        if (has_cur and cur_text.items.len > 0) {
            const owned = try cur_text.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(owned);
            try self.pending_blocks.append(self.gpa, .{
                .kind = cur_kind,
                .heading_level = cur_heading_level,
                .bbox = cur_bbox,
                .text = owned,
                .table_idx = null,
                .source_stream = cur_stream,
            });
        }
    }

    // -------------------------------------------------------------------------
    // Stage 5: GFM Markdown + Exact GroundedSpan Materialization
    // -------------------------------------------------------------------------

    fn finalizeLayout(
        self: *AnalyzerCtx,
        markdown_only: bool,
        page_idx: core.PageIndex,
        triage: core.PageTriage,
        crop_box: [4]f32,
    ) std.mem.Allocator.Error!PageLayout {
        const block_count = self.pending_blocks.items.len;
        if (block_count == 0) {
            return .{
                .page = page_idx,
                .triage = triage,
                .blocks = &.{},
                .markdown = &.{},
                .spans = &.{},
            };
        }

        var out_blocks: []LayoutBlock = if (markdown_only) &.{} else try self.gpa.alloc(LayoutBlock, block_count);
        var built_blocks: usize = 0;
        errdefer if (!markdown_only) {
            for (out_blocks[0..built_blocks]) |b| {
                if (b.text.len > 0) self.gpa.free(b.text);
                if (b.table) |tbl| {
                    for (tbl.cells) |cell| {
                        if (cell.text.len > 0) self.gpa.free(cell.text);
                    }
                    if (tbl.cells.len > 0) self.gpa.free(tbl.cells);
                }
            }
            self.gpa.free(out_blocks);
        };

        var md: std.ArrayListUnmanaged(u8) = .empty;
        errdefer md.deinit(self.gpa);
        var spans: std.ArrayListUnmanaged(core.GroundedSpan) = .empty;
        errdefer spans.deinit(self.gpa);

        for (self.pending_blocks.items, 0..) |*pb, bi| {
            if (bi > 0 and md.items.len > 0) {
                try md.appendSlice(self.gpa, "\n\n");
            }

            switch (pb.kind) {
                .heading => {
                    const prefix: []const u8 = switch (pb.heading_level) {
                        1 => "# ",
                        2 => "## ",
                        else => "### ",
                    };
                    try md.appendSlice(self.gpa, prefix);
                    const start: u32 = @intCast(md.items.len);
                    try md.appendSlice(self.gpa, pb.text);
                    const end: u32 = @intCast(md.items.len);
                    if (!markdown_only) {
                        if (end > start) {
                            try spans.append(self.gpa, .{
                                .page = page_idx,
                                .bbox_pt = normalizeBbox(pb.bbox, crop_box),
                                .utf8_offset = start,
                                .utf8_len = end - start,
                                .source_stream = pb.source_stream,
                            });
                        }
                        const owned_text = pb.text;
                        pb.text = &.{};
                        out_blocks[bi] = .{
                            .kind = .heading,
                            .heading_level = pb.heading_level,
                            .bbox = normalizeBbox(pb.bbox, crop_box),
                            .text = owned_text,
                            .table = null,
                            .source_stream = pb.source_stream,
                        };
                        built_blocks += 1;
                    }
                },
                .paragraph => {
                    const start: u32 = @intCast(md.items.len);
                    try md.appendSlice(self.gpa, pb.text);
                    const end: u32 = @intCast(md.items.len);
                    if (!markdown_only) {
                        if (end > start) {
                            try spans.append(self.gpa, .{
                                .page = page_idx,
                                .bbox_pt = normalizeBbox(pb.bbox, crop_box),
                                .utf8_offset = start,
                                .utf8_len = end - start,
                                .source_stream = pb.source_stream,
                            });
                        }
                        const owned_text = pb.text;
                        pb.text = &.{};
                        out_blocks[bi] = .{
                            .kind = .paragraph,
                            .heading_level = 0,
                            .bbox = normalizeBbox(pb.bbox, crop_box),
                            .text = owned_text,
                            .table = null,
                            .source_stream = pb.source_stream,
                        };
                        built_blocks += 1;
                    }
                },
                .list_item => {
                    const normalized_bullet = stripUnicodeBulletPrefix(pb.text);
                    const start: u32 = if (normalized_bullet) |rest| blk: {
                        try md.appendSlice(self.gpa, "- ");
                        const s: u32 = @intCast(md.items.len);
                        try md.appendSlice(self.gpa, rest);
                        break :blk s;
                    } else blk: {
                        const s: u32 = @intCast(md.items.len);
                        try md.appendSlice(self.gpa, pb.text);
                        break :blk s;
                    };
                    const end: u32 = @intCast(md.items.len);
                    if (!markdown_only) {
                        if (end > start) {
                            try spans.append(self.gpa, .{
                                .page = page_idx,
                                .bbox_pt = normalizeBbox(pb.bbox, crop_box),
                                .utf8_offset = start,
                                .utf8_len = end - start,
                                .source_stream = pb.source_stream,
                            });
                        }
                        const owned_text = pb.text;
                        pb.text = &.{};
                        out_blocks[bi] = .{
                            .kind = .list_item,
                            .heading_level = 0,
                            .bbox = normalizeBbox(pb.bbox, crop_box),
                            .text = owned_text,
                            .table = null,
                            .source_stream = pb.source_stream,
                        };
                        built_blocks += 1;
                    }
                },
                .table => {
                    const tbl_idx = pb.table_idx.?;
                    const itbl = &self.tables.items[tbl_idx];
                    const grid_len: usize = @as(usize, itbl.rows) * @as(usize, itbl.cols);
                    const anchor_grid = try self.gpa.alloc(?u32, grid_len);
                    defer self.gpa.free(anchor_grid);
                    @memset(anchor_grid, null);

                    var pub_cells: []TableCell = if (markdown_only) &.{} else try self.gpa.alloc(TableCell, itbl.cells.len);
                    var copied_cells: usize = 0;
                    errdefer if (!markdown_only) {
                        for (pub_cells[0..copied_cells]) |pc| {
                            if (pc.text.len > 0) self.gpa.free(pc.text);
                        }
                        self.gpa.free(pub_cells);
                    };

                    for (itbl.cells, 0..) |*ic, ci| {
                        const slot = @as(usize, ic.cell.row) * @as(usize, itbl.cols) + @as(usize, ic.cell.col);
                        if (slot < anchor_grid.len) anchor_grid[slot] = @intCast(ci);
                        if (!markdown_only) {
                            const owned_ct = ic.cell.text;
                            ic.cell.text = &.{};
                            pub_cells[ci] = .{
                                .row = ic.cell.row,
                                .col = ic.cell.col,
                                .row_span = ic.cell.row_span,
                                .col_span = ic.cell.col_span,
                                .text = owned_ct,
                                .bbox = normalizeBbox(ic.cell.bbox, crop_box),
                            };
                            copied_cells += 1;
                        }
                    }

                    for (0..itbl.rows) |r| {
                        if (r > 0) try md.append(self.gpa, '\n');
                        try md.append(self.gpa, '|');
                        for (0..itbl.cols) |c| {
                            try md.append(self.gpa, ' ');
                            if (anchor_grid[r * itbl.cols + c]) |ci| {
                                const ct = if (markdown_only) itbl.cells[ci].cell.text else pub_cells[ci].text;
                                if (ct.len > 0) {
                                    const c_start: u32 = @intCast(md.items.len);
                                    try appendMarkdownTableCellText(self.gpa, &md, ct);
                                    const c_end: u32 = @intCast(md.items.len);
                                    if (!markdown_only and c_end > c_start) {
                                        try spans.append(self.gpa, .{
                                            .page = page_idx,
                                            .bbox_pt = pub_cells[ci].bbox,
                                            .utf8_offset = c_start,
                                            .utf8_len = c_end - c_start,
                                            .source_stream = itbl.cells[ci].source_stream,
                                        });
                                    }
                                }
                            }
                            try md.appendSlice(self.gpa, " |");
                        }
                        if (r == 0) {
                            try md.appendSlice(self.gpa, "\n|");
                            for (0..itbl.cols) |_| {
                                try md.appendSlice(self.gpa, " --- |");
                            }
                        }
                    }

                    if (!markdown_only) {
                        out_blocks[bi] = .{
                            .kind = .table,
                            .heading_level = 0,
                            .bbox = normalizeBbox(itbl.bbox, crop_box),
                            .text = &.{},
                            .table = .{
                                .bbox = normalizeBbox(itbl.bbox, crop_box),
                                .rows = itbl.rows,
                                .cols = itbl.cols,
                                .cells = pub_cells,
                            },
                            .source_stream = itbl.source_stream,
                        };
                        built_blocks += 1;
                    }
                },
            }
        }

        const owned_md: []const u8 = if (md.items.len > 0) try md.toOwnedSlice(self.gpa) else blk: {
            md.deinit(self.gpa);
            break :blk &.{};
        };
        errdefer if (owned_md.len > 0) self.gpa.free(owned_md);
        const owned_spans: []const core.GroundedSpan = if (markdown_only) &.{} else try spans.toOwnedSlice(self.gpa);

        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = out_blocks,
            .markdown = owned_md,
            .spans = owned_spans,
        };
    }
};

// =============================================================================
// Pure utility helpers (Union-Find, interval math, heuristics)
// =============================================================================

fn ufFind(parent: []u32, x_in: u32) u32 {
    var x = x_in;
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

fn ufUnion(parent: []u32, a: u32, b: u32) void {
    const ra = ufFind(parent, a);
    const rb = ufFind(parent, b);
    if (ra == rb) return;
    if (ra < rb) {
        parent[rb] = ra;
    } else {
        parent[ra] = rb;
    }
}

fn clusterCoordsAsc(
    gpa: std.mem.Allocator,
    sorted_asc: []const f32,
    tol: f32,
    out: *std.ArrayListUnmanaged(f32),
) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < sorted_asc.len) {
        var sum = sorted_asc[i];
        var cnt: f32 = 1.0;
        var anchor = sorted_asc[i];
        i += 1;
        while (i < sorted_asc.len and sorted_asc[i] - anchor <= tol) {
            sum += sorted_asc[i];
            cnt += 1.0;
            anchor = sorted_asc[i];
            i += 1;
        }
        try out.append(gpa, sum / cnt);
    }
}

fn clusterCoordsDesc(
    gpa: std.mem.Allocator,
    sorted_desc: []const f32,
    tol: f32,
    out: *std.ArrayListUnmanaged(f32),
) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < sorted_desc.len) {
        var sum = sorted_desc[i];
        var cnt: f32 = 1.0;
        var anchor = sorted_desc[i];
        i += 1;
        while (i < sorted_desc.len and anchor - sorted_desc[i] <= tol) {
            sum += sorted_desc[i];
            cnt += 1.0;
            anchor = sorted_desc[i];
            i += 1;
        }
        try out.append(gpa, sum / cnt);
    }
}

// Shared sort comparators (reused across compactSort call sites to minimize WASM code size).

const RunSortCtx = struct {
    els: []const LayoutElement,
    runs: []const TextRun,
};

fn cmpGlyphYDescXAsc(its: []const GlyphItem, a: u32, b: u32) bool {
    const ga = its[a];
    const gb = its[b];
    if (ga.origin_y != gb.origin_y) return ga.origin_y > gb.origin_y;
    if (ga.origin_x != gb.origin_x) return ga.origin_x < gb.origin_x;
    return ga.glyph_idx < gb.glyph_idx;
}

fn cmpGlyphYAscXAsc(its: []const GlyphItem, a: u32, b: u32) bool {
    const ga = its[a];
    const gb = its[b];
    if (ga.origin_y != gb.origin_y) return ga.origin_y < gb.origin_y;
    if (ga.origin_x != gb.origin_x) return ga.origin_x < gb.origin_x;
    return ga.glyph_idx < gb.glyph_idx;
}

fn cmpGlyphXAscYDesc(its: []const GlyphItem, a: u32, b: u32) bool {
    const ga = its[a];
    const gb = its[b];
    if (ga.origin_x != gb.origin_x) return ga.origin_x < gb.origin_x;
    if (ga.origin_y != gb.origin_y) return ga.origin_y > gb.origin_y;
    return ga.glyph_idx < gb.glyph_idx;
}

fn cmpGlyphXDescYDesc(its: []const GlyphItem, a: u32, b: u32) bool {
    const ga = its[a];
    const gb = its[b];
    if (ga.origin_x != gb.origin_x) return ga.origin_x > gb.origin_x;
    if (ga.origin_y != gb.origin_y) return ga.origin_y > gb.origin_y;
    return ga.glyph_idx < gb.glyph_idx;
}

fn cmpGlyphYDescXDesc(its: []const GlyphItem, a: u32, b: u32) bool {
    const ga = its[a];
    const gb = its[b];
    if (ga.origin_y != gb.origin_y) return ga.origin_y > gb.origin_y;
    if (ga.origin_x != gb.origin_x) return ga.origin_x > gb.origin_x;
    return ga.glyph_idx < gb.glyph_idx;
}

fn cmpElemY1Desc(els: []const LayoutElement, a: u32, b: u32) bool {
    const ea = els[a];
    const eb = els[b];
    if (ea.bbox[3] != eb.bbox[3]) return ea.bbox[3] > eb.bbox[3];
    if (ea.bbox[0] != eb.bbox[0]) return ea.bbox[0] < eb.bbox[0];
    return ea.tie_key < eb.tie_key;
}

fn cmpElemX0Asc(els: []const LayoutElement, a: u32, b: u32) bool {
    const ea = els[a];
    const eb = els[b];
    if (ea.bbox[0] != eb.bbox[0]) return ea.bbox[0] < eb.bbox[0];
    if (ea.bbox[2] != eb.bbox[2]) return ea.bbox[2] < eb.bbox[2];
    return ea.tie_key < eb.tie_key;
}

fn cmpRunBaselineDesc(sc: RunSortCtx, a: u32, b: u32) bool {
    const ra = sc.runs[sc.els[a].index];
    const rb = sc.runs[sc.els[b].index];
    if (ra.baseline != rb.baseline) return ra.baseline > rb.baseline;
    if (ra.bbox[0] != rb.bbox[0]) return ra.bbox[0] < rb.bbox[0];
    return ra.min_glyph_idx < rb.min_glyph_idx;
}

fn cmpRunVertBaselineDesc(sc: RunSortCtx, a: u32, b: u32) bool {
    const ra = sc.runs[sc.els[a].index];
    const rb = sc.runs[sc.els[b].index];
    if (ra.baseline != rb.baseline) return ra.baseline > rb.baseline;
    if (ra.bbox[3] != rb.bbox[3]) return ra.bbox[3] > rb.bbox[3];
    return ra.min_glyph_idx < rb.min_glyph_idx;
}

fn cmpIntervalAsc(_: void, a: Interval, b: Interval) bool {
    if (a.lo != b.lo) return a.lo < b.lo;
    return a.hi < b.hi;
}

fn mergedIntervalCoverage(intervals: []Interval) f32 {
    if (intervals.len == 0) return 0.0;
    compactSort(Interval, intervals, {}, cmpIntervalAsc);
    var total: f32 = 0.0;
    var cur_lo = intervals[0].lo;
    var cur_hi = intervals[0].hi;
    for (intervals[1..]) |iv| {
        if (iv.lo <= cur_hi) {
            if (iv.hi > cur_hi) cur_hi = iv.hi;
        } else {
            total += cur_hi - cur_lo;
            cur_lo = iv.lo;
            cur_hi = iv.hi;
        }
    }
    total += cur_hi - cur_lo;
    return total;
}

fn mergeIntervalsInPlace(list: *std.ArrayListUnmanaged(Interval), min_gap: f32) void {
    if (list.items.len <= 1) return;
    compactSort(Interval, list.items, {}, cmpIntervalAsc);
    var write: usize = 0;
    for (1..list.items.len) |read| {
        const cur = list.items[read];
        if (cur.lo <= list.items[write].hi + min_gap) {
            if (cur.hi > list.items[write].hi) list.items[write].hi = cur.hi;
        } else {
            write += 1;
            list.items[write] = cur;
        }
    }
    list.items.len = write + 1;
}

fn findIntervalIndex(intervals: []const Interval, x: f32) usize {
    var best: usize = 0;
    var best_dist: f32 = std.math.inf(f32);
    for (intervals, 0..) |iv, i| {
        if (x >= iv.lo and x <= iv.hi) return i;
        const dist = if (x < iv.lo) iv.lo - x else x - iv.hi;
        if (dist < best_dist) {
            best_dist = dist;
            best = i;
        }
    }
    return best;
}

fn findGridCol(xs_asc: []const f32, x: f32) usize {
    const cols = xs_asc.len - 1;
    if (x <= xs_asc[0]) return 0;
    if (x >= xs_asc[cols]) return cols - 1;
    var lo: usize = 0;
    var hi: usize = cols;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (x < xs_asc[mid]) {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    return lo;
}

fn findGridRow(ys_desc: []const f32, y: f32) usize {
    const rows = ys_desc.len - 1;
    if (y >= ys_desc[0]) return 0;
    if (y <= ys_desc[rows]) return rows - 1;
    var lo: usize = 0;
    var hi: usize = rows;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (y > ys_desc[mid]) {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    return lo;
}

fn classifyHeadingLevel(text: []const u8, font_size: f32, median_fs: f32) u8 {
    if (text.len == 0 or text.len > 200) return 0;
    if (median_fs <= 0.1) return 0;
    const ratio = font_size / median_fs;
    if (ratio >= 1.60 or (ratio >= 1.45 and font_size - median_fs >= 6.0)) return 1;
    if (ratio >= 1.32) return 2;
    if (ratio >= 1.15) return 3;
    return 0;
}

fn isListItemStart(text: []const u8) bool {
    if (text.len < 2) return false;
    if ((text[0] == '-' or text[0] == '*') and text[1] == ' ') return true;
    if (stripUnicodeBulletPrefix(text) != null) return true;

    // Numbered list item: "1. ", "12) ", "(1) "
    var i: usize = 0;
    if (text[0] == '(') i = 1;
    const digit_start = i;
    while (i < text.len and i - digit_start < 3 and text[i] >= '0' and text[i] <= '9') : (i += 1) {}
    if (i > digit_start and i + 1 < text.len) {
        if ((text[i] == '.' or text[i] == ')') and text[i + 1] == ' ') return true;
    }
    return false;
}

fn stripUnicodeBulletPrefix(text: []const u8) ?[]const u8 {
    const bullets = [_][]const u8{
        "\xE2\x80\xA2", // •
        "\xE2\x97\xA6", // ◦
        "\xE2\x96\xAA", // ▪
        "\xE3\x83\xBB", // ・
    };
    for (bullets) |b| {
        if (std.mem.startsWith(u8, text, b)) {
            const rest = std.mem.trimStart(u8, text[b.len..], " \t");
            if (rest.len > 0) return rest;
        }
    }
    return null;
}

fn countWords(text: []const u8) usize {
    var words: usize = 0;
    var in_word = false;
    for (text) |ch| {
        const is_ws = ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
        if (is_ws) {
            in_word = false;
        } else if (!in_word) {
            in_word = true;
            words += 1;
        }
    }
    return words;
}

fn isNumericOrFinancialToken(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 28) return false;
    var digits: usize = 0;
    var letters: usize = 0;
    for (trimmed) |ch| {
        if (ch >= '0' and ch <= '9') {
            digits += 1;
        } else if ((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z')) {
            letters += 1;
        }
    }
    if (digits == 0) return false;
    // Pure numbers, currency ($1,200 / ¥500 / (310) / 14.5% / $120M), or fiscal years (FY2024).
    return letters <= 2 and digits >= 1;
}

fn appendMarkdownTableCellText(
    gpa: std.mem.Allocator,
    md: *std.ArrayListUnmanaged(u8),
    text: []const u8,
) std.mem.Allocator.Error!void {
    for (text) |ch| {
        switch (ch) {
            '\\' => try md.appendSlice(gpa, "\\\\"),
            '|' => try md.appendSlice(gpa, "\\|"),
            '\n', '\r' => try md.append(gpa, ' '),
            else => try md.append(gpa, ch),
        }
    }
}

// =============================================================================
// Unit tests
// =============================================================================

const TestTapeBuilder = struct {
    gpa: std.mem.Allocator,
    glyphs: std.ArrayListUnmanaged(GlyphQuad) = .empty,
    utf8: std.ArrayListUnmanaged(u8) = .empty,
    rules: std.ArrayListUnmanaged(RuleSeg) = .empty,
    images: std.ArrayListUnmanaged(tape_mod.ImageBox) = .empty,
    non_ws_count: u32 = 0,

    fn init(gpa: std.mem.Allocator) TestTapeBuilder {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *TestTapeBuilder) void {
        self.glyphs.deinit(self.gpa);
        self.utf8.deinit(self.gpa);
        self.rules.deinit(self.gpa);
        self.images.deinit(self.gpa);
    }

    fn addHorizontalText(
        self: *TestTapeBuilder,
        text: []const u8,
        x0: f32,
        y_baseline: f32,
        font_size: f32,
        stream: core.ObjRef,
    ) !void {
        const char_w = font_size * 0.55;
        const space_w = font_size * 0.30;
        var cursor_x = x0;
        var i: usize = 0;
        while (i < text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const slice = text[i .. i + seq_len];
            const is_ws = slice.len == 1 and slice[0] == ' ';
            const adv: f32 = if (is_ws) space_w else if (seq_len > 1) font_size else char_w;
            const off: u32 = @intCast(self.utf8.items.len);
            try self.utf8.appendSlice(self.gpa, slice);
            const flags = GlyphFlags{ .whitespace = is_ws };
            try self.glyphs.append(self.gpa, .{
                .bbox = .{ cursor_x, y_baseline - font_size * 0.2, cursor_x + adv, y_baseline + font_size * 0.8 },
                .origin_x = cursor_x,
                .origin_y = y_baseline,
                .end_x = cursor_x + adv,
                .end_y = y_baseline,
                .font_size = font_size,
                .space_width = space_w,
                .utf8_offset = off,
                .utf8_len = @intCast(slice.len),
                .writing_mode = 0,
                .flags = flags.toU8(),
                .source_stream = stream,
            });
            if (!is_ws) self.non_ws_count += 1;
            cursor_x += adv;
            i += seq_len;
        }
    }

    fn addVerticalText(
        self: *TestTapeBuilder,
        text: []const u8,
        x_col: f32,
        y_top: f32,
        font_size: f32,
        stream: core.ObjRef,
    ) !void {
        var cursor_y = y_top;
        var i: usize = 0;
        while (i < text.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const slice = text[i .. i + seq_len];
            const is_ws = slice.len == 1 and slice[0] == ' ';
            const off: u32 = @intCast(self.utf8.items.len);
            try self.utf8.appendSlice(self.gpa, slice);
            const flags = GlyphFlags{ .whitespace = is_ws };
            try self.glyphs.append(self.gpa, .{
                .bbox = .{ x_col - font_size * 0.5, cursor_y - font_size, x_col + font_size * 0.5, cursor_y },
                .origin_x = x_col,
                .origin_y = cursor_y,
                .end_x = x_col,
                .end_y = cursor_y - font_size,
                .font_size = font_size,
                .space_width = font_size * 0.35,
                .utf8_offset = off,
                .utf8_len = @intCast(slice.len),
                .writing_mode = 1,
                .flags = flags.toU8(),
                .source_stream = stream,
            });
            if (!is_ws) self.non_ws_count += 1;
            cursor_y -= font_size;
            i += seq_len;
        }
    }

    fn addHRule(self: *TestTapeBuilder, x0: f32, x1: f32, y: f32) !void {
        try self.rules.append(self.gpa, .{
            .x0 = x0,
            .y0 = y - 0.5,
            .x1 = x1,
            .y1 = y + 0.5,
            .thickness = 1.0,
            .is_horizontal = true,
        });
    }

    fn addVRule(self: *TestTapeBuilder, x: f32, y0: f32, y1: f32) !void {
        try self.rules.append(self.gpa, .{
            .x0 = x - 0.5,
            .y0 = y0,
            .x1 = x + 0.5,
            .y1 = y1,
            .thickness = 1.0,
            .is_horizontal = false,
        });
    }

    fn build(self: *const TestTapeBuilder) PageTape {
        return .{
            .glyphs = self.glyphs.items,
            .utf8_bytes = self.utf8.items,
            .rules = self.rules.items,
            .images = self.images.items,
            .crop_box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 },
            .non_ws_glyph_count = self.non_ws_count,
        };
    }
};

fn assertGroundedSpanInvariants(layout: *const PageLayout, expected_page: core.PageIndex) !void {
    try std.testing.expectEqual(expected_page, layout.page);
    for (layout.spans) |span| {
        try std.testing.expectEqual(expected_page, span.page);
        try std.testing.expect(span.utf8_len > 0);
        const start: usize = span.utf8_offset;
        const end: usize = start + span.utf8_len;
        try std.testing.expect(end <= layout.markdown.len);
        const slice = layout.markdown[start..end];
        try std.testing.expect(std.mem.trim(u8, slice, " \t\r\n").len > 0);
        try std.testing.expect(span.bbox_pt[0] <= span.bbox_pt[2]);
        try std.testing.expect(span.bbox_pt[1] <= span.bbox_pt[3]);
    }
}

test "2-column academic paper with spanning title preserves reading order" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(10, 0);

    // Spanning title (20pt) across both columns.
    try tb.addHorizontalText("Fast Pure-Zig PDF Layout Recovery", 110, 740, 20, stream);
    // Spanning author line (10pt) centered across gutter.
    try tb.addHorizontalText("Alice Smith and Bob Jones, Research Lab", 160, 712, 10, stream);

    // Interleave left and right column lines in content stream order to test spatial XY-Cut recovery.
    try tb.addHorizontalText("Introduction", 50, 670, 14, stream);
    try tb.addHorizontalText("Evaluation", 320, 670, 14, stream);

    try tb.addHorizontalText("Left column first sentence begins here.", 50, 650, 10, stream);
    try tb.addHorizontalText("Right column first sentence starts now.", 320, 650, 10, stream);

    try tb.addHorizontalText("Left column second line continues text.", 50, 636, 10, stream);
    try tb.addHorizontalText("Right column second line reports speed.", 320, 636, 10, stream);

    try tb.addHorizontalText("Left column third line finishes intro.", 50, 622, 10, stream);
    try tb.addHorizontalText("Right column third line concludes work.", 320, 622, 10, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(0));
    try std.testing.expect(layout.spans.len >= 4);
    try std.testing.expectEqual(core.PageTriage.born_digital, layout.triage);

    // Title must be heading level 1.
    try std.testing.expect(layout.blocks.len >= 4);
    try std.testing.expectEqual(BlockKind.heading, layout.blocks[0].kind);
    try std.testing.expectEqual(@as(u8, 1), layout.blocks[0].heading_level);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "# Fast Pure-Zig PDF Layout Recovery") != null);

    // Exact reading order: Title -> Author -> Left column top-to-bottom -> Right column top-to-bottom.
    const pos_title = std.mem.indexOf(u8, layout.markdown, "Fast Pure-Zig PDF Layout Recovery").?;
    const pos_intro = std.mem.indexOf(u8, layout.markdown, "Introduction").?;
    const pos_left1 = std.mem.indexOf(u8, layout.markdown, "Left column first sentence").?;
    const pos_left3 = std.mem.indexOf(u8, layout.markdown, "Left column third line").?;
    const pos_eval = std.mem.indexOf(u8, layout.markdown, "Evaluation").?;
    const pos_right1 = std.mem.indexOf(u8, layout.markdown, "Right column first sentence").?;
    const pos_right3 = std.mem.indexOf(u8, layout.markdown, "Right column third line").?;

    try std.testing.expect(pos_title < pos_intro);
    try std.testing.expect(pos_intro < pos_left1);
    try std.testing.expect(pos_left1 < pos_left3);
    try std.testing.expect(pos_left3 < pos_eval);
    try std.testing.expect(pos_eval < pos_right1);
    try std.testing.expect(pos_right1 < pos_right3);
}

test "ruled table recovers merged header cell (col_span = 2) and exact cell text" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(11, 0);

    // 3-row x 2-col ruled grid: xs=[50, 200, 350], ys=[500, 470, 440, 410].
    // Vertical divider at x=200 stops at y=470 -> row 0 is merged across cols 0..1 (col_span = 2).
    try tb.addHRule(50, 350, 500);
    try tb.addHRule(50, 350, 470);
    try tb.addHRule(50, 350, 440);
    try tb.addHRule(50, 350, 410);
    try tb.addVRule(50, 410, 500);
    try tb.addVRule(200, 410, 470); // Absent in header row [470, 500]!
    try tb.addVRule(350, 410, 500);

    try tb.addHorizontalText("Quarterly Results", 130, 480, 10, stream);
    try tb.addHorizontalText("Q1", 60, 450, 10, stream);
    try tb.addHorizontalText("$120M", 210, 450, 10, stream);
    try tb.addHorizontalText("Q2", 60, 420, 10, stream);
    try tb.addHorizontalText("$145M", 210, 420, 10, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(1), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(1));
    try std.testing.expectEqual(@as(usize, 1), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[0].kind);

    const tbl = layout.blocks[0].table.?;
    try std.testing.expectEqual(@as(u16, 3), tbl.rows);
    try std.testing.expectEqual(@as(u16, 2), tbl.cols);
    try std.testing.expectEqual(@as(usize, 5), tbl.cells.len);

    // Merged header cell at (0, 0) with col_span = 2.
    try std.testing.expectEqual(@as(u16, 0), tbl.cells[0].row);
    try std.testing.expectEqual(@as(u16, 0), tbl.cells[0].col);
    try std.testing.expectEqual(@as(u16, 1), tbl.cells[0].row_span);
    try std.testing.expectEqual(@as(u16, 2), tbl.cells[0].col_span);
    try std.testing.expectEqualStrings("Quarterly Results", tbl.cells[0].text);

    try std.testing.expectEqualStrings("Q1", tbl.cells[1].text);
    try std.testing.expectEqualStrings("$120M", tbl.cells[2].text);
    try std.testing.expectEqualStrings("Q2", tbl.cells[3].text);
    try std.testing.expectEqualStrings("$145M", tbl.cells[4].text);

    // Markdown emits GFM table syntax and GroundedSpans cover every non-empty cell.
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Quarterly Results |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| --- | --- |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Q1 | $120M |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Q2 | $145M |") != null);
    try std.testing.expectEqual(@as(usize, 5), layout.spans.len);
}

test "ruled table recovers row_span = 2 merged vertical cell" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(15, 0);

    // 3-row x 2-col grid: omit horizontal divider in col 0 between row 1 and row 2 -> row_span = 2.
    try tb.addHRule(50, 350, 500);
    try tb.addHRule(50, 350, 470);
    try tb.addHRule(200, 350, 440); // Only spans col 1!
    try tb.addHRule(50, 350, 410);
    try tb.addVRule(50, 410, 500);
    try tb.addVRule(200, 410, 500);
    try tb.addVRule(350, 410, 500);

    try tb.addHorizontalText("Region", 60, 480, 10, stream);
    try tb.addHorizontalText("Sales", 210, 480, 10, stream);
    try tb.addHorizontalText("APAC", 60, 435, 10, stream);
    try tb.addHorizontalText("$80M", 210, 450, 10, stream);
    try tb.addHorizontalText("$95M", 210, 420, 10, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(6), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(6));
    try std.testing.expectEqual(@as(usize, 1), layout.blocks.len);
    const tbl = layout.blocks[0].table.?;
    try std.testing.expectEqual(@as(u16, 3), tbl.rows);
    try std.testing.expectEqual(@as(u16, 2), tbl.cols);
    try std.testing.expectEqual(@as(usize, 5), tbl.cells.len);
    try std.testing.expectEqual(@as(u16, 1), tbl.cells[2].row);
    try std.testing.expectEqual(@as(u16, 0), tbl.cells[2].col);
    try std.testing.expectEqual(@as(u16, 2), tbl.cells[2].row_span);
    try std.testing.expectEqual(@as(u16, 1), tbl.cells[2].col_span);
    try std.testing.expectEqualStrings("APAC", tbl.cells[2].text);
}

test "borderless financial statement table detected with surrounding heading and paragraph" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(12, 0);

    // Heading above table.
    try tb.addHorizontalText("Consolidated Income Statement", 50, 740, 16, stream);

    // 4 rows x 3 columns, zero rules.
    try tb.addHorizontalText("Metric", 50, 700, 10, stream);
    try tb.addHorizontalText("FY2024", 280, 700, 10, stream);
    try tb.addHorizontalText("FY2025", 420, 700, 10, stream);

    try tb.addHorizontalText("Revenue", 50, 684, 10, stream);
    try tb.addHorizontalText("$1,200", 280, 684, 10, stream);
    try tb.addHorizontalText("$1,450", 420, 684, 10, stream);

    try tb.addHorizontalText("Operating Income", 50, 668, 10, stream);
    try tb.addHorizontalText("$310", 280, 668, 10, stream);
    try tb.addHorizontalText("$420", 420, 668, 10, stream);

    try tb.addHorizontalText("Net Income", 50, 652, 10, stream);
    try tb.addHorizontalText("$215", 280, 652, 10, stream);
    try tb.addHorizontalText("$295", 420, 652, 10, stream);

    // Footnote paragraph below table.
    try tb.addHorizontalText("All figures are reported in millions of US dollars.", 50, 600, 10, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(2), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(2));
    try std.testing.expectEqual(@as(usize, 3), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.heading, layout.blocks[0].kind);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[1].kind);
    try std.testing.expectEqual(BlockKind.paragraph, layout.blocks[2].kind);

    const tbl = layout.blocks[1].table.?;
    try std.testing.expectEqual(@as(u16, 4), tbl.rows);
    try std.testing.expectEqual(@as(u16, 3), tbl.cols);
    try std.testing.expectEqualStrings("Metric", tbl.cells[0].text);
    try std.testing.expectEqualStrings("FY2024", tbl.cells[1].text);
    try std.testing.expectEqualStrings("FY2025", tbl.cells[2].text);
    try std.testing.expectEqualStrings("Revenue", tbl.cells[3].text);
    try std.testing.expectEqualStrings("$1,200", tbl.cells[4].text);
    try std.testing.expectEqualStrings("$1,450", tbl.cells[5].text);

    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Metric | FY2024 | FY2025 |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Revenue | $1,200 | $1,450 |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Net Income | $215 | $295 |") != null);
}

test "Japanese vertical writing reads right-to-left columns and top-to-bottom within columns" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(13, 0);

    // Emit columns out of reading order (leftmost first) to verify spatial RTL sorting.
    try tb.addVerticalText("どこで生れたか", 460, 700, 12, stream);
    try tb.addVerticalText("吾輩は猫である", 500, 700, 12, stream);
    try tb.addVerticalText("名前はまだ無い", 480, 700, 12, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(3), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(3));
    try std.testing.expect(layout.spans.len >= 1);

    const pos_c1 = std.mem.indexOf(u8, layout.markdown, "吾輩は猫である").?;
    const pos_c2 = std.mem.indexOf(u8, layout.markdown, "名前はまだ無い").?;
    const pos_c3 = std.mem.indexOf(u8, layout.markdown, "どこで生れたか").?;
    try std.testing.expect(pos_c1 < pos_c2);
    try std.testing.expect(pos_c2 < pos_c3);
}

test "determinism across glyph permutations, CropBox normalization, list items, and empty scan triage" {
    const stream = core.ObjRef.init(14, 0);

    // 1. Empty page with large scan image -> image_only_scan triage, zero leaks.
    {
        var tb = TestTapeBuilder.init(std.testing.allocator);
        defer tb.deinit();
        try tb.images.append(std.testing.allocator, .{ .bbox = .{ 0, 0, 600, 780 }, .xobj_ref = null });
        const tape = tb.build();
        var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(4), .{ 0, 0, 612, 792 }, &tape);
        defer layout.deinit(std.testing.allocator);
        try std.testing.expectEqual(core.PageTriage.image_only_scan, layout.triage);
        try std.testing.expectEqual(@as(usize, 0), layout.blocks.len);
        try std.testing.expectEqual(@as(usize, 0), layout.markdown.len);
        try std.testing.expectEqual(@as(usize, 0), layout.spans.len);
    }

    // 2. Permuted glyph order produces byte-identical Markdown and Spans, with non-zero CropBox offset.
    {
        var tb1 = TestTapeBuilder.init(std.testing.allocator);
        defer tb1.deinit();
        try tb1.addHorizontalText("- First list item", 60, 700, 10, stream);
        try tb1.addHorizontalText("- Second list item", 60, 684, 10, stream);
        const tape1 = tb1.build();

        var tb2 = TestTapeBuilder.init(std.testing.allocator);
        defer tb2.deinit();
        try tb2.addHorizontalText("- Second list item", 60, 684, 10, stream);
        try tb2.addHorizontalText("- First list item", 60, 700, 10, stream);
        const tape2 = tb2.build();

        const crop: [4]f32 = .{ 10, 20, 610, 780 };
        var l1 = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(5), crop, &tape1);
        defer l1.deinit(std.testing.allocator);
        var l2 = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(5), crop, &tape2);
        defer l2.deinit(std.testing.allocator);

        try assertGroundedSpanInvariants(&l1, core.PageIndex.fromInt(5));
        try std.testing.expectEqualStrings(l1.markdown, l2.markdown);
        try std.testing.expectEqual(l1.spans.len, l2.spans.len);
        try std.testing.expectEqual(@as(usize, 2), l1.blocks.len);
        try std.testing.expectEqual(BlockKind.list_item, l1.blocks[0].kind);
        try std.testing.expectEqual(BlockKind.list_item, l1.blocks[1].kind);

        // CropBox origin (10, 20) subtracted from x=60 -> normalized x0 = 50.0.
        try std.testing.expectApproxEqAbs(@as(f32, 50.0), l1.spans[0].bbox_pt[0], 0.05);
    }
}

test "2-column layout with both spanning header and spanning footer preserves top-left-right-bottom order" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(16, 0);

    try tb.addHorizontalText("Spanning Paper Title Across Both Columns", 100, 740, 18, stream);

    try tb.addHorizontalText("Left alpha paragraph line one.", 50, 680, 10, stream);
    try tb.addHorizontalText("Right beta paragraph line one.", 320, 680, 10, stream);
    try tb.addHorizontalText("Left alpha paragraph line two.", 50, 666, 10, stream);
    try tb.addHorizontalText("Right beta paragraph line two.", 320, 666, 10, stream);
    try tb.addHorizontalText("Left alpha paragraph line three.", 50, 652, 10, stream);
    try tb.addHorizontalText("Right beta paragraph line three.", 320, 652, 10, stream);

    try tb.addHorizontalText("Spanning Footer Copyright 2026 Zerolith Research Group", 110, 50, 9, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(7), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(7));
    const p_hdr = std.mem.indexOf(u8, layout.markdown, "Spanning Paper Title").?;
    const p_l1 = std.mem.indexOf(u8, layout.markdown, "Left alpha paragraph line one").?;
    const p_l3 = std.mem.indexOf(u8, layout.markdown, "Left alpha paragraph line three").?;
    const p_r1 = std.mem.indexOf(u8, layout.markdown, "Right beta paragraph line one").?;
    const p_r3 = std.mem.indexOf(u8, layout.markdown, "Right beta paragraph line three").?;
    const p_ftr = std.mem.indexOf(u8, layout.markdown, "Spanning Footer Copyright").?;

    try std.testing.expect(p_hdr < p_l1);
    try std.testing.expect(p_l1 < p_l3);
    try std.testing.expect(p_l3 < p_r1);
    try std.testing.expect(p_r1 < p_r3);
    try std.testing.expect(p_r3 < p_ftr);
}

test "dense 2-column page with ruled table satisfies GroundedSpan invariants with zero leaks" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(17, 0);

    try tb.addHorizontalText("Dense Benchmark Paper Title Across Page", 100, 755, 18, stream);

    // 25 lines in left column + 25 lines in right column (~1,800 glyphs).
    for (0..25) |i| {
        const y: f32 = 710.0 - @as(f32, @floatFromInt(i)) * 13.0;
        try tb.addHorizontalText("Left column dense academic body line.", 50, y, 9.5, stream);
        try tb.addHorizontalText("Right column dense academic body line.", 320, y, 9.5, stream);
    }

    // Spanning ruled table below both columns.
    try tb.addHRule(50, 550, 340);
    try tb.addHRule(50, 550, 315);
    try tb.addHRule(50, 550, 290);
    try tb.addVRule(50, 290, 340);
    try tb.addVRule(300, 290, 340);
    try tb.addVRule(550, 290, 340);
    try tb.addHorizontalText("Candidate", 60, 323, 9.5, stream);
    try tb.addHorizontalText("Latency", 310, 323, 9.5, stream);
    try tb.addHorizontalText("XY-Cut++", 60, 298, 9.5, stream);
    try tb.addHorizontalText("0.12ms", 310, 298, 9.5, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(8), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(8));
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Candidate | Latency |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| XY-Cut++ | 0.12ms |") != null);

    const p_title = std.mem.indexOf(u8, layout.markdown, "Dense Benchmark Paper Title").?;
    const p_left = std.mem.indexOf(u8, layout.markdown, "Left column dense academic").?;
    const p_right = std.mem.indexOf(u8, layout.markdown, "Right column dense academic").?;
    const p_tbl = std.mem.indexOf(u8, layout.markdown, "| Candidate | Latency |").?;
    try std.testing.expect(p_title < p_left);
    try std.testing.expect(p_left < p_right);
    try std.testing.expect(p_right < p_tbl);
}

test "Graft 1: 2-column prose with date token and rotated margin stamp do not form fake tables" {
    const stream = core.ObjRef.init(20, 0);

    // 1A. Two-column long prose where left column ends a sentence with a numeric date ("31, 2011.").
    {
        var tb = TestTapeBuilder.init(std.testing.allocator);
        defer tb.deinit();

        try tb.addHorizontalText("Employers should implement the 2011 withholding", 42, 550, 9.5, stream);
        try tb.addHorizontalText("Tables for Income Tax Withholding are net wages after", 318, 550, 9.5, stream);
        try tb.addHorizontalText("tables as soon as possible, but not later than January", 42, 538, 9.5, stream);
        try tb.addHorizontalText("the deduction for total withholding allowances. The", 318, 538, 9.5, stream);
        try tb.addHorizontalText("31, 2011.", 42, 526, 9.5, stream);
        try tb.addHorizontalText("withholding allowance amounts by payroll period have", 318, 526, 9.5, stream);
        try tb.addHorizontalText("Use the 2010 withholding tables until you implement.", 42, 514, 9.5, stream);
        try tb.addHorizontalText("changed for all calendar year filings and returns.", 318, 514, 9.5, stream);

        const tape = tb.build();
        var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
        defer layout.deinit(std.testing.allocator);

        try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(0));
        for (layout.blocks) |b| {
            try std.testing.expect(b.kind != .table);
        }
        const p_l1 = std.mem.indexOf(u8, layout.markdown, "Employers should implement").?;
        const p_l4 = std.mem.indexOf(u8, layout.markdown, "Use the 2010 withholding").?;
        const p_r1 = std.mem.indexOf(u8, layout.markdown, "Tables for Income Tax").?;
        try std.testing.expect(p_l1 < p_l4);
        try std.testing.expect(p_l4 < p_r1);
    }

    // 1B. Narrow 90-degree rotated margin stamp on left edge alongside single-column abstract prose.
    {
        var tb = TestTapeBuilder.init(std.testing.allocator);
        defer tb.deinit();

        // Emit CCW rotated glyphs along left margin x=[15..36], orig=(32, y), end=(32, y+10).
        const stamp = "arXiv:2201.00214v1";
        var y_cur: f32 = 300.0;
        for (stamp) |ch| {
            const off: u32 = @intCast(tb.utf8.items.len);
            try tb.utf8.append(std.testing.allocator, ch);
            try tb.glyphs.append(std.testing.allocator, .{
                .bbox = .{ 15.0, y_cur, 36.0, y_cur + 10.0 },
                .origin_x = 32.0,
                .origin_y = y_cur,
                .end_x = 32.0,
                .end_y = y_cur + 10.0,
                .font_size = 20.0,
                .space_width = 5.0,
                .utf8_offset = off,
                .utf8_len = 1,
                .writing_mode = 0,
                .flags = (GlyphFlags{}).toU8(),
                .source_stream = stream,
            });
            tb.non_ws_count += 1;
            y_cur += 10.0;
        }

        try tb.addHorizontalText("Here, we study the temperature structure of flaring loops.", 92, 460, 10, stream);
        try tb.addHorizontalText("We use data for loops recorded in extreme ultraviolet bands.", 92, 444, 10, stream);
        try tb.addHorizontalText("The oscillation periods show close behavior to slow modes.", 92, 428, 10, stream);
        try tb.addHorizontalText("More accurate commentary requires broader observations.", 92, 412, 10, stream);

        const tape = tb.build();
        var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(1), .{ 0, 0, 612, 792 }, &tape);
        defer layout.deinit(std.testing.allocator);

        try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(1));
        for (layout.blocks) |b| {
            try std.testing.expect(b.kind != .table);
        }
        try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "Here, we study the temperature structure") != null);
    }
}

test "Graft 2: ruled table assigns whole words so rule-straddling words are not chopped mid-word" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(21, 0);

    // 3-row x 2-col ruled grid: xs=[100, 200, 300], ys=[500, 475, 450, 425].
    try tb.addHRule(100, 300, 500);
    try tb.addHRule(100, 300, 475);
    try tb.addHRule(100, 300, 450);
    try tb.addHRule(100, 300, 425);
    try tb.addVRule(100, 425, 500);
    try tb.addVRule(200, 425, 500);
    try tb.addVRule(300, 425, 500);

    // Word "VARIATION" starts at x=275 and straddles the right border x=300 (len=9, char_w=5.5 -> ends at 324.5).
    try tb.addHorizontalText("HARVEST", 110, 483, 10, stream);
    try tb.addHorizontalText("VARIATION", 275, 483, 10, stream);
    try tb.addHorizontalText("100.0", 110, 458, 10, stream);
    try tb.addHorizontalText("12.5", 210, 458, 10, stream);
    try tb.addHorizontalText("200.0", 110, 433, 10, stream);
    try tb.addHorizontalText("15.0", 210, 433, 10, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(2), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(2));
    // Must contain intact "VARIATION" and never chop it into "VARIA" / "TION".
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "VARIATION") != null);
}

test "Graft 3: tight 6-column numeric borderless table separates all 6 columns" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(22, 0);

    // Mirror MultiColumn.pdf geometry: fs=12, 3-digit numbers with ~17pt inter-column gaps (< 1.5*fs = 18pt).
    const rows = [_][6][]const u8{
        .{ "1", "100", "200", "25", "124", "224" },
        .{ "2", "101", "201", "26", "125", "225" },
        .{ "3", "102", "202", "27", "126", "226" },
        .{ "4", "103", "203", "28", "127", "227" },
        .{ "5", "104", "204", "29", "128", "228" },
    };
    const col_xs = [_]f32{ 56.8, 92.3, 127.7, 220.0, 255.5, 290.9 };
    for (rows, 0..) |row, r| {
        const y: f32 = 384.4 - @as(f32, @floatFromInt(r)) * 13.8;
        for (row, 0..) |cell, c| {
            try tb.addHorizontalText(cell, col_xs[c], y, 12.0, stream);
        }
    }

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(3), .{ 0, 0, 425.2, 451.8 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(3));
    try std.testing.expectEqual(@as(usize, 1), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[0].kind);
    const tbl = layout.blocks[0].table.?;
    try std.testing.expectEqual(@as(u16, 5), tbl.rows);
    try std.testing.expectEqual(@as(u16, 6), tbl.cols);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| 1 | 100 | 200 | 25 | 124 | 224 |") != null);
}

test "Review #3: 3-column horizontal-ruled table with long wrapped cell and narrow gutter (AnimalSounds geometry)" {
    var tb = TestTapeBuilder.init(std.testing.allocator);
    defer tb.deinit();
    const stream = core.ObjRef.init(23, 0);

    // Horizontal booktabs rules (0 vertical rules), matching AnimalSounds.pdf.
    try tb.addHRule(56.7, 555.3, 696.2);
    try tb.addHRule(56.7, 555.3, 673.6);
    try tb.addHRule(56.7, 555.3, 637.2);
    try tb.addHRule(56.7, 555.3, 559.4);

    // Row 0 (header above top rule)
    try tb.addHorizontalText("Animal", 61.0, 703.7, 12.0, stream);
    try tb.addHorizontalText("Action", 227.2, 703.7, 12.0, stream);
    try tb.addHorizontalText("Result", 393.4, 703.7, 12.0, stream);

    // Row 1
    try tb.addHorizontalText("Cat", 61.0, 681.1, 12.0, stream);
    try tb.addHorizontalText("Says", 227.2, 681.1, 12.0, stream);
    try tb.addHorizontalText("Meow", 393.4, 681.1, 12.0, stream);

    // Row 2: long word in col 0 comes within ~9pt of col 1 ("Says") and wraps to line 2 ("ecomyioides").
    try tb.addHorizontalText("Parastratiosphecomyiastr", 61.0, 658.5, 12.0, stream);
    try tb.addHorizontalText("ecomyioides", 61.0, 644.7, 12.0, stream);
    try tb.addHorizontalText("Says", 227.2, 658.5, 12.0, stream);
    try tb.addHorizontalText("bzzzzzzz", 393.4, 658.5, 12.0, stream);

    // Row 3: multi-line wrapped text in col 2 extending wider than header/previous rows.
    try tb.addHorizontalText("Fox", 61.0, 622.1, 12.0, stream);
    try tb.addHorizontalText("Says", 227.2, 622.1, 12.0, stream);
    try tb.addHorizontalText("Ring-", 393.4, 622.1, 12.0, stream);
    try tb.addHorizontalText("dingdingdingdingeringed", 393.4, 608.3, 12.0, stream);
    try tb.addHorizontalText("ing-", 393.4, 594.5, 12.0, stream);
    try tb.addHorizontalText("dingdingdingdingeringed", 393.4, 580.7, 12.0, stream);
    try tb.addHorizontalText("ing-dingdingdingding", 393.4, 566.9, 12.0, stream);

    const tape = tb.build();
    var layout = try analyzePage(std.testing.allocator, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer layout.deinit(std.testing.allocator);

    try assertGroundedSpanInvariants(&layout, core.PageIndex.fromInt(0));
    try std.testing.expectEqual(@as(usize, 1), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[0].kind);
    const tbl = layout.blocks[0].table.?;
    try std.testing.expectEqual(@as(u16, 4), tbl.rows);
    try std.testing.expectEqual(@as(u16, 3), tbl.cols);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Animal | Action | Result |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Cat | Says | Meow |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Parastratiosphecomyiastr ecomyioides | Says | bzzzzzzz |") != null);
    const pos_meow = std.mem.indexOf(u8, layout.markdown, "Meow").?;
    const pos_fox = std.mem.indexOf(u8, layout.markdown, "Fox").?;
    try std.testing.expect(pos_meow < pos_fox);
}

test "Regression: CJK paragraph line-wrap joining, GFM backslash-pipe escaping, degenerate table rejection, slanted vertical, and tate-chu-yoko" {
    const gpa = std.testing.allocator;
    const stream = core.ObjRef.init(4, 0);

    // A. CJK paragraph line-wrap joining at 1.70*fs leading (soumu_r07 geometry) + 1-em indent break.
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        const fs: f32 = 10.28;
        try tb.addHorizontalText("国内のデータ", 59.88, 700.00, fs, stream);
        try tb.addHorizontalText("センターを構築しネットワーク", 59.88, 682.56, fs, stream);
        try tb.addHorizontalText("運用を開始した。", 59.88, 665.12, fs, stream);
        try tb.addHorizontalText("さらに新たな基盤を整備する。", 70.16, 647.68, fs, stream);

        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 595, 842 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expectEqual(@as(usize, 2), pl.blocks.len);
        try std.testing.expectEqualStrings("国内のデータセンターを構築しネットワーク運用を開始した。", pl.blocks[0].text);
        try std.testing.expectEqualStrings("さらに新たな基盤を整備する。", pl.blocks[1].text);
    }

    // B. GFM table cell escaping for `\` and `\|` (source2e.pdf p.585).
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        try tb.addHRule(50, 450, 700);
        try tb.addHRule(50, 450, 670);
        try tb.addHRule(50, 450, 640);
        try tb.addVRule(50, 640, 700);
        try tb.addVRule(250, 640, 700);
        try tb.addVRule(450, 640, 700);
        try tb.addHorizontalText("Cmd", 60, 680, 10, stream);
        try tb.addHorizontalText("Meaning", 260, 680, 10, stream);
        try tb.addHorizontalText("\\TextOrMath \\|", 60, 650, 10, stream);
        try tb.addHorizontalText("DoubleBar", 260, 650, 10, stream);

        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "| \\\\TextOrMath \\\\\\| | DoubleBar |") != null);
    }

    // C. Degenerate 2x2 ruled grid with only 1 non-empty cell is rejected as a table.
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        try tb.addHRule(50, 350, 700);
        try tb.addHRule(50, 350, 650);
        try tb.addHRule(50, 350, 600);
        try tb.addVRule(50, 600, 700);
        try tb.addVRule(200, 600, 700);
        try tb.addVRule(350, 600, 700);
        try tb.addHorizontalText("SingleBoxLabel", 60, 670, 11, stream);

        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expectEqual(@as(usize, 1), pl.blocks.len);
        try std.testing.expectEqual(BlockKind.paragraph, pl.blocks[0].kind);
        try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "| --- |") == null);
    }

    // D. Slanted vertical column (vertical-text-selection.pdf geometry).
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        const chars = [_][]const u8{ "あ", "い", "う", "え", "お", "か", "き", "く" };
        for (chars, 0..) |ch, idx| {
            const x: f32 = 386.0 + @as(f32, @floatFromInt(idx)) * 10.0;
            const y: f32 = 430.0 - @as(f32, @floatFromInt(idx)) * 40.0;
            try tb.addVerticalText(ch, x, y, 40.0, stream);
        }
        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 600, 500 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expectEqual(@as(usize, 1), pl.blocks.len);
        try std.testing.expectEqualStrings("あいうえおかきく", pl.blocks[0].text);
    }

    // E. Vertical writing with inline horizontal tate-chu-yoko ("令和7年").
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        try tb.addVerticalText("令和", 200.0, 260.0, 12.0, stream);
        try tb.addHorizontalText("7", 196.0, 226.0, 12.0, stream);
        try tb.addVerticalText("年", 200.0, 222.0, 12.0, stream);

        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 300, 300 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expectEqualStrings("令和7年", pl.markdown);
    }

    // F. Multi-digit tate-chu-yoko ("11", "15", "19", "23", trailing "25") + vert_idx reallocation safety.
    {
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        // Column 1 (right, x=300): Tm-stepped geometry matching repro_tcy_uaf2.pdf
        try tb.addVerticalText("令", 300.0, 760.0, 10.0, stream);
        try tb.addVerticalText("和", 300.0, 749.0, 10.0, stream);
        try tb.addHorizontalText("11", 295.0, 738.0, 10.0, stream);
        try tb.addVerticalText("年", 300.0, 727.0, 10.0, stream);
        try tb.addVerticalText("月", 300.0, 716.0, 10.0, stream);
        try tb.addVerticalText("日", 300.0, 705.0, 10.0, stream);
        try tb.addVerticalText("作", 300.0, 694.0, 10.0, stream);
        try tb.addHorizontalText("15", 295.0, 683.0, 10.0, stream);
        try tb.addVerticalText("成", 300.0, 672.0, 10.0, stream);
        try tb.addVerticalText("済", 300.0, 661.0, 10.0, stream);
        try tb.addVerticalText("令", 300.0, 650.0, 10.0, stream);
        try tb.addVerticalText("和", 300.0, 639.0, 10.0, stream);
        try tb.addHorizontalText("19", 295.0, 628.0, 10.0, stream);
        try tb.addVerticalText("年", 300.0, 617.0, 10.0, stream);
        try tb.addVerticalText("月", 300.0, 606.0, 10.0, stream);
        try tb.addVerticalText("日", 300.0, 595.0, 10.0, stream);
        try tb.addVerticalText("作", 300.0, 584.0, 10.0, stream);
        // Non-contiguous reverse-emitted horizontal glyphs ("3" then "2" at x=295)
        try tb.addHorizontalText("3", 300.0, 573.0, 10.0, stream);
        try tb.addHorizontalText("2", 295.0, 573.0, 10.0, stream);
        try tb.addVerticalText("成", 300.0, 562.0, 10.0, stream);
        try tb.addVerticalText("済", 300.0, 551.0, 10.0, stream);
        try tb.addHorizontalText("25", 295.0, 540.0, 10.0, stream);

        // Column 2 (left, x=150): 14 additional TCY clusters to force multiple vert_idx reallocations
        var col2_y: f32 = 760.0;
        for (0..14) |_| {
            try tb.addVerticalText("第", 150.0, col2_y, 10.0, stream);
            try tb.addHorizontalText("12", 145.0, col2_y - 11.0, 10.0, stream);
            try tb.addVerticalText("条", 150.0, col2_y - 22.0, 10.0, stream);
            col2_y -= 36.0;
        }

        const tape = tb.build();
        var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 400, 800 }, &tape);
        defer pl.deinit(gpa);
        try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
        try std.testing.expect(std.mem.startsWith(u8, pl.markdown, "令和11年月日作15成済令和19年月日作23成済25"));
        try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "第12条") != null);
    }
}

test "layout keeps negative-X advance runs in logical order" {
    const gpa = std.testing.allocator;
    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    const stream = core.ObjRef{ .num = 1, .gen = 0 };
    const word = "RotatedText";
    var x: f32 = 200.0;
    for (word) |ch| {
        const buf = [_]u8{ch};
        const adv: f32 = 6.0;
        const off: u32 = @intCast(tb.utf8.items.len);
        try tb.utf8.appendSlice(gpa, &buf);
        try tb.glyphs.append(gpa, .{
            .bbox = .{ x - adv, 718.0, x, 730.0 },
            .origin_x = x,
            .origin_y = 720.0,
            .end_x = x - adv,
            .end_y = 720.0,
            .font_size = 12.0,
            .space_width = 3.0,
            .utf8_offset = off,
            .utf8_len = 1,
            .source_stream = stream,
            .writing_mode = 0,
            .flags = 0,
        });
        tb.non_ws_count += 1;
        x -= adv;
    }

    const tape = tb.build();
    var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer pl.deinit(gpa);
    try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
    try std.testing.expectEqualStrings("RotatedText", std.mem.trim(u8, pl.markdown, " \n"));
}

test "layout separates overlapping text layers from distinct source streams" {
    const gpa = std.testing.allocator;
    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    try tb.addHorizontalText("Hidden text", 72.0, 720.0, 12.0, .{ .num = 4, .gen = 0 });
    try tb.addHorizontalText("AP text", 72.0, 720.0, 12.0, .{ .num = 7, .gen = 0 });

    const tape = tb.build();
    var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer pl.deinit(gpa);
    try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
    try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "Hidden text") != null);
    try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "AP text") != null);
}

test "layout keeps borderless 2-column equal-width prose as prose not a table" {
    const gpa = std.testing.allocator;
    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    const s = core.ObjRef{ .num = 1, .gen = 0 };
    try tb.addHorizontalText("Left Line 1", 72.0, 720.0, 12.0, s);
    try tb.addHorizontalText("Left Line 2", 72.0, 706.0, 12.0, s);
    try tb.addHorizontalText("Left Line 3", 72.0, 692.0, 12.0, s);
    try tb.addHorizontalText("Right Line 1", 320.0, 720.0, 12.0, s);
    try tb.addHorizontalText("Right Line 2", 320.0, 706.0, 12.0, s);
    try tb.addHorizontalText("Right Line 3", 320.0, 692.0, 12.0, s);

    const tape = tb.build();
    var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer pl.deinit(gpa);
    try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
    try std.testing.expect(std.mem.indexOfScalar(u8, pl.markdown, '|') == null);
}

test "layout separates parallel 45-degree diagonal watermark lines" {
    const gpa = std.testing.allocator;
    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    const s = core.ObjRef{ .num = 1, .gen = 0 };
    const line1 = "SANDBOX";
    const line2 = "watermark";
    const step: f32 = 8.0;
    for (line1, 0..) |ch, idx| {
        const off: u32 = @intCast(tb.utf8.items.len);
        try tb.utf8.append(gpa, ch);
        const x = 100.0 + @as(f32, @floatFromInt(idx)) * step;
        const y = 200.0 + @as(f32, @floatFromInt(idx)) * step;
        try tb.glyphs.append(gpa, .{
            .bbox = .{ x, y, x + step, y + step },
            .origin_x = x,
            .origin_y = y,
            .end_x = x + step,
            .end_y = y + step,
            .font_size = 12.0,
            .space_width = 3.0,
            .utf8_offset = off,
            .utf8_len = 1,
            .source_stream = s,
            .writing_mode = 0,
            .flags = 0,
        });
    }
    for (line2, 0..) |ch, idx| {
        const off: u32 = @intCast(tb.utf8.items.len);
        try tb.utf8.append(gpa, ch);
        const x = 100.0 + @as(f32, @floatFromInt(idx)) * step;
        const y = 240.0 + @as(f32, @floatFromInt(idx)) * step;
        try tb.glyphs.append(gpa, .{
            .bbox = .{ x, y, x + step, y + step },
            .origin_x = x,
            .origin_y = y,
            .end_x = x + step,
            .end_y = y + step,
            .font_size = 12.0,
            .space_width = 3.0,
            .utf8_offset = off,
            .utf8_len = 1,
            .source_stream = s,
            .writing_mode = 0,
            .flags = 0,
        });
    }

    const tape = tb.build();
    var pl = try analyzePage(gpa, core.PageIndex.fromInt(0), .{ 0, 0, 612, 792 }, &tape);
    defer pl.deinit(gpa);
    try assertGroundedSpanInvariants(&pl, core.PageIndex.fromInt(0));
    try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "SANDBOX") != null);
    try std.testing.expect(std.mem.indexOf(u8, pl.markdown, "watermark") != null);
}
