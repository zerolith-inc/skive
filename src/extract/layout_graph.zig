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
        for (self.blocks) |blk| {
            if (blk.text.len > 0) gpa.free(blk.text);
            if (blk.table) |tbl| {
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
// Internal spatial & graph types (arena-backed, zero OS deps, wasm32-safe)
// =============================================================================

const HRule = struct {
    x0: f32,
    x1: f32,
    y: f32,
    thickness: f32,
};

const VRule = struct {
    x: f32,
    y0: f32,
    y1: f32,
    thickness: f32,
};

const RuleIndex = struct {
    h_rules: []const HRule = &.{},
    v_rules: []const VRule = &.{},

    fn build(arena: std.mem.Allocator, raw_rules: []const RuleSeg) std.mem.Allocator.Error!RuleIndex {
        if (raw_rules.len == 0) return .{};

        var hs: std.ArrayListUnmanaged(HRule) = .empty;
        var vs: std.ArrayListUnmanaged(VRule) = .empty;

        for (raw_rules) |r| {
            if (!isFinite(r.x0) or !isFinite(r.y0) or !isFinite(r.x1) or !isFinite(r.y1)) continue;
            const dx = @abs(r.x1 - r.x0);
            const dy = @abs(r.y1 - r.y0);
            if (r.is_horizontal or dx >= dy) {
                if (dx < 2.0) continue;
                try hs.append(arena, .{
                    .x0 = @min(r.x0, r.x1),
                    .x1 = @max(r.x0, r.x1),
                    .y = 0.5 * (r.y0 + r.y1),
                    .thickness = r.thickness,
                });
            } else {
                if (dy < 2.0) continue;
                try vs.append(arena, .{
                    .x = 0.5 * (r.x0 + r.x1),
                    .y0 = @min(r.y0, r.y1),
                    .y1 = @max(r.y0, r.y1),
                    .thickness = r.thickness,
                });
            }
        }

        // Sort & merge collinear overlapping/adjacent horizontal rules.
        std.mem.sort(HRule, hs.items, {}, struct {
            fn lessThan(_: void, a: HRule, b: HRule) bool {
                if (a.y != b.y) return a.y < b.y;
                return a.x0 < b.x0;
            }
        }.lessThan);

        var merged_h: std.ArrayListUnmanaged(HRule) = .empty;
        for (hs.items) |cur| {
            var did_merge = false;
            var back: usize = merged_h.items.len;
            while (back > 0) {
                back -= 1;
                const prev = &merged_h.items[back];
                if (cur.y - prev.y > 2.0) break;
                if (cur.x0 <= prev.x1 + 3.0 and cur.x1 >= prev.x0 - 3.0) {
                    prev.x0 = @min(prev.x0, cur.x0);
                    prev.x1 = @max(prev.x1, cur.x1);
                    prev.y = 0.5 * (prev.y + cur.y);
                    prev.thickness = @max(prev.thickness, cur.thickness);
                    did_merge = true;
                    break;
                }
            }
            if (!did_merge) try merged_h.append(arena, cur);
        }
        std.mem.sort(HRule, merged_h.items, {}, struct {
            fn lessThan(_: void, a: HRule, b: HRule) bool {
                if (a.y != b.y) return a.y < b.y;
                return a.x0 < b.x0;
            }
        }.lessThan);

        // Sort & merge collinear overlapping/adjacent vertical rules.
        std.mem.sort(VRule, vs.items, {}, struct {
            fn lessThan(_: void, a: VRule, b: VRule) bool {
                if (a.x != b.x) return a.x < b.x;
                return a.y0 < b.y0;
            }
        }.lessThan);

        var merged_v: std.ArrayListUnmanaged(VRule) = .empty;
        for (vs.items) |cur| {
            var did_merge = false;
            var back: usize = merged_v.items.len;
            while (back > 0) {
                back -= 1;
                const prev = &merged_v.items[back];
                if (cur.x - prev.x > 2.0) break;
                if (cur.y0 <= prev.y1 + 3.0 and cur.y1 >= prev.y0 - 3.0) {
                    prev.y0 = @min(prev.y0, cur.y0);
                    prev.y1 = @max(prev.y1, cur.y1);
                    prev.x = 0.5 * (prev.x + cur.x);
                    prev.thickness = @max(prev.thickness, cur.thickness);
                    did_merge = true;
                    break;
                }
            }
            if (!did_merge) try merged_v.append(arena, cur);
        }
        std.mem.sort(VRule, merged_v.items, {}, struct {
            fn lessThan(_: void, a: VRule, b: VRule) bool {
                if (a.x != b.x) return a.x < b.x;
                return a.y0 < b.y0;
            }
        }.lessThan);

        return .{
            .h_rules = merged_h.items,
            .v_rules = merged_v.items,
        };
    }

    fn lowerBoundH(self: *const RuleIndex, y: f32) usize {
        var lo: usize = 0;
        var hi: usize = self.h_rules.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.h_rules[mid].y < y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn lowerBoundV(self: *const RuleIndex, x: f32) usize {
        var lo: usize = 0;
        var hi: usize = self.v_rules.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.v_rules[mid].x < x) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Returns true if a horizontal or vertical rule wall separates bounding boxes `a` and `b`.
    fn crossesWall(self: *const RuleIndex, a: [4]f32, b: [4]f32) bool {
        if (self.h_rules.len == 0 and self.v_rules.len == 0) return false;

        const acx = 0.5 * (a[0] + a[2]);
        const acy = 0.5 * (a[1] + a[3]);
        const bcx = 0.5 * (b[0] + b[2]);
        const bcy = 0.5 * (b[1] + b[3]);

        // 1. Check horizontal rules intersecting center-to-center segment.
        if (self.h_rules.len > 0) {
            const y_lo = @min(acy, bcy);
            const y_hi = @max(acy, bcy);
            if (y_hi - y_lo > 0.25) {
                var idx = self.lowerBoundH(y_lo);
                while (idx < self.h_rules.len) : (idx += 1) {
                    const hr = self.h_rules[idx];
                    if (hr.y > y_hi) break;
                    const t = (hr.y - acy) / (bcy - acy);
                    const ix = acx + t * (bcx - acx);
                    if (ix >= hr.x0 - 1.5 and ix <= hr.x1 + 1.5) return true;
                }
            }
        }

        // 2. Check vertical rules intersecting center-to-center segment.
        if (self.v_rules.len > 0) {
            const x_lo = @min(acx, bcx);
            const x_hi = @max(acx, bcx);
            if (x_hi - x_lo > 0.25) {
                var idx = self.lowerBoundV(x_lo);
                while (idx < self.v_rules.len) : (idx += 1) {
                    const vr = self.v_rules[idx];
                    if (vr.x > x_hi) break;
                    const t = (vr.x - acx) / (bcx - acx);
                    const iy = acy + t * (bcy - acy);
                    if (iy >= vr.y0 - 1.5 and iy <= vr.y1 + 1.5) return true;
                }
            }
        }

        return false;
    }

    /// Returns true if a vertical rule lies between horizontal boxes `left` and `right`.
    fn hasVerticalWallBetween(self: *const RuleIndex, left: [4]f32, right: [4]f32) bool {
        if (self.v_rules.len == 0) return false;
        const x_lo = @min(left[2], right[0]) - 1.5;
        const x_hi = @max(left[2], right[0]) + 1.5;
        const y_lo = @min(left[1], right[1]);
        const y_hi = @max(left[3], right[3]);
        var idx = self.lowerBoundV(x_lo);
        while (idx < self.v_rules.len) : (idx += 1) {
            const vr = self.v_rules[idx];
            if (vr.x > x_hi) break;
            const ov = @min(vr.y1, y_hi) - @max(vr.y0, y_lo);
            if (ov > 1.0) return true;
        }
        return false;
    }

    /// Returns true if any horizontal rule spans across `[x0, x1]` within `[y_lo, y_hi]`.
    fn hasHorizontalRuleInRange(self: *const RuleIndex, x0: f32, x1: f32, y_lo: f32, y_hi: f32) bool {
        if (self.h_rules.len == 0) return false;
        const target_w = x1 - x0;
        if (target_w <= 1.0) return false;
        var idx = self.lowerBoundH(y_lo);
        while (idx < self.h_rules.len) : (idx += 1) {
            const hr = self.h_rules[idx];
            if (hr.y > y_hi) break;
            const ov = @min(hr.x1, x1) - @max(hr.x0, x0);
            if (ov >= target_w * 0.65) return true;
        }
        return false;
    }
};

/// Flat CSR 2D uniform spatial grid for O(1) expected neighbor queries.
const SpatialGrid = struct {
    min_x: f32,
    min_y: f32,
    inv_cell: f32,
    nx: u32,
    ny: u32,
    starts: []u32,
    items: []u32,

    fn build(
        arena: std.mem.Allocator,
        bboxes: []const [4]f32,
        cell_size: f32,
    ) std.mem.Allocator.Error!SpatialGrid {
        if (bboxes.len == 0) {
            return .{
                .min_x = 0,
                .min_y = 0,
                .inv_cell = 1.0,
                .nx = 1,
                .ny = 1,
                .starts = &.{},
                .items = &.{},
            };
        }

        var min_x: f32 = bboxes[0][0];
        var min_y: f32 = bboxes[0][1];
        var max_x: f32 = bboxes[0][2];
        var max_y: f32 = bboxes[0][3];
        for (bboxes[1..]) |b| {
            if (b[0] < min_x) min_x = b[0];
            if (b[1] < min_y) min_y = b[1];
            if (b[2] > max_x) max_x = b[2];
            if (b[3] > max_y) max_y = b[3];
        }

        const safe_cell = @max(cell_size, 8.0);
        const span_x = @max(max_x - min_x, 1.0);
        const span_y = @max(max_y - min_y, 1.0);
        const raw_nx: u32 = @intFromFloat(@ceil(span_x / safe_cell));
        const raw_ny: u32 = @intFromFloat(@ceil(span_y / safe_cell));
        const nx: u32 = @max(@as(u32, 1), @min(raw_nx, 128));
        const ny: u32 = @max(@as(u32, 1), @min(raw_ny, 128));
        const eff_cell = @max(safe_cell, @max(span_x / @as(f32, @floatFromInt(nx)), span_y / @as(f32, @floatFromInt(ny))));
        const inv_cell = 1.0 / eff_cell;
        const total_cells: usize = @as(usize, nx) * @as(usize, ny);

        const counts = try arena.alloc(u32, total_cells);
        @memset(counts, 0);

        for (bboxes) |b| {
            const cx = 0.5 * (b[0] + b[2]);
            const cy = 0.5 * (b[1] + b[3]);
            const gx = coordToCell(cx, min_x, inv_cell, nx);
            const gy = coordToCell(cy, min_y, inv_cell, ny);
            counts[@as(usize, gy) * nx + gx] += 1;
        }

        const starts = try arena.alloc(u32, total_cells + 1);
        var acc: u32 = 0;
        for (0..total_cells) |c| {
            starts[c] = acc;
            acc += counts[c];
        }
        starts[total_cells] = acc;

        const items = try arena.alloc(u32, bboxes.len);
        const cursor = try arena.alloc(u32, total_cells);
        @memcpy(cursor, starts[0..total_cells]);

        for (bboxes, 0..) |b, i| {
            const cx = 0.5 * (b[0] + b[2]);
            const cy = 0.5 * (b[1] + b[3]);
            const gx = coordToCell(cx, min_x, inv_cell, nx);
            const gy = coordToCell(cy, min_y, inv_cell, ny);
            const cell_idx = @as(usize, gy) * nx + gx;
            items[cursor[cell_idx]] = @intCast(i);
            cursor[cell_idx] += 1;
        }

        return .{
            .min_x = min_x,
            .min_y = min_y,
            .inv_cell = inv_cell,
            .nx = nx,
            .ny = ny,
            .starts = starts,
            .items = items,
        };
    }

    inline fn coordToCell(v: f32, min_v: f32, inv_cell: f32, n: u32) u32 {
        if (v <= min_v) return 0;
        const raw: u32 = @intFromFloat(@floor((v - min_v) * inv_cell));
        return if (raw >= n) n - 1 else raw;
    }

    inline fn cellSlice(self: *const SpatialGrid, gx: u32, gy: u32) []const u32 {
        const idx = @as(usize, gy) * self.nx + gx;
        return self.items[self.starts[idx]..self.starts[idx + 1]];
    }

    inline fn rangeX(self: *const SpatialGrid, x0: f32, x1: f32) [2]u32 {
        return .{
            coordToCell(x0, self.min_x, self.inv_cell, self.nx),
            coordToCell(x1, self.min_x, self.inv_cell, self.nx),
        };
    }

    inline fn rangeY(self: *const SpatialGrid, y0: f32, y1: f32) [2]u32 {
        return .{
            coordToCell(y0, self.min_y, self.inv_cell, self.ny),
            coordToCell(y1, self.min_y, self.inv_cell, self.ny),
        };
    }
};

const UnionFind = struct {
    parent: []u32,

    fn init(arena: std.mem.Allocator, n: usize) std.mem.Allocator.Error!UnionFind {
        const p = try arena.alloc(u32, n);
        for (0..n) |i| p[i] = @intCast(i);
        return .{ .parent = p };
    }

    fn find(self: *UnionFind, x: u32) u32 {
        var r = x;
        while (self.parent[r] != r) {
            self.parent[r] = self.parent[self.parent[r]];
            r = self.parent[r];
        }
        return r;
    }

    fn unite(self: *UnionFind, a: u32, b: u32) void {
        const ra = self.find(a);
        const rb = self.find(b);
        if (ra != rb) {
            if (ra < rb) self.parent[rb] = ra else self.parent[ra] = rb;
        }
    }
};

const WordNode = struct {
    bbox: [4]f32,
    baseline_y: f32,
    font_size: f32,
    space_width: f32,
    writing_mode: u8,
    source_stream: core.ObjRef,
    text: []const u8,
    glyph_count: u32,
    claimed: bool = false,
};

const LineNode = struct {
    bbox: [4]f32,
    font_size: f32,
    writing_mode: u8,
    source_stream: core.ObjRef,
    text: []const u8,
    word_count: u32,
    claimed: bool = false,
};

const InternalCell = struct {
    row: u16,
    col: u16,
    row_span: u16,
    col_span: u16,
    text: []const u8,
    bbox: [4]f32,
    source_stream: core.ObjRef,
};

const InternalTable = struct {
    bbox: [4]f32,
    rows: u16,
    cols: u16,
    cells: []const InternalCell,
    source_stream: core.ObjRef,
};

const InternalTextBlock = struct {
    kind: BlockKind,
    heading_level: u8,
    bbox: [4]f32,
    writing_mode: u8,
    source_stream: core.ObjRef,
    lines: []const u32, // indices into LineNode slice
};

const BlockItem = union(enum) {
    text_block: InternalTextBlock,
    table: InternalTable,

    fn bbox(self: BlockItem) [4]f32 {
        return switch (self) {
            .text_block => |tb| tb.bbox,
            .table => |tbl| tbl.bbox,
        };
    }

    fn sourceStream(self: BlockItem) core.ObjRef {
        return switch (self) {
            .text_block => |tb| tb.source_stream,
            .table => |tbl| tbl.source_stream,
        };
    }
};

// =============================================================================
// Entry Point: Candidate 3B Bottom-Up Proximity Visibility Graph
// =============================================================================

/// Candidate 3B: Bottom-Up Docstrum/Voronoi Proximity Visibility Graph layout and table detector.
pub fn analyzePage(
    gpa: std.mem.Allocator,
    page_idx: core.PageIndex,
    page_box: [4]f32,
    tape: *const PageTape,
) std.mem.Allocator.Error!PageLayout {
    const triage = tape.computeTriage();
    if (tape.glyphs.len == 0) {
        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = &.{},
            .markdown = &.{},
            .spans = &.{},
        };
    }

    var scratch_arena = std.heap.ArenaAllocator.init(gpa);
    defer scratch_arena.deinit();
    const arena = scratch_arena.allocator();

    const norm_box = normalizePageBox(page_box, tape);
    const page_w = @max(norm_box[2] - norm_box[0], 1.0);

    // 1. Build fast O(log R) sorted/merged horizontal & vertical RuleSeg spatial index.
    const rule_index = try RuleIndex.build(arena, tape.rules);

    // 2. Assemble adjacent glyphs into horizontal & vertical WordNodes (rule-pruned).
    const words = try buildWordNodes(arena, tape, &rule_index);
    if (words.len == 0) {
        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = &.{},
            .markdown = &.{},
            .spans = &.{},
        };
    }

    const body_fs = computeMedianFontSize(arena, words);

    // 3. Detect ruled tables directly from connected RuleSeg lattice subgraphs (with row_span/col_span).
    var detected_tables: std.ArrayListUnmanaged(InternalTable) = .empty;
    try detectRuledTables(arena, &rule_index, words, &detected_tables);

    // 4. Build bottom-up nearest-neighbor visibility graph on remaining WordNodes and form LineNodes.
    const lines = try buildLineNodes(arena, words, &rule_index, body_fs, page_w);

    // 5. Detect borderless 2D aligned-column tables (3+ rows, 2+ columns) from horizontal LineNodes.
    try detectBorderlessTables(arena, lines, &rule_index, page_w, &detected_tables);

    // 6. Cluster remaining unclaimed LineNodes into coherent TextBlocks via proximity visibility graph.
    const text_blocks = try clusterLinesToBlocks(arena, lines, &rule_index, body_fs);

    // 7. Combine TextBlocks + Tables and sort via topological reading-order DAG.
    var all_items: std.ArrayListUnmanaged(BlockItem) = .empty;
    try all_items.ensureTotalCapacity(arena, text_blocks.len + detected_tables.items.len);
    for (text_blocks) |tb| {
        all_items.appendAssumeCapacity(.{ .text_block = tb });
    }
    for (detected_tables.items) |tbl| {
        all_items.appendAssumeCapacity(.{ .table = tbl });
    }

    if (all_items.items.len == 0) {
        return .{
            .page = page_idx,
            .triage = triage,
            .blocks = &.{},
            .markdown = &.{},
            .spans = &.{},
        };
    }

    const is_vertical_page = isVerticalDominant(words);
    const ordered_indices = try sortBlocksTopological(arena, all_items.items, is_vertical_page);

    // 8. Emit final GFM Markdown, GroundedSpans, and owned LayoutBlocks into `gpa`.
    return try materializePageLayout(
        gpa,
        arena,
        page_idx,
        triage,
        norm_box,
        all_items.items,
        ordered_indices,
        lines,
    );
}

// =============================================================================
// Step 1: WordNode Assembly (O(N log N) sweep with rule-wall pruning)
// =============================================================================

const IndexedGlyph = struct {
    idx: u32,
    bbox: [4]f32,
    origin_y: f32,
    font_size: f32,
    space_width: f32,
};

const WordBuilder = struct {
    bbox: [4]f32,
    baseline_y: f32,
    font_size: f32,
    space_width: f32,
    writing_mode: u8,
    source_stream: core.ObjRef,
    glyph_indices: std.ArrayListUnmanaged(u32) = .empty,
};

fn buildWordNodes(
    arena: std.mem.Allocator,
    tape: *const PageTape,
    rule_index: *const RuleIndex,
) std.mem.Allocator.Error![]WordNode {
    var horiz: std.ArrayListUnmanaged(IndexedGlyph) = .empty;
    var vert: std.ArrayListUnmanaged(IndexedGlyph) = .empty;
    var fs_sum: f64 = 0.0;
    var fs_cnt: usize = 0;

    for (tape.glyphs, 0..) |q, i| {
        if (q.utf8_len == 0) continue;
        if ((q.flags & GlyphFlags.bit_whitespace) != 0) continue;
        const slice = q.utf8Slice(tape.utf8_bytes);
        if (isAllWhitespace(slice)) continue;
        if (!isFiniteRect(q.bbox)) continue;

        const norm_b = [4]f32{
            @min(q.bbox[0], q.bbox[2]),
            @min(q.bbox[1], q.bbox[3]),
            @max(q.bbox[0], q.bbox[2]),
            @max(q.bbox[1], q.bbox[3]),
        };
        const fs = if (q.font_size > 0.5 and isFinite(q.font_size))
            q.font_size
        else
            @max(norm_b[3] - norm_b[1], 8.0);
        const sw = if (q.space_width > 0.1 and isFinite(q.space_width))
            q.space_width
        else
            fs * 0.28;

        fs_sum += fs;
        fs_cnt += 1;

        const ig = IndexedGlyph{
            .idx = @intCast(i),
            .bbox = norm_b,
            .origin_y = if (isFinite(q.origin_y) and q.origin_y != 0.0) q.origin_y else norm_b[1],
            .font_size = fs,
            .space_width = sw,
        };
        if (q.writing_mode == 1) {
            try vert.append(arena, ig);
        } else {
            try horiz.append(arena, ig);
        }
    }

    if (horiz.items.len == 0 and vert.items.len == 0) return &.{};
    const avg_fs: f32 = if (fs_cnt > 0) @floatCast(fs_sum / @as(f64, @floatFromInt(fs_cnt))) else 10.0;

    var builders: std.ArrayListUnmanaged(WordBuilder) = .empty;

    // Assemble horizontal words via x-ascending sweep + y-bucketed active tails.
    if (horiz.items.len > 0) {
        std.mem.sort(IndexedGlyph, horiz.items, {}, struct {
            fn lessThan(_: void, a: IndexedGlyph, b: IndexedGlyph) bool {
                if (a.bbox[0] != b.bbox[0]) return a.bbox[0] < b.bbox[0];
                return a.idx < b.idx;
            }
        }.lessThan);

        var min_y: f32 = horiz.items[0].bbox[1];
        var max_y: f32 = horiz.items[0].bbox[3];
        for (horiz.items[1..]) |g| {
            if (g.bbox[1] < min_y) min_y = g.bbox[1];
            if (g.bbox[3] > max_y) max_y = g.bbox[3];
        }
        const bucket_h = @max(avg_fs * 0.6, 4.0);
        const span_y = @max(max_y - min_y, 1.0);
        const raw_nb: usize = @intFromFloat(@ceil(span_y / bucket_h));
        const num_buckets = @max(@as(usize, 1), @min(raw_nb, 256));
        const eff_bh = @max(bucket_h, span_y / @as(f32, @floatFromInt(num_buckets)));
        const inv_bh = 1.0 / eff_bh;

        const buckets = try arena.alloc(std.ArrayListUnmanaged(u32), num_buckets);
        for (buckets) |*b| b.* = .empty;

        for (horiz.items) |g| {
            const g_cy = 0.5 * (g.bbox[1] + g.bbox[3]);
            const bi = coordBucket(g_cy, min_y, inv_bh, num_buckets);
            const b_lo = if (bi > 0) bi - 1 else 0;
            const b_hi = @min(bi + 1, num_buckets - 1);

            var best_w: ?u32 = null;
            var best_score: f32 = std.math.inf(f32);

            var b_idx = b_lo;
            while (b_idx <= b_hi) : (b_idx += 1) {
                for (buckets[b_idx].items) |w_id| {
                    const wb = &builders.items[w_id];
                    const max_fs = @max(wb.font_size, g.font_size);
                    const min_fs = @min(wb.font_size, g.font_size);
                    if (max_fs / @max(min_fs, 0.1) > 1.35) continue;

                    const dy_base = @abs(g.origin_y - wb.baseline_y);
                    const v_ov = @min(wb.bbox[3], g.bbox[3]) - @max(wb.bbox[1], g.bbox[1]);
                    const min_h = @max(@min(wb.bbox[3] - wb.bbox[1], g.bbox[3] - g.bbox[1]), 1.0);
                    if (dy_base > 0.45 * max_fs and v_ov < 0.45 * min_h) continue;

                    const gap = g.bbox[0] - wb.bbox[2];
                    const ref_space = @max(wb.space_width, g.space_width);
                    const space_thresh = @max(0.20 * max_fs, 0.35 * ref_space);
                    if (gap < -0.35 * max_fs or gap > space_thresh) continue;

                    if (rule_index.crossesWall(wb.bbox, g.bbox)) continue;

                    const score = @abs(gap) + dy_base * 0.5;
                    if (score < best_score) {
                        best_score = score;
                        best_w = w_id;
                    }
                }
            }

            if (best_w) |w_id| {
                const wb = &builders.items[w_id];
                try wb.glyph_indices.append(arena, g.idx);
                wb.bbox = unionRect(wb.bbox, g.bbox);
                wb.space_width = @max(wb.space_width, g.space_width);
            } else {
                const new_id: u32 = @intCast(builders.items.len);
                var wb = WordBuilder{
                    .bbox = g.bbox,
                    .baseline_y = g.origin_y,
                    .font_size = g.font_size,
                    .space_width = g.space_width,
                    .writing_mode = 0,
                    .source_stream = tape.glyphs[g.idx].source_stream,
                };
                try wb.glyph_indices.append(arena, g.idx);
                try builders.append(arena, wb);
                try buckets[bi].append(arena, new_id);
            }
        }
    }

    // Assemble vertical words/runs via y-descending sweep + x-bucketed active tails.
    if (vert.items.len > 0) {
        std.mem.sort(IndexedGlyph, vert.items, {}, struct {
            fn lessThan(_: void, a: IndexedGlyph, b: IndexedGlyph) bool {
                if (a.bbox[3] != b.bbox[3]) return a.bbox[3] > b.bbox[3];
                return a.idx < b.idx;
            }
        }.lessThan);

        var min_x: f32 = vert.items[0].bbox[0];
        var max_x: f32 = vert.items[0].bbox[2];
        for (vert.items[1..]) |g| {
            if (g.bbox[0] < min_x) min_x = g.bbox[0];
            if (g.bbox[2] > max_x) max_x = g.bbox[2];
        }
        const bucket_w = @max(avg_fs * 0.6, 4.0);
        const span_x = @max(max_x - min_x, 1.0);
        const raw_nb: usize = @intFromFloat(@ceil(span_x / bucket_w));
        const num_buckets = @max(@as(usize, 1), @min(raw_nb, 256));
        const eff_bw = @max(bucket_w, span_x / @as(f32, @floatFromInt(num_buckets)));
        const inv_bw = 1.0 / eff_bw;

        const buckets = try arena.alloc(std.ArrayListUnmanaged(u32), num_buckets);
        for (buckets) |*b| b.* = .empty;

        for (vert.items) |g| {
            const g_cx = 0.5 * (g.bbox[0] + g.bbox[2]);
            const bi = coordBucket(g_cx, min_x, inv_bw, num_buckets);
            const b_lo = if (bi > 0) bi - 1 else 0;
            const b_hi = @min(bi + 1, num_buckets - 1);

            var best_w: ?u32 = null;
            var best_score: f32 = std.math.inf(f32);

            var b_idx = b_lo;
            while (b_idx <= b_hi) : (b_idx += 1) {
                for (buckets[b_idx].items) |w_id| {
                    const wb = &builders.items[w_id];
                    const max_fs = @max(wb.font_size, g.font_size);
                    const min_fs = @min(wb.font_size, g.font_size);
                    if (max_fs / @max(min_fs, 0.1) > 1.35) continue;

                    const w_cx = 0.5 * (wb.bbox[0] + wb.bbox[2]);
                    const dx_c = @abs(g_cx - w_cx);
                    if (dx_c > 0.45 * max_fs) continue;

                    const gap = wb.bbox[1] - g.bbox[3];
                    if (gap < -0.35 * max_fs or gap > 0.55 * max_fs) continue;

                    if (rule_index.crossesWall(wb.bbox, g.bbox)) continue;

                    const score = @abs(gap) + dx_c * 0.5;
                    if (score < best_score) {
                        best_score = score;
                        best_w = w_id;
                    }
                }
            }

            if (best_w) |w_id| {
                const wb = &builders.items[w_id];
                try wb.glyph_indices.append(arena, g.idx);
                wb.bbox = unionRect(wb.bbox, g.bbox);
            } else {
                const new_id: u32 = @intCast(builders.items.len);
                var wb = WordBuilder{
                    .bbox = g.bbox,
                    .baseline_y = g.origin_y,
                    .font_size = g.font_size,
                    .space_width = g.space_width,
                    .writing_mode = 1,
                    .source_stream = tape.glyphs[g.idx].source_stream,
                };
                try wb.glyph_indices.append(arena, g.idx);
                try builders.append(arena, wb);
                try buckets[bi].append(arena, new_id);
            }
        }
    }

    // Materialize final WordNode slice with concatenated UTF-8 text.
    const words = try arena.alloc(WordNode, builders.items.len);
    for (builders.items, 0..) |wb, wi| {
        var total_len: usize = 0;
        for (wb.glyph_indices.items) |gi| {
            total_len += tape.glyphs[gi].utf8_len;
        }
        const buf = try arena.alloc(u8, total_len);
        var pos: usize = 0;
        for (wb.glyph_indices.items) |gi| {
            const s = tape.glyphs[gi].utf8Slice(tape.utf8_bytes);
            @memcpy(buf[pos .. pos + s.len], s);
            pos += s.len;
        }
        words[wi] = .{
            .bbox = wb.bbox,
            .baseline_y = wb.baseline_y,
            .font_size = wb.font_size,
            .space_width = wb.space_width,
            .writing_mode = wb.writing_mode,
            .source_stream = wb.source_stream,
            .text = buf,
            .glyph_count = @intCast(wb.glyph_indices.items.len),
            .claimed = false,
        };
    }

    return words;
}

// =============================================================================
// Step 2: Ruled Table Detection from Connected RuleSeg Lattice Subgraphs
// =============================================================================

fn detectRuledTables(
    arena: std.mem.Allocator,
    rule_index: *const RuleIndex,
    words: []WordNode,
    out_tables: *std.ArrayListUnmanaged(InternalTable),
) std.mem.Allocator.Error!void {
    const nh = rule_index.h_rules.len;
    const nv = rule_index.v_rules.len;
    if (nh < 2 or nv < 2) return;

    const total = nh + nv;
    var uf = try UnionFind.init(arena, total);
    const tol: f32 = 4.0;

    // Connect intersecting/touching horizontal and vertical rules via O(R log R) binary search.
    for (rule_index.h_rules, 0..) |hr, hi| {
        var vi = rule_index.lowerBoundV(hr.x0 - tol);
        while (vi < nv) : (vi += 1) {
            const vr = rule_index.v_rules[vi];
            if (vr.x > hr.x1 + tol) break;
            if (hr.y >= vr.y0 - tol and hr.y <= vr.y1 + tol) {
                uf.unite(@intCast(hi), @intCast(nh + vi));
            }
        }
    }

    // Group rule indices by component root.
    var comp_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var comp_h: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
    var comp_v: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;

    for (0..nh) |hi| {
        const root = uf.find(@intCast(hi));
        const gop = try comp_map.getOrPut(arena, root);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(comp_h.items.len);
            try comp_h.append(arena, .empty);
            try comp_v.append(arena, .empty);
        }
        try comp_h.items[gop.value_ptr.*].append(arena, @intCast(hi));
    }
    for (0..nv) |vi| {
        const root = uf.find(@intCast(nh + vi));
        const gop = try comp_map.getOrPut(arena, root);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(comp_h.items.len);
            try comp_h.append(arena, .empty);
            try comp_v.append(arena, .empty);
        }
        try comp_v.items[gop.value_ptr.*].append(arena, @intCast(vi));
    }

    // Evaluate each connected rule subgraph as a potential ruled table.
    for (0..comp_h.items.len) |cid| {
        const h_ids = comp_h.items[cid].items;
        const v_ids = comp_v.items[cid].items;
        if (h_ids.len < 2 or v_ids.len < 2) continue;

        // Quantize unique X coordinates (ascending) and Y coordinates (descending top-to-bottom).
        var raw_xs: std.ArrayListUnmanaged(f32) = .empty;
        for (v_ids) |vi| try raw_xs.append(arena, rule_index.v_rules[vi].x);
        const xs = try deduplicateCoords(arena, raw_xs.items, 3.0, false);

        var raw_ys: std.ArrayListUnmanaged(f32) = .empty;
        for (h_ids) |hi| try raw_ys.append(arena, rule_index.h_rules[hi].y);
        const ys = try deduplicateCoords(arena, raw_ys.items, 3.0, true);

        // A 1x1 box (2 h_rules + 2 v_rules) is a callout/sidebar frame, NOT a table.
        if (xs.len < 3 or ys.len < 3) continue;
        const cols: usize = xs.len - 1;
        const rows: usize = ys.len - 1;
        if (rows * cols > 4096 or rows > std.math.maxInt(u16) or cols > std.math.maxInt(u16)) continue;

        // Detect merged cells (col_span / row_span) by testing whether internal walls exist.
        var cell_uf = try UnionFind.init(arena, rows * cols);

        // Horizontal adjacency: (r, c) <-> (r, c+1) separated by vertical line at xs[c+1] on [ys[r+1], ys[r]].
        for (0..rows) |r| {
            const y_top = ys[r];
            const y_bot = ys[r + 1];
            const h_span = y_top - y_bot;
            if (h_span <= 0.5) continue;
            for (0..cols - 1) |c| {
                const wall_x = xs[c + 1];
                if (!hasVerticalWallSegment(rule_index.v_rules, v_ids, wall_x, y_bot, y_top, h_span * 0.5)) {
                    cell_uf.unite(@intCast(r * cols + c), @intCast(r * cols + c + 1));
                }
            }
        }

        // Vertical adjacency: (r, c) <-> (r+1, c) separated by horizontal line at ys[r+1] on [xs[c], xs[c+1]].
        for (0..rows - 1) |r| {
            const wall_y = ys[r + 1];
            for (0..cols) |c| {
                const x_left = xs[c];
                const x_right = xs[c + 1];
                const w_span = x_right - x_left;
                if (w_span <= 0.5) continue;
                if (!hasHorizontalWallSegment(rule_index.h_rules, h_ids, wall_y, x_left, x_right, w_span * 0.5)) {
                    cell_uf.unite(@intCast(r * cols + c), @intCast((r + 1) * cols + c));
                }
            }
        }

        // Compute bounding (min_r, min_c, max_r, max_c) for each merged cell root.
        const CellMeta = struct {
            min_r: u16 = std.math.maxInt(u16),
            min_c: u16 = std.math.maxInt(u16),
            max_r: u16 = 0,
            max_c: u16 = 0,
            words: std.ArrayListUnmanaged(u32) = .empty,
        };

        var root_to_cell: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        var cell_metas: std.ArrayListUnmanaged(CellMeta) = .empty;
        const slot_to_cell = try arena.alloc(u32, rows * cols);

        for (0..rows) |r| {
            for (0..cols) |c| {
                const root = cell_uf.find(@intCast(r * cols + c));
                const gop = try root_to_cell.getOrPut(arena, root);
                if (!gop.found_existing) {
                    gop.value_ptr.* = @intCast(cell_metas.items.len);
                    try cell_metas.append(arena, .{});
                }
                const ci = gop.value_ptr.*;
                slot_to_cell[r * cols + c] = ci;
                const m = &cell_metas.items[ci];
                const ru: u16 = @intCast(r);
                const cu: u16 = @intCast(c);
                if (ru < m.min_r) m.min_r = ru;
                if (cu < m.min_c) m.min_c = cu;
                if (ru > m.max_r) m.max_r = ru;
                if (cu > m.max_c) m.max_c = cu;
            }
        }

        // Collect unclaimed WordNodes falling inside this ruled table's bounding box.
        const tbl_bbox = [4]f32{ xs[0], ys[rows], xs[cols], ys[0] };
        var captured_words: std.ArrayListUnmanaged(u32) = .empty;

        for (words, 0..) |w, wi| {
            if (w.claimed) continue;
            const cx = 0.5 * (w.bbox[0] + w.bbox[2]);
            const cy = 0.5 * (w.bbox[1] + w.bbox[3]);
            if (cx < tbl_bbox[0] - 2.0 or cx > tbl_bbox[2] + 2.0 or cy < tbl_bbox[1] - 2.0 or cy > tbl_bbox[3] + 2.0) {
                continue;
            }
            const c_idx = findIntervalAsc(xs, cx) orelse continue;
            const r_idx = findIntervalDesc(ys, cy) orelse continue;
            const ci = slot_to_cell[r_idx * cols + c_idx];
            try cell_metas.items[ci].words.append(arena, @intCast(wi));
            try captured_words.append(arena, @intCast(wi));
        }

        // Validate table has meaningful populated cells across >= 2 columns or >= 2 rows.
        var pop_cells: usize = 0;
        var col_mask: u64 = 0;
        var row_mask: u64 = 0;
        for (cell_metas.items) |m| {
            if (m.words.items.len > 0) {
                pop_cells += 1;
                if (m.min_c < 64) col_mask |= (@as(u64, 1) << @intCast(m.min_c));
                if (m.min_r < 64) row_mask |= (@as(u64, 1) << @intCast(m.min_r));
            }
        }
        if (pop_cells < 2 or (@popCount(col_mask) < 2 and @popCount(row_mask) < 2)) continue;

        // Claim captured words and emit InternalCells sorted by (row, col).
        for (captured_words.items) |wi| {
            words[wi].claimed = true;
        }

        var cells_out: std.ArrayListUnmanaged(InternalCell) = .empty;
        try cells_out.ensureTotalCapacity(arena, cell_metas.items.len);
        var tbl_stream = core.ObjRef.init(0, 0);
        var has_stream = false;

        for (cell_metas.items) |m| {
            const cell_bbox = [4]f32{
                xs[m.min_c],
                ys[@as(usize, m.max_r) + 1],
                xs[@as(usize, m.max_c) + 1],
                ys[m.min_r],
            };
            const text = try assembleWordsText(arena, words, m.words.items);
            const cell_stream = if (m.words.items.len > 0) words[m.words.items[0]].source_stream else core.ObjRef.init(0, 0);
            if (!has_stream and m.words.items.len > 0) {
                tbl_stream = cell_stream;
                has_stream = true;
            }
            cells_out.appendAssumeCapacity(.{
                .row = m.min_r,
                .col = m.min_c,
                .row_span = m.max_r - m.min_r + 1,
                .col_span = m.max_c - m.min_c + 1,
                .text = text,
                .bbox = cell_bbox,
                .source_stream = cell_stream,
            });
        }

        std.mem.sort(InternalCell, cells_out.items, {}, struct {
            fn lessThan(_: void, a: InternalCell, b: InternalCell) bool {
                if (a.row != b.row) return a.row < b.row;
                return a.col < b.col;
            }
        }.lessThan);

        try out_tables.append(arena, .{
            .bbox = tbl_bbox,
            .rows = @intCast(rows),
            .cols = @intCast(cols),
            .cells = cells_out.items,
            .source_stream = tbl_stream,
        });
    }
}

fn hasVerticalWallSegment(v_rules: []const VRule, v_ids: []const u32, x: f32, y0: f32, y1: f32, min_cov: f32) bool {
    var cov: f32 = 0.0;
    for (v_ids) |vi| {
        const vr = v_rules[vi];
        if (@abs(vr.x - x) > 3.5) continue;
        const ov = @min(vr.y1, y1) - @max(vr.y0, y0);
        if (ov > 0.0) cov += ov;
    }
    return cov >= min_cov;
}

fn hasHorizontalWallSegment(h_rules: []const HRule, h_ids: []const u32, y: f32, x0: f32, x1: f32, min_cov: f32) bool {
    var cov: f32 = 0.0;
    for (h_ids) |hi| {
        const hr = h_rules[hi];
        if (@abs(hr.y - y) > 3.5) continue;
        const ov = @min(hr.x1, x1) - @max(hr.x0, x0);
        if (ov > 0.0) cov += ov;
    }
    return cov >= min_cov;
}

fn deduplicateCoords(arena: std.mem.Allocator, vals: []f32, tol: f32, descending: bool) std.mem.Allocator.Error![]f32 {
    if (vals.len == 0) return &.{};
    if (descending) {
        std.mem.sort(f32, vals, {}, struct {
            fn gt(_: void, a: f32, b: f32) bool {
                return a > b;
            }
        }.gt);
    } else {
        std.mem.sort(f32, vals, {}, struct {
            fn lt(_: void, a: f32, b: f32) bool {
                return a < b;
            }
        }.lt);
    }
    var out: std.ArrayListUnmanaged(f32) = .empty;
    var sum: f32 = vals[0];
    var cnt: f32 = 1.0;
    var anchor: f32 = vals[0];
    for (vals[1..]) |v| {
        if (@abs(v - anchor) <= tol) {
            sum += v;
            cnt += 1.0;
        } else {
            try out.append(arena, sum / cnt);
            anchor = v;
            sum = v;
            cnt = 1.0;
        }
    }
    try out.append(arena, sum / cnt);
    return out.items;
}

fn findIntervalAsc(coords: []const f32, v: f32) ?usize {
    if (coords.len < 2) return null;
    if (v < coords[0] - 2.0 or v > coords[coords.len - 1] + 2.0) return null;
    var lo: usize = 0;
    var hi: usize = coords.len - 1;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (coords[mid] <= v) lo = mid else hi = mid;
    }
    return lo;
}

fn findIntervalDesc(coords: []const f32, v: f32) ?usize {
    if (coords.len < 2) return null;
    if (v > coords[0] + 2.0 or v < coords[coords.len - 1] - 2.0) return null;
    var lo: usize = 0;
    var hi: usize = coords.len - 1;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (coords[mid] >= v) lo = mid else hi = mid;
    }
    return lo;
}

// =============================================================================
// Step 3: Nearest-Neighbor Visibility Graph -> LineNode Assembly
// =============================================================================

fn buildLineNodes(
    arena: std.mem.Allocator,
    words: []WordNode,
    rule_index: *const RuleIndex,
    body_fs: f32,
    page_w: f32,
) std.mem.Allocator.Error![]LineNode {
    var active_ids: std.ArrayListUnmanaged(u32) = .empty;
    for (words, 0..) |w, i| {
        if (!w.claimed) try active_ids.append(arena, @intCast(i));
    }
    const n = active_ids.items.len;
    if (n == 0) return &.{};

    const bboxes = try arena.alloc([4]f32, n);
    for (active_ids.items, 0..) |wi, i| {
        bboxes[i] = words[wi].bbox;
    }

    const cell_s = std.math.clamp(body_fs * 2.5, 16.0, 64.0);
    const grid = try SpatialGrid.build(arena, bboxes, cell_s);

    // Nearest visible right neighbor (for horizontal words) and down neighbor (for vertical words).
    const next_nb = try arena.alloc(?u32, n);
    const next_gap = try arena.alloc(f32, n);
    const prev_nb = try arena.alloc(?u32, n);
    const prev_gap = try arena.alloc(f32, n);
    @memset(next_nb, null);
    @memset(next_gap, std.math.inf(f32));
    @memset(prev_nb, null);
    @memset(prev_gap, std.math.inf(f32));

    var small_gaps: std.ArrayListUnmanaged(f32) = .empty;

    for (0..n) |i| {
        const wi = words[active_ids.items[i]];
        const b = wi.bbox;
        const cx = 0.5 * (b[0] + b[2]);
        const cy = 0.5 * (b[1] + b[3]);

        if (wi.writing_mode == 0) {
            const search_dx = @min(@max(wi.font_size * 4.5, 48.0), page_w * 0.35);
            const search_dy = @max(wi.font_size * 0.9, 8.0);
            const rx = grid.rangeX(b[2] - wi.font_size * 0.5, b[2] + search_dx);
            const ry = grid.rangeY(cy - search_dy, cy + search_dy);

            var best_j: ?u32 = null;
            var best_dx: f32 = std.math.inf(f32);

            var gy = ry[0];
            while (gy <= ry[1]) : (gy += 1) {
                var gx = rx[0];
                while (gx <= rx[1]) : (gx += 1) {
                    for (grid.cellSlice(gx, gy)) |j| {
                        if (j == i) continue;
                        const wj = words[active_ids.items[j]];
                        if (wj.writing_mode != 0) continue;

                        const max_fs = @max(wi.font_size, wj.font_size);
                        const min_fs = @min(wi.font_size, wj.font_size);
                        if (max_fs / @max(min_fs, 0.1) > 1.45) continue;

                        const j_cy = 0.5 * (wj.bbox[1] + wj.bbox[3]);
                        if (@abs(j_cy - cy) > 0.45 * max_fs) continue;

                        const dx = wj.bbox[0] - b[2];
                        if (dx < -0.25 * max_fs or dx > search_dx) continue;

                        if (dx < best_dx) {
                            if (rule_index.crossesWall(b, wj.bbox)) continue;
                            if (rule_index.hasVerticalWallBetween(b, wj.bbox)) continue;
                            best_dx = dx;
                            best_j = j;
                        }
                    }
                }
            }

            if (best_j) |j| {
                next_nb[i] = j;
                next_gap[i] = best_dx;
                if (best_dx >= 0.0 and best_dx <= 1.2 * wi.font_size) {
                    try small_gaps.append(arena, best_dx);
                }
                if (best_dx < prev_gap[j]) {
                    prev_gap[j] = best_dx;
                    prev_nb[j] = @intCast(i);
                }
            }
        } else {
            // Vertical Japanese mode: search downward along the same column.
            const search_dy = @max(wi.font_size * 3.0, 32.0);
            const search_dx = @max(wi.font_size * 0.9, 8.0);
            const rx = grid.rangeX(cx - search_dx, cx + search_dx);
            const ry = grid.rangeY(b[1] - search_dy, b[1] + wi.font_size * 0.5);

            var best_j: ?u32 = null;
            var best_dy: f32 = std.math.inf(f32);

            var gy = ry[0];
            while (gy <= ry[1]) : (gy += 1) {
                var gx = rx[0];
                while (gx <= rx[1]) : (gx += 1) {
                    for (grid.cellSlice(gx, gy)) |j| {
                        if (j == i) continue;
                        const wj = words[active_ids.items[j]];
                        if (wj.writing_mode != 1) continue;

                        const max_fs = @max(wi.font_size, wj.font_size);
                        const min_fs = @min(wi.font_size, wj.font_size);
                        if (max_fs / @max(min_fs, 0.1) > 1.35) continue;

                        const j_cx = 0.5 * (wj.bbox[0] + wj.bbox[2]);
                        if (@abs(j_cx - cx) > 0.45 * max_fs) continue;

                        const dy = b[1] - wj.bbox[3];
                        if (dy < -0.25 * max_fs or dy > search_dy) continue;

                        if (dy < best_dy) {
                            if (rule_index.crossesWall(b, wj.bbox)) continue;
                            best_dy = dy;
                            best_j = j;
                        }
                    }
                }
            }

            if (best_j) |j| {
                next_nb[i] = j;
                next_gap[i] = best_dy;
                if (best_dy < prev_gap[j]) {
                    prev_gap[j] = best_dy;
                    prev_nb[j] = @intCast(i);
                }
            }
        }
    }

    // Compute adaptive Docstrum same-line inter-word spacing threshold.
    var med_wg: f32 = body_fs * 0.35;
    if (small_gaps.items.len > 0) {
        std.mem.sort(f32, small_gaps.items, {}, struct {
            fn lt(_: void, a: f32, b: f32) bool {
                return a < b;
            }
        }.lt);
        med_wg = small_gaps.items[small_gaps.items.len / 2];
    }

    // Link mutually-visible same-line neighbors into chains.
    const chain_next = try arena.alloc(?u32, n);
    const has_pred = try arena.alloc(bool, n);
    @memset(chain_next, null);
    @memset(has_pred, false);

    for (0..n) |i| {
        const j = next_nb[i] orelse continue;
        if (prev_nb[j] != @as(u32, @intCast(i))) continue;

        const wi = words[active_ids.items[i]];
        const wj = words[active_ids.items[j]];
        const max_fs = @max(wi.font_size, wj.font_size);

        if (wi.writing_mode == 0) {
            const ref_space = @max(wi.space_width, wj.space_width);
            const raw_thresh = @max(med_wg * 2.4, ref_space * 2.5);
            const thresh = std.math.clamp(raw_thresh, 1.15 * max_fs, 1.75 * max_fs);
            if (next_gap[i] <= thresh) {
                chain_next[i] = j;
                has_pred[j] = true;
            }
        } else {
            if (next_gap[i] <= 1.35 * max_fs) {
                chain_next[i] = j;
                has_pred[j] = true;
            }
        }
    }

    // Walk chain heads to materialize LineNodes.
    const visited = try arena.alloc(bool, n);
    @memset(visited, false);

    var lines: std.ArrayListUnmanaged(LineNode) = .empty;
    for (0..n) |start| {
        if (has_pred[start] or visited[start]) continue;
        try appendChainAsLine(arena, words, active_ids.items, chain_next, visited, @intCast(start), &lines);
    }
    // Safety sweep in case any degenerate cycle existed.
    for (0..n) |start| {
        if (!visited[start]) {
            try appendChainAsLine(arena, words, active_ids.items, chain_next, visited, @intCast(start), &lines);
        }
    }

    return lines.items;
}

fn appendChainAsLine(
    arena: std.mem.Allocator,
    words: []const WordNode,
    active_ids: []const u32,
    chain_next: []const ?u32,
    visited: []bool,
    start: u32,
    out_lines: *std.ArrayListUnmanaged(LineNode),
) std.mem.Allocator.Error!void {
    var text_buf: std.ArrayListUnmanaged(u8) = .empty;
    var cur_opt: ?u32 = start;
    var bbox = words[active_ids[start]].bbox;
    const wm = words[active_ids[start]].writing_mode;
    const stream = words[active_ids[start]].source_stream;
    var fs_weighted: f64 = 0.0;
    var char_weight: f64 = 0.0;
    var word_count: u32 = 0;

    while (cur_opt) |cur| {
        if (visited[cur]) break;
        visited[cur] = true;
        const w = words[active_ids[cur]];
        if (text_buf.items.len > 0) {
            if (wm == 0 and needsSpaceBetween(text_buf.items, w.text)) {
                try text_buf.append(arena, ' ');
            }
        }
        try text_buf.appendSlice(arena, w.text);
        bbox = unionRect(bbox, w.bbox);
        const wt: f64 = @floatFromInt(@max(w.glyph_count, 1));
        fs_weighted += @as(f64, w.font_size) * wt;
        char_weight += wt;
        word_count += 1;
        cur_opt = chain_next[cur];
    }

    if (text_buf.items.len == 0) return;
    try out_lines.append(arena, .{
        .bbox = bbox,
        .font_size = @floatCast(fs_weighted / @max(char_weight, 1.0)),
        .writing_mode = wm,
        .source_stream = stream,
        .text = text_buf.items,
        .word_count = word_count,
        .claimed = false,
    });
}

// =============================================================================
// Step 4: Borderless Table Detection (2D Aligned Column Subgraphs)
// =============================================================================

const VisualRow = struct {
    y0: f32,
    y1: f32,
    cy: f32,
    font_size: f32,
    line_ids: std.ArrayListUnmanaged(u32) = .empty,
};

const ColTrack = struct {
    x0: f32,
    x1: f32,
};

fn detectBorderlessTables(
    arena: std.mem.Allocator,
    lines: []LineNode,
    rule_index: *const RuleIndex,
    page_w: f32,
    out_tables: *std.ArrayListUnmanaged(InternalTable),
) std.mem.Allocator.Error!void {
    // Collect unclaimed horizontal LineNodes sorted top-to-bottom.
    var h_ids: std.ArrayListUnmanaged(u32) = .empty;
    for (lines, 0..) |l, i| {
        if (!l.claimed and l.writing_mode == 0) {
            try h_ids.append(arena, @intCast(i));
        }
    }
    if (h_ids.items.len < 6) return; // Need at least 3 rows x 2 cols.

    const SortCtx = struct {
        lines: []const LineNode,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            const la = ctx.lines[a];
            const lb = ctx.lines[b];
            const cya = 0.5 * (la.bbox[1] + la.bbox[3]);
            const cyb = 0.5 * (lb.bbox[1] + lb.bbox[3]);
            if (@abs(cya - cyb) > 0.01) return cya > cyb;
            return la.bbox[0] < lb.bbox[0];
        }
    };
    std.mem.sort(u32, h_ids.items, SortCtx{ .lines = lines }, SortCtx.lessThan);

    // Group lines into visual rows sharing baselines, splitting across vertical rule walls.
    var rows: std.ArrayListUnmanaged(VisualRow) = .empty;
    for (h_ids.items) |lid| {
        const l = lines[lid];
        const lcy = 0.5 * (l.bbox[1] + l.bbox[3]);

        var placed = false;
        if (rows.items.len > 0) {
            const last = &rows.items[rows.items.len - 1];
            const max_fs = @max(last.font_size, l.font_size);
            if (@abs(lcy - last.cy) <= 0.45 * max_fs) {
                try last.line_ids.append(arena, lid);
                last.y0 = @min(last.y0, l.bbox[1]);
                last.y1 = @max(last.y1, l.bbox[3]);
                placed = true;
            }
        }
        if (!placed) {
            var r = VisualRow{
                .y0 = l.bbox[1],
                .y1 = l.bbox[3],
                .cy = lcy,
                .font_size = l.font_size,
            };
            try r.line_ids.append(arena, lid);
            try rows.append(arena, r);
        }
    }

    // Sort each visual row left-to-right and drop any trailing cell separated by a vertical rule wall.
    const XSortCtx = struct {
        lines: []const LineNode,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            return ctx.lines[a].bbox[0] < ctx.lines[b].bbox[0];
        }
    };
    for (rows.items) |*r| {
        std.mem.sort(u32, r.line_ids.items, XSortCtx{ .lines = lines }, XSortCtx.lessThan);
        // If a vertical rule wall isolates a boxed sidebar within this visual row, keep the unblocked prefix.
        if (r.line_ids.items.len >= 2) {
            var keep: usize = 1;
            while (keep < r.line_ids.items.len) : (keep += 1) {
                const prev_b = lines[r.line_ids.items[keep - 1]].bbox;
                const cur_b = lines[r.line_ids.items[keep]].bbox;
                if (rule_index.hasVerticalWallBetween(prev_b, cur_b)) break;
            }
            r.line_ids.items.len = keep;
        }
    }

    // Scan maximal contiguous runs of multi-cell rows (>= 3 rows).
    var r_idx: usize = 0;
    while (r_idx < rows.items.len) {
        if (rows.items[r_idx].line_ids.items.len < 2) {
            r_idx += 1;
            continue;
        }

        const run_start = r_idx;
        var run_end = r_idx + 1;
        while (run_end < rows.items.len) : (run_end += 1) {
            const prev_r = rows.items[run_end - 1];
            const cur_r = rows.items[run_end];
            if (cur_r.line_ids.items.len < 2) break;

            const max_fs = @max(prev_r.font_size, cur_r.font_size);
            const min_fs = @min(prev_r.font_size, cur_r.font_size);
            if (max_fs / @max(min_fs, 0.1) > 1.45) break;

            const dy = prev_r.y0 - cur_r.y1;
            if (dy < -0.35 * max_fs or dy > 2.8 * max_fs) break;
        }

        const run_len = run_end - run_start;
        if (run_len >= 3) {
            try tryEmitBorderlessTable(arena, lines, rows.items[run_start..run_end], rule_index, page_w, out_tables);
        }

        r_idx = run_end;
    }
}

fn tryEmitBorderlessTable(
    arena: std.mem.Allocator,
    lines: []LineNode,
    run: []const VisualRow,
    rule_index: *const RuleIndex,
    page_w: f32,
    out_tables: *std.ArrayListUnmanaged(InternalTable),
) std.mem.Allocator.Error!void {
    // Project X intervals from rows with modal/maximum cell count to avoid merged cells gluing columns.
    var max_cells: usize = 0;
    for (run) |r| {
        if (r.line_ids.items.len > max_cells) max_cells = r.line_ids.items.len;
    }
    if (max_cells < 2) return;

    var intervals: std.ArrayListUnmanaged(ColTrack) = .empty;
    for (run) |r| {
        if (r.line_ids.items.len < max_cells) continue;
        for (r.line_ids.items) |lid| {
            const b = lines[lid].bbox;
            try intervals.append(arena, .{ .x0 = b[0], .x1 = b[2] });
        }
    }
    if (intervals.items.len == 0) return;

    std.mem.sort(ColTrack, intervals.items, {}, struct {
        fn lt(_: void, a: ColTrack, b: ColTrack) bool {
            return a.x0 < b.x0;
        }
    }.lt);

    var tracks: std.ArrayListUnmanaged(ColTrack) = .empty;
    for (intervals.items) |iv| {
        if (tracks.items.len == 0) {
            try tracks.append(arena, iv);
        } else {
            const last = &tracks.items[tracks.items.len - 1];
            if (iv.x0 <= last.x1 + 2.0) {
                last.x1 = @max(last.x1, iv.x1);
            } else {
                try tracks.append(arena, iv);
            }
        }
    }

    const num_cols = tracks.items.len;
    if (num_cols < 2 or num_cols > std.math.maxInt(u16) or run.len > std.math.maxInt(u16)) return;

    // Compute table bounding box and tabular discriminators (preventing false positives on 2-column prose).
    var tbl_bbox = [4]f32{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    var col_numeric = try arena.alloc(u32, num_cols);
    var col_data_cnt = try arena.alloc(u32, num_cols);
    @memset(col_numeric, 0);
    @memset(col_data_cnt, 0);

    var total_cells: usize = 0;
    var total_words: usize = 0;
    var total_cell_w: f64 = 0.0;

    for (run, 0..) |r, ri| {
        for (r.line_ids.items) |lid| {
            const l = lines[lid];
            tbl_bbox = unionRect(tbl_bbox, l.bbox);
            const span = mapToTracks(tracks.items, l.bbox[0], l.bbox[2]);
            total_cells += 1;
            total_words += l.word_count;
            total_cell_w += (l.bbox[2] - l.bbox[0]);
            if (ri > 0 and span.start == span.end) {
                col_data_cnt[span.start] += 1;
                if (looksTabularNumeric(l.text)) {
                    col_numeric[span.start] += 1;
                }
            }
        }
    }

    var has_numeric_col = false;
    for (0..num_cols) |c| {
        if (col_data_cnt[c] >= 2 and col_numeric[c] * 2 >= col_data_cnt[c]) {
            has_numeric_col = true;
            break;
        }
    }

    const has_booktabs_rule = rule_index.hasHorizontalRuleInRange(
        tbl_bbox[0],
        tbl_bbox[2],
        tbl_bbox[1] - 6.0,
        tbl_bbox[3] + 6.0,
    );
    const avg_words = @as(f64, @floatFromInt(total_words)) / @as(f64, @floatFromInt(@max(total_cells, 1)));
    const avg_cell_w = total_cell_w / @as(f64, @floatFromInt(@max(total_cells, 1)));

    if (num_cols == 2) {
        // Strict guard for 2-column borderless tables so 2-column prose papers are never misclassified.
        if (!has_booktabs_rule and !(has_numeric_col and avg_words <= 4.5)) return;
    } else {
        // 3+ aligned columns: accept if numeric column, booktabs rule, or compact non-prose columns.
        if (!has_numeric_col and !has_booktabs_rule and avg_cell_w > page_w * 0.30 and avg_words > 5.0) return;
    }

    // Build table cells (supporting merged col_span cells across tracks) and claim lines.
    var cells_out: std.ArrayListUnmanaged(InternalCell) = .empty;
    var tbl_stream = core.ObjRef.init(0, 0);
    var has_stream = false;

    for (run, 0..) |r, ri| {
        // Map each cell in row to its track range; merge multiple fragments landing on the same track.
        var last_col: ?usize = null;
        for (r.line_ids.items) |lid| {
            lines[lid].claimed = true;
            const l = lines[lid];
            if (!has_stream) {
                tbl_stream = l.source_stream;
                has_stream = true;
            }
            const span = mapToTracks(tracks.items, l.bbox[0], l.bbox[2]);
            if (last_col) |lc| {
                if (span.start == lc and cells_out.items.len > 0) {
                    const prev_cell = &cells_out.items[cells_out.items.len - 1];
                    const joined = try std.fmt.allocPrint(arena, "{s} {s}", .{ prev_cell.text, l.text });
                    prev_cell.text = joined;
                    prev_cell.bbox = unionRect(prev_cell.bbox, l.bbox);
                    const new_end = @max(@as(usize, prev_cell.col) + prev_cell.col_span - 1, span.end);
                    prev_cell.col_span = @intCast(new_end - prev_cell.col + 1);
                    continue;
                }
            }
            try cells_out.append(arena, .{
                .row = @intCast(ri),
                .col = @intCast(span.start),
                .row_span = 1,
                .col_span = @intCast(span.end - span.start + 1),
                .text = l.text,
                .bbox = l.bbox,
                .source_stream = l.source_stream,
            });
            last_col = span.start;
        }
    }

    try out_tables.append(arena, .{
        .bbox = tbl_bbox,
        .rows = @intCast(run.len),
        .cols = @intCast(num_cols),
        .cells = cells_out.items,
        .source_stream = tbl_stream,
    });
}

fn mapToTracks(tracks: []const ColTrack, x0: f32, x1: f32) struct { start: usize, end: usize } {
    var first: ?usize = null;
    var last: usize = 0;
    for (tracks, 0..) |tr, ci| {
        const ov = @min(x1, tr.x1) - @max(x0, tr.x0);
        if (ov > 0.0) {
            if (first == null) first = ci;
            last = ci;
        }
    }
    if (first) |f| return .{ .start = f, .end = last };

    // Fallback: closest track by center distance.
    const cx = 0.5 * (x0 + x1);
    var best_c: usize = 0;
    var best_d: f32 = std.math.inf(f32);
    for (tracks, 0..) |tr, ci| {
        const d = @abs(cx - 0.5 * (tr.x0 + tr.x1));
        if (d < best_d) {
            best_d = d;
            best_c = ci;
        }
    }
    return .{ .start = best_c, .end = best_c };
}

// =============================================================================
// Step 5: Line-to-Block Clustering (Proximity Visibility Graph Connected Components)
// =============================================================================

fn clusterLinesToBlocks(
    arena: std.mem.Allocator,
    lines: []const LineNode,
    rule_index: *const RuleIndex,
    body_fs: f32,
) std.mem.Allocator.Error![]InternalTextBlock {
    var active: std.ArrayListUnmanaged(u32) = .empty;
    for (lines, 0..) |l, i| {
        if (!l.claimed) try active.append(arena, @intCast(i));
    }
    const n = active.items.len;
    if (n == 0) return &.{};

    const bboxes = try arena.alloc([4]f32, n);
    for (active.items, 0..) |lid, i| bboxes[i] = lines[lid].bbox;

    const cell_s = std.math.clamp(body_fs * 3.0, 24.0, 72.0);
    const grid = try SpatialGrid.build(arena, bboxes, cell_s);

    // Precompute nearest vertical below / above neighbor counts for horizontal lines to prevent
    // spanning titles or L-shaped wide blocks from gluing into narrow columns.
    const down_nb = try arena.alloc(?u32, n);
    const down_gap = try arena.alloc(f32, n);
    const children_below = try arena.alloc(u32, n);
    const parents_above = try arena.alloc(u32, n);
    @memset(down_nb, null);
    @memset(down_gap, std.math.inf(f32));
    @memset(children_below, 0);
    @memset(parents_above, 0);

    for (0..n) |i| {
        const li = lines[active.items[i]];
        const b = li.bbox;
        const cy = 0.5 * (b[1] + b[3]);

        if (li.writing_mode == 0) {
            const search_dy = @max(li.font_size * 2.2, 24.0);
            const rx = grid.rangeX(b[0] - li.font_size * 2.0, b[2] + li.font_size * 2.0);
            const ry = grid.rangeY(b[1] - search_dy, b[1] + li.font_size * 0.5);

            var best_j: ?u32 = null;
            var best_dy: f32 = std.math.inf(f32);
            var direct_below: std.ArrayListUnmanaged(u32) = .empty;

            var gy = ry[0];
            while (gy <= ry[1]) : (gy += 1) {
                var gx = rx[0];
                while (gx <= rx[1]) : (gx += 1) {
                    for (grid.cellSlice(gx, gy)) |j| {
                        if (j == i) continue;
                        const lj = lines[active.items[j]];
                        if (lj.writing_mode != 0) continue;

                        const max_fs = @max(li.font_size, lj.font_size);
                        const h_ov = @min(b[2], lj.bbox[2]) - @max(b[0], lj.bbox[0]);
                        if (h_ov <= 0.0) continue;

                        const gap = b[1] - lj.bbox[3];
                        const center_dy = cy - 0.5 * (lj.bbox[1] + lj.bbox[3]);
                        if (gap < -0.35 * max_fs or gap > 1.25 * max_fs or center_dy > 2.2 * max_fs) continue;
                        if (rule_index.crossesWall(b, lj.bbox)) continue;

                        // Track distinct horizontally separated immediate children below `i`.
                        if (gap <= 1.0 * max_fs) {
                            try direct_below.append(arena, j);
                        }
                        if (gap < best_dy) {
                            best_dy = gap;
                            best_j = j;
                        }
                    }
                }
            }

            // Count horizontally separated siblings on the closest band directly below `i`.
            if (best_j) |bj| {
                down_nb[i] = bj;
                down_gap[i] = best_dy;
                const bj_cy = 0.5 * (lines[active.items[bj]].bbox[1] + lines[active.items[bj]].bbox[3]);
                var sib_cnt: u32 = 0;
                for (direct_below.items) |cand| {
                    const cb = lines[active.items[cand]].bbox;
                    const c_cy = 0.5 * (cb[1] + cb[3]);
                    if (@abs(c_cy - bj_cy) <= 0.6 * li.font_size) {
                        sib_cnt += 1;
                    }
                }
                children_below[i] = sib_cnt;
                parents_above[bj] += 1;
            }
        } else {
            // Vertical Japanese line: find nearest visible left neighbor (next column right-to-left).
            const search_dx = @max(li.font_size * 2.5, 28.0);
            const rx = grid.rangeX(b[0] - search_dx, b[0] + li.font_size * 0.5);
            const ry = grid.rangeY(b[1] - li.font_size * 2.0, b[3] + li.font_size * 2.0);

            var best_j: ?u32 = null;
            var best_dx: f32 = std.math.inf(f32);

            var gy = ry[0];
            while (gy <= ry[1]) : (gy += 1) {
                var gx = rx[0];
                while (gx <= rx[1]) : (gx += 1) {
                    for (grid.cellSlice(gx, gy)) |j| {
                        if (j == i) continue;
                        const lj = lines[active.items[j]];
                        if (lj.writing_mode != 1) continue;

                        const max_fs = @max(li.font_size, lj.font_size);
                        const v_ov = @min(b[3], lj.bbox[3]) - @max(b[1], lj.bbox[1]);
                        if (v_ov <= 0.0) continue;

                        const gap = b[0] - lj.bbox[2];
                        if (gap < -0.35 * max_fs or gap > 1.35 * max_fs) continue;
                        if (rule_index.crossesWall(b, lj.bbox)) continue;

                        if (gap < best_dx) {
                            best_dx = gap;
                            best_j = j;
                        }
                    }
                }
            }

            if (best_j) |bj| {
                down_nb[i] = bj;
                down_gap[i] = best_dx;
            }
        }
    }

    // Unite adjacent lines into coherent blocks via Union-Find.
    var uf = try UnionFind.init(arena, n);
    for (0..n) |i| {
        const j = down_nb[i] orelse continue;
        const li = lines[active.items[i]];
        const lj = lines[active.items[j]];
        const max_fs = @max(li.font_size, lj.font_size);
        const min_fs = @min(li.font_size, lj.font_size);
        if (max_fs / @max(min_fs, 0.1) > 1.25) continue;

        if (li.writing_mode == 0) {
            if (children_below[i] > 1 or parents_above[j] > 1) continue;
            if (down_gap[i] > 0.90 * max_fs) continue;
            const center_dy = 0.5 * (li.bbox[1] + li.bbox[3]) - 0.5 * (lj.bbox[1] + lj.bbox[3]);
            if (center_dy > 1.90 * max_fs) continue;
            if (isListItemStart(lj.text)) continue;

            const left_aligned = @abs(li.bbox[0] - lj.bbox[0]) <= 2.2 * max_fs;
            const right_aligned = @abs(li.bbox[2] - lj.bbox[2]) <= 2.2 * max_fs;
            const center_aligned = @abs(0.5 * (li.bbox[0] + li.bbox[2]) - 0.5 * (lj.bbox[0] + lj.bbox[2])) <= 1.5 * max_fs;
            if (!left_aligned and !right_aligned and !center_aligned) continue;

            uf.unite(@intCast(i), j);
        } else {
            if (down_gap[i] > 1.25 * max_fs) continue;
            const top_aligned = @abs(li.bbox[3] - lj.bbox[3]) <= 2.5 * max_fs;
            if (!top_aligned) continue;
            uf.unite(@intCast(i), j);
        }
    }

    // Collect connected components into InternalTextBlocks.
    var comp_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var groups: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
    for (0..n) |i| {
        const root = uf.find(@intCast(i));
        const gop = try comp_map.getOrPut(arena, root);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(groups.items.len);
            try groups.append(arena, .empty);
        }
        try groups.items[gop.value_ptr.*].append(arena, active.items[i]);
    }

    var blocks = try arena.alloc(InternalTextBlock, groups.items.len);
    for (groups.items, 0..) |*grp, gi| {
        const wm = lines[grp.items[0]].writing_mode;
        if (wm == 0) {
            const Ctx = struct {
                lines: []const LineNode,
                fn lt(ctx: @This(), a: u32, b: u32) bool {
                    const cya = 0.5 * (ctx.lines[a].bbox[1] + ctx.lines[a].bbox[3]);
                    const cyb = 0.5 * (ctx.lines[b].bbox[1] + ctx.lines[b].bbox[3]);
                    if (@abs(cya - cyb) > 0.01) return cya > cyb;
                    return ctx.lines[a].bbox[0] < ctx.lines[b].bbox[0];
                }
            };
            std.mem.sort(u32, grp.items, Ctx{ .lines = lines }, Ctx.lt);
        } else {
            // Vertical Japanese: right-to-left columns (`cx` descending).
            const Ctx = struct {
                lines: []const LineNode,
                fn lt(ctx: @This(), a: u32, b: u32) bool {
                    const cxa = 0.5 * (ctx.lines[a].bbox[0] + ctx.lines[a].bbox[2]);
                    const cxb = 0.5 * (ctx.lines[b].bbox[0] + ctx.lines[b].bbox[2]);
                    if (@abs(cxa - cxb) > 0.01) return cxa > cxb;
                    return ctx.lines[a].bbox[3] > ctx.lines[b].bbox[3];
                }
            };
            std.mem.sort(u32, grp.items, Ctx{ .lines = lines }, Ctx.lt);
        }

        var blk_bbox = lines[grp.items[0]].bbox;
        var fs_sum: f64 = 0.0;
        var byte_sum: usize = 0;
        for (grp.items) |lid| {
            const l = lines[lid];
            blk_bbox = unionRect(blk_bbox, l.bbox);
            const wt = @max(l.text.len, 1);
            fs_sum += @as(f64, l.font_size) * @as(f64, @floatFromInt(wt));
            byte_sum += wt;
        }
        const avg_fs: f32 = @floatCast(fs_sum / @as(f64, @floatFromInt(@max(byte_sum, 1))));
        const first_line = lines[grp.items[0]];

        var kind: BlockKind = .paragraph;
        var heading_level: u8 = 0;
        if (avg_fs >= body_fs * 1.55) {
            kind = .heading;
            heading_level = 1;
        } else if (avg_fs >= body_fs * 1.30) {
            kind = .heading;
            heading_level = 2;
        } else if (avg_fs >= body_fs * 1.15 and grp.items.len <= 2 and byte_sum <= 140) {
            kind = .heading;
            heading_level = 3;
        } else if (isListItemStart(first_line.text)) {
            kind = .list_item;
        }

        blocks[gi] = .{
            .kind = kind,
            .heading_level = heading_level,
            .bbox = blk_bbox,
            .writing_mode = wm,
            .source_stream = first_line.source_stream,
            .lines = grp.items,
        };
    }

    return blocks;
}

// =============================================================================
// Step 6: Topological Reading-Order DAG (Kahn's Algorithm with Column Priority)
// =============================================================================

fn sortBlocksTopological(
    arena: std.mem.Allocator,
    items: []const BlockItem,
    is_vertical_page: bool,
) std.mem.Allocator.Error![]u32 {
    const n = items.len;
    const out = try arena.alloc(u32, n);
    if (n == 0) return out;
    if (n == 1) {
        out[0] = 0;
        return out;
    }

    // For pathological pages with > 256 blocks, use deterministic spatial sort to preserve O(N log N).
    if (n > 256) {
        for (0..n) |i| out[i] = @intCast(i);
        const Ctx = struct {
            items: []const BlockItem,
            vertical: bool,
            fn lt(ctx: @This(), a: u32, b: u32) bool {
                const ba = ctx.items[a].bbox();
                const bb = ctx.items[b].bbox();
                if (ctx.vertical) {
                    if (@abs(ba[2] - bb[2]) > 2.0) return ba[2] > bb[2];
                    return ba[3] > bb[3];
                } else {
                    if (@abs(ba[3] - bb[3]) > 2.0) return ba[3] > bb[3];
                    return ba[0] < bb[0];
                }
            }
        };
        std.mem.sort(u32, out, Ctx{ .items = items, .vertical = is_vertical_page }, Ctx.lt);
        return out;
    }

    const adj = try arena.alloc(std.ArrayListUnmanaged(u32), n);
    for (adj) |*a| a.* = .empty;
    const in_deg = try arena.alloc(u32, n);
    @memset(in_deg, 0);

    // Detect true full-band spanning blocks (spanning headers/footers that cover multiple columns
    // or >= 60% of content width without side-by-side siblings), so single-column paragraphs in
    // ragged-bottom columns are never mistaken for full-page footers.
    var content_min_x: f32 = items[0].bbox()[0];
    var content_max_x: f32 = items[0].bbox()[2];
    for (items[1..]) |it| {
        const b = it.bbox();
        if (b[0] < content_min_x) content_min_x = b[0];
        if (b[2] > content_max_x) content_max_x = b[2];
    }
    const content_w = @max(content_max_x - content_min_x, 1.0);

    const has_vert_sibling = try arena.alloc(bool, n);
    @memset(has_vert_sibling, false);
    for (0..n) |u| {
        const bu = items[u].bbox();
        for (u + 1..n) |v| {
            const bv = items[v].bbox();
            const v_ov = @min(bu[3], bv[3]) - @max(bu[1], bv[1]);
            const h_ov = @min(bu[2], bv[2]) - @max(bu[0], bv[0]);
            if (v_ov > 1.0 and h_ov <= 1.0) {
                has_vert_sibling[u] = true;
                has_vert_sibling[v] = true;
            }
        }
    }

    const is_full_band = try arena.alloc(bool, n);
    @memset(is_full_band, false);
    for (0..n) |u| {
        if (has_vert_sibling[u]) continue;
        const bu = items[u].bbox();
        const u_w = bu[2] - bu[0];
        if (u_w >= content_w * 0.60) {
            is_full_band[u] = true;
            continue;
        }
        // Check if `u` spans horizontally across at least two horizontally disjoint blocks.
        var min_ov_x1: f32 = std.math.inf(f32);
        var max_ov_x0: f32 = -std.math.inf(f32);
        for (0..n) |v| {
            if (u == v) continue;
            const bv = items[v].bbox();
            if (@min(bu[2], bv[2]) - @max(bu[0], bv[0]) > 1.0) {
                if (bv[2] < min_ov_x1) min_ov_x1 = bv[2];
                if (bv[0] > max_ov_x0) max_ov_x0 = bv[0];
            }
        }
        if (max_ov_x0 > min_ov_x1 + 1.0) {
            is_full_band[u] = true;
            continue;
        }
        // Short centered heading at the very top of the page.
        if (items[u] == .text_block and items[u].text_block.kind == .heading) {
            var any_above = false;
            for (0..n) |v| {
                if (u != v and items[v].bbox()[1] >= bu[3] - 2.0) {
                    any_above = true;
                    break;
                }
            }
            if (!any_above) is_full_band[u] = true;
        }
    }

    // Build directed precedence edges `u -> v` ("u precedes v in reading order").
    for (0..n) |u| {
        const bu = items[u].bbox();
        const u_cy = 0.5 * (bu[1] + bu[3]);
        for (0..n) |v| {
            if (u == v) continue;
            const bv = items[v].bbox();
            const v_cy = 0.5 * (bv[1] + bv[3]);

            const h_ov = @min(bu[2], bv[2]) - @max(bu[0], bv[0]);
            const v_ov = @min(bu[3], bv[3]) - @max(bu[1], bv[1]);

            var precedes = false;
            if (h_ov > 1.0) {
                // Horizontally overlapping: strictly above precedes below.
                if (bu[1] >= bv[3] - 2.0 or (v_ov <= 1.0 and u_cy > v_cy)) {
                    precedes = true;
                }
            } else if (v_ov > 1.0) {
                // Vertically overlapping, horizontally disjoint: LTR (or RTL for Japanese vertical).
                if (!is_vertical_page) {
                    if (bu[2] <= bv[0] + 2.0) precedes = true;
                } else {
                    if (bu[0] >= bv[2] - 2.0) precedes = true;
                }
            } else if (!is_vertical_page and (is_full_band[u] or is_full_band[v]) and bu[1] >= bv[3] - 2.0) {
                // Full-band header/title above or full-band footer below multi-column blocks.
                precedes = true;
            }

            if (precedes) {
                try adj[u].append(arena, @intCast(v));
                in_deg[v] += 1;
            }
        }
    }

    // Deterministic priority Kahn's topological sort (column-first for LTR, right-column-first for vertical).
    const emitted = try arena.alloc(bool, n);
    @memset(emitted, false);

    for (0..n) |step| {
        var best_u: ?u32 = null;
        for (0..n) |u| {
            if (emitted[u] or in_deg[u] != 0) continue;
            if (best_u == null or blockPriorityLess(items, @intCast(u), best_u.?, is_vertical_page)) {
                best_u = @intCast(u);
            }
        }

        // Cycle fallback: pick unvisited node with minimum in-degree deterministically.
        if (best_u == null) {
            var min_deg: u32 = std.math.maxInt(u32);
            for (0..n) |u| {
                if (emitted[u]) continue;
                if (in_deg[u] < min_deg or (in_deg[u] == min_deg and (best_u == null or blockPriorityLess(items, @intCast(u), best_u.?, is_vertical_page)))) {
                    min_deg = in_deg[u];
                    best_u = @intCast(u);
                }
            }
        }

        const chosen = best_u.?;
        emitted[chosen] = true;
        out[step] = chosen;
        for (adj[chosen].items) |v| {
            if (in_deg[v] > 0) in_deg[v] -= 1;
        }
    }

    return out;
}

fn blockPriorityLess(items: []const BlockItem, a: u32, b: u32, is_vertical_page: bool) bool {
    const ba = items[a].bbox();
    const bb = items[b].bbox();
    if (!is_vertical_page) {
        // Column-first: finish left column (smaller x0) before advancing right; tie-break top-to-bottom.
        if (@abs(ba[0] - bb[0]) > 4.0) return ba[0] < bb[0];
        if (@abs(ba[3] - bb[3]) > 1.0) return ba[3] > bb[3];
        return a < b;
    } else {
        // Japanese vertical: finish rightmost column (larger x1) first; tie-break top-to-bottom.
        if (@abs(ba[2] - bb[2]) > 4.0) return ba[2] > bb[2];
        if (@abs(ba[3] - bb[3]) > 1.0) return ba[3] > bb[3];
        return a < b;
    }
}

// =============================================================================
// Step 7: GFM Markdown, GroundedSpan, and Owned PageLayout Materialization
// =============================================================================

fn materializePageLayout(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    page_idx: core.PageIndex,
    triage: core.PageTriage,
    norm_box: [4]f32,
    items: []const BlockItem,
    order: []const u32,
    lines: []const LineNode,
) std.mem.Allocator.Error!PageLayout {
    var md_buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer md_buf.deinit(gpa);

    var spans_buf: std.ArrayListUnmanaged(core.GroundedSpan) = .empty;
    errdefer spans_buf.deinit(gpa);

    var blocks_buf: std.ArrayListUnmanaged(LayoutBlock) = .empty;
    errdefer {
        for (blocks_buf.items) |blk| {
            if (blk.text.len > 0) gpa.free(blk.text);
            if (blk.table) |tbl| {
                for (tbl.cells) |cell| {
                    if (cell.text.len > 0) gpa.free(cell.text);
                }
                if (tbl.cells.len > 0) gpa.free(tbl.cells);
            }
        }
        blocks_buf.deinit(gpa);
    }

    for (order) |idx| {
        const item = items[idx];
        switch (item) {
            .text_block => |tb| {
                // Pre-check that at least one line has non-empty trimmed text.
                var has_non_empty = false;
                for (tb.lines) |lid| {
                    if (std.mem.trim(u8, lines[lid].text, " \t\r\n").len > 0) {
                        has_non_empty = true;
                        break;
                    }
                }
                if (!has_non_empty) continue;

                if (md_buf.items.len > 0) {
                    try md_buf.appendSlice(gpa, "\n\n");
                }

                // Emit heading/list prefix.
                if (tb.kind == .heading) {
                    const prefix: []const u8 = switch (tb.heading_level) {
                        1 => "# ",
                        2 => "## ",
                        else => "### ",
                    };
                    try md_buf.appendSlice(gpa, prefix);
                }

                var blk_text: std.ArrayListUnmanaged(u8) = .empty;
                defer blk_text.deinit(gpa);

                for (tb.lines, 0..) |lid, li_pos| {
                    const ln = lines[lid];
                    const raw_trimmed = std.mem.trim(u8, ln.text, " \t\r\n");
                    if (raw_trimmed.len == 0) continue;

                    var emit_str = raw_trimmed;
                    if (tb.kind == .list_item and li_pos == 0) {
                        if (stripBulletPrefix(raw_trimmed)) |stripped| {
                            try md_buf.appendSlice(gpa, "- ");
                            try blk_text.appendSlice(gpa, "- ");
                            emit_str = stripped;
                        }
                    } else if (blk_text.items.len > 0) {
                        if (tb.writing_mode == 0 and needsSpaceBetween(blk_text.items, emit_str)) {
                            try md_buf.append(gpa, ' ');
                            try blk_text.append(gpa, ' ');
                        }
                    }

                    if (emit_str.len == 0) continue;
                    const off: u32 = @intCast(md_buf.items.len);
                    try md_buf.appendSlice(gpa, emit_str);
                    try blk_text.appendSlice(gpa, emit_str);
                    const span_len: u32 = @intCast(md_buf.items.len - off);

                    if (span_len > 0) {
                        try spans_buf.append(gpa, .{
                            .page = page_idx,
                            .bbox_pt = normalizeBboxToCropBox(ln.bbox, norm_box),
                            .utf8_offset = off,
                            .utf8_len = span_len,
                            .source_stream = ln.source_stream,
                        });
                    }
                }

                const owned_text = if (blk_text.items.len > 0) try blk_text.toOwnedSlice(gpa) else "";
                errdefer if (owned_text.len > 0) gpa.free(owned_text);

                try blocks_buf.append(gpa, .{
                    .kind = tb.kind,
                    .heading_level = tb.heading_level,
                    .bbox = normalizeBboxToCropBox(tb.bbox, norm_box),
                    .text = owned_text,
                    .table = null,
                    .source_stream = tb.source_stream,
                });
            },
            .table => |tbl| {
                if (tbl.rows == 0 or tbl.cols == 0) continue;
                if (md_buf.items.len > 0) {
                    try md_buf.appendSlice(gpa, "\n\n");
                }

                const md_table_start = md_buf.items.len;

                // Map anchor cells into a (rows x cols) lookup grid for GFM table emission.
                const grid_len = @as(usize, tbl.rows) * @as(usize, tbl.cols);
                const cell_grid = try arena.alloc(?usize, grid_len);
                @memset(cell_grid, null);
                for (tbl.cells, 0..) |c, ci| {
                    if (c.row < tbl.rows and c.col < tbl.cols) {
                        cell_grid[@as(usize, c.row) * tbl.cols + c.col] = ci;
                    }
                }

                // Emit GFM Markdown table rows + per-cell GroundedSpans.
                for (0..tbl.rows) |r| {
                    try md_buf.append(gpa, '|');
                    for (0..tbl.cols) |c| {
                        try md_buf.append(gpa, ' ');
                        if (cell_grid[r * tbl.cols + c]) |ci| {
                            const ic = tbl.cells[ci];
                            const trimmed = std.mem.trim(u8, ic.text, " \t\r\n");
                            if (trimmed.len > 0) {
                                const off: u32 = @intCast(md_buf.items.len);
                                try appendEscapedGfmCell(gpa, &md_buf, trimmed);
                                const span_len: u32 = @intCast(md_buf.items.len - off);
                                if (span_len > 0) {
                                    try spans_buf.append(gpa, .{
                                        .page = page_idx,
                                        .bbox_pt = normalizeBboxToCropBox(ic.bbox, norm_box),
                                        .utf8_offset = off,
                                        .utf8_len = span_len,
                                        .source_stream = ic.source_stream,
                                    });
                                }
                            }
                        }
                        try md_buf.appendSlice(gpa, " |");
                    }
                    if (r == 0) {
                        try md_buf.append(gpa, '\n');
                        try md_buf.append(gpa, '|');
                        for (0..tbl.cols) |_| {
                            try md_buf.appendSlice(gpa, " --- |");
                        }
                    }
                    if (r + 1 < tbl.rows) {
                        try md_buf.append(gpa, '\n');
                    }
                }

                const owned_tbl_md = if (md_buf.items.len > md_table_start)
                    try gpa.dupe(u8, md_buf.items[md_table_start..])
                else
                    "";
                errdefer if (owned_tbl_md.len > 0) gpa.free(owned_tbl_md);

                var owned_cells = try gpa.alloc(TableCell, tbl.cells.len);
                var initialized_cells: usize = 0;
                errdefer {
                    for (owned_cells[0..initialized_cells]) |oc| {
                        if (oc.text.len > 0) gpa.free(oc.text);
                    }
                    if (owned_cells.len > 0) gpa.free(owned_cells);
                }

                for (tbl.cells, 0..) |ic, ci| {
                    const trimmed = std.mem.trim(u8, ic.text, " \t\r\n");
                    const owned_cell_text = if (trimmed.len > 0) try gpa.dupe(u8, trimmed) else "";
                    owned_cells[ci] = .{
                        .row = ic.row,
                        .col = ic.col,
                        .row_span = ic.row_span,
                        .col_span = ic.col_span,
                        .text = owned_cell_text,
                        .bbox = normalizeBboxToCropBox(ic.bbox, norm_box),
                    };
                    initialized_cells += 1;
                }

                try blocks_buf.append(gpa, .{
                    .kind = .table,
                    .heading_level = 0,
                    .bbox = normalizeBboxToCropBox(tbl.bbox, norm_box),
                    .text = owned_tbl_md,
                    .table = .{
                        .bbox = normalizeBboxToCropBox(tbl.bbox, norm_box),
                        .rows = tbl.rows,
                        .cols = tbl.cols,
                        .cells = owned_cells,
                    },
                    .source_stream = tbl.source_stream,
                });
            },
        }
    }

    const final_blocks = if (blocks_buf.items.len > 0) try blocks_buf.toOwnedSlice(gpa) else blk: {
        blocks_buf.deinit(gpa);
        break :blk &.{};
    };
    errdefer {
        for (final_blocks) |blk_item| {
            if (blk_item.text.len > 0) gpa.free(blk_item.text);
            if (blk_item.table) |t| {
                for (t.cells) |c| {
                    if (c.text.len > 0) gpa.free(c.text);
                }
                if (t.cells.len > 0) gpa.free(t.cells);
            }
        }
        if (final_blocks.len > 0) gpa.free(final_blocks);
    }

    const final_md = if (md_buf.items.len > 0) try md_buf.toOwnedSlice(gpa) else blk: {
        md_buf.deinit(gpa);
        break :blk "";
    };
    errdefer if (final_md.len > 0) gpa.free(final_md);

    const final_spans = if (spans_buf.items.len > 0) try spans_buf.toOwnedSlice(gpa) else blk: {
        spans_buf.deinit(gpa);
        break :blk &.{};
    };

    return .{
        .page = page_idx,
        .triage = triage,
        .blocks = final_blocks,
        .markdown = final_md,
        .spans = final_spans,
    };
}

// =============================================================================
// Geometry, typography, and text helper utilities
// =============================================================================

inline fn isFinite(v: f32) bool {
    return std.math.isFinite(v);
}

inline fn isFiniteRect(r: [4]f32) bool {
    return isFinite(r[0]) and isFinite(r[1]) and isFinite(r[2]) and isFinite(r[3]);
}

inline fn unionRect(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @min(a[0], b[0]),
        @min(a[1], b[1]),
        @max(a[2], b[2]),
        @max(a[3], b[3]),
    };
}

inline fn coordBucket(v: f32, min_v: f32, inv_step: f32, n: usize) usize {
    if (v <= min_v) return 0;
    const raw: usize = @intFromFloat(@floor((v - min_v) * inv_step));
    return if (raw >= n) n - 1 else raw;
}

fn normalizePageBox(page_box: [4]f32, tape: *const PageTape) [4]f32 {
    if (isFiniteRect(page_box)) {
        const x0 = @min(page_box[0], page_box[2]);
        const y0 = @min(page_box[1], page_box[3]);
        const x1 = @max(page_box[0], page_box[2]);
        const y1 = @max(page_box[1], page_box[3]);
        if (x1 > x0 and y1 > y0) return .{ x0, y0, x1, y1 };
    }
    if (!tape.crop_box.isEmpty()) {
        return tape.crop_box.toF32Array();
    }
    return .{ 0, 0, 612, 792 };
}

fn normalizeBboxToCropBox(b: [4]f32, crop: [4]f32) [4]f32 {
    const w = @max(crop[2] - crop[0], 0.0);
    const h = @max(crop[3] - crop[1], 0.0);
    var x0 = b[0] - crop[0];
    var y0 = b[1] - crop[1];
    var x1 = b[2] - crop[0];
    var y1 = b[3] - crop[1];
    if (w > 0.0) {
        x0 = std.math.clamp(x0, 0.0, w);
        x1 = std.math.clamp(x1, x0, w);
    }
    if (h > 0.0) {
        y0 = std.math.clamp(y0, 0.0, h);
        y1 = std.math.clamp(y1, y0, h);
    }
    return .{ x0, y0, x1, y1 };
}

fn computeMedianFontSize(arena: std.mem.Allocator, words: []const WordNode) f32 {
    if (words.len == 0) return 10.0;
    const sizes = arena.alloc(f32, words.len) catch return 10.0;
    for (words, 0..) |w, i| sizes[i] = w.font_size;
    std.mem.sort(f32, sizes, {}, struct {
        fn lt(_: void, a: f32, b: f32) bool {
            return a < b;
        }
    }.lt);
    return @max(sizes[sizes.len / 2], 4.0);
}

fn isVerticalDominant(words: []const WordNode) bool {
    var h_bytes: usize = 0;
    var v_bytes: usize = 0;
    for (words) |w| {
        if (w.writing_mode == 1) v_bytes += w.text.len else h_bytes += w.text.len;
    }
    return v_bytes > h_bytes;
}

fn assembleWordsText(arena: std.mem.Allocator, words: []const WordNode, word_ids: []u32) std.mem.Allocator.Error![]const u8 {
    if (word_ids.len == 0) return "";
    if (word_ids.len == 1) return words[word_ids[0]].text;

    // Sort words inside a cell top-to-bottom by line band, then left-to-right.
    const Ctx = struct {
        words: []const WordNode,
        fn lt(ctx: @This(), a: u32, b: u32) bool {
            const wa = ctx.words[a];
            const wb = ctx.words[b];
            const cya = 0.5 * (wa.bbox[1] + wa.bbox[3]);
            const cyb = 0.5 * (wb.bbox[1] + wb.bbox[3]);
            const max_fs = @max(wa.font_size, wb.font_size);
            if (@abs(cya - cyb) > 0.5 * max_fs) return cya > cyb;
            return wa.bbox[0] < wb.bbox[0];
        }
    };
    std.mem.sort(u32, word_ids, Ctx{ .words = words }, Ctx.lt);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    for (word_ids) |wi| {
        const t = words[wi].text;
        if (t.len == 0) continue;
        if (buf.items.len > 0 and needsSpaceBetween(buf.items, t)) {
            try buf.append(arena, ' ');
        }
        try buf.appendSlice(arena, t);
    }
    return buf.items;
}

fn isAllWhitespace(s: []const u8) bool {
    for (s) |b| {
        if (b != ' ' and b != '\t' and b != '\n' and b != '\r' and b != 0x0B and b != 0x0C) return false;
    }
    return true;
}

fn needsSpaceBetween(left: []const u8, right: []const u8) bool {
    if (left.len == 0 or right.len == 0) return false;
    const last_b = left[left.len - 1];
    const first_b = right[0];
    if (last_b == ' ' or first_b == ' ') return false;
    // Do not insert ASCII space between adjacent multibyte CJK codepoints.
    if (last_b >= 0x80 and first_b >= 0x80) {
        if (isCjkTrailing(left) and isCjkLeading(right)) return false;
    }
    return true;
}

fn isCjkCodepoint(cp: u21) bool {
    return (cp >= 0x3000 and cp <= 0x30FF) or // CJK punctuation, Hiragana, Katakana
        (cp >= 0x3400 and cp <= 0x4DBF) or // CJK Unified Ext A
        (cp >= 0x4E00 and cp <= 0x9FFF) or // CJK Unified Ideographs
        (cp >= 0xFF00 and cp <= 0xFFEF); // Fullwidth forms
}

fn isCjkLeading(s: []const u8) bool {
    if (s.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return false;
    if (len > s.len) return false;
    const cp = std.unicode.utf8Decode(s[0..len]) catch return false;
    return isCjkCodepoint(cp);
}

fn isCjkTrailing(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = s.len;
    while (i > 0) {
        i -= 1;
        if ((s[i] & 0xC0) != 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch return false;
            if (i + len != s.len) return false;
            const cp = std.unicode.utf8Decode(s[i..s.len]) catch return false;
            return isCjkCodepoint(cp);
        }
    }
    return false;
}

fn isListItemStart(text: []const u8) bool {
    const t = std.mem.trimStart(u8, text, " \t");
    if (t.len < 2) return false;
    if ((t[0] == '-' or t[0] == '*') and t[1] == ' ') return true;
    // UTF-8 bullet symbols: • (E2 80 A2), ◦ (E2 97 A6), ▪ (E2 96 AA), ● (E2 97 8F), ・ (E3 83 BB)
    if (std.mem.startsWith(u8, t, "\xE2\x80\xA2") or
        std.mem.startsWith(u8, t, "\xE2\x97\xA6") or
        std.mem.startsWith(u8, t, "\xE2\x96\xAA") or
        std.mem.startsWith(u8, t, "\xE2\x97\x8F") or
        std.mem.startsWith(u8, t, "\xE3\x83\xBB"))
    {
        return true;
    }
    // Ordered list marker like "1. " or "2) "
    var i: usize = 0;
    while (i < t.len and i < 3 and t[i] >= '0' and t[i] <= '9') : (i += 1) {}
    if (i > 0 and i + 1 < t.len and (t[i] == '.' or t[i] == ')') and t[i + 1] == ' ') {
        return true;
    }
    return false;
}

fn stripBulletPrefix(text: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, text, " \t");
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*') and t[1] == ' ') {
        return std.mem.trimStart(u8, t[2..], " \t");
    }
    const bullets = [_][]const u8{ "\xE2\x80\xA2", "\xE2\x97\xA6", "\xE2\x96\xAA", "\xE2\x97\x8F", "\xE3\x83\xBB" };
    for (bullets) |b| {
        if (std.mem.startsWith(u8, t, b)) {
            return std.mem.trimStart(u8, t[b.len..], " \t");
        }
    }
    return null;
}

fn looksTabularNumeric(s: []const u8) bool {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return false;
    var digits: usize = 0;
    var numeric_chars: usize = 0;
    for (t) |b| {
        if (b >= '0' and b <= '9') {
            digits += 1;
            numeric_chars += 1;
        } else if (b == '.' or b == ',' or b == '$' or b == '%' or b == '-' or b == '+' or b == '(' or b == ')' or b == ' ') {
            numeric_chars += 1;
        }
    }
    if (digits == 0) return false;
    // Also recognize currency prefixes like ¥ (C2 A5) or € (E2 82 AC).
    return numeric_chars * 2 >= t.len or std.mem.startsWith(u8, t, "\xC2\xA5") or std.mem.startsWith(u8, t, "\xE2\x82\xAC");
}

fn appendEscapedGfmCell(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) std.mem.Allocator.Error!void {
    for (text) |b| {
        switch (b) {
            '|' => try out.appendSlice(gpa, "\\|"),
            '\n', '\r' => try out.append(gpa, ' '),
            else => try out.append(gpa, b),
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
    stream: core.ObjRef = core.ObjRef.init(10, 0),

    fn init(gpa: std.mem.Allocator) TestTapeBuilder {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *TestTapeBuilder) void {
        self.glyphs.deinit(self.gpa);
        self.utf8.deinit(self.gpa);
        self.rules.deinit(self.gpa);
        self.images.deinit(self.gpa);
    }

    /// Appends a horizontal UTF-8 text string starting at `(x, baseline_y)` with font size `fs`.
    fn addHorizText(self: *TestTapeBuilder, text: []const u8, start_x: f32, baseline_y: f32, fs: f32) !void {
        var cur_x = start_x;
        const space_w = fs * 0.30;
        var i: usize = 0;
        while (i < text.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const end = @min(i + cp_len, text.len);
            const slice = text[i..end];
            i = end;

            const is_space = slice.len == 1 and slice[0] == ' ';
            if (is_space) {
                cur_x += space_w;
                continue;
            }
            const char_w: f32 = if (slice.len > 1) fs * 0.95 else fs * 0.52;
            const off: u32 = @intCast(self.utf8.items.len);
            try self.utf8.appendSlice(self.gpa, slice);
            try self.glyphs.append(self.gpa, .{
                .bbox = .{ cur_x, baseline_y - 0.2 * fs, cur_x + char_w, baseline_y + 0.8 * fs },
                .origin_x = cur_x,
                .origin_y = baseline_y,
                .end_x = cur_x + char_w,
                .end_y = baseline_y,
                .font_size = fs,
                .space_width = space_w,
                .utf8_offset = off,
                .utf8_len = @intCast(slice.len),
                .writing_mode = 0,
                .flags = 0,
                .source_stream = self.stream,
                .source_byte_start = 0,
                .source_byte_len = 0,
            });
            self.non_ws_count += 1;
            cur_x += char_w;
        }
    }

    /// Appends a Japanese vertical (`writing_mode == 1`) UTF-8 string flowing top-to-bottom at column `center_x`.
    fn addVertText(self: *TestTapeBuilder, text: []const u8, center_x: f32, top_y: f32, fs: f32) !void {
        var cur_y = top_y;
        const step = fs * 1.05;
        var i: usize = 0;
        while (i < text.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const end = @min(i + cp_len, text.len);
            const slice = text[i..end];
            i = end;

            if (slice.len == 1 and slice[0] == ' ') {
                cur_y -= step * 0.5;
                continue;
            }
            const off: u32 = @intCast(self.utf8.items.len);
            try self.utf8.appendSlice(self.gpa, slice);
            try self.glyphs.append(self.gpa, .{
                .bbox = .{ center_x - 0.5 * fs, cur_y - fs, center_x + 0.5 * fs, cur_y },
                .origin_x = center_x,
                .origin_y = cur_y,
                .end_x = center_x,
                .end_y = cur_y - fs,
                .font_size = fs,
                .space_width = fs * 0.5,
                .utf8_offset = off,
                .utf8_len = @intCast(slice.len),
                .writing_mode = 1,
                .flags = 0,
                .source_stream = self.stream,
                .source_byte_start = 0,
                .source_byte_len = 0,
            });
            self.non_ws_count += 1;
            cur_y -= step;
        }
    }

    fn addHRule(self: *TestTapeBuilder, x0: f32, x1: f32, y: f32) !void {
        try self.rules.append(self.gpa, .{
            .x0 = x0,
            .y0 = y,
            .x1 = x1,
            .y1 = y,
            .thickness = 1.0,
            .is_horizontal = true,
        });
    }

    fn addVRule(self: *TestTapeBuilder, x: f32, y0: f32, y1: f32) !void {
        try self.rules.append(self.gpa, .{
            .x0 = x,
            .y0 = y0,
            .x1 = x,
            .y1 = y1,
            .thickness = 1.0,
            .is_horizontal = false,
        });
    }

    fn addBoxRules(self: *TestTapeBuilder, x0: f32, y0: f32, x1: f32, y1: f32) !void {
        try self.addHRule(x0, x1, y0);
        try self.addHRule(x0, x1, y1);
        try self.addVRule(x0, y0, y1);
        try self.addVRule(x1, y0, y1);
    }

    fn build(self: *const TestTapeBuilder, page_box: [4]f32) PageTape {
        return .{
            .glyphs = self.glyphs.items,
            .utf8_bytes = self.utf8.items,
            .rules = self.rules.items,
            .images = self.images.items,
            .crop_box = .{
                .x0 = page_box[0],
                .y0 = page_box[1],
                .x1 = page_box[2],
                .y1 = page_box[3],
            },
            .non_ws_glyph_count = self.non_ws_count,
        };
    }
};

fn expectValidGroundedSpans(layout: *const PageLayout, page_idx: core.PageIndex) !void {
    try std.testing.expectEqual(page_idx, layout.page);
    if (layout.blocks.len > 0) {
        try std.testing.expect(layout.spans.len > 0);
    }
    for (layout.spans) |sp| {
        try std.testing.expectEqual(page_idx, sp.page);
        try std.testing.expect(sp.utf8_len > 0);
        const start: usize = sp.utf8_offset;
        const end: usize = start + sp.utf8_len;
        try std.testing.expect(end <= layout.markdown.len);
        const slice = layout.markdown[start..end];
        const trimmed = std.mem.trim(u8, slice, " \t\r\n");
        try std.testing.expect(trimmed.len > 0);
        try std.testing.expect(sp.bbox_pt[0] <= sp.bbox_pt[2]);
        try std.testing.expect(sp.bbox_pt[1] <= sp.bbox_pt[3]);
    }
}

test "2-column paper with spanning title and non-guillotine sidebar/callout" {
    const gpa = std.testing.allocator;
    const page_box = [4]f32{ 0, 0, 612, 792 };
    const page_idx = core.PageIndex.fromInt(0);

    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    // Spanning H1 title across both columns.
    try tb.addHorizText("Graph Layout Analysis Paper", 60, 740, 20);

    // Left column (two paragraphs).
    try tb.addHorizText("Left column first line here", 60, 680, 10);
    try tb.addHorizText("Left column second line here", 60, 666, 10);
    try tb.addHorizText("Left second paragraph starts", 60, 620, 10);
    try tb.addHorizText("Left second paragraph ends", 60, 606, 10);

    // Middle/right main column (next to a right-hand boxed sidebar).
    try tb.addHorizText("Right column top line", 265, 680, 10);
    try tb.addHorizText("Right column next line", 265, 666, 10);

    // Non-guillotine callout/sidebar framed by 4 RuleSeg walls.
    try tb.addBoxRules(445, 590, 565, 700);
    try tb.addHorizText("Sidebar note", 455, 675, 10);
    try tb.addHorizText("important tip", 455, 661, 10);

    // L-shaped wider block spanning below both the right column and the sidebar.
    try tb.addHorizText("Concluding wide section under right column and sidebar", 265, 540, 10);
    try tb.addHorizText("continues seamlessly across the lower right region", 265, 526, 10);

    const tape = tb.build(page_box);
    var layout = try analyzePage(gpa, page_idx, page_box, &tape);
    defer layout.deinit(gpa);

    try std.testing.expectEqual(core.PageTriage.born_digital, layout.triage);
    try expectValidGroundedSpans(&layout, page_idx);

    // First block must be the spanning H1 title.
    try std.testing.expect(layout.blocks.len >= 5);
    try std.testing.expectEqual(BlockKind.heading, layout.blocks[0].kind);
    try std.testing.expectEqual(@as(u8, 1), layout.blocks[0].heading_level);
    try std.testing.expect(std.mem.startsWith(u8, layout.markdown, "# Graph Layout Analysis Paper"));

    // No block should be misclassified as a table.
    for (layout.blocks) |blk| {
        try std.testing.expect(blk.kind != .table);
    }

    // Verify reading order: Title < Left1 < Left2 < RightTop < Sidebar < Concluding wide section.
    const pos_title = std.mem.indexOf(u8, layout.markdown, "Graph Layout Analysis Paper").?;
    const pos_left1 = std.mem.indexOf(u8, layout.markdown, "Left column first line here").?;
    const pos_left2 = std.mem.indexOf(u8, layout.markdown, "Left second paragraph starts").?;
    const pos_right = std.mem.indexOf(u8, layout.markdown, "Right column top line").?;
    const pos_sidebar = std.mem.indexOf(u8, layout.markdown, "Sidebar note").?;
    const pos_bottom = std.mem.indexOf(u8, layout.markdown, "Concluding wide section").?;

    try std.testing.expect(pos_title < pos_left1);
    try std.testing.expect(pos_left1 < pos_left2);
    try std.testing.expect(pos_left2 < pos_right);
    try std.testing.expect(pos_right < pos_sidebar);
    try std.testing.expect(pos_sidebar < pos_bottom);
}

test "ruled table with merged cell (col_span = 2) and row_span = 2" {
    const gpa = std.testing.allocator;
    const page_box = [4]f32{ 0, 0, 612, 792 };
    const page_idx = core.PageIndex.fromInt(1);

    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    // 4-row x 3-col ruled grid:
    // xs = [60, 200, 340, 480]
    // ys = [680, 650, 620, 590, 560]
    // Row 0: (0,0)="Category" | (0,1..2 col_span=2)="Revenue"
    // Row 1: (1,0..2,0 row_span=2)="Cloud" | (1,1)="Q1" | (1,2)="120"
    // Row 2: (merged from row 1)           | (2,1)="Q2" | (2,2)="150"
    // Row 3: (3,0)="Total"                 | (3,1)="H1" | (3,2)="270"
    try tb.addHRule(60, 480, 680);
    try tb.addHRule(60, 480, 650);
    try tb.addHRule(200, 480, 620); // Missing on [60..200] -> merges (1,0) and (2,0) into row_span=2!
    try tb.addHRule(60, 480, 590);
    try tb.addHRule(60, 480, 560);

    try tb.addVRule(60, 560, 680);
    try tb.addVRule(200, 560, 680);
    try tb.addVRule(340, 560, 650); // Stops at y=650 -> merges (0,1) and (0,2) into col_span=2!
    try tb.addVRule(480, 560, 680);

    try tb.addHorizText("Category", 70, 660, 10);
    try tb.addHorizText("Revenue", 300, 660, 10);
    try tb.addHorizText("Cloud", 70, 615, 10);
    try tb.addHorizText("Q1", 210, 630, 10);
    try tb.addHorizText("120", 350, 630, 10);
    try tb.addHorizText("Q2", 210, 600, 10);
    try tb.addHorizText("150", 350, 600, 10);
    try tb.addHorizText("Total", 70, 570, 10);
    try tb.addHorizText("H1", 210, 570, 10);
    try tb.addHorizText("270", 350, 570, 10);

    const tape = tb.build(page_box);
    var layout = try analyzePage(gpa, page_idx, page_box, &tape);
    defer layout.deinit(gpa);

    try expectValidGroundedSpans(&layout, page_idx);
    try std.testing.expectEqual(@as(usize, 1), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[0].kind);

    const tbl = layout.blocks[0].table.?;
    try std.testing.expectEqual(@as(u16, 4), tbl.rows);
    try std.testing.expectEqual(@as(u16, 3), tbl.cols);

    var found_col_span = false;
    var found_row_span = false;
    var found_total = false;
    for (tbl.cells) |cell| {
        if (cell.row == 0 and cell.col == 1) {
            try std.testing.expectEqual(@as(u16, 2), cell.col_span);
            try std.testing.expectEqual(@as(u16, 1), cell.row_span);
            try std.testing.expectEqualStrings("Revenue", cell.text);
            found_col_span = true;
        }
        if (cell.row == 1 and cell.col == 0) {
            try std.testing.expectEqual(@as(u16, 2), cell.row_span);
            try std.testing.expectEqual(@as(u16, 1), cell.col_span);
            try std.testing.expectEqualStrings("Cloud", cell.text);
            found_row_span = true;
        }
        if (cell.row == 3 and cell.col == 2) {
            try std.testing.expectEqualStrings("270", cell.text);
            found_total = true;
        }
    }
    try std.testing.expect(found_col_span);
    try std.testing.expect(found_row_span);
    try std.testing.expect(found_total);

    // GFM table formatting check.
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Category | Revenue |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| --- | --- | --- |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Total | H1 | 270 |") != null);
}

test "borderless financial statement table (4 rows, 3 aligned columns)" {
    const gpa = std.testing.allocator;
    const page_box = [4]f32{ 0, 0, 612, 792 };
    const page_idx = core.PageIndex.fromInt(2);

    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    // Title above table.
    try tb.addHorizText("Income Statement", 60, 720, 16);

    // Borderless 4x3 table (no RuleSegs at all).
    try tb.addHorizText("Metric", 60, 670, 10);
    try tb.addHorizText("FY2024", 260, 670, 10);
    try tb.addHorizText("FY2025", 380, 670, 10);

    try tb.addHorizText("Revenue", 60, 652, 10);
    try tb.addHorizText("$1,200", 260, 652, 10);
    try tb.addHorizText("$1,500", 380, 652, 10);

    try tb.addHorizText("Operating Income", 60, 634, 10);
    try tb.addHorizText("$300", 260, 634, 10);
    try tb.addHorizText("$420", 380, 634, 10);

    try tb.addHorizText("Net Income", 60, 616, 10);
    try tb.addHorizText("$210", 260, 616, 10);
    try tb.addHorizText("$310", 380, 616, 10);

    // Footnote paragraph below table.
    try tb.addHorizText("All figures are reported in USD millions.", 60, 565, 10);

    const tape = tb.build(page_box);
    var layout = try analyzePage(gpa, page_idx, page_box, &tape);
    defer layout.deinit(gpa);

    try expectValidGroundedSpans(&layout, page_idx);
    try std.testing.expectEqual(@as(usize, 3), layout.blocks.len);
    try std.testing.expectEqual(BlockKind.heading, layout.blocks[0].kind);
    try std.testing.expectEqual(BlockKind.table, layout.blocks[1].kind);
    try std.testing.expectEqual(BlockKind.paragraph, layout.blocks[2].kind);

    const tbl = layout.blocks[1].table.?;
    try std.testing.expectEqual(@as(u16, 4), tbl.rows);
    try std.testing.expectEqual(@as(u16, 3), tbl.cols);
    try std.testing.expectEqual(@as(usize, 12), tbl.cells.len);

    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Metric | FY2024 | FY2025 |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Revenue | $1,200 | $1,500 |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "| Net Income | $210 | $310 |") != null);
    try std.testing.expect(std.mem.indexOf(u8, layout.markdown, "All figures are reported in USD millions.") != null);
}

test "Japanese vertical writing (writing_mode == 1, right-to-left columns)" {
    const gpa = std.testing.allocator;
    const page_box = [4]f32{ 0, 0, 612, 792 };
    const page_idx = core.PageIndex.fromInt(3);

    var tb = TestTapeBuilder.init(gpa);
    defer tb.deinit();

    // Vertical heading on far right, followed right-to-left by three body columns.
    // Deliberately insert glyphs out of reading order to verify topological sorting.
    try tb.addVertText("名前はまだ無い", 460, 700, 12);
    try tb.addVertText("吾輩は猫である", 482, 700, 12);
    try tb.addVertText("どこで生れたか", 420, 700, 12);
    try tb.addVertText("第一章", 525, 700, 20);

    const tape = tb.build(page_box);
    var layout = try analyzePage(gpa, page_idx, page_box, &tape);
    defer layout.deinit(gpa);

    try expectValidGroundedSpans(&layout, page_idx);
    try std.testing.expect(layout.blocks.len >= 2);
    try std.testing.expectEqual(BlockKind.heading, layout.blocks[0].kind);

    const pos_h = std.mem.indexOf(u8, layout.markdown, "第一章").?;
    const pos_c1 = std.mem.indexOf(u8, layout.markdown, "吾輩は猫である").?;
    const pos_c2 = std.mem.indexOf(u8, layout.markdown, "名前はまだ無い").?;
    const pos_c3 = std.mem.indexOf(u8, layout.markdown, "どこで生れたか").?;

    try std.testing.expect(pos_h < pos_c1);
    try std.testing.expect(pos_c1 < pos_c2);
    try std.testing.expect(pos_c2 < pos_c3);
}

test "list items, scanned page triage, CropBox normalization, and dense page" {
    const gpa = std.testing.allocator;

    // 1. Image-only scanned page triage.
    {
        const page_box = [4]f32{ 0, 0, 612, 792 };
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        try tb.images.append(gpa, .{ .bbox = .{ 0, 0, 600, 780 }, .xobj_ref = core.ObjRef.init(5, 0) });
        const tape = tb.build(page_box);
        var layout = try analyzePage(gpa, core.PageIndex.fromInt(4), page_box, &tape);
        defer layout.deinit(gpa);
        try std.testing.expectEqual(core.PageTriage.image_only_scan, layout.triage);
        try std.testing.expectEqual(@as(usize, 0), layout.blocks.len);
        try std.testing.expectEqual(@as(usize, 0), layout.markdown.len);
        try std.testing.expectEqual(@as(usize, 0), layout.spans.len);
    }

    // 2. Bullet list items + non-zero CropBox origin normalization.
    {
        const page_box = [4]f32{ 50, 100, 662, 892 };
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        try tb.addHorizText("- First item in list", 100, 750, 11);
        try tb.addHorizText("- Second item in list", 100, 734, 11);
        const tape = tb.build(page_box);
        var layout = try analyzePage(gpa, core.PageIndex.fromInt(5), page_box, &tape);
        defer layout.deinit(gpa);
        try expectValidGroundedSpans(&layout, core.PageIndex.fromInt(5));
        try std.testing.expectEqual(@as(usize, 2), layout.blocks.len);
        try std.testing.expectEqual(BlockKind.list_item, layout.blocks[0].kind);
        try std.testing.expectEqual(BlockKind.list_item, layout.blocks[1].kind);
        // CropBox origin (50, 100) subtracted from GroundedSpan bbox_pt.
        try std.testing.expect(layout.spans[0].bbox_pt[0] >= 49.0 and layout.spans[0].bbox_pt[0] <= 51.0);
    }

    // 3. Dense synthetic page (40 lines x 2 columns) verifying O(N log N) scaling & zero leaks.
    {
        const page_box = [4]f32{ 0, 0, 612, 792 };
        var tb = TestTapeBuilder.init(gpa);
        defer tb.deinit();
        for (0..40) |row| {
            const y: f32 = 750.0 - @as(f32, @floatFromInt(row)) * 15.0;
            try tb.addHorizText("Dense left column sentence text", 40, y, 10);
            try tb.addHorizText("Dense right column sentence text", 320, y, 10);
        }
        const tape = tb.build(page_box);
        var layout = try analyzePage(gpa, core.PageIndex.fromInt(6), page_box, &tape);
        defer layout.deinit(gpa);
        try expectValidGroundedSpans(&layout, core.PageIndex.fromInt(6));
        try std.testing.expect(layout.spans.len >= 80);
    }
}
