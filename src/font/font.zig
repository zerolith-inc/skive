const std = @import("std");

pub const agl = @import("agl.zig");
pub const encoding = @import("encoding.zig");
pub const cmap = @import("cmap.zig");
pub const truetype = @import("truetype.zig");
pub const std14 = @import("std14.zig");
pub const type1 = @import("type1.zig");
pub const cjk = @import("cjk.zig");

pub const WritingMode = cmap.WritingMode;
pub const UnicodeMapping = agl.UnicodeMapping;
pub const RosKind = cjk.RosKind;
pub const PredefinedCMap = cjk.PredefinedCMap;

/// Stream-backed `/CIDToGIDMap` mapping CID -> TrueType GID (big-endian `u16` array).
/// When `gids` is empty, represents `/Identity` (`gid = cid`).
pub const CidToGidMap = struct {
    gids: []const u16 = &.{},
    owns_memory: bool = false,

    /// Parse a PDF `/CIDToGIDMap` stream (big-endian 16-bit GIDs indexed by CID).
    pub fn parse(allocator: std.mem.Allocator, raw_bytes: []const u8) std.mem.Allocator.Error!CidToGidMap {
        const count = raw_bytes.len / 2;
        if (count == 0) return .{};
        const owned = try allocator.alloc(u16, count);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            owned[i] = (@as(u16, raw_bytes[i * 2]) << 8) | raw_bytes[i * 2 + 1];
        }
        return .{ .gids = owned, .owns_memory = true };
    }

    pub fn deinit(self: *CidToGidMap, allocator: std.mem.Allocator) void {
        if (self.owns_memory and self.gids.len > 0) {
            allocator.free(self.gids);
        }
        self.* = .{};
    }

    /// Map a CID to its TrueType GID. Returns `null` if out of bounds or GID 0 (`.notdef`).
    pub fn lookup(self: *const CidToGidMap, cid: u32) ?u16 {
        if (self.gids.len == 0) {
            return if (cid <= 0xFFFF) @intCast(cid) else null;
        }
        if (cid >= self.gids.len) return null;
        const gid = self.gids[cid];
        return if (gid == 0) null else gid;
    }
};

pub const CidWidthRange = struct {
    first_cid: u32,
    last_cid: u32,
    max_last: u32 = 0,
    seq: u32 = 0,
    width_1000: f32,
};

pub const CidWidths = struct {
    ranges: []const CidWidthRange = &.{},
    owns_memory: bool = false,

    pub fn build(allocator: std.mem.Allocator, ranges: []const CidWidthRange) std.mem.Allocator.Error!CidWidths {
        if (ranges.len == 0) return .{};
        const owned = try allocator.dupe(CidWidthRange, ranges);
        for (owned, 0..) |*r, idx| r.seq = @intCast(idx);
        std.sort.heap(CidWidthRange, owned, {}, struct {
            fn lt(_: void, a: CidWidthRange, b: CidWidthRange) bool {
                if (a.first_cid != b.first_cid) return a.first_cid < b.first_cid;
                return a.seq < b.seq;
            }
        }.lt);
        var cur_max: u32 = 0;
        for (owned) |*r| {
            if (r.last_cid > cur_max) cur_max = r.last_cid;
            r.max_last = cur_max;
        }
        return .{ .ranges = owned, .owns_memory = true };
    }

    pub fn deinit(self: *CidWidths, allocator: std.mem.Allocator) void {
        if (self.owns_memory and self.ranges.len > 0) {
            allocator.free(self.ranges);
        }
        self.* = .{};
    }

    pub fn lookup(self: *const CidWidths, cid: u32) ?f32 {
        if (self.ranges.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = self.ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.ranges[mid].first_cid <= cid) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        var best: ?CidWidthRange = null;
        while (lo > 0) {
            lo -= 1;
            const r = self.ranges[lo];
            if (r.max_last != 0 and r.max_last < cid) break;
            if (cid >= r.first_cid and cid <= r.last_cid) {
                if (best == null or r.seq > best.?.seq) {
                    best = r;
                }
            }
        }
        return if (best) |b| b.width_1000 else null;
    }
};

pub const CidVerticalRange = struct {
    first_cid: u32,
    last_cid: u32,
    max_last: u32 = 0,
    seq: u32 = 0,
    w1y_1000: f32,
    vx_1000: f32,
    vy_1000: f32,
};

pub const CidVerticalMetrics = struct {
    ranges: []const CidVerticalRange = &.{},
    owns_memory: bool = false,

    pub fn build(allocator: std.mem.Allocator, ranges: []const CidVerticalRange) std.mem.Allocator.Error!CidVerticalMetrics {
        if (ranges.len == 0) return .{};
        const owned = try allocator.dupe(CidVerticalRange, ranges);
        for (owned, 0..) |*r, idx| r.seq = @intCast(idx);
        std.sort.heap(CidVerticalRange, owned, {}, struct {
            fn lt(_: void, a: CidVerticalRange, b: CidVerticalRange) bool {
                if (a.first_cid != b.first_cid) return a.first_cid < b.first_cid;
                return a.seq < b.seq;
            }
        }.lt);
        var cur_max: u32 = 0;
        for (owned) |*r| {
            if (r.last_cid > cur_max) cur_max = r.last_cid;
            r.max_last = cur_max;
        }
        return .{ .ranges = owned, .owns_memory = true };
    }

    pub fn deinit(self: *CidVerticalMetrics, allocator: std.mem.Allocator) void {
        if (self.owns_memory and self.ranges.len > 0) {
            allocator.free(self.ranges);
        }
        self.* = .{};
    }

    pub fn lookup(self: *const CidVerticalMetrics, cid: u32) ?CidVerticalRange {
        if (self.ranges.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = self.ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.ranges[mid].first_cid <= cid) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        var best: ?CidVerticalRange = null;
        while (lo > 0) {
            lo -= 1;
            const r = self.ranges[lo];
            if (r.max_last != 0 and r.max_last < cid) break;
            if (cid >= r.first_cid and cid <= r.last_cid) {
                if (best == null or r.seq > best.?.seq) {
                    best = r;
                }
            }
        }
        return best;
    }
};

pub const DecodedGlyph = struct {
    code: u32,
    cid: u32,
    byte_len: u8 = 1,
    utf8_buf: [16]u8 = .{0} ** 16,
    utf8_len: u8 = 0,
    utf8_ext: []const u8 = &.{},
    /// Horizontal advance width in em units (width_1000 / 1000.0).
    width_em: f32,
    /// Vertical advance displacement in em units (w1y_1000 / 1000.0, typically -1.0 for WMode 1).
    v_advance_em: f32,
    unmapped: bool,

    pub fn utf8Slice(self: *const DecodedGlyph) []const u8 {
        if (self.utf8_ext.len > 0) return self.utf8_ext;
        return self.utf8_buf[0..self.utf8_len];
    }
};

pub const FontMetrics = struct {
    writing_mode: WritingMode = .horizontal,
    is_cid: bool = false,
    is_identity_cmap: bool = false,

    /// Default horizontal width in 1/1000 em units (/DW for CIDFont or /MissingWidth).
    default_width: f32 = 1000.0,
    /// Default vertical origin Y in 1/1000 em units (/DW2[0]).
    default_v_origin_y: f32 = 880.0,
    /// Default vertical advance in 1/1000 em units (/DW2[1]).
    default_v_advance: f32 = -1000.0,
    /// Space width in 1/1000 em units for word-gap detection.
    space_width: f32 = 250.0,

    /// Single-byte font widths in 1/1000 em units (indexed by code 0..255).
    simple_widths: [256]f32 = .{0.0} ** 256,
    simple_widths_set: [4]u64 = .{0} ** 4,

    cid_widths: CidWidths = .{},
    cid_v_metrics: CidVerticalMetrics = .{},

    to_unicode: ?cmap.CMap = null,
    encoding_cmap: ?cmap.CMap = null,
    predefined_cmap: ?cjk.PredefinedCMap = null,
    cid_ros: ?cjk.RosKind = null,
    cid_to_gid_map: ?CidToGidMap = null,
    encoding_table: ?encoding.EncodingTable = null,
    tt_gid_to_unicode: ?truetype.GidToUnicodeMap = null,
    tt_font: ?truetype.TrueTypeFont = null,
    std14_fallback: ?std14.Standard14Font = null,

    pub fn deinit(self: *FontMetrics, allocator: std.mem.Allocator) void {
        self.cid_widths.deinit(allocator);
        self.cid_v_metrics.deinit(allocator);
        if (self.to_unicode) |*cm| cm.deinit(allocator);
        if (self.encoding_cmap) |*cm| cm.deinit(allocator);
        if (self.cid_to_gid_map) |*m| m.deinit(allocator);
        if (self.tt_gid_to_unicode) |*m| m.deinit(allocator);
        self.* = .{};
    }

    pub fn setSimpleWidth(self: *FontMetrics, code: u8, width_1000: f32) void {
        self.simple_widths[code] = width_1000;
        self.simple_widths_set[code >> 6] |= (@as(u64, 1) << @as(u6, @intCast(code & 63)));
    }

    pub fn hasSimpleWidth(self: *const FontMetrics, code: u8) bool {
        return (self.simple_widths_set[code >> 6] & (@as(u64, 1) << @as(u6, @intCast(code & 63)))) != 0;
    }

    /// Return horizontal advance width in raw PDF 1/1000 em units.
    pub fn glyphWidth1000(self: *const FontMetrics, code: u32, cid: u32) f32 {
        if (self.is_cid) {
            if (self.cid_widths.lookup(cid)) |w| return w;
            if (self.tt_font) |*tt| {
                const gid_opt: ?u16 = if (self.cid_to_gid_map) |*cgm|
                    cgm.lookup(cid)
                else if (cid <= 0xFFFF)
                    @intCast(cid)
                else
                    null;
                if (gid_opt) |gid| {
                    if (tt.advanceWidthEm1000(gid)) |w| return w;
                }
            }
            return self.default_width;
        }

        if (code <= 0xFF) {
            const c8: u8 = @intCast(code);
            if (self.hasSimpleWidth(c8)) return self.simple_widths[c8];
            if (self.std14_fallback) |s14| return s14.width1000(c8);
        }
        if (self.tt_font) |*tt| {
            if (code <= 0xFFFF and tt.cmap.len > 0) {
                var gid_opt: ?u16 = null;
                if (code <= 0xFF) {
                    if (self.encoding_table) |*enc| {
                        const mapping = enc.lookup(@intCast(code));
                        if (mapping.firstCodepoint()) |cp| {
                            gid_opt = tt.unicodeToGid(cp);
                        }
                    }
                }
                if (gid_opt == null) {
                    gid_opt = tt.unicodeToGid(@intCast(code));
                }
                if (gid_opt) |gid| {
                    if (tt.advanceWidthEm1000(gid)) |w| return w;
                }
            }
        }
        return self.default_width;
    }

    /// Return horizontal advance width in em units (`glyphWidth1000 / 1000.0`).
    pub fn glyphWidthEm(self: *const FontMetrics, code: u32, cid: u32) f32 {
        return self.glyphWidth1000(code, cid) / 1000.0;
    }

    /// Return vertical advance displacement in raw PDF 1/1000 em units (default -1000.0).
    pub fn glyphVerticalAdvance1000(self: *const FontMetrics, cid: u32) f32 {
        if (self.cid_v_metrics.lookup(cid)) |vm| return vm.w1y_1000;
        return self.default_v_advance;
    }

    /// Return vertical origin Y in raw PDF 1/1000 em units (default 880.0).
    pub fn glyphVerticalOriginY1000(self: *const FontMetrics, cid: u32) f32 {
        if (self.cid_v_metrics.lookup(cid)) |vm| return vm.vy_1000;
        return self.default_v_origin_y;
    }

    /// Zero-allocation pull iterator decoding raw PDF string bytes into `DecodedGlyph` items.
    pub fn iterateGlyphs(self: *const FontMetrics, raw_bytes: []const u8) GlyphIterator {
        return .{
            .metrics = self,
            .raw_bytes = raw_bytes,
            .pos = 0,
        };
    }

    /// Decode raw PDF string bytes into `out` using variable-length CMap codespace rules
    /// and the 4-stage Unicode fallback (`ToUnicode` -> `Encoding+AGL` -> embedded TrueType `cmap` -> `U+FFFD`).
    pub fn decodeString(
        self: *const FontMetrics,
        raw_bytes: []const u8,
        allocator: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(DecodedGlyph),
    ) std.mem.Allocator.Error!void {
        var it = self.iterateGlyphs(raw_bytes);
        while (it.next()) |g| {
            try out.append(allocator, g);
        }
    }
};

pub const GlyphIterator = struct {
    metrics: *const FontMetrics,
    raw_bytes: []const u8,
    pos: usize = 0,

    pub fn next(self: *GlyphIterator) ?DecodedGlyph {
        if (self.pos >= self.raw_bytes.len) return null;
        const m = self.metrics;
        const rem = self.raw_bytes[self.pos..];

        // 1. Variable-length character code consumption.
        var step: cmap.CodeStep = undefined;
        var cid: u32 = 0;
        var direct_unicode: ?u21 = null;

        if (m.is_cid) {
            if (m.encoding_cmap) |*enc_cm| {
                var resolved_in_enc = false;
                if (enc_cm.codespaces.len > 0) {
                    const enc_step = enc_cm.nextCode(rem);
                    if (enc_step.matched) {
                        if (enc_cm.lookupCid(enc_step.byte_len, enc_step.code)) |mapped_cid| {
                            step = enc_step;
                            cid = mapped_cid;
                            resolved_in_enc = true;
                        } else if (m.predefined_cmap == null) {
                            step = enc_step;
                            cid = enc_step.code;
                            resolved_in_enc = true;
                        }
                    }
                }
                if (!resolved_in_enc) {
                    if (m.predefined_cmap) |pcmap| {
                        const pstep = pcmap.nextStep(rem);
                        if (!pstep.matched and enc_cm.codespaces.len > 0) {
                            const enc_step = enc_cm.nextCode(rem);
                            if (enc_step.matched) {
                                step = enc_step;
                                cid = enc_step.code;
                                resolved_in_enc = true;
                            }
                        }
                        if (!resolved_in_enc) {
                            step = .{ .code = pstep.code, .byte_len = pstep.byte_len, .matched = pstep.matched };
                            direct_unicode = pstep.direct_unicode;
                            cid = enc_cm.lookupCid(step.byte_len, step.code) orelse pstep.cid;
                        }
                    } else {
                        step = enc_cm.nextCode(rem);
                        cid = enc_cm.lookupCid(step.byte_len, step.code) orelse step.code;
                    }
                }
            } else if (m.predefined_cmap) |pcmap| {
                const pstep = pcmap.nextStep(rem);
                step = .{ .code = pstep.code, .byte_len = pstep.byte_len, .matched = pstep.matched };
                cid = pstep.cid;
                direct_unicode = pstep.direct_unicode;
            } else if (!m.is_identity_cmap and m.to_unicode != null and m.to_unicode.?.codespaces.len > 0) {
                step = m.to_unicode.?.nextCode(rem);
                cid = step.code;
            } else if (rem.len >= 2) {
                const code = (@as(u32, rem[0]) << 8) | rem[1];
                step = .{ .code = code, .byte_len = 2, .matched = true };
                cid = code;
            } else {
                step = .{ .code = rem[0], .byte_len = 1, .matched = false };
                cid = rem[0];
            }
        } else {
            step = .{ .code = rem[0], .byte_len = 1, .matched = true };
            cid = rem[0];
        }

        const consume: usize = if (step.byte_len == 0) 1 else @min(@as(usize, step.byte_len), rem.len);
        self.pos += consume;

        var glyph = DecodedGlyph{
            .code = step.code,
            .cid = cid,
            .byte_len = step.byte_len,
            .width_em = m.glyphWidthEm(step.code, cid),
            .v_advance_em = m.glyphVerticalAdvance1000(cid) / 1000.0,
            .unmapped = true,
        };

        // 2. Stage 1: /ToUnicode CMap (per-code fallback when empty or partial).
        if (m.to_unicode) |*to_u| {
            if (!to_u.isEmpty()) {
                var scratch: [4]u8 = undefined;
                const found = to_u.lookupUnicode(step.byte_len, step.code, &scratch) orelse
                    (if (!m.is_cid and step.byte_len == 1) to_u.lookupUnicode(2, step.code, &scratch) else null);
                if (found) |utf8| {
                    if (utf8.len > 0) {
                        setGlyphUtf8(&glyph, utf8);
                        glyph.unmapped = false;
                        return glyph;
                    }
                }
            }
        }

        // 3. Stage 2: Predefined Unicode CMap (Uni*-UTF16/UCS2-*).
        if (direct_unicode) |cp| {
            if (encodeGlyphCodepoint(&glyph, cp)) return glyph;
        }
        // When a non-Identity predefined CMap maps a character code to CID 0 (.notdef),
        // emit an empty glyph (advancing text position without fabricating U+FFFD).
        if (m.is_cid) {
            if (m.predefined_cmap) |pcmap| {
                if (!pcmap.isIdentity() and cid == 0) {
                    glyph.utf8_len = 0;
                    glyph.unmapped = true;
                    return glyph;
                }
            }
        }

        // 4. Stage 3: Base / Embedded Type 1 / CFF Encoding + /Differences (AGL).
        if (!m.is_cid and step.code <= 0xFF) {
            if (m.encoding_table) |*enc| {
                const mapping = enc.lookup(@intCast(step.code));
                if (!mapping.isEmpty()) {
                    setGlyphUtf8(&glyph, mapping.utf8Slice());
                    glyph.unmapped = false;
                    return glyph;
                }
            }
        }

        // 5. Stage 4: Explicit CIDToGIDMap stream -> Embedded TrueType reverse cmap.
        if (m.is_cid) {
            if (m.cid_to_gid_map) |*cgm| {
                if (m.tt_gid_to_unicode) |*rev| {
                    if (cgm.lookup(cid)) |gid| {
                        if (rev.lookup(gid)) |cp| {
                            if (encodeGlyphCodepoint(&glyph, cp)) return glyph;
                        }
                    }
                }
            }

            // 6. Stage 5: CJK ROS CID-to-Unicode table (Adobe-Japan1/GB1/CNS1/Korea1).
            const effective_ros: ?cjk.RosKind = m.cid_ros orelse
                (if (m.predefined_cmap) |pc| pc.defaultRos() else null);
            if (effective_ros) |ros| {
                var ubuf: [4]u8 = undefined;
                if (cjk.cidToUtf8(ros, cid, &ubuf)) |utf8| {
                    if (utf8.len > 0 and utf8.len <= glyph.utf8_buf.len) {
                        @memcpy(glyph.utf8_buf[0..utf8.len], utf8);
                        glyph.utf8_len = @intCast(utf8.len);
                        glyph.unmapped = false;
                        return glyph;
                    }
                }
            }
        }

        // 7. Stage 6: Identity TrueType reverse cmap (GID == code/CID -> Unicode).
        if (m.tt_gid_to_unicode) |*rev| {
            if (cid <= 0xFFFF) {
                if (rev.lookup(@intCast(cid))) |cp| {
                    if (encodeGlyphCodepoint(&glyph, cp)) return glyph;
                }
            }
        }

        // 8. Stage 7: Unmapped fallback -> U+FFFD.
        const fffd = "\xEF\xBF\xBD";
        @memcpy(glyph.utf8_buf[0..fffd.len], fffd);
        glyph.utf8_len = fffd.len;
        glyph.unmapped = true;
        return glyph;
    }
};

fn encodeGlyphCodepoint(glyph: *DecodedGlyph, cp: u21) bool {
    var tmp: [4]u8 = undefined;
    if (std.unicode.utf8Encode(cp, &tmp)) |n| {
        setGlyphUtf8(glyph, tmp[0..n]);
        glyph.unmapped = false;
        return true;
    } else |_| {
        return false;
    }
}

fn setGlyphUtf8(glyph: *DecodedGlyph, utf8: []const u8) void {
    if (utf8.len <= glyph.utf8_buf.len) {
        @memcpy(glyph.utf8_buf[0..utf8.len], utf8);
        glyph.utf8_len = @intCast(utf8.len);
        glyph.utf8_ext = &.{};
    } else {
        glyph.utf8_len = 0;
        glyph.utf8_ext = utf8;
    }
}

test {
    std.testing.refAllDecls(@This());
}

test "FontMetrics 4-stage fallback: ToUnicode -> Encoding+AGL -> TrueType cmap -> U+FFFD" {
    const sfnt = try truetype.buildSyntheticTestSfnt(std.testing.allocator);
    defer std.testing.allocator.free(sfnt);
    const tt = try truetype.TrueTypeFont.parse(sfnt);
    const rev = try tt.buildGidToUnicode(std.testing.allocator);

    const tounicode_src =
        \\1 begincodespacerange
        \\<00> <FF>
        \\endcodespacerange
        \\1 beginbfchar
        \\<01> <3042>
        \\endbfchar
    ;
    const cm = try cmap.CMap.parse(std.testing.allocator, tounicode_src);

    const diff_names = [_][]const u8{"Euro"};
    const enc = encoding.EncodingTable.build(.win_ansi, &.{
        .{ .first_code = 0x02, .glyph_names = &diff_names },
    });

    var fm: FontMetrics = .{
        .is_cid = false,
        .default_width = 500.0,
        .to_unicode = cm,
        .encoding_table = enc,
        .tt_gid_to_unicode = rev,
        .tt_font = tt,
        .std14_fallback = .helvetica,
    };
    defer fm.deinit(std.testing.allocator);

    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    // 0x01 -> ToUnicode ("あ")
    // 0x02 -> Encoding+Differences ("€")
    // 0x03 -> TrueType GID 3 ("あ", since 0x03 is unmapped in WinAnsi and ToUnicode)
    // 0x81 -> Unmapped everywhere -> U+FFFD, unmapped=true
    try fm.decodeString(&.{ 0x01, 0x02, 0x03, 0x81 }, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 4), glyphs.items.len);

    try std.testing.expectEqualStrings("あ", glyphs.items[0].utf8Slice());
    try std.testing.expect(!glyphs.items[0].unmapped);
    try std.testing.expectEqualStrings("€", glyphs.items[1].utf8Slice());
    try std.testing.expect(!glyphs.items[1].unmapped);
    try std.testing.expectEqualStrings("あ", glyphs.items[2].utf8Slice());
    try std.testing.expect(!glyphs.items[2].unmapped);
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", glyphs.items[3].utf8Slice());
    try std.testing.expect(glyphs.items[3].unmapped);
}

test "FontMetrics CID Identity-H and vertical WMode 1 decoding with /W and /W2" {
    const tounicode_src =
        \\/WMode 1 def
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\1 beginbfchar
        \\<0001> <65E5>
        \\<0002> <672C>
        \\endbfchar
    ;
    const cm = try cmap.CMap.parse(std.testing.allocator, tounicode_src);

    const w_ranges = try std.testing.allocator.alloc(CidWidthRange, 1);
    w_ranges[0] = .{ .first_cid = 1, .last_cid = 1, .width_1000 = 500.0 };
    const v_ranges = try std.testing.allocator.alloc(CidVerticalRange, 1);
    v_ranges[0] = .{ .first_cid = 2, .last_cid = 2, .w1y_1000 = -900.0, .vx_1000 = 500.0, .vy_1000 = 880.0 };

    var fm: FontMetrics = .{
        .writing_mode = cm.writing_mode,
        .is_cid = true,
        .is_identity_cmap = true,
        .default_width = 1000.0,
        .default_v_origin_y = 880.0,
        .default_v_advance = -1000.0,
        .cid_widths = .{ .ranges = w_ranges, .owns_memory = true },
        .cid_v_metrics = .{ .ranges = v_ranges, .owns_memory = true },
        .to_unicode = cm,
    };
    defer fm.deinit(std.testing.allocator);

    try std.testing.expectEqual(WritingMode.vertical, fm.writing_mode);

    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try fm.decodeString(&.{ 0x00, 0x01, 0x00, 0x02 }, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 2), glyphs.items.len);

    try std.testing.expectEqualStrings("日", glyphs.items[0].utf8Slice());
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), glyphs.items[0].width_em, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), glyphs.items[0].v_advance_em, 0.001);

    try std.testing.expectEqualStrings("本", glyphs.items[1].utf8Slice());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), glyphs.items[1].width_em, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.9), glyphs.items[1].v_advance_em, 0.001);
}

test "FontMetrics variable-length CID encoding CMap, simple width override, and CidWidths.build" {
    // Mixed 1-byte ASCII + 2-byte Shift-JIS-like CID encoding CMap
    const enc_cmap_src =
        \\2 begincodespacerange
        \\<20> <7E>
        \\<8140> <9FFC>
        \\endcodespacerange
        \\1 begincidrange
        \\<20> <7E> 1
        \\endcidrange
        \\1 begincidchar
        \\<8140> 500
        \\endcidchar
    ;
    const to_u_src =
        \\2 begincodespacerange
        \\<20> <7E>
        \\<8140> <9FFC>
        \\endcodespacerange
        \\2 beginbfchar
        \\<41> <0041>
        \\<8140> <3000>
        \\endbfchar
    ;
    const cid_widths = try CidWidths.build(std.testing.allocator, &.{
        .{ .first_cid = 500, .last_cid = 510, .width_1000 = 1000.0 },
        .{ .first_cid = 1, .last_cid = 95, .width_1000 = 500.0 },
    });

    var fm: FontMetrics = .{
        .is_cid = true,
        .default_width = 1000.0,
        .cid_widths = cid_widths,
        .encoding_cmap = try cmap.CMap.parse(std.testing.allocator, enc_cmap_src),
        .to_unicode = try cmap.CMap.parse(std.testing.allocator, to_u_src),
    };
    defer fm.deinit(std.testing.allocator);

    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try fm.decodeString(&.{ 0x41, 0x81, 0x40 }, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 2), glyphs.items.len);
    try std.testing.expectEqualStrings("A", glyphs.items[0].utf8Slice());
    try std.testing.expectEqual(@as(u32, 34), glyphs.items[0].cid); // 1 + (0x41 - 0x20)
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), glyphs.items[0].width_em, 0.001);
    try std.testing.expectEqualStrings("\xE3\x80\x80", glyphs.items[1].utf8Slice()); // U+3000 ideographic space
    try std.testing.expectEqual(@as(u32, 500), glyphs.items[1].cid);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), glyphs.items[1].width_em, 0.001);

    // Simple font with explicit /Widths overriding Standard 14
    var simple: FontMetrics = .{
        .is_cid = false,
        .encoding_table = encoding.EncodingTable.fromBase(.win_ansi),
        .std14_fallback = .helvetica,
    };
    simple.setSimpleWidth('A', 750.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.750), simple.glyphWidthEm('A', 'A'), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.278), simple.glyphWidthEm(' ', ' '), 0.001);
}

test "FontMetrics CIDToGIDMap -> TrueType reverse cmap & hmtx widths, plus empty/partial ToUnicode fallback" {
    const sfnt = try truetype.buildSyntheticTestSfnt(std.testing.allocator);
    defer std.testing.allocator.free(sfnt);
    const tt = try truetype.TrueTypeFont.parse(sfnt);
    const rev = try tt.buildGidToUnicode(std.testing.allocator);

    // Synthetic CIDToGIDMap stream: CID 0 -> GID 0, CID 1 -> GID 3 ('あ', aw=1000), CID 2 -> GID 1 ('A', aw=600)
    const raw_cgm = [_]u8{ 0x00, 0x00, 0x00, 0x03, 0x00, 0x01 };
    const cgm = try CidToGidMap.parse(std.testing.allocator, &raw_cgm);

    // Partial ToUnicode that maps only CID 0x0001 -> 'X', leaving CID 0x0002 to fall through to CIDToGIDMap -> TrueType!
    const partial_tu =
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\1 beginbfchar
        \\<0001> <0058>
        \\endbfchar
    ;
    var fm: FontMetrics = .{
        .is_cid = true,
        .predefined_cmap = .identity_h,
        .to_unicode = try cmap.CMap.parse(std.testing.allocator, partial_tu),
        .cid_to_gid_map = cgm,
        .tt_gid_to_unicode = rev,
        .tt_font = tt,
    };
    defer fm.deinit(std.testing.allocator);

    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try fm.decodeString(&.{ 0x00, 0x01, 0x00, 0x02 }, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 2), glyphs.items.len);
    // CID 1 hits partial ToUnicode -> 'X', width from hmtx[GID 3] = 1000/1000 = 1.0
    try std.testing.expectEqualStrings("X", glyphs.items[0].utf8Slice());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), glyphs.items[0].width_em, 0.001);
    // CID 2 misses partial ToUnicode -> falls through to CIDToGIDMap(2 -> GID 1) -> TrueType 'A', width hmtx[GID 1] = 0.6
    try std.testing.expectEqualStrings("A", glyphs.items[1].utf8Slice());
    try std.testing.expect(!glyphs.items[1].unmapped);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), glyphs.items[1].width_em, 0.001);

    // Empty /ToUnicode (like tracemonkey Calibri) falls through to EncodingTable / TrueType cmap!
    const empty_tu =
        \\1 begincodespacerange
        \\<00> <FF>
        \\endcodespacerange
    ;
    var empty_fm: FontMetrics = .{
        .is_cid = false,
        .to_unicode = try cmap.CMap.parse(std.testing.allocator, empty_tu),
        .encoding_table = encoding.EncodingTable.fromBase(.win_ansi),
    };
    defer empty_fm.deinit(std.testing.allocator);
    glyphs.clearRetainingCapacity();
    try empty_fm.decodeString("Hi", std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 2), glyphs.items.len);
    try std.testing.expectEqualStrings("H", glyphs.items[0].utf8Slice());
    try std.testing.expectEqualStrings("i", glyphs.items[1].utf8Slice());
}

test "FontMetrics decodes CJK ROS (vertical.pdf Adobe-Japan1) and predefined GBK-EUC-H end-to-end" {
    // 1. vertical.pdf: Identity-V + Adobe-Japan1 ROS, no ToUnicode
    var vert_fm: FontMetrics = .{
        .writing_mode = .vertical,
        .is_cid = true,
        .predefined_cmap = .identity_v,
        .cid_ros = .adobe_japan1,
    };
    defer vert_fm.deinit(std.testing.allocator);

    const vert_bytes = [_]u8{
        0x03, 0x4B, 0x03, 0x4D, 0x03, 0x4F, 0x03, 0x51, 0x03, 0x53,
        0x0C, 0xD4, 0x0E, 0x8A, 0x07, 0xA0,
    };
    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try vert_fm.decodeString(&vert_bytes, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 8), glyphs.items.len);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (glyphs.items) |g| {
        try std.testing.expect(!g.unmapped);
        try text.appendSlice(std.testing.allocator, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("あいうえお日本語", text.items);

    // 2. perf_text_cjk_nonembedded.pdf: GBK-EUC-H + Adobe-GB1 (implicit via defaultRos)
    var gbk_fm: FontMetrics = .{
        .is_cid = true,
        .predefined_cmap = cjk.PredefinedCMap.fromName("GBK-EUC-H"),
    };
    defer gbk_fm.deinit(std.testing.allocator);
    glyphs.clearRetainingCapacity();
    text.clearRetainingCapacity();
    const gbk_bytes = [_]u8{ 0xB4, 0xAD, 0xBB, 0xD3, 0xD6, 0xD0, 0x55 };
    try gbk_fm.decodeString(&gbk_bytes, std.testing.allocator, &glyphs);
    for (glyphs.items) |g| {
        try std.testing.expect(!g.unmapped);
        try text.appendSlice(std.testing.allocator, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("喘挥中U", text.items);
}

test "FontMetrics omits undefined codepoints in predefined UniJIS-UCS2-H and GBK-EUC-H without U+FFFD" {
    // 1. UniJIS-UCS2-H: に(306B) ば(3070) い(3044) 偞(505E, undef) 朊(670A, undef) 疘(7598, undef) ぞ(305E)
    var jis_fm: FontMetrics = .{
        .is_cid = true,
        .predefined_cmap = cjk.PredefinedCMap.fromName("UniJIS-UCS2-H"),
    };
    defer jis_fm.deinit(std.testing.allocator);

    const jis_bytes = [_]u8{
        0x30, 0x6B, 0x30, 0x70, 0x30, 0x44,
        0x50, 0x5E, 0x67, 0x0A, 0x75, 0x98,
        0x30, 0x5E,
    };
    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    try jis_fm.decodeString(&jis_bytes, std.testing.allocator, &glyphs);
    try std.testing.expectEqual(@as(usize, 7), glyphs.items.len);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (glyphs.items) |g| {
        try text.appendSlice(std.testing.allocator, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("にばいぞ", text.items);

    // 2. GBK-EUC-H: 狂(BFF1) + unassigned hole 0xD7FD + 柄(B1FA) -> "狂柄" (no U+FFFD)
    var gbk_fm: FontMetrics = .{
        .is_cid = true,
        .predefined_cmap = cjk.PredefinedCMap.fromName("GBK-EUC-H"),
    };
    defer gbk_fm.deinit(std.testing.allocator);
    glyphs.clearRetainingCapacity();
    text.clearRetainingCapacity();
    const gbk_bytes = [_]u8{ 0xBF, 0xF1, 0xD7, 0xFD, 0xB1, 0xFA };
    try gbk_fm.decodeString(&gbk_bytes, std.testing.allocator, &glyphs);
    for (glyphs.items) |g| {
        try text.appendSlice(std.testing.allocator, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("狂柄", text.items);
}

test "Regression: CidWidths and CidVerticalMetrics lookup handles >8 inner override ranges" {
    var w_ranges: [13]CidWidthRange = undefined;
    w_ranges[0] = .{ .first_cid = 1, .last_cid = 255, .width_1000 = 600.0 };
    for (0..12) |k| {
        const cid: u32 = @intCast(16 + k);
        w_ranges[1 + k] = .{ .first_cid = cid, .last_cid = cid, .width_1000 = 1000.0 };
    }
    var cw = try CidWidths.build(std.testing.allocator, &w_ranges);
    defer cw.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?f32, 1000.0), cw.lookup(20));
    try std.testing.expectEqual(@as(?f32, 600.0), cw.lookup(0x48));

    var v_ranges: [13]CidVerticalRange = undefined;
    v_ranges[0] = .{ .first_cid = 1, .last_cid = 255, .w1y_1000 = -1000.0, .vx_1000 = 500.0, .vy_1000 = 880.0 };
    for (0..12) |k| {
        const cid: u32 = @intCast(16 + k);
        v_ranges[1 + k] = .{ .first_cid = cid, .last_cid = cid, .w1y_1000 = -500.0, .vx_1000 = 500.0, .vy_1000 = 880.0 };
    }
    var cvm = try CidVerticalMetrics.build(std.testing.allocator, &v_ranges);
    defer cvm.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f32, -500.0), cvm.lookup(20).?.w1y_1000);
    try std.testing.expectEqual(@as(f32, -1000.0), cvm.lookup(0x48).?.w1y_1000);
}

test "Regression: /UseCMap + narrow custom begincodespacerange preserves 1-byte and 2-byte base CMap step widths" {
    const gaiji_cmap_src =
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\/90ms-RKSJ-H usecmap
        \\/CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 6 >> def
        \\/CMapName /90ms-RKSJ-H-Gaiji def /CMapType 1 def /WMode 0 def
        \\1 begincodespacerange <F040> <F0FC> endcodespacerange
        \\1 begincidchar <F040> 842 endcidchar
        \\endcmap CMapName currentdict /CMap defineresource pop end end
    ;
    const enc_cm = try cmap.CMap.parse(std.testing.allocator, gaiji_cmap_src);
    var fm: FontMetrics = .{
        .is_cid = true,
        .encoding_cmap = enc_cm,
        .predefined_cmap = cjk.PredefinedCMap.fromName("90ms-RKSJ-H"),
        .cid_ros = .adobe_japan1,
    };
    defer fm.deinit(std.testing.allocator);

    var glyphs: std.ArrayListUnmanaged(DecodedGlyph) = .empty;
    defer glyphs.deinit(std.testing.allocator);
    // 'A' (0x41) + 'あ' (0x82A0) + 'B' (0x42) + 'い' (0x82A2) + gaiji 0xF040 (-> CID 842 'ぁ')
    const raw = [_]u8{ 0x41, 0x82, 0xA0, 0x42, 0x82, 0xA2, 0xF0, 0x40 };
    try fm.decodeString(&raw, std.testing.allocator, &glyphs);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    for (glyphs.items) |g| {
        try out.appendSlice(std.testing.allocator, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("AあBいぁ", out.items);
}
