const std = @import("std");
const core = @import("../core/core.zig");
const font = @import("../font/font.zig");
const content = @import("../content/content.zig");
const resources = @import("resources.zig");

/// Per-page extraction result produced lock-free by a single worker.
pub const PageResult = struct {
    text: []u8,
    glyphs_extracted: u64,
    triage: core.PageTriage,
    needs_ocr: bool,
};

const RecentGlyph = struct {
    utf8_buf: [16]u8 = .{0} ** 16,
    utf8_len: u8 = 0,
    bbox: [4]f32 = .{ 0, 0, 0, 0 },
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    font_size: f32 = 0,

    fn utf8Slice(self: *const RecentGlyph) []const u8 {
        return self.utf8_buf[0..self.utf8_len];
    }
};

const ResourceScope = struct {
    /// Ordered leaf-to-root resource dictionaries for the current page or Form XObject.
    dicts: []const core.DictView = &.{},
};

const CachedForm = struct {
    stream_bytes: []const u8,
    matrix: content.Matrix,
    bbox: ?content.Rect,
    resource_token: usize,
};

const CachedXObject = union(enum) {
    image,
    form: CachedForm,
};

/// Single-pass direct `content.Executor` sink assembling normalized UTF-8 text,
/// filtering clipped and pseudo-bold duplicate glyphs, and computing `PageTriage`.
pub const ExtractSink = struct {
    pub const recent_ring_size: usize = 16;
    pub const max_scope_depth: usize = 20;
    pub const max_form_cache_entries: usize = 128;
    pub const max_form_cache_bytes: usize = 8 * 1024 * 1024;

    doc: *const core.Document,
    res_table: *const resources.ResourceTable,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    crop_box: content.Rect,

    /// Page-scoped output buffer.
    out: std.ArrayListUnmanaged(u8) = .empty,

    /// Resource scope stack (index 0 = page `/Resources` chain, deeper = Form XObject `/Resources`).
    scopes: [max_scope_depth]ResourceScope = undefined,
    scope_depth: usize = 0,
    /// Temporary Form XObject scope storage indexed by `resource_token`.
    form_scopes: std.ArrayListUnmanaged(ResourceScope) = .empty,
    /// Cache of rare inline (direct, non-indirect) fonts decoded lazily into `scratch.allocator()`.
    inline_fonts: std.StringHashMapUnmanaged(*const font.FontMetrics) = .empty,
    /// Cache of resolved indirect category sub-dictionaries (e.g. `/Font 10 0 R`, `/XObject 11 0 R`).
    resolved_cat_dicts: std.AutoHashMapUnmanaged(u64, core.DictView) = .empty,
    /// Bounded page-scoped cache of decoded XObjects keyed by `ObjRef.toKey()` (`u64`).
    xobj_cache: std.AutoHashMapUnmanaged(u64, CachedXObject) = .empty,
    /// Bounded page-scoped cache of decoded annotation `/AP /N` streams keyed by `ObjRef.toKey()`.
    annot_stream_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    form_cache_bytes: usize = 0,

    // Previous emitted glyph tracking for word spacing and line breaks.
    has_prev: bool = false,
    prev_origin_x: f32 = 0.0,
    prev_origin_y: f32 = 0.0,
    prev_end_x: f32 = 0.0,
    prev_end_y: f32 = 0.0,
    prev_font_size: f32 = 12.0,
    prev_space_width: f32 = 3.0,
    prev_writing_mode: font.WritingMode = .horizontal,
    last_was_ws: bool = true,

    // Recent glyph ring for pseudo-bold duplicate detection (covers both char-by-char and word-by-word double draws).
    recent: [recent_ring_size]RecentGlyph = undefined,
    recent_len: usize = 0,
    recent_head: usize = 0,

    // Stats & PageTriage counters.
    glyphs_extracted: u64 = 0,
    non_ws_glyphs: u64 = 0,
    unmapped_or_pua_glyphs: u64 = 0,
    image_area_sum: f64 = 0.0,
    small_closed_subpaths: u32 = 0,
    rule_count: u32 = 0,

    pub fn init(
        doc: *const core.Document,
        res_table: *const resources.ResourceTable,
        scratch: *core.PageScratch,
        out_alloc: std.mem.Allocator,
        page: core.PageMeta,
    ) anyerror!ExtractSink {
        const media = content.Rect.fromArray(page.media_box);
        const crop = content.Rect.fromArray(page.crop_box);
        const inter = if (!media.isEmpty() and !crop.isEmpty()) crop.intersect(media) else crop;
        const visible_box = if (!inter.isEmpty()) inter else if (!crop.isEmpty()) crop else media;

        var self = ExtractSink{
            .doc = doc,
            .res_table = res_table,
            .scratch = scratch,
            .out_alloc = out_alloc,
            .crop_box = visible_box,
        };

        // Resolve page's `/Resources` chain once into `scratch.allocator()`.
        var page_dicts: std.ArrayListUnmanaged(core.DictView) = .empty;
        if (page.resources_chain.len > 0) {
            for (page.resources_chain) |rv| {
                const resolved = doc.resolveIndirect(scratch, rv) catch continue;
                if (resolved.asDict()) |d| {
                    try page_dicts.append(scratch.allocator(), d);
                }
            }
        } else if (page.resources) |rv| {
            const resolved = doc.resolveIndirect(scratch, rv) catch .null_val;
            if (resolved.asDict()) |d| {
                try page_dicts.append(scratch.allocator(), d);
            }
        }

        self.scopes[0] = .{ .dicts = page_dicts.items };
        self.scope_depth = 1;
        return self;
    }

    pub fn deinit(self: *ExtractSink) void {
        self.out.deinit(self.out_alloc);
    }

    fn currentScope(self: *const ExtractSink) ResourceScope {
        if (self.scope_depth == 0) return .{};
        return self.scopes[self.scope_depth - 1];
    }

    /// Look up a named entry inside a sub-dictionary (e.g. `.Font`, `.XObject`, `.Properties`),
    /// searching current scope first and falling back to parent scopes if absent.
    /// Indirect category dictionaries (e.g. `/Font 10 0 R`) are resolved BEFORE looking up `name`
    /// in `scratch.local_names` so dynamic names inside indirect dicts are interned first.
    fn findResourceEntry(self: *ExtractSink, category: core.NameId, name: []const u8) ?core.Value {
        var cached_nid: ?core.NameId = self.scratch.local_names.lookup(name);
        var s_idx: usize = self.scope_depth;
        while (s_idx > 0) {
            s_idx -= 1;
            for (self.scopes[s_idx].dicts) |res_dict| {
                const cat_val = res_dict.get(category) orelse continue;
                const cat_dict: core.DictView = switch (cat_val) {
                    .dict => |d| d,
                    .indirect => |ref| blk: {
                        const key = ref.toKey();
                        if (self.resolved_cat_dicts.get(key)) |cached| break :blk cached;
                        const cat_direct = self.doc.resolveIndirect(self.scratch, cat_val) catch continue;
                        const d = cat_direct.asDict() orelse continue;
                        self.resolved_cat_dicts.put(self.scratch.allocator(), key, d) catch {};
                        break :blk d;
                    },
                    else => continue,
                };
                const nid = cached_nid orelse blk: {
                    const found = self.scratch.local_names.lookup(name) orelse continue;
                    cached_nid = found;
                    break :blk found;
                };
                if (cat_dict.get(nid)) |entry| {
                    return entry;
                }
            }
        }
        return null;
    }

    pub fn lookupFont(self: *ExtractSink, name: []const u8) ?*const font.FontMetrics {
        const entry = self.findResourceEntry(.Font, name) orelse return null;
        if (entry == .indirect) {
            if (self.res_table.getFont(entry.indirect)) |fm| {
                return fm;
            }
            // Fallback: decode indirect font not discovered in Phase 1 (e.g. deeply nested or late resource).
            const direct = self.doc.resolveIndirect(self.scratch, entry) catch return null;
            const fdict = direct.asDict() orelse return null;
            return self.decodeInlineFont(name, fdict);
        }
        if (entry.asDict()) |fdict| {
            return self.decodeInlineFont(name, fdict);
        }
        return null;
    }

    fn decodeInlineFont(self: *ExtractSink, name: []const u8, fdict: core.DictView) ?*const font.FontMetrics {
        if (self.inline_fonts.get(name)) |cached| return cached;
        const a = self.scratch.allocator();
        const fm_val = resources.decodeFontDict(self.doc, self.scratch, a, fdict) catch return null;
        const ptr = a.create(font.FontMetrics) catch return null;
        ptr.* = fm_val;
        const owned_name = a.dupe(u8, name) catch return ptr;
        self.inline_fonts.put(a, owned_name, ptr) catch {};
        return ptr;
    }

    pub fn lookupPropertyActualText(self: *ExtractSink, prop_name: []const u8) ?[]const u8 {
        const entry = self.findResourceEntry(.Properties, prop_name) orelse return null;
        const direct = self.doc.resolveIndirect(self.scratch, entry) catch return null;
        const pdict = direct.asDict() orelse return null;
        const at_val = pdict.get(.ActualText) orelse return null;
        const at_direct = self.doc.resolveIndirect(self.scratch, at_val) catch return null;
        const s = at_direct.asString() orelse return null;
        return s.bytes;
    }

    pub fn resolveXObject(self: *ExtractSink, name: []const u8) anyerror!content.XObjectKind {
        const entry = self.findResourceEntry(.XObject, name) orelse return .none;
        const obj_key: u64 = if (entry == .indirect) entry.indirect.toKey() else 0;

        if (obj_key != 0) {
            if (self.xobj_cache.get(obj_key)) |cached| {
                return switch (cached) {
                    .image => .image,
                    .form => |f| .{ .form = .{
                        .obj_key = obj_key,
                        .stream_bytes = f.stream_bytes,
                        .matrix = f.matrix,
                        .bbox = f.bbox,
                        .resource_token = f.resource_token,
                    } },
                };
            }
        }

        const direct = self.doc.resolveIndirect(self.scratch, entry) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .none,
        };
        const st = direct.asStream() orelse return .none;
        const subtype = st.dict.getName(.Subtype) orelse return .none;

        if (subtype == .Image) {
            if (obj_key != 0 and self.xobj_cache.count() < max_form_cache_entries) {
                self.xobj_cache.put(self.scratch.allocator(), obj_key, .image) catch {};
            }
            return .image;
        }
        if (subtype != .Form) return .none;

        const form_bytes = self.doc.decodeStream(self.scratch, st) catch |err| switch (err) {
            error.OutOfMemory, error.StreamTooLarge => return err,
            else => return .none,
        };

        var matrix = content.Matrix.identity;
        if (st.dict.get(.Matrix)) |m_val| {
            const m_direct = self.doc.resolveIndirect(self.scratch, m_val) catch .null_val;
            if (m_direct.asArray()) |m_arr| {
                if (m_arr.len >= 6) {
                    var vals: [6]f64 = undefined;
                    var ok = true;
                    for (0..6) |k| {
                        const elem = self.doc.resolveIndirect(self.scratch, m_arr[k]) catch .null_val;
                        vals[k] = elem.asNumber() orelse {
                            ok = false;
                            break;
                        };
                    }
                    if (ok) matrix = .{ .m = vals };
                }
            }
        }

        var bbox: ?content.Rect = null;
        if (st.dict.get(.BBox)) |b_val| {
            const b_direct = self.doc.resolveIndirect(self.scratch, b_val) catch .null_val;
            if (b_direct.asArray()) |b_arr| {
                if (b_arr.len >= 4) {
                    var vals: [4]f64 = undefined;
                    var ok = true;
                    for (0..4) |k| {
                        const elem = self.doc.resolveIndirect(self.scratch, b_arr[k]) catch .null_val;
                        vals[k] = elem.asNumber() orelse {
                            ok = false;
                            break;
                        };
                    }
                    if (ok) bbox = content.Rect.fromArray(vals);
                }
            }
        }

        var token: usize = 0;
        if (st.dict.get(.Resources)) |fres_val| {
            const fres_direct = self.doc.resolveIndirect(self.scratch, fres_val) catch .null_val;
            if (fres_direct.asDict()) |fres_dict| {
                const slice = try self.scratch.allocator().alloc(core.DictView, 1);
                slice[0] = fres_dict;
                try self.form_scopes.append(self.scratch.allocator(), .{ .dicts = slice });
                token = self.form_scopes.items.len; // 1-based token (`0` = inherit parent scope)
            }
        }

        if (obj_key != 0 and
            self.xobj_cache.count() < max_form_cache_entries and
            self.form_cache_bytes + form_bytes.len <= max_form_cache_bytes)
        {
            if (self.xobj_cache.put(self.scratch.allocator(), obj_key, .{ .form = .{
                .stream_bytes = form_bytes,
                .matrix = matrix,
                .bbox = bbox,
                .resource_token = token,
            } })) |_| {
                self.form_cache_bytes += form_bytes.len;
            } else |_| {}
        }

        return .{ .form = .{
            .obj_key = obj_key,
            .stream_bytes = form_bytes,
            .matrix = matrix,
            .bbox = bbox,
            .resource_token = token,
        } };
    }

    /// Registers a direct `/Resources` dictionary slice as a temporary scope token for annotation appearances.
    pub fn registerScopeDicts(self: *ExtractSink, dicts: []const core.DictView) anyerror!usize {
        if (dicts.len == 0) return 0;
        const copy = try self.scratch.allocator().dupe(core.DictView, dicts);
        try self.form_scopes.append(self.scratch.allocator(), .{ .dicts = copy });
        return self.form_scopes.items.len;
    }

    /// Decodes a Form XObject stream (e.g. annotation appearance `/AP /N`) using the bounded page Form cache.
    pub fn decodeCachedFormStream(self: *ExtractSink, obj_key: u64, st: core.StreamRef) anyerror![]const u8 {
        if (obj_key != 0) {
            if (self.annot_stream_cache.get(obj_key)) |cached_bytes| return cached_bytes;
            if (self.xobj_cache.get(obj_key)) |cached| {
                if (cached == .form) return cached.form.stream_bytes;
            }
        }
        const bytes = try self.doc.decodeStream(self.scratch, st);
        if (obj_key != 0 and
            self.annot_stream_cache.count() < max_form_cache_entries and
            self.form_cache_bytes + bytes.len <= max_form_cache_bytes)
        {
            if (self.annot_stream_cache.put(self.scratch.allocator(), obj_key, bytes)) |_| {
                self.form_cache_bytes += bytes.len;
            } else |_| {}
        }
        return bytes;
    }

    pub fn pushResourceScope(self: *ExtractSink, token: usize) void {
        if (self.scope_depth >= max_scope_depth) return;
        if (token > 0 and token <= self.form_scopes.items.len) {
            self.scopes[self.scope_depth] = self.form_scopes.items[token - 1];
        } else {
            self.scopes[self.scope_depth] = self.currentScope();
        }
        self.scope_depth += 1;
    }

    pub fn popResourceScope(self: *ExtractSink) void {
        if (self.scope_depth > 1) {
            self.scope_depth -= 1;
        }
    }

    pub fn onGlyph(self: *ExtractSink, ev: content.GlyphEvent) anyerror!void {
        // 1. Skip glyphs completely outside active ClipBBox or outside visible page box (CropBox ∩ MediaBox).
        if (ev.clipped) return;
        if (!self.crop_box.isEmpty() and isGlyphOutsideVisibleBox(self.crop_box, ev.bbox)) return;
        if (ev.utf8.len == 0) return;

        // Strip NUL bytes (never meaningful Unicode text, breaks C callers).
        if (ev.utf8.len == 1 and ev.utf8[0] == 0) return;

        const is_ws = isAllAsciiOrUnicodeSpace(ev.utf8);

        // 2. Deduplicate pseudo-bold overlapping glyphs (same text within <0.15 em & >85% overlap).
        if (!is_ws and !ev.is_actual_text and self.isPseudoBoldDuplicate(ev)) {
            return;
        }

        const fs: f32 = if (ev.font_size > 0.1) ev.font_size else 12.0;
        const max_fs: f32 = @max(fs, self.prev_font_size);

        // 3. Emit newline on line transition or space on horizontal/vertical word gap.
        if (self.has_prev) {
            if (ev.writing_mode == .horizontal) {
                const dy = @abs(ev.origin_y - self.prev_origin_y);
                if (dy > 0.55 * max_fs) {
                    if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] != '\n') {
                        try self.out.append(self.out_alloc, '\n');
                        self.last_was_ws = true;
                    }
                } else if (!is_ws and !self.last_was_ws) {
                    const gap = ev.origin_x - self.prev_end_x;
                    const ref_space = @max(ev.space_width, self.prev_space_width);
                    const space_thresh = @max(0.20 * fs, 0.35 * ref_space);
                    if (gap > space_thresh or gap < -0.5 * max_fs) {
                        try self.out.append(self.out_alloc, ' ');
                        self.last_was_ws = true;
                    }
                }
            } else {
                const dx = @abs(ev.origin_x - self.prev_origin_x);
                if (dx > 0.55 * max_fs) {
                    if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] != '\n') {
                        try self.out.append(self.out_alloc, '\n');
                        self.last_was_ws = true;
                    }
                } else if (!is_ws and !self.last_was_ws) {
                    const v_gap = self.prev_end_y - ev.origin_y;
                    if (v_gap > 0.35 * fs or v_gap < -0.5 * max_fs) {
                        try self.out.append(self.out_alloc, ' ');
                        self.last_was_ws = true;
                    }
                }
            }
        }

        // 4. Append glyph UTF-8 payload.
        if (is_ws) {
            if (!self.last_was_ws) {
                try self.out.append(self.out_alloc, ' ');
                self.last_was_ws = true;
            }
        } else {
            try self.out.appendSlice(self.out_alloc, ev.utf8);
            self.last_was_ws = false;
            self.non_ws_glyphs += 1;
            if (ev.unmapped or isPrivateUseArea(ev.utf8)) {
                self.unmapped_or_pua_glyphs += 1;
            }
            self.recordRecentGlyph(ev);
        }

        self.glyphs_extracted += 1;
        self.has_prev = true;
        self.prev_origin_x = ev.origin_x;
        self.prev_origin_y = ev.origin_y;
        self.prev_end_x = ev.end_x;
        self.prev_end_y = ev.end_y;
        self.prev_font_size = fs;
        self.prev_space_width = ev.space_width;
        self.prev_writing_mode = ev.writing_mode;
    }

    pub fn onRule(self: *ExtractSink, _: content.RuleSeg) anyerror!void {
        self.rule_count +|= 1;
    }

    pub fn onImage(self: *ExtractSink, box: content.ImageBox) anyerror!void {
        const img_rect = content.Rect{
            .x0 = box.bbox[0],
            .y0 = box.bbox[1],
            .x1 = box.bbox[2],
            .y1 = box.bbox[3],
        };
        const clamped = if (!self.crop_box.isEmpty()) img_rect.intersect(self.crop_box) else img_rect;
        if (!clamped.isEmpty()) {
            self.image_area_sum += clamped.area();
        }
    }

    pub fn onClosedSubpaths(self: *ExtractSink, small_count: u32) void {
        self.small_closed_subpaths +|= small_count;
    }

    fn recordRecentGlyph(self: *ExtractSink, ev: content.GlyphEvent) void {
        if (ev.utf8.len > 16) return;
        var slot = RecentGlyph{
            .utf8_len = @intCast(ev.utf8.len),
            .bbox = ev.bbox,
            .origin_x = ev.origin_x,
            .origin_y = ev.origin_y,
            .font_size = if (ev.font_size > 0.1) ev.font_size else 12.0,
        };
        @memcpy(slot.utf8_buf[0..ev.utf8.len], ev.utf8);
        self.recent[self.recent_head] = slot;
        self.recent_head = (self.recent_head + 1) % recent_ring_size;
        if (self.recent_len < recent_ring_size) self.recent_len += 1;
    }

    fn isPseudoBoldDuplicate(self: *const ExtractSink, ev: content.GlyphEvent) bool {
        if (self.recent_len == 0 or ev.utf8.len > 16) return false;
        const fs: f32 = if (ev.font_size > 0.1) ev.font_size else 12.0;
        const max_disp: f32 = 0.15 * fs;

        for (0..self.recent_len) |i| {
            const prev = &self.recent[i];
            if (prev.utf8_len != ev.utf8.len) continue;
            if (!std.mem.eql(u8, prev.utf8Slice(), ev.utf8)) continue;

            const dx = @abs(ev.origin_x - prev.origin_x);
            const dy = @abs(ev.origin_y - prev.origin_y);
            if (dx >= max_disp or dy >= max_disp) continue;

            // Verify >85% bounding box overlap (or tiny displacement on degenerate boxes).
            const overlap = bboxOverlapRatio(prev.bbox, ev.bbox);
            if (overlap >= 0.85 or (dx < 0.06 * fs and dy < 0.06 * fs)) {
                return true;
            }
        }
        return false;
    }

    /// Finalizes the page result, appending the standard `\f` (`0x0C`) page separator
    /// and classifying five-class `PageTriage`.
    pub fn finishPage(self: *ExtractSink) anyerror!PageResult {
        try self.out.append(self.out_alloc, 0x0C);

        const page_area = if (!self.crop_box.isEmpty()) self.crop_box.area() else (612.0 * 792.0);
        const img_cov: f64 = if (page_area > 1.0) @min(self.image_area_sum / page_area, 1.0) else 0.0;

        const triage: core.PageTriage = blk: {
            if (self.non_ws_glyphs == 0) {
                if (img_cov >= 0.35) break :blk .image_only_scan;
                if (self.small_closed_subpaths >= 300) break :blk .vector_outlined_text;
                break :blk .born_digital;
            }
            if (self.non_ws_glyphs >= 10) {
                const bad_ratio = @as(f64, @floatFromInt(self.unmapped_or_pua_glyphs)) /
                    @as(f64, @floatFromInt(self.non_ws_glyphs));
                if (bad_ratio > 0.30) break :blk .garbled_encoding;
            }
            if (img_cov >= 0.50 and self.non_ws_glyphs < 50) {
                break :blk .hybrid_partial_scan;
            }
            break :blk .born_digital;
        };

        return .{
            .text = try self.out.toOwnedSlice(self.out_alloc),
            .glyphs_extracted = self.glyphs_extracted,
            .triage = triage,
            .needs_ocr = triage != .born_digital,
        };
    }
};

fn isGlyphOutsideVisibleBox(box: content.Rect, bbox: [4]f32) bool {
    const cx: f64 = (@as(f64, bbox[0]) + @as(f64, bbox[2])) * 0.5;
    const cy: f64 = (@as(f64, bbox[1]) + @as(f64, bbox[3])) * 0.5;
    return cx < box.x0 or cx > box.x1 or cy < box.y0 or cy > box.y1;
}

fn bboxOverlapRatio(a: [4]f32, b: [4]f32) f32 {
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

fn isPrivateUseArea(utf8: []const u8) bool {
    if (utf8.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(utf8[0]) catch return false;
    if (len > utf8.len) return false;
    const cp = std.unicode.utf8Decode(utf8[0..len]) catch return false;
    return (cp >= 0xE000 and cp <= 0xF8FF) or (cp >= 0xF0000 and cp <= 0x10FFFD) or cp == 0xFFFD;
}
