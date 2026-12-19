const std = @import("std");
const core = @import("../core/core.zig");
const font = @import("../font/font.zig");
const state = @import("state.zig");
const content = @import("content.zig");

/// Compact per-glyph flag bitfield stored as `u8` inside `GlyphQuad`.
pub const GlyphFlags = packed struct(u8) {
    unmapped: bool = false,
    stroked: bool = false,
    invisible: bool = false,
    whitespace: bool = false,
    actual_text: bool = false,
    pua: bool = false,
    _reserved: u2 = 0,

    pub const bit_unmapped: u8 = 1 << 0;
    pub const bit_stroked: u8 = 1 << 1;
    pub const bit_invisible: u8 = 1 << 2;
    pub const bit_whitespace: u8 = 1 << 3;
    pub const bit_actual_text: u8 = 1 << 4;
    pub const bit_pua: u8 = 1 << 5;

    pub inline fn toU8(self: GlyphFlags) u8 {
        return @bitCast(self);
    }

    pub inline fn fromU8(raw: u8) GlyphFlags {
        return @bitCast(raw);
    }
};

/// Compact (56-byte) arena-backed glyph record.
/// Holds geometry, text-assembly advance metrics, UTF-8 pool slice locator, and source stream ref.
pub const GlyphQuad = struct {
    /// Normalized page/device-space bounding box `[x0, y0, x1, y1]`.
    bbox: [4]f32,
    /// Glyph baseline origin in page space.
    origin_x: f32,
    origin_y: f32,
    /// Glyph advance endpoint in page space.
    end_x: f32,
    end_y: f32,
    /// Effective font size in page-space points.
    font_size: f32,
    /// Effective space width in page-space points.
    space_width: f32,
    /// Byte offset into `PageTape.utf8_bytes`.
    utf8_offset: u32,
    /// Byte length inside `PageTape.utf8_bytes`.
    utf8_len: u16,
    /// `font.WritingMode` (`0` = horizontal, `1` = vertical).
    writing_mode: u8,
    /// Packed `GlyphFlags` bitmask.
    flags: u8,
    /// Source content stream or Form XObject indirect reference.
    source_stream: core.ObjRef,

    pub inline fn utf8Slice(self: GlyphQuad, utf8_bytes: []const u8) []const u8 {
        const start: usize = self.utf8_offset;
        const end: usize = start + self.utf8_len;
        return utf8_bytes[start..end];
    }

    pub inline fn parsedFlags(self: GlyphQuad) GlyphFlags {
        return GlyphFlags.fromU8(self.flags);
    }

    pub inline fn writingMode(self: GlyphQuad) font.WritingMode {
        return if (self.writing_mode == 1) .vertical else .horizontal;
    }
};

comptime {
    std.debug.assert(@sizeOf(GlyphQuad) == 56);
    std.debug.assert(@sizeOf(GlyphFlags) == 1);
}

/// Horizontal or vertical vector ruling segment recorded in page space for table detection (Slice 2).
pub const RuleSeg = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    thickness: f32,
    is_horizontal: bool,
};

/// Image bounding box in page space with optional Image XObject reference (`null` for inline `BI..EI`).
pub const ImageBox = struct {
    bbox: [4]f32,
    xobj_ref: ?core.ObjRef = null,
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
};

/// Immutable flat arena-backed page IR produced by `PageTapeBuilder.finish()`.
/// All slices live in `PageScratch.allocator()` and require no individual deallocation.
pub const PageTape = struct {
    glyphs: []const GlyphQuad = &.{},
    utf8_bytes: []const u8 = &.{},
    rules: []const RuleSeg = &.{},
    images: []const ImageBox = &.{},
    crop_box: state.Rect = .{},
    closed_subpath_count: u32 = 0,
    unmapped_glyph_count: u32 = 0,
    non_ws_glyph_count: u32 = 0,
    unmapped_or_pua_count: u32 = 0,

    /// Emits normalized UTF-8 page text without the trailing `\f` (`0x0C`) separator,
    /// matching `ExtractSink`'s line-break and word-spacing assembly bit-for-bit.
    pub fn emitTextBody(
        self: *const PageTape,
        gpa: std.mem.Allocator,
        out_buf: *std.ArrayListUnmanaged(u8),
    ) std.mem.Allocator.Error!void {
        if (self.glyphs.len == 0) return;

        var total_utf8: usize = 0;
        for (self.glyphs) |q| total_utf8 += q.utf8_len;
        const est_max = total_utf8 + self.glyphs.len + 1;
        try out_buf.ensureUnusedCapacity(gpa, est_max);

        const page_start = out_buf.items.len;
        var line_start = page_start;
        var line_rtl_neg_x: usize = 0;
        var line_rtl_pos_x: usize = 0;
        var has_prev = false;
        var prev_origin_x: f32 = 0.0;
        var prev_origin_y: f32 = 0.0;
        var prev_end_x: f32 = 0.0;
        var prev_end_y: f32 = 0.0;
        var prev_font_size: f32 = 12.0;
        var prev_space_width: f32 = 3.0;
        var last_was_ws = true;

        for (self.glyphs) |q| {
            const is_ws = (q.flags & GlyphFlags.bit_whitespace) != 0;
            const fs: f32 = if (q.font_size > 0.1) q.font_size else 12.0;
            const max_fs: f32 = @max(fs, prev_font_size);

            if (has_prev) {
                if (q.writing_mode == @intFromEnum(font.WritingMode.horizontal)) {
                    const g_dx = q.end_x - q.origin_x;
                    const g_dy = q.end_y - q.origin_y;
                    const is_rotated_vert = (@abs(g_dy) > @abs(g_dx));
                    const is_reversed_x = (!is_rotated_vert and g_dx < -1e-4);
                    const ref_space = @max(q.space_width, prev_space_width);
                    const eff_fs = if (ref_space > 0.1) @min(fs, ref_space * 3.6) else fs;
                    const space_thresh = @max(0.20 * eff_fs, 0.35 * ref_space);
                    if (is_rotated_vert) {
                        const dx_b = @abs(q.origin_x - prev_origin_x);
                        if (dx_b > 0.55 * max_fs) {
                            if (out_buf.items.len > page_start and out_buf.items[out_buf.items.len - 1] != '\n') {
                                if (line_rtl_pos_x >= line_rtl_neg_x and line_rtl_pos_x > 0) {
                                    try reorderVisualBidiUtf8(gpa, out_buf, line_start);
                                }
                                line_rtl_neg_x = 0;
                                line_rtl_pos_x = 0;
                                out_buf.appendAssumeCapacity('\n');
                                line_start = out_buf.items.len;
                                last_was_ws = true;
                            }
                        } else if (!is_ws and !last_was_ws) {
                            const v_gap = if (g_dy >= 0) (q.origin_y - prev_end_y) else (prev_end_y - q.origin_y);
                            if (v_gap > space_thresh or v_gap < -0.5 * max_fs) {
                                out_buf.appendAssumeCapacity(' ');
                                last_was_ws = true;
                            }
                        }
                    } else if (is_reversed_x) {
                        const dy = @abs(q.origin_y - prev_origin_y);
                        if (dy > 0.55 * max_fs) {
                            if (out_buf.items.len > page_start and out_buf.items[out_buf.items.len - 1] != '\n') {
                                if (line_rtl_pos_x >= line_rtl_neg_x and line_rtl_pos_x > 0) {
                                    try reorderVisualBidiUtf8(gpa, out_buf, line_start);
                                }
                                line_rtl_neg_x = 0;
                                line_rtl_pos_x = 0;
                                out_buf.appendAssumeCapacity('\n');
                                line_start = out_buf.items.len;
                                last_was_ws = true;
                            }
                        } else if (!is_ws and !last_was_ws) {
                            const gap = prev_end_x - q.origin_x;
                            if (gap > space_thresh or gap < -0.5 * max_fs) {
                                out_buf.appendAssumeCapacity(' ');
                                last_was_ws = true;
                            }
                        }
                    } else {
                        const dy = @abs(q.origin_y - prev_origin_y);
                        if (dy > 0.55 * max_fs) {
                            if (out_buf.items.len > page_start and out_buf.items[out_buf.items.len - 1] != '\n') {
                                if (line_rtl_pos_x >= line_rtl_neg_x and line_rtl_pos_x > 0) {
                                    try reorderVisualBidiUtf8(gpa, out_buf, line_start);
                                }
                                line_rtl_neg_x = 0;
                                line_rtl_pos_x = 0;
                                out_buf.appendAssumeCapacity('\n');
                                line_start = out_buf.items.len;
                                last_was_ws = true;
                            }
                        } else if (!is_ws and !last_was_ws) {
                            const gap = q.origin_x - prev_end_x;
                            if (gap > space_thresh or gap < -0.5 * max_fs) {
                                out_buf.appendAssumeCapacity(' ');
                                last_was_ws = true;
                            }
                        }
                    }
                } else {
                    const dx = @abs(q.origin_x - prev_origin_x);
                    if (dx > 0.55 * max_fs) {
                        if (out_buf.items.len > page_start and out_buf.items[out_buf.items.len - 1] != '\n') {
                            if (line_rtl_pos_x >= line_rtl_neg_x and line_rtl_pos_x > 0) {
                                    try reorderVisualBidiUtf8(gpa, out_buf, line_start);
                                }
                                line_rtl_neg_x = 0;
                                line_rtl_pos_x = 0;
                                out_buf.appendAssumeCapacity('\n');
                                line_start = out_buf.items.len;
                            last_was_ws = true;
                        }
                    } else if (!is_ws and !last_was_ws) {
                        const v_gap = prev_end_y - q.origin_y;
                        if (v_gap > 0.35 * fs or v_gap < -0.5 * max_fs) {
                            out_buf.appendAssumeCapacity(' ');
                            last_was_ws = true;
                        }
                    }
                }
            }

            if (is_ws) {
                if (!last_was_ws) {
                    out_buf.appendAssumeCapacity(' ');
                    last_was_ws = true;
                }
            } else {
                const slice = q.utf8Slice(self.utf8_bytes);
                if (slice.len > 0 and slice[0] >= 0x80) {
                    const slen = std.unicode.utf8ByteSequenceLength(slice[0]) catch 1;
                    const cp0: u21 = std.unicode.utf8Decode(slice[0..@min(slen, slice.len)]) catch 0;
                    if (isRtlLetterCp(cp0)) {
                        if (q.end_x < q.origin_x - 0.01 * fs) line_rtl_neg_x += 1 else line_rtl_pos_x += 1;
                    }
                }
                out_buf.appendSliceAssumeCapacity(slice);
                last_was_ws = false;
            }

            has_prev = true;
            prev_origin_x = q.origin_x;
            prev_origin_y = q.origin_y;
            prev_end_x = q.end_x;
            prev_end_y = q.end_y;
            prev_font_size = fs;
            prev_space_width = q.space_width;
        }
        if (line_rtl_pos_x >= line_rtl_neg_x and line_rtl_pos_x > 0) {
            try reorderVisualBidiUtf8(gpa, out_buf, line_start);
        }
    }

    /// Emits normalized UTF-8 page text terminated by `\f` (`0x0C`),
    /// reproducing `ExtractSink.finishPage()` output bit-for-bit.
    pub fn emitText(
        self: *const PageTape,
        gpa: std.mem.Allocator,
        out_buf: *std.ArrayListUnmanaged(u8),
    ) std.mem.Allocator.Error!void {
        try self.emitTextBody(gpa, out_buf);
        try out_buf.append(gpa, 0x0C);
    }

    /// Computes five-class `core.PageTriage` directly from recorded tape primitives
    /// using a zero-allocation 16x16 bitmask union grid (`[4]u64`) over `crop_box`.
    pub fn computeTriage(self: *const PageTape) core.PageTriage {
        const page_box = if (!self.crop_box.isEmpty())
            self.crop_box
        else
            state.Rect{ .x0 = 0.0, .y0 = 0.0, .x1 = 612.0, .y1 = 792.0 };

        var img_mask: [4]u64 = .{ 0, 0, 0, 0 };
        var hi_res_mask: [4]u64 = .{ 0, 0, 0, 0 };
        var img_union_y0: f64 = std.math.inf(f64);
        var img_union_y1: f64 = -std.math.inf(f64);

        for (self.images) |img| {
            const has_dims = (img.pixel_width > 0 or img.pixel_height > 0);
            // Ignore tiny < 8x8 pixel decorative / gradient / spacer images.
            if (has_dims and (img.pixel_width < 8 or img.pixel_height < 8)) continue;

            const img_rect = state.Rect{
                .x0 = @min(img.bbox[0], img.bbox[2]),
                .y0 = @min(img.bbox[1], img.bbox[3]),
                .x1 = @max(img.bbox[0], img.bbox[2]),
                .y1 = @max(img.bbox[1], img.bbox[3]),
            };
            const clamped = img_rect.intersect(page_box);
            if (clamped.isEmpty()) continue;

            if (clamped.y0 < img_union_y0) img_union_y0 = clamped.y0;
            if (clamped.y1 > img_union_y1) img_union_y1 = clamped.y1;

            const m = rectToGridMask(page_box, clamped);
            for (0..4) |w| img_mask[w] |= m[w];
            if (has_dims and img.pixel_width >= 64 and img.pixel_height >= 64) {
                for (0..4) |w| hi_res_mask[w] |= m[w];
            }
        }

        const img_cells = popCount256(img_mask);
        const hi_res_cells = popCount256(hi_res_mask);
        const img_cov: f64 = @as(f64, @floatFromInt(img_cells)) / 256.0;
        const hi_res_cov: f64 = @as(f64, @floatFromInt(hi_res_cells)) / 256.0;

        if (self.non_ws_glyph_count == 0) {
            if (img_cov >= 0.35 or hi_res_cov >= 0.15) return .image_only_scan;
            if (self.closed_subpath_count >= 300) return .vector_outlined_text;
            return .born_digital;
        }

        const bad_ratio = @as(f64, @floatFromInt(self.unmapped_or_pua_count)) /
            @as(f64, @floatFromInt(self.non_ws_glyph_count));
        if (bad_ratio > 0.30) return .garbled_encoding;

        if (self.non_ws_glyph_count < 20 and
            self.closed_subpath_count >= 300 and
            self.closed_subpath_count >= self.non_ws_glyph_count * 25)
        {
            return .vector_outlined_text;
        }

        if (img_cov >= 0.50 and self.non_ws_glyph_count < 50) {
            var text_mask: [4]u64 = .{ 0, 0, 0, 0 };
            var text_in_img_y0: f64 = std.math.inf(f64);
            var text_in_img_y1: f64 = -std.math.inf(f64);
            for (self.glyphs) |q| {
                if ((q.flags & GlyphFlags.bit_whitespace) != 0) continue;
                const fs: f64 = if (q.font_size > 0.5) q.font_size else 12.0;
                const pad_x = 0.35 * fs;
                const pad_y = 0.15 * fs;
                const gr = state.Rect{
                    .x0 = @as(f64, @min(q.bbox[0], q.bbox[2])) - pad_x,
                    .y0 = @as(f64, @min(q.bbox[1], q.bbox[3])) - pad_y,
                    .x1 = @as(f64, @max(q.bbox[0], q.bbox[2])) + pad_x,
                    .y1 = @as(f64, @max(q.bbox[1], q.bbox[3])) + pad_y,
                };
                const gm = rectToGridMask(page_box, gr);
                var overlaps_img = false;
                for (0..4) |w| {
                    text_mask[w] |= gm[w];
                    if ((gm[w] & img_mask[w]) != 0) overlaps_img = true;
                }
                if (overlaps_img) {
                    const gy0: f64 = @min(q.bbox[1], q.bbox[3]);
                    const gy1: f64 = @max(q.bbox[1], q.bbox[3]);
                    if (gy0 < text_in_img_y0) text_in_img_y0 = gy0;
                    if (gy1 > text_in_img_y1) text_in_img_y1 = gy1;
                }
            }
            var uncovered_mask: [4]u64 = undefined;
            var overlaid_mask: [4]u64 = undefined;
            for (0..4) |w| {
                uncovered_mask[w] = img_mask[w] & ~text_mask[w];
                overlaid_mask[w] = img_mask[w] & text_mask[w];
            }
            const uncovered_cov = @as(f64, @floatFromInt(popCount256(uncovered_mask))) / 256.0;
            const overlaid_ratio = if (img_cells > 0)
                @as(f64, @floatFromInt(popCount256(overlaid_mask))) / @as(f64, @floatFromInt(img_cells))
            else
                0.0;
            const img_h = @max(img_union_y1 - img_union_y0, 1.0);
            const text_span_ratio = if (text_in_img_y1 > text_in_img_y0)
                (text_in_img_y1 - text_in_img_y0) / img_h
            else
                0.0;

            const is_wallpaper_with_body_text = (overlaid_ratio >= 0.20) or
                (text_span_ratio >= 0.30 and (overlaid_ratio >= 0.08 or self.non_ws_glyph_count >= 24));
            if (uncovered_cov >= 0.45 and !is_wallpaper_with_body_text) {
                return .hybrid_partial_scan;
            }
        }
        return .born_digital;
    }

    pub inline fn needsOcr(self: *const PageTape) bool {
        return self.computeTriage() != .born_digital;
    }

    pub inline fn glyphCount(self: *const PageTape) u64 {
        return @intCast(self.glyphs.len);
    }
};

/// Arena-backed `content.Executor(Sink)` implementation that records clipped,
/// pseudo-bold-deduplicated `GlyphQuad`s, `RuleSeg`s, and `ImageBox`es
/// into a flat `PageTape`.
///
/// `Resolver` provides page/Form resource lookups (`lookupFont`, `lookupPropertyActualText`,
/// `resolveXObject`, `pushResourceScope`, `popResourceScope`) or `void` for standalone use.
pub fn PageTapeBuilder(comptime Resolver: type) type {
    const has_resolver = Resolver != void;

    return struct {
        const Self = @This();

        pub const recent_ring_size: usize = 128;
        pub const max_stream_stack: usize = 24;
        const initial_utf8_cap: usize = 512;

        arena: std.mem.Allocator,
        resolver: Resolver,
        raw_crop_box: state.Rect,
        crop_box: state.Rect,
        rotate_deg: u16 = 0,

        // Flat arena-backed chunked collectors (zero realloc copies during execution;
        // single-chunk pages return zero-copy in `finish()`, multi-chunk pages flatten once).
        glyphs: ChunkedList(GlyphQuad, 256) = .{},
        utf8_bytes: std.ArrayListUnmanaged(u8) = .empty,
        rules: ChunkedList(RuleSeg, 128) = .{},
        images: ChunkedList(ImageBox, 16) = .{},

        // Source-stream tracking across page streams and nested Form XObjects.
        current_source_stream: core.ObjRef = core.ObjRef.init(0, 0),
        stream_stack: [max_stream_stack]core.ObjRef = undefined,
        stream_stack_depth: usize = 0,
        pending_form_ref: ?core.ObjRef = null,
        pending_image_ref: ?core.ObjRef = null,
        pending_image_dims: [2]u32 = .{ 0, 0 },

        // Compact index + L1-hot SoA coordinate ring referencing recent non-ws glyphs
        // in `self.glyphs` for SIMD-accelerated zero-copy pseudo-bold duplicate detection.
        recent_indices: [recent_ring_size]u32 = undefined,
        recent_x: [recent_ring_size]f32 = .{std.math.inf(f32)} ** recent_ring_size,
        recent_y: [recent_ring_size]f32 = .{std.math.inf(f32)} ** recent_ring_size,
        recent_len: usize = 0,
        recent_head: usize = 0,

        // PageTriage & extraction counters.
        glyphs_extracted: u64 = 0,
        non_ws_glyph_count: u32 = 0,
        unmapped_glyph_count: u32 = 0,
        unmapped_or_pua_count: u32 = 0,
        closed_subpath_count: u32 = 0,

        pub fn init(arena: std.mem.Allocator, resolver: Resolver, crop_box: state.Rect) Self {
            return initRotated(arena, resolver, crop_box, 0);
        }

        pub fn initRotated(arena: std.mem.Allocator, resolver: Resolver, raw_crop_box: state.Rect, rotate_deg: i16) Self {
            const rot: u16 = if (raw_crop_box.isEmpty()) 0 else core.normalizeRotate(rotate_deg);
            const upright_box: state.Rect = switch (rot) {
                90, 270 => .{ .x0 = 0.0, .y0 = 0.0, .x1 = raw_crop_box.height(), .y1 = raw_crop_box.width() },
                180 => .{ .x0 = 0.0, .y0 = 0.0, .x1 = raw_crop_box.width(), .y1 = raw_crop_box.height() },
                else => raw_crop_box,
            };
            return .{
                .arena = arena,
                .resolver = resolver,
                .raw_crop_box = raw_crop_box,
                .crop_box = upright_box,
                .rotate_deg = rot,
            };
        }

        inline fn transformPoint(self: *const Self, x: f32, y: f32) [2]f32 {
            return switch (self.rotate_deg) {
                90 => .{
                    y - @as(f32, @floatCast(self.raw_crop_box.y0)),
                    @as(f32, @floatCast(self.raw_crop_box.x1)) - x,
                },
                180 => .{
                    @as(f32, @floatCast(self.raw_crop_box.x1)) - x,
                    @as(f32, @floatCast(self.raw_crop_box.y1)) - y,
                },
                270 => .{
                    @as(f32, @floatCast(self.raw_crop_box.y1)) - y,
                    x - @as(f32, @floatCast(self.raw_crop_box.x0)),
                },
                else => .{ x, y },
            };
        }

        inline fn transformBbox(self: *const Self, b: [4]f32) [4]f32 {
            if (self.rotate_deg == 0) return b;
            const p0 = self.transformPoint(b[0], b[1]);
            const p1 = self.transformPoint(b[2], b[3]);
            return .{
                @min(p0[0], p1[0]),
                @min(p0[1], p1[1]),
                @max(p0[0], p1[0]),
                @max(p0[1], p1[1]),
            };
        }

        /// Sets the active source content stream reference for subsequently recorded glyphs.
        pub fn setSourceStream(self: *Self, ref: core.ObjRef) void {
            self.current_source_stream = ref;
            self.pending_form_ref = null;
        }

        inline fn checkResolverOom(self: *const Self) std.mem.Allocator.Error!void {
            if (has_resolver) {
                const ResolverChild = comptime resolverTargetType(Resolver);
                if (@hasField(ResolverChild, "oom") and self.resolver.oom) {
                    return error.OutOfMemory;
                }
            }
        }

        // ---------------------------------------------------------------------
        // `content.Executor(Sink)` interface
        // ---------------------------------------------------------------------

        pub fn lookupFont(self: *Self, name: []const u8) ?*const font.FontMetrics {
            if (!has_resolver) return null;
            return self.resolver.lookupFont(name);
        }

        pub fn lookupPropertyActualText(self: *Self, prop_name: []const u8) ?[]const u8 {
            if (!has_resolver) return null;
            return self.resolver.lookupPropertyActualText(prop_name);
        }

        pub fn lookupMcidActualText(self: *Self, mcid: i64) ?[]const u8 {
            if (!has_resolver) return null;
            const ResolverChild = comptime resolverTargetType(Resolver);
            if (@hasDecl(ResolverChild, "lookupMcidActualText")) {
                return self.resolver.lookupMcidActualText(mcid);
            }
            return null;
        }

        pub fn resolveXObject(self: *Self, name: []const u8) anyerror!content.XObjectKind {
            self.pending_image_ref = null;
            self.pending_image_dims = .{ 0, 0 };
            self.pending_form_ref = null;
            if (!has_resolver) return .none;

            const kind = try self.resolver.resolveXObject(name);
            switch (kind) {
                .none => {},
                .image => {
                    const ResolverChild = comptime resolverTargetType(Resolver);
                    if (@hasDecl(ResolverChild, "lastImageObjRef")) {
                        self.pending_image_ref = self.resolver.lastImageObjRef();
                    }
                    if (@hasDecl(ResolverChild, "lastImageDims")) {
                        self.pending_image_dims = self.resolver.lastImageDims();
                    }
                },
                .form => |form| {
                    if (form.obj_key != 0) {
                        self.pending_form_ref = objRefFromKey(form.obj_key);
                    }
                },
            }
            return kind;
        }

        pub fn pushResourceScope(self: *Self, token: usize) void {
            if (self.stream_stack_depth < max_stream_stack) {
                self.stream_stack[self.stream_stack_depth] = self.current_source_stream;
                self.stream_stack_depth += 1;
            }
            if (self.pending_form_ref) |ref| {
                self.current_source_stream = ref;
                self.pending_form_ref = null;
            }
            if (has_resolver) {
                self.resolver.pushResourceScope(token);
            }
        }

        pub fn popResourceScope(self: *Self) void {
            if (self.stream_stack_depth > 0) {
                self.stream_stack_depth -= 1;
                self.current_source_stream = self.stream_stack[self.stream_stack_depth];
            }
            if (has_resolver) {
                self.resolver.popResourceScope();
            }
        }

        pub fn onGlyph(self: *Self, ev_in: content.GlyphEvent) anyerror!void {
            try self.checkResolverOom();
            // 1. Skip clipped, off-visible-box, empty, or NUL glyphs (matching ExtractSink).
            if (ev_in.clipped) return;
            if (!self.raw_crop_box.isEmpty() and isGlyphOutsideVisibleBox(self.raw_crop_box, ev_in.bbox)) return;
            if (ev_in.utf8.len == 0) return;
            if (ev_in.utf8.len == 1 and ev_in.utf8[0] == 0) return;

            // Scrub disallowed C0 control bytes (b < 0x20 except tab, LF, CR, FF) such as
            // InDesign 0x07 Indent-to-Here emitted via /ToUnicode. Fast-path when clean.
            var has_bad_c0 = false;
            for (ev_in.utf8) |b| {
                if (b < 0x20 and b != '\t' and b != '\n' and b != '\r' and b != 0x0C) {
                    has_bad_c0 = true;
                    break;
                }
            }
            var c0_stack_buf: [64]u8 = undefined;
            var ev = ev_in;
            if (has_bad_c0) {
                if (ev_in.utf8.len <= c0_stack_buf.len) {
                    var n: usize = 0;
                    for (ev_in.utf8) |b| {
                        if (b >= 0x20 or b == '\t' or b == '\n' or b == '\r' or b == 0x0C) {
                            c0_stack_buf[n] = b;
                            n += 1;
                        }
                    }
                    if (n == 0) return;
                    ev.utf8 = c0_stack_buf[0..n];
                } else {
                    var cleaned = try self.arena.alloc(u8, ev_in.utf8.len);
                    var n: usize = 0;
                    for (ev_in.utf8) |b| {
                        if (b >= 0x20 or b == '\t' or b == '\n' or b == '\r' or b == 0x0C) {
                            cleaned[n] = b;
                            n += 1;
                        }
                    }
                    if (n == 0) return;
                    ev.utf8 = cleaned[0..n];
                }
            }
            if (self.rotate_deg != 0) {
                const orig = self.transformPoint(ev_in.origin_x, ev_in.origin_y);
                const endp = self.transformPoint(ev_in.end_x, ev_in.end_y);
                ev.bbox = self.transformBbox(ev_in.bbox);
                ev.origin_x = orig[0];
                ev.origin_y = orig[1];
                ev.end_x = endp[0];
                ev.end_y = endp[1];
            }

            const is_ws = isAllAsciiOrUnicodeSpace(ev.utf8);

            // 2. Deduplicate pseudo-bold overlapping glyphs against recent ring.
            if (!is_ws and !ev.is_actual_text and self.isPseudoBoldDuplicate(ev)) {
                return;
            }

            // Grow `utf8_bytes` by 2x (small ~1-3 bytes/glyph) and append `GlyphQuad` into
            // fixed 16 KiB arena chunks with zero realloc copies or abandoned slabs.
            const take_len: usize = @min(ev.utf8.len, std.math.maxInt(u16));
            try growList2x(u8, &self.utf8_bytes, self.arena, take_len, initial_utf8_cap);

            const utf8_off = std.math.cast(u32, self.utf8_bytes.items.len) orelse return error.OutOfMemory;
            self.utf8_bytes.appendSliceAssumeCapacity(ev.utf8[0..take_len]);

            const is_pua = !is_ws and isPrivateUseArea(ev.utf8);
            const is_bad = !is_ws and (ev.unmapped or is_pua or isGarbledControlOrNonChar(ev.utf8));
            const flags = GlyphFlags{
                .unmapped = ev.unmapped,
                .stroked = isStrokedRenderMode(ev.render_mode),
                .invisible = ev.render_mode == 3,
                .whitespace = is_ws,
                .actual_text = ev.is_actual_text,
                .pua = is_pua,
            };

            const quad_idx = std.math.cast(u32, self.glyphs.len) orelse return error.OutOfMemory;
            try self.glyphs.append(self.arena, .{
                .bbox = ev.bbox,
                .origin_x = ev.origin_x,
                .origin_y = ev.origin_y,
                .end_x = ev.end_x,
                .end_y = ev.end_y,
                .font_size = ev.font_size,
                .space_width = ev.space_width,
                .utf8_offset = utf8_off,
                .utf8_len = @intCast(take_len),
                .writing_mode = @intFromEnum(ev.writing_mode),
                .flags = flags.toU8(),
                .source_stream = self.current_source_stream,
            });

            if (!is_ws) {
                self.non_ws_glyph_count +|= 1;
                if (ev.unmapped) {
                    self.unmapped_glyph_count +|= 1;
                }
                if (is_bad) {
                    self.unmapped_or_pua_count +|= 1;
                }
                if (take_len <= 16) {
                    self.recent_indices[self.recent_head] = quad_idx;
                    self.recent_x[self.recent_head] = ev.origin_x;
                    self.recent_y[self.recent_head] = ev.origin_y;
                    self.recent_head = (self.recent_head + 1) % recent_ring_size;
                    if (self.recent_len < recent_ring_size) self.recent_len += 1;
                }
            }

            self.glyphs_extracted += 1;
        }

        pub fn onRule(self: *Self, seg: state.RuleSeg) anyerror!void {
            if (self.rotate_deg == 0) {
                const thickness: f32 = if (seg.is_horizontal)
                    @abs(seg.y1 - seg.y0)
                else
                    @abs(seg.x1 - seg.x0);
                try self.rules.append(self.arena, .{
                    .x0 = seg.x0,
                    .y0 = seg.y0,
                    .x1 = seg.x1,
                    .y1 = seg.y1,
                    .thickness = thickness,
                    .is_horizontal = seg.is_horizontal,
                });
                return;
            }

            const p0 = self.transformPoint(seg.x0, seg.y0);
            const p1 = self.transformPoint(seg.x1, seg.y1);
            const is_horiz = if (self.rotate_deg == 90 or self.rotate_deg == 270)
                !seg.is_horizontal
            else
                seg.is_horizontal;
            if (is_horiz) {
                try self.rules.append(self.arena, .{
                    .x0 = @min(p0[0], p1[0]),
                    .y0 = p0[1],
                    .x1 = @max(p0[0], p1[0]),
                    .y1 = p1[1],
                    .thickness = @abs(p1[1] - p0[1]),
                    .is_horizontal = true,
                });
            } else {
                try self.rules.append(self.arena, .{
                    .x0 = p0[0],
                    .y0 = @min(p0[1], p1[1]),
                    .x1 = p1[0],
                    .y1 = @max(p0[1], p1[1]),
                    .thickness = @abs(p1[0] - p0[0]),
                    .is_horizontal = false,
                });
            }
        }

        pub fn onImage(self: *Self, box: state.ImageBox) anyerror!void {
            const ref = self.pending_image_ref;
            const dims = self.pending_image_dims;
            self.pending_image_ref = null;
            self.pending_image_dims = .{ 0, 0 };
            const pw = if (box.pixel_width > 0) box.pixel_width else dims[0];
            const ph = if (box.pixel_height > 0) box.pixel_height else dims[1];
            try self.images.append(self.arena, .{
                .bbox = self.transformBbox(box.bbox),
                .xobj_ref = ref,
                .pixel_width = pw,
                .pixel_height = ph,
            });
        }

        pub fn onClosedSubpaths(self: *Self, small_count: u32) void {
            self.closed_subpath_count +|= small_count;
        }

        /// Finalizes the recorded primitives into a flat, contiguous `PageTape` backed by `self.arena`.
        pub fn finish(self: *const Self) std.mem.Allocator.Error!PageTape {
            try self.checkResolverOom();
            return .{
                .glyphs = try self.glyphs.toFlatSlice(self.arena),
                .utf8_bytes = self.utf8_bytes.items,
                .rules = try self.rules.toFlatSlice(self.arena),
                .images = try self.images.toFlatSlice(self.arena),
                .crop_box = self.crop_box,
                .closed_subpath_count = self.closed_subpath_count,
                .unmapped_glyph_count = self.unmapped_glyph_count,
                .non_ws_glyph_count = self.non_ws_glyph_count,
                .unmapped_or_pua_count = self.unmapped_or_pua_count,
            };
        }

        fn isCombiningMarkUtf8(utf8: []const u8) bool {
            const view = std.unicode.Utf8View.init(utf8) catch return false;
            var it = view.iterator();
            const cp = it.nextCodepoint() orelse return false;
            if (it.nextCodepoint() != null) return false;
            return (cp >= 0x0300 and cp <= 0x036F) or
                (cp >= 0x0591 and cp <= 0x05C7) or
                (cp >= 0x0610 and cp <= 0x061A) or
                (cp >= 0x064B and cp <= 0x065F) or
                cp == 0x0670 or
                (cp >= 0x06D6 and cp <= 0x06ED) or
                (cp >= 0x1AB0 and cp <= 0x1AFF) or
                (cp >= 0x1DC0 and cp <= 0x1DFF) or
                (cp >= 0x20D0 and cp <= 0x20FF) or
                (cp >= 0xFE20 and cp <= 0xFE2F);
        }

        fn isPseudoBoldDuplicate(self: *const Self, ev: content.GlyphEvent) bool {
            if (self.recent_len == 0 or ev.utf8.len > 16) return false;
            if (isCombiningMarkUtf8(ev.utf8)) return false;
            const fs: f32 = if (ev.font_size > 0.1) ev.font_size else 12.0;
            const max_disp: f32 = 0.15 * fs;

            const lane_len = 16;
            const Vec = @Vector(lane_len, f32);
            const ex: Vec = @splat(ev.origin_x);
            const ey: Vec = @splat(ev.origin_y);
            const md: Vec = @splat(max_disp);
            const utf8_pool = self.utf8_bytes.items;

            var base: usize = 0;
            while (base < self.recent_len) : (base += lane_len) {
                const vx: Vec = self.recent_x[base..][0..lane_len].*;
                const vy: Vec = self.recent_y[base..][0..lane_len].*;
                var mask: u16 = @bitCast((@abs(ex - vx) < md) & (@abs(ey - vy) < md));
                while (mask != 0) {
                    const bit: usize = @ctz(mask);
                    mask &= mask - 1;
                    const i = base + bit;
                    if (i >= self.recent_len) break;
                    const prev = self.glyphs.at(self.recent_indices[i]);
                    if (prev.utf8_len != ev.utf8.len) continue;
                    if (!std.mem.eql(u8, prev.utf8Slice(utf8_pool), ev.utf8)) continue;

                    const dx = @abs(ev.origin_x - prev.origin_x);
                    const dy = @abs(ev.origin_y - prev.origin_y);
                    const overlap = bboxOverlapRatio(prev.bbox, ev.bbox);
                    if (overlap >= 0.85 or (dx < 0.03 * fs and dy < 0.03 * fs)) {
                        return true;
                    }
                }
            }
            return false;
        }
    };
}

/// Arena-friendly fixed-chunk collector that avoids exponential `ArenaAllocator` slab
/// abandonment during growth. Single-chunk pages materialize zero-copy; larger pages
/// flatten into one exact-size contiguous slice in `toFlatSlice`.
fn ChunkedList(comptime T: type, comptime chunk_len: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(chunk_len));
    const shift = std.math.log2_int(usize, chunk_len);
    const mask = chunk_len - 1;

    return struct {
        const Self = @This();
        const inline_chunks: usize = 16;

        inline_ptrs: [inline_chunks]*[chunk_len]T = undefined,
        ext_ptrs: std.ArrayListUnmanaged(*[chunk_len]T) = .empty,
        chunk_count: usize = 0,
        len: usize = 0,

        inline fn chunkPtr(self: *const Self, chunk_idx: usize) *[chunk_len]T {
            if (chunk_idx < inline_chunks) return self.inline_ptrs[chunk_idx];
            return self.ext_ptrs.items[chunk_idx - inline_chunks];
        }

        pub inline fn at(self: *const Self, idx: usize) *const T {
            return &self.chunkPtr(idx >> shift)[idx & mask];
        }

        pub fn append(self: *Self, arena: std.mem.Allocator, item: T) std.mem.Allocator.Error!void {
            const c_idx = self.len >> shift;
            const offset = self.len & mask;
            if (c_idx >= self.chunk_count) {
                const new_chunk = try arena.create([chunk_len]T);
                if (self.chunk_count < inline_chunks) {
                    self.inline_ptrs[self.chunk_count] = new_chunk;
                } else {
                    try self.ext_ptrs.append(arena, new_chunk);
                }
                self.chunk_count += 1;
            }
            self.chunkPtr(c_idx)[offset] = item;
            self.len += 1;
        }

        pub fn toFlatSlice(self: *const Self, arena: std.mem.Allocator) std.mem.Allocator.Error![]const T {
            if (self.len == 0) return &.{};
            if (self.chunk_count == 1) {
                return self.inline_ptrs[0][0..self.len];
            }
            const out = try arena.alloc(T, self.len);
            var written: usize = 0;
            for (0..self.chunk_count) |c_idx| {
                const take = @min(chunk_len, self.len - written);
                @memcpy(out[written .. written + take], self.chunkPtr(c_idx)[0..take]);
                written += take;
            }
            return out;
        }
    };
}

/// Standalone `PageTapeBuilder` requiring no external resource resolver (test-only).
const StandaloneTapeBuilder = PageTapeBuilder(void);

fn growList2x(
    comptime T: type,
    list: *std.ArrayListUnmanaged(T),
    arena: std.mem.Allocator,
    min_additional: usize,
    initial_cap: usize,
) std.mem.Allocator.Error!void {
    const needed = std.math.add(usize, list.items.len, min_additional) catch return error.OutOfMemory;
    if (needed <= list.capacity) return;
    var next_cap: usize = if (list.capacity == 0) initial_cap else (std.math.mul(usize, list.capacity, 2) catch needed);
    while (next_cap < needed) {
        next_cap = std.math.mul(usize, next_cap, 2) catch needed;
        if (next_cap == needed) break;
    }
    try list.ensureTotalCapacityPrecise(arena, next_cap);
}

fn resolverTargetType(comptime Resolver: type) type {
    return switch (@typeInfo(Resolver)) {
        .pointer => |p| p.child,
        else => Resolver,
    };
}

inline fn objRefFromKey(key: u64) core.ObjRef {
    return core.ObjRef.init(@truncate(key >> 16), @truncate(key & 0xFFFF));
}

inline fn isStrokedRenderMode(render_mode: i32) bool {
    return render_mode == 1 or render_mode == 2 or render_mode == 5 or render_mode == 6;
}

inline fn isGlyphOutsideVisibleBox(box: state.Rect, bbox: [4]f32) bool {
    const cx: f64 = (@as(f64, bbox[0]) + @as(f64, bbox[2])) * 0.5;
    const cy: f64 = (@as(f64, bbox[1]) + @as(f64, bbox[3])) * 0.5;
    return cx < box.x0 or cx > box.x1 or cy < box.y0 or cy > box.y1;
}

inline fn bboxOverlapRatio(a: [4]f32, b: [4]f32) f32 {
    const ix0 = @max(a[0], b[0]);
    const iy0 = @max(a[1], b[1]);
    const ix1 = @min(a[2], b[2]);
    const iy1 = @min(a[3], b[3]);
    if (ix1 <= ix0 or iy1 <= iy0) return 0.0;
    const inter = (ix1 - ix0) * (iy1 - iy0);
    const area_a = @max(0.0, a[2] - a[0]) * @max(0.0, a[3] - a[1]);
    const area_b = @max(0.0, b[2] - b[0]) * @max(0.0, b[3] - b[1]);
    const denom = @min(area_a, area_b);
    if (denom <= 1e-6) return 0.0;
    return inter / denom;
}

fn isAllAsciiOrUnicodeSpace(utf8: []const u8) bool {
    if (utf8.len == 1 and utf8[0] < 0x80) {
        const b = utf8[0];
        return b == ' ' or (b >= 0x09 and b <= 0x0D);
    }
    var i: usize = 0;
    while (i < utf8.len) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch return false;
        if (i + len > utf8.len) return false;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch return false;
        const ws = switch (cp) {
            ' ', '\t', '\n', '\r', 0x0B, 0x0C, 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
            else => false,
        };
        if (!ws) return false;
        i += len;
    }
    return true;
}

fn popCount256(mask: [4]u64) u32 {
    var sum: u32 = 0;
    for (mask) |w| sum += @popCount(w);
    return sum;
}

fn rectToGridMask(page_box: state.Rect, r: state.Rect) [4]u64 {
    var out: [4]u64 = .{ 0, 0, 0, 0 };
    const pw = page_box.width();
    const ph = page_box.height();
    if (pw <= 1e-6 or ph <= 1e-6) return out;
    const clamped = r.intersect(page_box);
    if (clamped.isEmpty()) return out;

    const fx0 = std.math.clamp((clamped.x0 - page_box.x0) / pw * 16.0, 0.0, 16.0);
    const fx1 = std.math.clamp((clamped.x1 - page_box.x0) / pw * 16.0, 0.0, 16.0);
    const fy0 = std.math.clamp((clamped.y0 - page_box.y0) / ph * 16.0, 0.0, 16.0);
    const fy1 = std.math.clamp((clamped.y1 - page_box.y0) / ph * 16.0, 0.0, 16.0);

    const cx0: usize = @min(@as(usize, @intFromFloat(@floor(fx0))), 15);
    const cx1: usize = @min(@as(usize, @intFromFloat(@ceil(fx1))), 16);
    const cy0: usize = @min(@as(usize, @intFromFloat(@floor(fy0))), 15);
    const cy1: usize = @min(@as(usize, @intFromFloat(@ceil(fy1))), 16);

    var row = cy0;
    while (row < cy1) : (row += 1) {
        const cell_y0 = @as(f64, @floatFromInt(row));
        const cell_y1 = cell_y0 + 1.0;
        if (@min(fy1, cell_y1) - @max(fy0, cell_y0) < 0.35) continue;
        var col = cx0;
        while (col < cx1) : (col += 1) {
            const cell_x0 = @as(f64, @floatFromInt(col));
            const cell_x1 = cell_x0 + 1.0;
            if (@min(fx1, cell_x1) - @max(fx0, cell_x0) < 0.35) continue;
            const bit_idx = row * 16 + col;
            out[bit_idx >> 6] |= (@as(u64, 1) << @as(u6, @intCast(bit_idx & 63)));
        }
    }
    return out;
}

fn isPrivateUseArea(utf8: []const u8) bool {
    if (utf8.len == 0 or utf8[0] < 0x80) return false;
    const len = std.unicode.utf8ByteSequenceLength(utf8[0]) catch return false;
    if (len > utf8.len) return false;
    const cp = std.unicode.utf8Decode(utf8[0..len]) catch return false;
    return (cp >= 0xE000 and cp <= 0xF8FF) or (cp >= 0xF0000 and cp <= 0x10FFFD) or cp == 0xFFFD;
}


fn isStrongRtlCp(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x05FF) or
        (cp >= 0x0600 and cp <= 0x06FF) or
        (cp >= 0x0750 and cp <= 0x077F) or
        (cp >= 0x08A0 and cp <= 0x08FF) or
        (cp >= 0xFB50 and cp <= 0xFDFF) or
        (cp >= 0xFE70 and cp <= 0xFEFF);
}

fn isRtlLetterCp(cp: u21) bool {
    return isStrongRtlCp(cp) and !(cp >= 0x0660 and cp <= 0x0669) and !(cp >= 0x06F0 and cp <= 0x06F9);
}

fn isLtrOrDigitCp(cp: u21) bool {
    return (cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z') or
        (cp >= '0' and cp <= '9') or
        (cp >= 0x00C0 and cp <= 0x024F);
}

fn isLtrAlphaCp(cp: u21) bool {
    return (cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z') or
        (cp >= 0x00C0 and cp <= 0x024F);
}

fn isCombiningMarkCp(cp: u21) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x0591 and cp <= 0x05C7) or
        (cp >= 0x0610 and cp <= 0x061A) or
        (cp >= 0x064B and cp <= 0x065F) or
        (cp == 0x0670) or
        (cp >= 0x06D6 and cp <= 0x06ED);
}

fn isBidiBridgeCp(cp: u21) bool {
    return cp == ' ' or cp == '.' or cp == ',' or cp == '/' or cp == '-' or cp == ':' or cp == '+' or cp == '%' or cp == '_';
}

const BidiCluster = struct {
    start: usize,
    end: usize,
    first_cp: u21,
    has_rtl: bool,
    has_ltr_alpha: bool,
    has_ltr_or_digit: bool,
};

pub fn reorderVisualBidiUtf8(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), line_start: usize) std.mem.Allocator.Error!void {
    const line = out.items[line_start..];
    if (line.len < 2) return;

    var has_non_ascii = false;
    for (line) |b| {
        if (b >= 0x80) {
            has_non_ascii = true;
            break;
        }
    }
    if (!has_non_ascii) return;

    var clusters: std.ArrayListUnmanaged(BidiCluster) = .empty;
    defer clusters.deinit(gpa);

    var rtl_count: usize = 0;
    var ltr_count: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const end = @min(i + seq_len, line.len);
        const cp: u21 = std.unicode.utf8Decode(line[i..end]) catch 0xFFFD;
        if (isCombiningMarkCp(cp) and clusters.items.len > 0) {
            clusters.items[clusters.items.len - 1].end = end;
            i = end;
            continue;
        }
        const h_rtl = isRtlLetterCp(cp);
        const h_ltr_a = isLtrAlphaCp(cp);
        const h_ltr_d = isLtrOrDigitCp(cp);
        if (h_rtl) rtl_count += 1;
        if (h_ltr_a) ltr_count += 1;
        try clusters.append(gpa, .{
            .start = i,
            .end = end,
            .first_cp = cp,
            .has_rtl = h_rtl,
            .has_ltr_alpha = h_ltr_a,
            .has_ltr_or_digit = h_ltr_d,
        });
        i = end;
    }

    if (rtl_count < 1 or clusters.items.len < 2) return;

    const cs = clusters.items;
    var tmp: std.ArrayListUnmanaged(u8) = .empty;
    defer tmp.deinit(gpa);
    try tmp.ensureTotalCapacity(gpa, line.len);

    if (rtl_count > ltr_count) {
        // RTL paragraph: walk visual left-to-right clusters from right to left,
        // keeping embedded LTR/numeric spans forward left-to-right.
        var idx = cs.len;
        while (idx > 0) {
            const c = cs[idx - 1];
            if (c.has_ltr_or_digit) {
                var span_start = idx - 1;
                while (span_start > 0) {
                    const prev = cs[span_start - 1];
                    if (prev.has_ltr_or_digit) {
                        span_start -= 1;
                        continue;
                    }
                    if (isBidiBridgeCp(prev.first_cp)) {
                        var peek = span_start - 1;
                        while (peek > 0 and isBidiBridgeCp(cs[peek - 1].first_cp)) peek -= 1;
                        if (peek > 0 and cs[peek - 1].has_ltr_or_digit) {
                            span_start = peek - 1;
                            continue;
                        }
                    }
                    break;
                }
                for (span_start..idx) |k| {
                    tmp.appendSliceAssumeCapacity(line[cs[k].start..cs[k].end]);
                }
                idx = span_start;
            } else {
                tmp.appendSliceAssumeCapacity(line[c.start..c.end]);
                idx -= 1;
            }
        }
    } else {
        // LTR paragraph with embedded RTL: walk left to right, reversing each
        // maximal contiguous visual-RTL cluster sub-span in place.
        var idx: usize = 0;
        while (idx < cs.len) {
            if (cs[idx].has_rtl) {
                var span_end = idx + 1;
                var last_rtl = idx + 1;
                while (span_end < cs.len) {
                    if (cs[span_end].has_rtl) {
                        span_end += 1;
                        last_rtl = span_end;
                    } else if (isBidiBridgeCp(cs[span_end].first_cp) or
                        (cs[span_end].first_cp >= 0x0600 and cs[span_end].first_cp <= 0x06FF))
                    {
                        span_end += 1;
                    } else {
                        break;
                    }
                }
                var k = last_rtl;
                while (k > idx) {
                    k -= 1;
                    tmp.appendSliceAssumeCapacity(line[cs[k].start..cs[k].end]);
                }
                idx = last_rtl;
            } else {
                tmp.appendSliceAssumeCapacity(line[cs[idx].start..cs[idx].end]);
                idx += 1;
            }
        }
    }

    @memcpy(out.items[line_start .. line_start + line.len], tmp.items);
}

fn isGarbledControlOrNonChar(utf8: []const u8) bool {
    var i: usize = 0;
    while (i < utf8.len) {
        const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch return true;
        if (i + len > utf8.len) return true;
        const cp = std.unicode.utf8Decode(utf8[i .. i + len]) catch return true;
        if (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)) return true;
        if (cp == 0xFFFD or (cp & 0xFFFE) == 0xFFFE or (cp >= 0xFDD0 and cp <= 0xFDEF)) return true;
        i += len;
    }
    return false;
}

// =============================================================================
// Unit tests
// =============================================================================

const MockResolver = struct {
    form_stream: []const u8 = &.{},
    form_ref: core.ObjRef = core.ObjRef.init(42, 0),
    image_ref: core.ObjRef = core.ObjRef.init(99, 0),
    last_img_ref: ?core.ObjRef = null,
    scope_depth: usize = 0,

    pub fn lookupFont(_: *MockResolver, _: []const u8) ?*const font.FontMetrics {
        return null;
    }

    pub fn lookupPropertyActualText(_: *MockResolver, prop_name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, prop_name, "MC0")) return "\xFE\xFF\x30\x42"; // "あ"
        return null;
    }

    pub fn resolveXObject(self: *MockResolver, name: []const u8) anyerror!content.XObjectKind {
        self.last_img_ref = null;
        if (std.mem.eql(u8, name, "Fm1")) {
            return .{ .form = .{
                .obj_key = self.form_ref.toKey(),
                .stream_bytes = self.form_stream,
                .matrix = state.Matrix.translation(0.0, -20.0),
                .bbox = .{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 200 },
                .resource_token = 1,
            } };
        }
        if (std.mem.eql(u8, name, "Im1")) {
            self.last_img_ref = self.image_ref;
            return .image;
        }
        return .none;
    }

    pub fn lastImageObjRef(self: *const MockResolver) ?core.ObjRef {
        return self.last_img_ref;
    }

    pub fn pushResourceScope(self: *MockResolver, _: usize) void {
        self.scope_depth += 1;
    }

    pub fn popResourceScope(self: *MockResolver) void {
        if (self.scope_depth > 0) self.scope_depth -= 1;
    }
};

test "PageTapeBuilder records GlyphQuads, RuleSegs, ImageBoxes, source_stream, and emits exact text" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    var resolver = MockResolver{
        .form_stream = "BT /F1 10 Tf 10 100 Td (Form) Tj ET",
        .form_ref = core.ObjRef.init(42, 0),
        .image_ref = core.ObjRef.init(99, 0),
    };

    const page_box = state.Rect{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };
    var builder = PageTapeBuilder(*MockResolver).init(scratch.allocator(), &resolver, page_box);
    const page_stream_ref = core.ObjRef.init(7, 0);
    builder.setSourceStream(page_stream_ref);

    var exec = content.Executor(PageTapeBuilder(*MockResolver)).init(scratch.allocator(), &builder);
    defer exec.deinit();

    // Stream exercises:
    // - Horizontal rule (`re f`)
    // - Image XObject (`/Im1 Do`) with ObjRef capture
    // - Inline image (`BI..EI`) with null xobj_ref
    // - Clipping (`IN` inside clip, `OUT` clipped)
    // - Pseudo-bold duplicate (`A` drawn twice with 0.2pt shift -> collapsed to single `A`)
    // - Stroked render mode (`1 Tr`)
    // - Word spacing gap & line break
    // - Form XObject (`/Fm1 Do`) tracking nested `source_stream = ObjRef(42, 0)`
    const stream =
        \\10 500 200 1 re f
        \\q 100 0 0 80 20 30 cm /Im1 Do Q
        \\q 50 0 0 40 200 30 cm BI /W 1 /H 1 /CS /G /BPC 8 ID X EI Q
        \\q 0 0 300 700 re W n
        \\BT
        \\/F1 12 Tf
        \\1 0 0 1 10 600 Tm
        \\(A) Tj
        \\1 0 0 1 10.2 600 Tm
        \\(A) Tj
        \\1 Tr
        \\1 0 0 1 50 600 Tm
        \\(B) Tj
        \\0 Tr
        \\1 0 0 1 400 600 Tm
        \\(OUT) Tj
        \\ET
        \\Q
        \\/Fm1 Do
    ;
    try exec.execute(stream);

    const tape = try builder.finish();
    try std.testing.expectEqual(@as(usize, 6), tape.glyphs.len); // 'A', 'B', 'F', 'o', 'r', 'm'
    try std.testing.expectEqual(@as(usize, 1), tape.rules.len);
    try std.testing.expect(tape.rules[0].is_horizontal);
    try std.testing.expectEqual(@as(usize, 2), tape.images.len);
    try std.testing.expectEqual(core.ObjRef.init(99, 0), tape.images[0].xobj_ref.?);
    try std.testing.expectEqual(@as(?core.ObjRef, null), tape.images[1].xobj_ref);

    // Verify source_stream & flags captured accurately on page glyphs and Form XObject glyphs.
    try std.testing.expectEqual(page_stream_ref, tape.glyphs[0].source_stream);
    try std.testing.expect(!tape.glyphs[0].parsedFlags().stroked);
    try std.testing.expect(tape.glyphs[1].parsedFlags().stroked);
    try std.testing.expectEqual(core.ObjRef.init(42, 0), tape.glyphs[2].source_stream);

    // Emit text and verify exact word-space, newline, and trailing form-feed formatting.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try tape.emitText(std.testing.allocator, &out);
    try std.testing.expectEqualStrings("A B\nForm\x0C", out.items);
    try std.testing.expectEqual(core.PageTriage.born_digital, tape.computeTriage());
}

test "PageTape computes five-class PageTriage accurately with zero leaks" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    const page_box = state.Rect{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };

    // 1. Image-only scan (>= 35% coverage, 0 glyphs)
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);
        try b.onImage(.{ .bbox = .{ 0, 0, 80, 80 } });
        const t = try b.finish();
        try std.testing.expectEqual(core.PageTriage.image_only_scan, t.computeTriage());
        try std.testing.expect(t.needsOcr());
    }

    // 2. Vector outlined text (>= 300 small closed subpaths, 0 glyphs)
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);
        b.onClosedSubpaths(350);
        const t = try b.finish();
        try std.testing.expectEqual(core.PageTriage.vector_outlined_text, t.computeTriage());
        try std.testing.expectEqual(@as(u32, 350), t.closed_subpath_count);
    }

    // 3. Garbled encoding (>30% unmapped or PUA with >= 10 non-ws glyphs)
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);
        for (0..10) |i| {
            const x: f32 = @floatFromInt(i * 8 + 2);
            try b.onGlyph(.{
                .utf8 = if (i < 4) "\u{FFFD}" else "x",
                .code = @intCast(i),
                .cid = @intCast(i),
                .bbox = .{ x, 10, x + 6, 22 },
                .origin_x = x,
                .origin_y = 10,
                .end_x = x + 6,
                .end_y = 10,
                .font_size = 12,
                .space_width = 3,
                .writing_mode = .horizontal,
                .unmapped = i < 4,
                .render_mode = 0,
                .clipped = false,
            });
        }
        const t = try b.finish();
        try std.testing.expectEqual(@as(u32, 4), t.unmapped_glyph_count);
        try std.testing.expectEqual(core.PageTriage.garbled_encoding, t.computeTriage());
    }

    // 4. Hybrid partial scan (>= 50% image coverage + < 50 non-ws glyphs)
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);
        try b.onImage(.{ .bbox = .{ 0, 0, 80, 80 } });
        try b.onGlyph(.{
            .utf8 = "H",
            .code = 'H',
            .cid = 'H',
            .bbox = .{ 5, 5, 11, 17 },
            .origin_x = 5,
            .origin_y = 5,
            .end_x = 11,
            .end_y = 5,
            .font_size = 12,
            .space_width = 3,
            .writing_mode = .horizontal,
            .unmapped = false,
            .render_mode = 0,
            .clipped = false,
        });
        const t = try b.finish();
        try std.testing.expectEqual(core.PageTriage.hybrid_partial_scan, t.computeTriage());
    }
}

test "PageTape vertical Japanese text and multi-page emitText buffer reuse" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    const page_box = state.Rect{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 };
    var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);

    // Two vertical columns: x=500 ("日本"), x=480 ("語")
    const chars = [_]struct { s: []const u8, x: f32, y: f32, ey: f32 }{
        .{ .s = "日", .x = 500, .y = 700, .ey = 688 },
        .{ .s = "本", .x = 500, .y = 688, .ey = 676 },
        .{ .s = "語", .x = 480, .y = 700, .ey = 688 },
    };
    for (chars) |c| {
        try b.onGlyph(.{
            .utf8 = c.s,
            .code = 1,
            .cid = 1,
            .bbox = .{ c.x - 6, c.ey, c.x + 6, c.y },
            .origin_x = c.x,
            .origin_y = c.y,
            .end_x = c.x,
            .end_y = c.ey,
            .font_size = 12,
            .space_width = 3,
            .writing_mode = .vertical,
            .unmapped = false,
            .render_mode = 0,
            .clipped = false,
        });
    }

    const t1 = try b.finish();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try t1.emitText(std.testing.allocator, &out);

    // Second page starting with leading whitespace followed by newline transition
    // must NOT inject a spurious newline after Page 1's `\f`.
    scratch.reset();
    var b2 = StandaloneTapeBuilder.init(scratch.allocator(), {}, page_box);
    try b2.onGlyph(.{
        .utf8 = " ",
        .code = ' ',
        .cid = 0,
        .bbox = .{ 10, 700, 14, 712 },
        .origin_x = 10,
        .origin_y = 700,
        .end_x = 14,
        .end_y = 700,
        .font_size = 12,
        .space_width = 3,
        .writing_mode = .horizontal,
        .unmapped = false,
        .render_mode = 0,
        .clipped = false,
    });
    try b2.onGlyph(.{
        .utf8 = "Z",
        .code = 'Z',
        .cid = 0,
        .bbox = .{ 10, 600, 18, 612 },
        .origin_x = 10,
        .origin_y = 600,
        .end_x = 18,
        .end_y = 600,
        .font_size = 12,
        .space_width = 3,
        .writing_mode = .horizontal,
        .unmapped = false,
        .render_mode = 0,
        .clipped = false,
    });
    const t2 = try b2.finish();
    try t2.emitText(std.testing.allocator, &out);

    try std.testing.expectEqualStrings("日本\n語\x0CZ\x0C", out.items);
}

test "PageTape edge cases: empty page, NUL stripping, off-CropBox culling, Unicode spaces, ActualText, and PUA triage" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    const crop = state.Rect{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 200 };

    // 1. Empty page emits only form-feed and born_digital triage.
    {
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, crop);
        const t = try b.finish();
        try std.testing.expectEqual(@as(usize, 0), t.glyphs.len);
        try std.testing.expectEqual(core.PageTriage.born_digital, t.computeTriage());
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try t.emitText(std.testing.allocator, &out);
        try std.testing.expectEqualStrings("\x0C", out.items);
    }

    // 2. NUL, empty, off-CropBox, ideographic space (\u{3000}), ActualText repeat, and >16B string.
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, crop);

        // Stripped: NUL, empty, off-CropBox
        try b.onGlyph(.{ .utf8 = "\x00", .code = 0, .cid = 0, .bbox = .{ 10, 10, 16, 22 }, .origin_x = 10, .origin_y = 10, .end_x = 16, .end_y = 10, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false });
        try b.onGlyph(.{ .utf8 = "", .code = 0, .cid = 0, .bbox = .{ 10, 10, 16, 22 }, .origin_x = 10, .origin_y = 10, .end_x = 16, .end_y = 10, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false });
        try b.onGlyph(.{ .utf8 = "X", .code = 'X', .cid = 'X', .bbox = .{ 250, 10, 260, 22 }, .origin_x = 250, .origin_y = 10, .end_x = 260, .end_y = 10, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false });

        // ActualText repeated at same position must NOT be pseudo-bold deduped
        try b.onGlyph(.{ .utf8 = "fi", .code = 1, .cid = 1, .bbox = .{ 10, 100, 20, 112 }, .origin_x = 10, .origin_y = 100, .end_x = 20, .end_y = 100, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false, .is_actual_text = true });
        try b.onGlyph(.{ .utf8 = "fi", .code = 1, .cid = 1, .bbox = .{ 10, 100, 20, 112 }, .origin_x = 10, .origin_y = 100, .end_x = 20, .end_y = 100, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false, .is_actual_text = true });

        // Consecutive Unicode spaces collapse to single ASCII space
        try b.onGlyph(.{ .utf8 = "\u{3000}", .code = 0x3000, .cid = 0, .bbox = .{ 20, 100, 32, 112 }, .origin_x = 20, .origin_y = 100, .end_x = 32, .end_y = 100, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false });
        try b.onGlyph(.{ .utf8 = "\u{00A0}", .code = 0xA0, .cid = 0, .bbox = .{ 32, 100, 36, 112 }, .origin_x = 32, .origin_y = 100, .end_x = 36, .end_y = 100, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 0, .clipped = false });

        // >16 byte payload
        try b.onGlyph(.{ .utf8 = "0123456789ABCDEFGH", .code = 2, .cid = 2, .bbox = .{ 36, 100, 120, 112 }, .origin_x = 36, .origin_y = 100, .end_x = 120, .end_y = 100, .font_size = 12, .space_width = 3, .writing_mode = .horizontal, .unmapped = false, .render_mode = 3, .clipped = false });

        const t = try b.finish();
        try std.testing.expectEqual(@as(usize, 5), t.glyphs.len);
        try std.testing.expect(t.glyphs[4].parsedFlags().invisible);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try t.emitTextBody(std.testing.allocator, &out);
        try std.testing.expectEqualStrings("fi fi 0123456789ABCDEFGH", out.items);
    }

    // 3. PUA glyphs without `unmapped=true` still trigger `.garbled_encoding`.
    {
        scratch.reset();
        var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, crop);
        for (0..10) |i| {
            const x: f32 = @floatFromInt(i * 10 + 5);
            try b.onGlyph(.{
                .utf8 = if (i < 4) "\u{E001}" else "a",
                .code = @intCast(i),
                .cid = @intCast(i),
                .bbox = .{ x, 50, x + 6, 62 },
                .origin_x = x,
                .origin_y = 50,
                .end_x = x + 6,
                .end_y = 50,
                .font_size = 12,
                .space_width = 3,
                .writing_mode = .horizontal,
                .unmapped = false,
                .render_mode = 0,
                .clipped = false,
            });
        }
        const t = try b.finish();
        try std.testing.expectEqual(@as(u32, 0), t.unmapped_glyph_count);
        try std.testing.expectEqual(core.PageTriage.garbled_encoding, t.computeTriage());
    }
}

test "PageTape multi-chunk flattening preserves exact order and zero leaks above chunk boundaries" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    const crop = state.Rect{ .x0 = 0, .y0 = 0, .x1 = 10000, .y1 = 1000 };
    var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, crop);

    // Push 600 glyphs (> 2 chunks of 256) and 150 rules (> 1 chunk of 128).
    var expected: [600]u8 = undefined;
    for (0..600) |i| {
        const ch: u8 = @intCast('A' + (i % 26));
        expected[i] = ch;
        const x: f32 = @floatFromInt(i * 6);
        try b.onGlyph(.{
            .utf8 = expected[i .. i + 1],
            .code = ch,
            .cid = ch,
            .bbox = .{ x, 100, x + 6, 112 },
            .origin_x = x,
            .origin_y = 100,
            .end_x = x + 6,
            .end_y = 100,
            .font_size = 12,
            .space_width = 3,
            .writing_mode = .horizontal,
            .unmapped = false,
            .render_mode = 0,
            .clipped = false,
        });
    }
    for (0..150) |i| {
        const y: f32 = @floatFromInt(i * 4);
        try b.onRule(.{ .x0 = 0, .y0 = y, .x1 = 100, .y1 = y, .is_horizontal = true });
    }

    const t = try b.finish();
    try std.testing.expectEqual(@as(usize, 600), t.glyphs.len);
    try std.testing.expectEqual(@as(usize, 150), t.rules.len);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try t.emitTextBody(std.testing.allocator, &out);
    try std.testing.expectEqualStrings(&expected, out.items);
}

test "Regression: PageTapeBuilder deduplicates >16-char fake-bold lines and triages <10 garbled glyphs and vector outlines" {
    var scratch = core.PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    var b = StandaloneTapeBuilder.init(scratch.allocator(), {}, .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 });
    const heading = "Chapter2SoumuMinistryDigitalStrategy40Ch";
    for (0..2) |pass| {
        const dx: f32 = if (pass == 1) 0.2 else 0.0;
        for (heading, 0..) |ch, idx| {
            const x: f32 = 72.0 + @as(f32, @floatFromInt(idx)) * 7.0 + dx;
            const buf = [1]u8{ch};
            try b.onGlyph(.{
                .utf8 = &buf,
                .code = ch,
                .cid = ch,
                .bbox = .{ x, 700.0, x + 6.5, 712.0 },
                .origin_x = x,
                .origin_y = 700.0,
                .end_x = x + 7.0,
                .end_y = 700.0,
                .font_size = 12.0,
                .space_width = 3.0,
                .writing_mode = .horizontal,
                .unmapped = false,
                .render_mode = 0,
                .clipped = false,
            });
        }
    }
    const tape = try b.finish();
    try std.testing.expectEqual(heading.len, tape.glyphs.len);

    // <10 garbled non-ws glyphs (e.g. 4 unmapped glyphs) must classify as .garbled_encoding.
    const t_garbled = PageTape{
        .crop_box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 },
        .non_ws_glyph_count = 4,
        .unmapped_glyph_count = 4,
        .unmapped_or_pua_count = 4,
    };
    try std.testing.expectEqual(core.PageTriage.garbled_encoding, t_garbled.computeTriage());

    // >= 300 closed subpaths with a tiny 3-char label must classify as .vector_outlined_text.
    const t_vec = PageTape{
        .crop_box = .{ .x0 = 0, .y0 = 0, .x1 = 612, .y1 = 792 },
        .closed_subpath_count = 350,
        .non_ws_glyph_count = 3,
    };
    try std.testing.expectEqual(core.PageTriage.vector_outlined_text, t_vec.computeTriage());
}
