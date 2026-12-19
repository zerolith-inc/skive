const std = @import("std");
const builtin = @import("builtin");
const agl = @import("agl.zig");
const encoding = @import("encoding.zig");
const cjk = @import("cjk.zig");
const cjk_data = @import("cjk_data.zig");

// Standard 258-entry Macintosh `post` table glyph names (OpenType/TrueType spec).
const mac_post_glyph_names = [_][]const u8{
    ".notdef",        ".null",          "nonmarkingreturn", "space",          "exclam",
    "quotedbl",       "numbersign",     "dollar",         "percent",        "ampersand",
    "quotesingle",    "parenleft",      "parenright",     "asterisk",       "plus",
    "comma",          "hyphen",         "period",         "slash",          "zero",
    "one",            "two",            "three",          "four",           "five",
    "six",            "seven",          "eight",          "nine",           "colon",
    "semicolon",      "less",           "equal",          "greater",        "question",
    "at",             "A",              "B",              "C",              "D",
    "E",              "F",              "G",              "H",              "I",
    "J",              "K",              "L",              "M",              "N",
    "O",              "P",              "Q",              "R",              "S",
    "T",              "U",              "V",              "W",              "X",
    "Y",              "Z",              "bracketleft",    "backslash",      "bracketright",
    "asciicircum",    "underscore",     "grave",          "a",              "b",
    "c",              "d",              "e",              "f",              "g",
    "h",              "i",              "j",              "k",              "l",
    "m",              "n",              "o",              "p",              "q",
    "r",              "s",              "t",              "u",              "v",
    "w",              "x",              "y",              "z",              "braceleft",
    "bar",            "braceright",     "asciitilde",     "Adieresis",      "Aring",
    "Ccedilla",       "Eacute",         "Ntilde",         "Odieresis",      "Udieresis",
    "aacute",         "agrave",         "acircumflex",    "adieresis",      "atilde",
    "aring",          "ccedilla",       "eacute",         "egrave",         "ecircumflex",
    "edieresis",      "iacute",         "igrave",         "icircumflex",    "idieresis",
    "ntilde",         "oacute",         "ograve",         "ocircumflex",    "odieresis",
    "otilde",         "uacute",         "ugrave",         "ucircumflex",    "udieresis",
    "dagger",         "degree",         "cent",           "sterling",       "section",
    "bullet",         "paragraph",      "germandbls",     "registered",     "copyright",
    "trademark",      "acute",          "dieresis",       "notequal",       "AE",
    "Oslash",         "infinity",       "plusminus",      "lessequal",      "greaterequal",
    "yen",            "mu",             "partialdiff",    "summation",      "product",
    "pi",             "integral",       "ordfeminine",    "ordmasculine",   "Omega",
    "ae",             "oslash",         "questiondown",   "exclamdown",     "logicalnot",
    "radical",        "florin",         "approxequal",    "Delta",          "guillemotleft",
    "guillemotright", "ellipsis",       "nonbreakingspace", "Agrave",       "Atilde",
    "Otilde",         "OE",             "oe",             "endash",         "emdash",
    "quotedblleft",   "quotedblright",  "quoteleft",      "quoteright",     "divide",
    "lozenge",        "ydieresis",      "Ydieresis",      "fraction",       "currency",
    "guilsinglleft",  "guilsinglright", "fi",             "fl",             "daggerdbl",
    "periodcentered", "quotesinglbase", "quotedblbase",   "perthousand",    "Acircumflex",
    "Ecircumflex",    "Aacute",         "Edieresis",      "Egrave",         "Iacute",
    "Icircumflex",    "Idieresis",      "Igrave",         "Oacute",         "Ocircumflex",
    "apple",          "Ograve",         "Uacute",         "Ucircumflex",    "Ugrave",
    "dotlessi",       "circumflex",     "tilde",          "macron",         "breve",
    "dotaccent",      "ring",           "cedilla",        "hungarumlaut",   "ogonek",
    "caron",          "Lslash",         "lslash",         "Scaron",         "scaron",
    "Zcaron",         "zcaron",         "brokenbar",      "Eth",            "eth",
    "Yacute",         "yacute",         "Thorn",          "thorn",          "minus",
    "multiply",       "onesuperior",    "twosuperior",    "threesuperior",  "onehalf",
    "onequarter",     "threequarters",  "franc",          "Gbreve",         "gbreve",
    "Idotaccent",     "Scedilla",       "scedilla",       "Cacute",         "cacute",
    "Ccaron",         "ccaron",         "dcroat",
};

pub const TrueTypeError = error{
    InvalidSfnt,
    TruncatedTable,
    InvalidUnitsPerEm,
};

pub const GidUnicodeEntry = struct {
    gid: u16,
    codepoint: u21,
};

pub const GidToUnicodeMap = struct {
    dense: []u21 = &.{},
    sparse: []GidUnicodeEntry = &.{},

    pub fn deinit(self: *GidToUnicodeMap, allocator: std.mem.Allocator) void {
        if (self.dense.len > 0) allocator.free(self.dense);
        if (self.sparse.len > 0) allocator.free(self.sparse);
        self.* = .{};
    }

    pub fn lookup(self: *const GidToUnicodeMap, gid: u16) ?u21 {
        if (self.dense.len > 0) {
            if (gid < self.dense.len and self.dense[gid] != 0) {
                return self.dense[gid];
            }
            return null;
        }
        var lo: usize = 0;
        var hi: usize = self.sparse.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const entry = self.sparse[mid];
            if (entry.gid == gid) return entry.codepoint;
            if (entry.gid < gid) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }
};

fn readU16Be(bytes: []const u8, off: usize) u16 {
    return (@as(u16, bytes[off]) << 8) | bytes[off + 1];
}

fn readU32Be(bytes: []const u8, off: usize) u32 {
    return (@as(u32, bytes[off]) << 24) |
        (@as(u32, bytes[off + 1]) << 16) |
        (@as(u32, bytes[off + 2]) << 8) |
        bytes[off + 3];
}

fn resolveSfntDirectoryOffset(data: []const u8, font_index: u32) ?usize {
    if (data.len < 12) return null;
    const tag = data[0..4];
    if (std.mem.eql(u8, tag, "ttcf")) {
        if (data.len < 16) return null;
        const num_fonts = readU32Be(data, 8);
        if (font_index >= num_fonts) return null;
        const idx_off = 12 + @as(u64, font_index) * 4;
        if (idx_off + 4 > data.len) return null;
        const dir_off: usize = readU32Be(data, @intCast(idx_off));
        if (dir_off + 12 > data.len) return null;
        return dir_off;
    }
    const ver = readU32Be(data, 0);
    const valid_sfnt = (ver == 0x00010000) or
        std.mem.eql(u8, tag, "OTTO") or
        std.mem.eql(u8, tag, "true") or
        std.mem.eql(u8, tag, "typ1");
    if (!valid_sfnt) return null;
    return 0;
}

const SelectedCmap = struct {
    format: u16,
    subtable: []const u8,
    is_symbol: bool,
    is_mac_roman: bool = false,
};

fn selectBestCmapSubtable(cmap_bytes: []const u8) ?SelectedCmap {
    if (cmap_bytes.len < 4) return null;
    const num_tables = readU16Be(cmap_bytes, 2);
    var best: ?SelectedCmap = null;
    var best_score: u8 = 0;

    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec_off = 4 + i * 8;
        if (rec_off + 8 > cmap_bytes.len) break;
        const platform_id = readU16Be(cmap_bytes, rec_off);
        const encoding_id = readU16Be(cmap_bytes, rec_off + 2);
        const sub_off: usize = readU32Be(cmap_bytes, rec_off + 4);
        if (sub_off + 2 > cmap_bytes.len) continue;

        const format = readU16Be(cmap_bytes, sub_off);
        var score: u8 = 0;
        var is_symbol = false;
        var is_mac_roman = false;

        if (format == 12) {
            if ((platform_id == 3 and encoding_id == 10) or (platform_id == 0 and (encoding_id == 4 or encoding_id == 6))) {
                score = 100;
            } else if (platform_id == 0 or platform_id == 3) {
                score = 70;
            }
        } else if (format == 4) {
            if ((platform_id == 3 and encoding_id == 1) or (platform_id == 0 and encoding_id <= 3)) {
                score = 80;
            } else if (platform_id == 3 and encoding_id == 0) {
                score = 40;
                is_symbol = true;
            }
        } else if (format == 6) {
            if ((platform_id == 3 and encoding_id == 1) or (platform_id == 0 and encoding_id <= 4)) {
                score = 60;
            } else if (platform_id == 3 and encoding_id == 0) {
                score = 35;
                is_symbol = true;
            } else if (platform_id == 1 and encoding_id == 0) {
                score = 32;
                is_mac_roman = true;
            }
        } else if (format == 0 and platform_id == 1 and encoding_id == 0) {
            score = 30;
            is_mac_roman = true;
        }

        if (score > best_score) {
            best_score = score;
            best = .{
                .format = format,
                .subtable = cmap_bytes[sub_off..],
                .is_symbol = is_symbol,
                .is_mac_roman = is_mac_roman,
            };
        }
    }
    return best;
}

fn findCmapSubtable(cmap_bytes: []const u8, want_platform: u16, want_encoding: u16) ?SelectedCmap {
    if (cmap_bytes.len < 4) return null;
    const num_tables = readU16Be(cmap_bytes, 2);
    var best: ?SelectedCmap = null;
    var best_score: u8 = 0;

    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec_off = 4 + i * 8;
        if (rec_off + 8 > cmap_bytes.len) break;
        const platform_id = readU16Be(cmap_bytes, rec_off);
        const encoding_id = readU16Be(cmap_bytes, rec_off + 2);
        if (platform_id != want_platform or encoding_id != want_encoding) continue;
        const sub_off: usize = readU32Be(cmap_bytes, rec_off + 4);
        if (sub_off + 2 > cmap_bytes.len) continue;
        const format = readU16Be(cmap_bytes, sub_off);
        const score: u8 = switch (format) {
            4 => 30,
            6 => 20,
            0 => 10,
            else => 0,
        };
        if (score > best_score) {
            best_score = score;
            best = .{
                .format = format,
                .subtable = cmap_bytes[sub_off..],
                .is_symbol = (want_platform == 3 and want_encoding == 0),
                .is_mac_roman = (want_platform == 1 and want_encoding == 0),
            };
        }
    }
    return best;
}

fn findBestUnicodeCmapSubtable(cmap_bytes: []const u8) ?SelectedCmap {
    if (cmap_bytes.len < 4) return null;
    const num_tables = readU16Be(cmap_bytes, 2);
    var best: ?SelectedCmap = null;
    var best_score: u8 = 0;

    var i: usize = 0;
    while (i < num_tables) : (i += 1) {
        const rec_off = 4 + i * 8;
        if (rec_off + 8 > cmap_bytes.len) break;
        const platform_id = readU16Be(cmap_bytes, rec_off);
        const encoding_id = readU16Be(cmap_bytes, rec_off + 2);
        const sub_off: usize = readU32Be(cmap_bytes, rec_off + 4);
        if (sub_off + 2 > cmap_bytes.len) continue;
        const format = readU16Be(cmap_bytes, sub_off);

        var score: u8 = 0;
        if (format == 12) {
            if ((platform_id == 3 and encoding_id == 10) or (platform_id == 0 and (encoding_id == 4 or encoding_id == 6))) {
                score = 100;
            } else if (platform_id == 0 or (platform_id == 3 and encoding_id == 1)) {
                score = 70;
            }
        } else if (format == 4) {
            if ((platform_id == 3 and encoding_id == 1) or (platform_id == 0 and encoding_id <= 3)) {
                score = 80;
            }
        } else if (format == 6) {
            if ((platform_id == 3 and encoding_id == 1) or (platform_id == 0 and encoding_id <= 4)) {
                score = 60;
            }
        }

        if (score > best_score) {
            best_score = score;
            best = .{
                .format = format,
                .subtable = cmap_bytes[sub_off..],
                .is_symbol = false,
                .is_mac_roman = false,
            };
        }
    }
    return best;
}

fn lookupRawCode(sel: SelectedCmap, code: u32) ?u16 {
    return switch (sel.format) {
        0 => blk: {
            if (code >= 256 or sel.subtable.len < 262) break :blk null;
            const gid = sel.subtable[6 + code];
            break :blk if (gid == 0) null else gid;
        },
        4 => if (code <= 0xFFFF) lookupFormat4(sel.subtable, @intCast(code)) else null,
        6 => blk: {
            if (sel.subtable.len < 10) break :blk null;
            const first_code: u32 = readU16Be(sel.subtable, 6);
            const raw_count: usize = readU16Be(sel.subtable, 8);
            const max_entries = (sel.subtable.len - 10) / 2;
            const entry_count = @min(raw_count, max_entries);
            if (code < first_code or code >= first_code + entry_count) break :blk null;
            const gid = readU16Be(sel.subtable, 10 + @as(usize, @intCast(code - first_code)) * 2);
            break :blk if (gid == 0) null else gid;
        },
        12 => if (code <= 0x10FFFF) lookupFormat12(sel.subtable, @intCast(code)) else null,
        else => null,
    };
}

fn lookupPostV2CustomName(post: []const u8, gid: u16) ?[]const u8 {
    if (post.len < 4) return null;
    const version = readU32Be(post, 0);
    if (version == 0x00010000) {
        if (gid < mac_post_glyph_names.len) return mac_post_glyph_names[gid];
        return null;
    }
    if (post.len < 34 or version != 0x00020000) return null;
    const num_glyphs: usize = readU16Be(post, 32);
    if (gid >= num_glyphs) return null;
    const idx_table_end = 34 + num_glyphs * 2;
    if (idx_table_end > post.len) return null;
    const name_idx = readU16Be(post, 34 + @as(usize, gid) * 2);
    if (name_idx < 258) return mac_post_glyph_names[name_idx];

    const target = name_idx - 258;
    var pos = idx_table_end;
    var cur: usize = 0;
    while (pos < post.len) : (cur += 1) {
        const slen = post[pos];
        pos += 1;
        if (pos + slen > post.len) return null;
        if (cur == target) return post[pos .. pos + slen];
        pos += slen;
    }
    return null;
}

pub const TrueTypeFont = struct {
    data: []const u8,
    units_per_em: u16,
    num_glyphs: u16,
    number_of_h_metrics: u16,
    hmtx: []const u8,
    cmap: []const u8,
    post: []const u8,

    pub fn parse(data: []const u8) TrueTypeError!TrueTypeFont {
        return parseCollection(data, 0);
    }

    pub fn parseCollection(data: []const u8, font_index: u32) TrueTypeError!TrueTypeFont {
        const dir_off = resolveSfntDirectoryOffset(data, font_index) orelse return error.InvalidSfnt;
        const head = findTableAt(data, dir_off, "head") orelse return error.TruncatedTable;
        if (head.len < 20) return error.TruncatedTable;
        const units_per_em = readU16Be(head, 18);
        if (units_per_em == 0) return error.InvalidUnitsPerEm;

        const maxp = findTableAt(data, dir_off, "maxp");
        const num_glyphs: u16 = if (maxp) |m| (if (m.len >= 6) readU16Be(m, 4) else 0) else 0;

        const hhea = findTableAt(data, dir_off, "hhea");
        const number_of_h_metrics: u16 = if (hhea) |h| (if (h.len >= 36) readU16Be(h, 34) else 0) else 0;

        const hmtx = findTableAt(data, dir_off, "hmtx") orelse &.{};
        const cmap_tbl = findTableAt(data, dir_off, "cmap") orelse &.{};
        const post_tbl = findTableAt(data, dir_off, "post") orelse &.{};

        return .{
            .data = data,
            .units_per_em = units_per_em,
            .num_glyphs = num_glyphs,
            .number_of_h_metrics = number_of_h_metrics,
            .hmtx = hmtx,
            .cmap = cmap_tbl,
            .post = post_tbl,
        };
    }

    pub fn findTable(data: []const u8, tag: *const [4]u8) ?[]const u8 {
        const dir_off = resolveSfntDirectoryOffset(data, 0) orelse return null;
        return findTableAt(data, dir_off, tag);
    }

    fn findTableAt(data: []const u8, dir_off: usize, tag: *const [4]u8) ?[]const u8 {
        if (dir_off + 12 > data.len) return null;
        const num_tables = readU16Be(data, dir_off + 4);
        var i: usize = 0;
        while (i < num_tables) : (i += 1) {
            const rec_off = dir_off + 12 + i * 16;
            if (rec_off + 16 > data.len) break;
            if (std.mem.eql(u8, data[rec_off .. rec_off + 4], tag)) {
                const offset: u64 = readU32Be(data, rec_off + 8);
                const length: u64 = readU32Be(data, rec_off + 12);
                if (offset + length > data.len) return null;
                return data[@intCast(offset)..@intCast(offset + length)];
            }
        }
        return null;
    }

    /// Return horizontal advance width in font design units (0..units_per_em).
    pub fn advanceWidthDesignUnits(self: *const TrueTypeFont, gid: u16) ?u16 {
        if (self.hmtx.len < 4 or self.number_of_h_metrics == 0) return null;
        if (self.num_glyphs > 0 and gid >= self.num_glyphs) return null;
        const metric_idx: usize = if (gid < self.number_of_h_metrics)
            gid
        else
            self.number_of_h_metrics - 1;
        const off = metric_idx * 4;
        if (off + 2 > self.hmtx.len) return null;
        return readU16Be(self.hmtx, off);
    }

    /// Return horizontal advance width normalized to PDF 1/1000 em glyph space units.
    pub fn advanceWidthEm1000(self: *const TrueTypeFont, gid: u16) ?f32 {
        const aw = self.advanceWidthDesignUnits(gid) orelse return null;
        return (@as(f32, @floatFromInt(aw)) * 1000.0) / @as(f32, @floatFromInt(self.units_per_em));
    }

    /// Zero-copy forward lookup from Unicode scalar value to glyph ID.
    pub fn unicodeToGid(self: *const TrueTypeFont, cp: u21) ?u16 {
        const sel = selectBestCmapSubtable(self.cmap) orelse return null;
        return switch (sel.format) {
            4 => lookupFormat4(sel.subtable, cp),
            6 => lookupFormat6(sel.subtable, sel.is_mac_roman, sel.is_symbol, cp),
            12 => lookupFormat12(sel.subtable, cp),
            0 => lookupFormat0(sel.subtable, cp),
            else => null,
        };
    }

    /// Build a reverse GID -> Unicode lookup map from the best `cmap` subtable
    /// for embedded TrueType fonts lacking `/ToUnicode`.
    pub fn buildGidToUnicode(self: *const TrueTypeFont, allocator: std.mem.Allocator) std.mem.Allocator.Error!GidToUnicodeMap {
        if (findBestUnicodeCmapSubtable(self.cmap)) |sel| {
            return self.buildGidToUnicodeFromSubtable(sel, allocator);
        }
        // Fallback: legacy Microsoft CJK cmap subtables (3,2)=Shift_JIS, (3,3)=GBK, (3,4)=Big5, (3,5)=Wansung.
        if (try self.buildGidToUnicodeFromLegacyCjk(allocator)) |map| {
            return map;
        }
        const sel = selectBestCmapSubtable(self.cmap) orelse return .{};
        return self.buildGidToUnicodeFromSubtable(sel, allocator);
    }

    fn buildGidToUnicodeFromLegacyCjk(self: *const TrueTypeFont, allocator: std.mem.Allocator) std.mem.Allocator.Error!?GidToUnicodeMap {
        const LegacySpec = struct { enc_id: u16, cmap_tbl: cjk_data.CompactRangeTable, ros: cjk.RosKind };
        const specs = [_]LegacySpec{
            .{ .enc_id = 2, .cmap_tbl = cjk_data.cmap_90ms_rksj, .ros = .adobe_japan1 },
            .{ .enc_id = 3, .cmap_tbl = cjk_data.cmap_gbk_euc, .ros = .adobe_gb1 },
            .{ .enc_id = 4, .cmap_tbl = cjk_data.cmap_b5pc, .ros = .adobe_cns1 },
            .{ .enc_id = 5, .cmap_tbl = cjk_data.cmap_kscms_uhc, .ros = .adobe_korea1 },
        };
        for (specs) |spec| {
            const sub = findCmapSubtable(self.cmap, 3, spec.enc_id) orelse continue;
            var entries: std.ArrayListUnmanaged(GidUnicodeEntry) = .empty;
            errdefer entries.deinit(allocator);
            const cap_gids: u32 = if (self.num_glyphs > 0) self.num_glyphs else 65535;
            var code: u32 = 0x20;
            while (code <= 0xFFFF) : (code += 1) {
                const gid = lookupRawCode(sub, code) orelse continue;
                if (gid == 0 or gid >= cap_gids) continue;
                const cp: u21 = if (code < 0x80)
                    @intCast(code)
                else if (spec.enc_id == 2 and code >= 0xA0 and code <= 0xDF)
                    (cjk.cidToUnicode(.adobe_japan1, 326 + (code - 0xA0)) orelse continue)
                else blk: {
                    const cid = spec.cmap_tbl.lookup(@intCast(code)) orelse continue;
                    break :blk cjk.cidToUnicode(spec.ros, cid) orelse continue;
                };
                if (cp == 0) continue;
                try entries.append(allocator, .{ .gid = gid, .codepoint = cp });
            }
            if (entries.items.len == 0) {
                entries.deinit(allocator);
                continue;
            }
            std.sort.heap(GidUnicodeEntry, entries.items, {}, struct {
                fn lt(_: void, a: GidUnicodeEntry, b: GidUnicodeEntry) bool {
                    if (a.gid != b.gid) return a.gid < b.gid;
                    return a.codepoint < b.codepoint;
                }
            }.lt);
            var write: usize = 0;
            for (entries.items) |item| {
                if (write > 0 and entries.items[write - 1].gid == item.gid) continue;
                entries.items[write] = item;
                write += 1;
            }
            entries.items.len = write;
            return .{ .sparse = try entries.toOwnedSlice(allocator) };
        }
        return null;
    }

    fn buildGidToUnicodeFromSubtable(
        self: *const TrueTypeFont,
        sel: SelectedCmap,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!GidToUnicodeMap {
        const use_dense = self.num_glyphs > 0 and self.num_glyphs <= 4096;

        if (use_dense) {
            const dense = try allocator.alloc(u21, self.num_glyphs);
            @memset(dense, 0);
            var ctx = DenseCollector{ .dense = dense };
            collectSubtable(sel, self.num_glyphs, &ctx, DenseCollector.put);
            return .{ .dense = dense };
        }

        var entries: std.ArrayListUnmanaged(GidUnicodeEntry) = .empty;
        errdefer entries.deinit(allocator);
        const cap_gids: u32 = if (self.num_glyphs > 0) self.num_glyphs else 65535;
        var ctx = SparseCollector{
            .allocator = allocator,
            .list = &entries,
            .oom = false,
            .limit = cap_gids,
        };
        collectSubtable(sel, cap_gids, &ctx, SparseCollector.put);
        if (ctx.oom) return error.OutOfMemory;

        std.sort.heap(GidUnicodeEntry, entries.items, {}, struct {
            fn lt(_: void, a: GidUnicodeEntry, b: GidUnicodeEntry) bool {
                if (a.gid != b.gid) return a.gid < b.gid;
                return a.codepoint < b.codepoint;
            }
        }.lt);

        // Deduplicate keeping the lowest Unicode codepoint per GID.
        var write: usize = 0;
        for (entries.items) |item| {
            if (write > 0 and entries.items[write - 1].gid == item.gid) continue;
            entries.items[write] = item;
            write += 1;
        }
        entries.items.len = write;
        return .{ .sparse = try entries.toOwnedSlice(allocator) };
    }

    /// Derive a 1-byte PDF character code -> Unicode `EncodingTable` for simple TrueType fonts
    /// lacking `/Encoding` and `/ToUnicode` (ISO 32000-1 §9.6.6.4: `(3, 0)` symbol or `(1, 0)` MacRoman
    /// maps 1-byte character codes to GIDs, then `(3, 1)`/`(0, *)` Unicode cmap, `post` v2.0 names,
    /// or the subtable's native single-byte encoding maps to Unicode).
    /// Returns `null` when neither a `(3, 0)` nor a `(1, 0)` subtable is present.
    pub fn buildSimpleEncodingTable(
        self: *const TrueTypeFont,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!?encoding.EncodingTable {
        const sym_sub = findCmapSubtable(self.cmap, 3, 0);
        const mac_sub = findCmapSubtable(self.cmap, 1, 0);
        if (sym_sub == null and mac_sub == null) return null;

        var rev_uni: GidToUnicodeMap = if (findBestUnicodeCmapSubtable(self.cmap)) |uni_sub|
            try self.buildGidToUnicodeFromSubtable(uni_sub, allocator)
        else
            .{};
        defer rev_uni.deinit(allocator);

        var table: encoding.EncodingTable = .{};
        var mapped_count: usize = 0;

        var code: u16 = 0;
        while (code < 256) : (code += 1) {
            const gid_opt: ?u16 = if (sym_sub) |sym|
                lookupRawCode(sym, 0xF000 | @as(u32, code)) orelse
                    lookupRawCode(sym, code) orelse
                    lookupRawCode(sym, 0xF100 | @as(u32, code)) orelse
                    lookupRawCode(sym, 0xF200 | @as(u32, code))
            else
                lookupRawCode(mac_sub.?, code);

            const gid = gid_opt orelse continue;

            var mapping: agl.UnicodeMapping = .{};
            if (rev_uni.lookup(gid)) |cp| {
                // Normalize Microsoft Symbol PUA mirror (0xF020..0xF0FF) when duplicated into (3,1)
                // on fonts like WPTypographicSymbols (e.g. U+F046 -> 'F').
                const norm_cp: u21 = if (sym_sub != null and cp >= 0xF020 and cp <= 0xF0FF)
                    cp - 0xF000
                else
                    cp;
                mapping = agl.UnicodeMapping.fromCodepoint(norm_cp);
            } else if (lookupPostV2CustomName(self.post, gid)) |gname| {
                mapping = agl.lookupGlyphName(gname);
            }

            if (mapping.isEmpty()) {
                const c8: u8 = @intCast(code);
                const fallback_cp: u21 = if (sym_sub != null) blk: {
                    const wa = encoding.baseCodepoint(.win_ansi, c8);
                    break :blk if (wa != 0) wa else if (c8 >= 0x20) @as(u21, c8) else 0;
                } else blk: {
                    const mr = encoding.baseCodepoint(.mac_roman, c8);
                    break :blk if (mr != 0) mr else if (c8 >= 0x20) @as(u21, c8) else 0;
                };
                if (fallback_cp != 0) {
                    mapping = agl.UnicodeMapping.fromCodepoint(fallback_cp);
                }
            }

            if (!mapping.isEmpty()) {
                table.entries[code] = mapping;
                mapped_count += 1;
            }
        }

        if (mapped_count == 0) return null;
        return table;
    }
};

const max_collect_steps: u32 = 131_072;

const DenseCollector = struct {
    dense: []u21,

    fn put(self: *DenseCollector, gid: u16, cp: u21) bool {
        if (gid == 0 or gid >= self.dense.len) return true;
        if (self.dense[gid] == 0 or cp < self.dense[gid]) {
            self.dense[gid] = cp;
        }
        return true;
    }
};

const SparseCollector = struct {
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(GidUnicodeEntry),
    oom: bool,
    limit: u32,

    fn put(self: *SparseCollector, gid: u16, cp: u21) bool {
        if (self.oom) return false;
        if (gid == 0) return true;
        if (self.list.items.len >= max_collect_steps) return false;
        self.list.append(self.allocator, .{ .gid = gid, .codepoint = cp }) catch {
            self.oom = true;
            return false;
        };
        return self.list.items.len < max_collect_steps;
    }
};

fn collectSubtable(
    sel: SelectedCmap,
    max_gids: u32,
    ctx: anytype,
    comptime put_fn: fn (@TypeOf(ctx), u16, u21) bool,
) void {
    switch (sel.format) {
        4 => collectFormat4(sel.subtable, sel.is_symbol, ctx, put_fn),
        6 => collectFormat6(sel.subtable, sel.is_mac_roman, sel.is_symbol, ctx, put_fn),
        12 => collectFormat12(sel.subtable, max_gids, ctx, put_fn),
        0 => collectFormat0(sel.subtable, ctx, put_fn),
        else => {},
    }
}

fn lookupFormat4(sub: []const u8, cp: u21) ?u16 {
    if (cp > 0xFFFF or sub.len < 14) return null;
    const target: u16 = @intCast(cp);
    const seg_count_x2: usize = readU16Be(sub, 6);
    if (seg_count_x2 == 0 or (seg_count_x2 & 1) != 0) return null;
    const seg_count = seg_count_x2 / 2;

    const end_off: usize = 14;
    const start_off: usize = end_off + seg_count_x2 + 2;
    const delta_off: usize = start_off + seg_count_x2;
    const range_off: usize = delta_off + seg_count_x2;
    if (range_off + seg_count_x2 > sub.len) return null;

    // Binary search endCode[] for first segment with end_code >= target.
    var lo: usize = 0;
    var hi: usize = seg_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const end_code = readU16Be(sub, end_off + mid * 2);
        if (end_code < target) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo >= seg_count) return null;
    const start_code = readU16Be(sub, start_off + lo * 2);
    const end_code = readU16Be(sub, end_off + lo * 2);
    if (target < start_code or target > end_code or (start_code == 0xFFFF and end_code == 0xFFFF)) return null;

    const id_delta = readU16Be(sub, delta_off + lo * 2);
    const ro_pos = range_off + lo * 2;
    const id_range_offset = readU16Be(sub, ro_pos);
    if (id_range_offset == 0) {
        const gid = target +% id_delta;
        return if (gid == 0) null else gid;
    }
    const glyph_off = ro_pos + id_range_offset + @as(usize, target - start_code) * 2;
    if (glyph_off + 2 > sub.len) return null;
    const raw_gid = readU16Be(sub, glyph_off);
    if (raw_gid == 0) return null;
    return raw_gid +% id_delta;
}

fn collectFormat4(
    sub: []const u8,
    is_symbol: bool,
    ctx: anytype,
    comptime put_fn: fn (@TypeOf(ctx), u16, u21) bool,
) void {
    if (sub.len < 14) return;
    const seg_count_x2: usize = readU16Be(sub, 6);
    if (seg_count_x2 == 0 or (seg_count_x2 & 1) != 0) return;
    const seg_count = seg_count_x2 / 2;

    const end_off: usize = 14;
    const start_off: usize = end_off + seg_count_x2 + 2;
    const delta_off: usize = start_off + seg_count_x2;
    const range_off: usize = delta_off + seg_count_x2;
    if (range_off + seg_count_x2 > sub.len) return;

    var steps: u32 = 0;
    var s: usize = 0;
    outer: while (s < seg_count) : (s += 1) {
        const end_code = readU16Be(sub, end_off + s * 2);
        const start_code = readU16Be(sub, start_off + s * 2);
        if (start_code == 0xFFFF and end_code == 0xFFFF) break;
        if (start_code > end_code) continue;

        const id_delta = readU16Be(sub, delta_off + s * 2);
        const ro_pos = range_off + s * 2;
        const id_range_offset = readU16Be(sub, ro_pos);

        var c: u32 = start_code;
        while (c <= end_code) : (c += 1) {
            if (steps >= max_collect_steps) break :outer;
            steps += 1;
            const c16: u16 = @intCast(c);
            const gid: u16 = blk: {
                if (id_range_offset == 0) {
                    break :blk c16 +% id_delta;
                }
                const glyph_off = ro_pos + id_range_offset + @as(usize, c16 - start_code) * 2;
                if (glyph_off + 2 > sub.len) break :blk 0;
                const raw_gid = readU16Be(sub, glyph_off);
                break :blk if (raw_gid == 0) 0 else raw_gid +% id_delta;
            };
            if (gid == 0) continue;
            // Symbol fonts often map 0xF020..0xF0FF; strip 0xF000 prefix when non-Unicode symbol.
            const cp: u21 = if (is_symbol and c >= 0xF020 and c <= 0xF0FF)
                @intCast(c - 0xF000)
            else if (c >= 0xD800 and c <= 0xDFFF)
                continue
            else
                @intCast(c);
            if (!put_fn(ctx, gid, cp)) break :outer;
        }
    }
}

fn lookupFormat12(sub: []const u8, cp: u21) ?u16 {
    if (sub.len < 16) return null;
    const raw_groups = readU32Be(sub, 12);
    const max_groups = (sub.len - 16) / 12;
    const num_groups: usize = @min(raw_groups, max_groups);
    const target: u32 = cp;

    var lo: usize = 0;
    var hi: usize = num_groups;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const off = 16 + mid * 12;
        const start_cc = readU32Be(sub, off);
        const end_cc = readU32Be(sub, off + 4);
        if (target < start_cc) {
            hi = mid;
        } else if (target > end_cc) {
            lo = mid + 1;
        } else {
            const start_gid = readU32Be(sub, off + 8);
            const gid = start_gid + (target - start_cc);
            if (gid == 0 or gid > 0xFFFF) return null;
            return @intCast(gid);
        }
    }
    return null;
}

fn collectFormat12(
    sub: []const u8,
    max_gids: u32,
    ctx: anytype,
    comptime put_fn: fn (@TypeOf(ctx), u16, u21) bool,
) void {
    if (sub.len < 16) return;
    const raw_groups = readU32Be(sub, 12);
    const max_groups = (sub.len - 16) / 12;
    const num_groups: usize = @min(raw_groups, max_groups);
    const cap_span: u32 = if (max_gids > 0) max_gids else 65535;

    var steps: u32 = 0;
    var g: usize = 0;
    outer: while (g < num_groups) : (g += 1) {
        const off = 16 + g * 12;
        const start_cc = readU32Be(sub, off);
        const end_cc = readU32Be(sub, off + 4);
        const start_gid = readU32Be(sub, off + 8);
        if (start_cc > end_cc or start_cc > 0x10FFFF or start_gid > 0xFFFF) continue;

        const clamped_end = @min(end_cc, 0x10FFFF);
        const raw_span: u64 = @as(u64, clamped_end) - @as(u64, start_cc) + 1;
        const gid_headroom: u64 = 0x10000 - start_gid;
        const span: u32 = @intCast(@min(raw_span, @min(@as(u64, cap_span), gid_headroom)));

        var i: u32 = 0;
        while (i < span) : (i += 1) {
            if (steps >= max_collect_steps) break :outer;
            steps += 1;
            const cc = start_cc + i;
            if (cc >= 0xD800 and cc <= 0xDFFF) continue;
            const gid: u16 = @intCast(start_gid + i);
            if (gid != 0) {
                if (!put_fn(ctx, gid, @intCast(cc))) break :outer;
            }
        }
    }
}

fn lookupFormat6(sub: []const u8, is_mac_roman: bool, is_symbol: bool, cp: u21) ?u16 {
    if (sub.len < 10) return null;
    const first_code: u32 = readU16Be(sub, 6);
    const raw_count: usize = readU16Be(sub, 8);
    const max_entries = (sub.len - 10) / 2;
    const entry_count = @min(raw_count, max_entries);

    if (is_mac_roman) {
        var i: usize = 0;
        while (i < entry_count) : (i += 1) {
            const code = first_code + @as(u32, @intCast(i));
            if (code > 0xFF) break;
            const mac_cp = encoding.baseCodepoint(.mac_roman, @intCast(code));
            if (mac_cp != 0 and mac_cp == cp) {
                const gid = readU16Be(sub, 10 + i * 2);
                return if (gid == 0) null else gid;
            }
        }
        return null;
    }

    const target: u32 = cp;
    if (target >= first_code and target < first_code + entry_count) {
        const gid = readU16Be(sub, 10 + @as(usize, @intCast(target - first_code)) * 2);
        if (gid != 0) return gid;
    }
    if (is_symbol and target >= 0x20 and target <= 0xFF) {
        const sym_code = target + 0xF000;
        if (sym_code >= first_code and sym_code < first_code + entry_count) {
            const gid = readU16Be(sub, 10 + @as(usize, @intCast(sym_code - first_code)) * 2);
            if (gid != 0) return gid;
        }
    }
    return null;
}

fn collectFormat6(
    sub: []const u8,
    is_mac_roman: bool,
    is_symbol: bool,
    ctx: anytype,
    comptime put_fn: fn (@TypeOf(ctx), u16, u21) bool,
) void {
    if (sub.len < 10) return;
    const first_code: u32 = readU16Be(sub, 6);
    const raw_count: usize = readU16Be(sub, 8);
    const max_entries = (sub.len - 10) / 2;
    const entry_count = @min(raw_count, max_entries);

    var i: usize = 0;
    while (i < entry_count) : (i += 1) {
        const gid = readU16Be(sub, 10 + i * 2);
        if (gid == 0) continue;
        const code = first_code + @as(u32, @intCast(i));
        if (is_mac_roman) {
            if (code > 0xFF) break;
            const cp = encoding.baseCodepoint(.mac_roman, @intCast(code));
            if (cp != 0) {
                if (!put_fn(ctx, gid, cp)) return;
            }
        } else {
            if (code > 0xFFFF) break;
            const cp: u21 = if (is_symbol and code >= 0xF020 and code <= 0xF0FF)
                @intCast(code - 0xF000)
            else if (code >= 0xD800 and code <= 0xDFFF)
                continue
            else
                @intCast(code);
            if (!put_fn(ctx, gid, cp)) return;
        }
    }
}

fn lookupFormat0(sub: []const u8, cp: u21) ?u16 {
    if (sub.len < 262) return null;
    var b: usize = 0;
    while (b < 256) : (b += 1) {
        const mac_cp = encoding.baseCodepoint(.mac_roman, @intCast(b));
        if (mac_cp != 0 and mac_cp == cp) {
            const gid = sub[6 + b];
            return if (gid == 0) null else gid;
        }
    }
    return null;
}

fn collectFormat0(
    sub: []const u8,
    ctx: anytype,
    comptime put_fn: fn (@TypeOf(ctx), u16, u21) bool,
) void {
    if (sub.len < 262) return;
    var b: usize = 0;
    while (b < 256) : (b += 1) {
        const gid = sub[6 + b];
        if (gid == 0) continue;
        const cp = encoding.baseCodepoint(.mac_roman, @intCast(b));
        if (cp != 0) {
            if (!put_fn(ctx, gid, cp)) return;
        }
    }
}

/// Test helper: builds a minimal valid sfnt font with head, hhea, maxp, hmtx, and cmap Format 4.
/// Maps 'A' (0x41) -> GID 1 (aw=600/1000), 'B' (0x42) -> GID 2 (aw=700/1000), U+3042 -> GID 3 (aw=1000/1000).
pub fn buildSyntheticTestSfnt(allocator: std.mem.Allocator) ![]u8 {
    if (!builtin.is_test) @compileError("buildSyntheticTestSfnt is test-only");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const w16 = struct {
        fn put(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, v, .big);
            try list.appendSlice(alloc, &b);
        }
    }.put;
    const w32 = struct {
        fn put(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            try list.appendSlice(alloc, &b);
        }
    }.put;

    // head (54 bytes): unitsPerEm = 2000 at offset 18
    var head = [_]u8{0} ** 54;
    std.mem.writeInt(u16, head[18..20], 2000, .big);

    // hhea (36 bytes): numberOfHMetrics = 4 at offset 34
    var hhea = [_]u8{0} ** 36;
    std.mem.writeInt(u16, hhea[34..36], 4, .big);

    // maxp (6 bytes): numGlyphs = 4 at offset 4
    var maxp = [_]u8{0} ** 6;
    std.mem.writeInt(u16, maxp[4..6], 4, .big);

    // hmtx (4 * 4 = 16 bytes): GID 0=1000, GID 1=1200 (600/1000), GID 2=1400 (700/1000), GID 3=2000 (1000/1000)
    var hmtx = [_]u8{0} ** 16;
    std.mem.writeInt(u16, hmtx[0..2], 1000, .big);
    std.mem.writeInt(u16, hmtx[4..6], 1200, .big);
    std.mem.writeInt(u16, hmtx[8..10], 1400, .big);
    std.mem.writeInt(u16, hmtx[12..14], 2000, .big);

    // cmap: header (4) + 1 encoding record (8) + Format 4 subtable
    // Segments: [0x0041..0x0042] delta=-64 (0x41->1, 0x42->2), [0x3042..0x3042] delta=-0x303F (0x3042->3), [0xFFFF..0xFFFF] delta=1
    var cmap_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer cmap_buf.deinit(allocator);
    try w16(&cmap_buf, allocator, 0); // version
    try w16(&cmap_buf, allocator, 1); // numTables
    try w16(&cmap_buf, allocator, 3); // platformID = Windows
    try w16(&cmap_buf, allocator, 1); // encodingID = Unicode BMP
    try w32(&cmap_buf, allocator, 12); // offset = 12
    // Format 4: 14 header bytes + 3*2*4 + 2 (reservedPad) = 40 bytes
    try w16(&cmap_buf, allocator, 4); // format
    try w16(&cmap_buf, allocator, 40); // length
    try w16(&cmap_buf, allocator, 0); // language
    try w16(&cmap_buf, allocator, 6); // segCountX2 = 3 * 2
    try w16(&cmap_buf, allocator, 4); // searchRange
    try w16(&cmap_buf, allocator, 1); // entrySelector
    try w16(&cmap_buf, allocator, 2); // rangeShift
    // endCode[3]
    try w16(&cmap_buf, allocator, 0x0042);
    try w16(&cmap_buf, allocator, 0x3042);
    try w16(&cmap_buf, allocator, 0xFFFF);
    try w16(&cmap_buf, allocator, 0); // reservedPad
    // startCode[3]
    try w16(&cmap_buf, allocator, 0x0041);
    try w16(&cmap_buf, allocator, 0x3042);
    try w16(&cmap_buf, allocator, 0xFFFF);
    // idDelta[3] (mod 65536)
    try w16(&cmap_buf, allocator, @bitCast(@as(i16, -64)));
    try w16(&cmap_buf, allocator, @bitCast(@as(i16, -0x303F)));
    try w16(&cmap_buf, allocator, 1);
    // idRangeOffset[3]
    try w16(&cmap_buf, allocator, 0);
    try w16(&cmap_buf, allocator, 0);
    try w16(&cmap_buf, allocator, 0);

    const TableSpec = struct { tag: *const [4]u8, bytes: []const u8 };
    const tables = [_]TableSpec{
        .{ .tag = "cmap", .bytes = cmap_buf.items },
        .{ .tag = "head", .bytes = &head },
        .{ .tag = "hhea", .bytes = &hhea },
        .{ .tag = "hmtx", .bytes = &hmtx },
        .{ .tag = "maxp", .bytes = &maxp },
    };

    // Offset table (12 bytes) + 5 table records (80 bytes) = 92 bytes
    try w32(&out, allocator, 0x00010000);
    try w16(&out, allocator, tables.len);
    try w16(&out, allocator, 64);
    try w16(&out, allocator, 2);
    try w16(&out, allocator, 16);

    var cur_off: u32 = 12 + tables.len * 16;
    for (tables) |t| {
        try out.appendSlice(allocator, t.tag);
        try w32(&out, allocator, 0); // checksum
        try w32(&out, allocator, cur_off);
        try w32(&out, allocator, @intCast(t.bytes.len));
        cur_off += @intCast((t.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |t| {
        try out.appendSlice(allocator, t.bytes);
        while (out.items.len % 4 != 0) {
            try out.append(allocator, 0);
        }
    }
    return try out.toOwnedSlice(allocator);
}

test "TrueTypeFont reads synthetic sfnt hmtx widths and Format 4 cmap reverse map" {
    const sfnt = try buildSyntheticTestSfnt(std.testing.allocator);
    defer std.testing.allocator.free(sfnt);

    const tt = try TrueTypeFont.parse(sfnt);
    try std.testing.expectEqual(@as(u16, 2000), tt.units_per_em);
    try std.testing.expectEqual(@as(u16, 4), tt.num_glyphs);

    // hmtx widths in 1/1000 em
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), tt.advanceWidthEm1000(1).?, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 700.0), tt.advanceWidthEm1000(2).?, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1000.0), tt.advanceWidthEm1000(3).?, 0.01);
    try std.testing.expectEqual(@as(?f32, null), tt.advanceWidthEm1000(4));

    // Forward cmap
    try std.testing.expectEqual(@as(?u16, 1), tt.unicodeToGid('A'));
    try std.testing.expectEqual(@as(?u16, 2), tt.unicodeToGid('B'));
    try std.testing.expectEqual(@as(?u16, 3), tt.unicodeToGid(0x3042));

    // Reverse GID -> Unicode map
    var rev = try tt.buildGidToUnicode(std.testing.allocator);
    defer rev.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u21, 'A'), rev.lookup(1));
    try std.testing.expectEqual(@as(?u21, 'B'), rev.lookup(2));
    try std.testing.expectEqual(@as(?u21, 0x3042), rev.lookup(3));
    try std.testing.expectEqual(@as(?u21, null), rev.lookup(0));
}

test "TrueTypeFont handles Format 12 supplementary planes and Format 0 MacRoman safely" {
    // Minimal Format 12 subtable: U+20BB7 (𠮷) -> GID 5
    var fmt12 = [_]u8{0} ** (4 + 8 + 16 + 12);
    std.mem.writeInt(u16, fmt12[2..4], 1, .big); // numTables
    std.mem.writeInt(u16, fmt12[4..6], 3, .big); // Windows
    std.mem.writeInt(u16, fmt12[6..8], 10, .big); // Unicode full
    std.mem.writeInt(u32, fmt12[8..12], 12, .big); // offset
    std.mem.writeInt(u16, fmt12[12..14], 12, .big); // format 12
    std.mem.writeInt(u32, fmt12[16..20], 28, .big); // length
    std.mem.writeInt(u32, fmt12[24..28], 1, .big); // numGroups
    std.mem.writeInt(u32, fmt12[28..32], 0x20BB7, .big); // startCharCode
    std.mem.writeInt(u32, fmt12[32..36], 0x20BB7, .big); // endCharCode
    std.mem.writeInt(u32, fmt12[36..40], 5, .big); // startGlyphID

    const tt12 = TrueTypeFont{
        .data = &.{},
        .units_per_em = 1000,
        .num_glyphs = 10,
        .number_of_h_metrics = 0,
        .hmtx = &.{},
        .cmap = &fmt12,
        .post = &.{},
    };
    try std.testing.expectEqual(@as(?u16, 5), tt12.unicodeToGid(0x20BB7));
    var rev12 = try tt12.buildGidToUnicode(std.testing.allocator);
    defer rev12.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u21, 0x20BB7), rev12.lookup(5));

    // Format 0 MacRoman: byte 0x80 (Ä = U+00C4) -> GID 7
    var fmt0 = [_]u8{0} ** (4 + 8 + 262);
    std.mem.writeInt(u16, fmt0[2..4], 1, .big);
    std.mem.writeInt(u16, fmt0[4..6], 1, .big); // Mac
    std.mem.writeInt(u16, fmt0[6..8], 0, .big); // Roman
    std.mem.writeInt(u32, fmt0[8..12], 12, .big);
    std.mem.writeInt(u16, fmt0[12..14], 0, .big); // format 0
    std.mem.writeInt(u16, fmt0[14..16], 262, .big);
    fmt0[12 + 6 + 0x80] = 7;

    const tt0 = TrueTypeFont{
        .data = &.{},
        .units_per_em = 1000,
        .num_glyphs = 16,
        .number_of_h_metrics = 0,
        .hmtx = &.{},
        .cmap = &fmt0,
        .post = &.{},
    };
    try std.testing.expectEqual(@as(?u16, 7), tt0.unicodeToGid(0x00C4));
    var rev0 = try tt0.buildGidToUnicode(std.testing.allocator);
    defer rev0.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u21, 0x00C4), rev0.lookup(7));

    // Malformed / truncated input returns clean error without panicking
    try std.testing.expectError(error.InvalidSfnt, TrueTypeFont.parse("bad"));
}

test "TrueTypeFont handles Format 6 MacRoman and Unicode subtables" {
    // Format 6 MacRoman (platform=1, enc=0): firstCode=0x41 ('A'), entryCount=64,
    // mapping 0x41 ('A') -> GID 10, 0x42 ('B') -> GID 11, 0x80 (Ä = U+00C4) -> GID 25.
    const mac_first: u16 = 0x41;
    const mac_count: u16 = 64; // covers 0x41..0x80 inclusive
    var fmt6_mac = [_]u8{0} ** (4 + 8 + 10 + mac_count * 2);
    std.mem.writeInt(u16, fmt6_mac[2..4], 1, .big); // numTables
    std.mem.writeInt(u16, fmt6_mac[4..6], 1, .big); // platformID = Mac
    std.mem.writeInt(u16, fmt6_mac[6..8], 0, .big); // encodingID = Roman
    std.mem.writeInt(u32, fmt6_mac[8..12], 12, .big); // offset
    std.mem.writeInt(u16, fmt6_mac[12..14], 6, .big); // format = 6
    std.mem.writeInt(u16, fmt6_mac[14..16], 10 + mac_count * 2, .big); // length
    std.mem.writeInt(u16, fmt6_mac[16..18], 0, .big); // language
    std.mem.writeInt(u16, fmt6_mac[18..20], mac_first, .big); // firstCode
    std.mem.writeInt(u16, fmt6_mac[20..22], mac_count, .big); // entryCount
    std.mem.writeInt(u16, fmt6_mac[22 + 0 * 2 .. 24 + 0 * 2], 10, .big); // 'A' -> GID 10
    std.mem.writeInt(u16, fmt6_mac[22 + 1 * 2 .. 24 + 1 * 2], 11, .big); // 'B' -> GID 11
    std.mem.writeInt(u16, fmt6_mac[22 + (0x80 - mac_first) * 2 .. 24 + (0x80 - mac_first) * 2], 25, .big); // 0x80 -> GID 25

    const tt_mac = TrueTypeFont{
        .data = &.{},
        .units_per_em = 1000,
        .num_glyphs = 32,
        .number_of_h_metrics = 0,
        .hmtx = &.{},
        .cmap = &fmt6_mac,
        .post = &.{},
    };
    try std.testing.expectEqual(@as(?u16, 10), tt_mac.unicodeToGid('A'));
    try std.testing.expectEqual(@as(?u16, 11), tt_mac.unicodeToGid('B'));
    try std.testing.expectEqual(@as(?u16, 25), tt_mac.unicodeToGid(0x00C4));
    try std.testing.expectEqual(@as(?u16, null), tt_mac.unicodeToGid('C'));

    var rev_mac = try tt_mac.buildGidToUnicode(std.testing.allocator);
    defer rev_mac.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u21, 'A'), rev_mac.lookup(10));
    try std.testing.expectEqual(@as(?u21, 'B'), rev_mac.lookup(11));
    try std.testing.expectEqual(@as(?u21, 0x00C4), rev_mac.lookup(25));
    try std.testing.expectEqual(@as(?u21, null), rev_mac.lookup(0));

    // Format 6 Unicode (platform=3, enc=1): firstCode=0x03B1 (α), entryCount=2 -> GID 4, 5.
    var fmt6_uni = [_]u8{0} ** (4 + 8 + 10 + 2 * 2);
    std.mem.writeInt(u16, fmt6_uni[2..4], 1, .big);
    std.mem.writeInt(u16, fmt6_uni[4..6], 3, .big); // Windows
    std.mem.writeInt(u16, fmt6_uni[6..8], 1, .big); // Unicode BMP
    std.mem.writeInt(u32, fmt6_uni[8..12], 12, .big);
    std.mem.writeInt(u16, fmt6_uni[12..14], 6, .big); // format = 6
    std.mem.writeInt(u16, fmt6_uni[14..16], 14, .big);
    std.mem.writeInt(u16, fmt6_uni[18..20], 0x03B1, .big); // firstCode = α
    std.mem.writeInt(u16, fmt6_uni[20..22], 2, .big); // entryCount
    std.mem.writeInt(u16, fmt6_uni[22..24], 4, .big); // α -> GID 4
    std.mem.writeInt(u16, fmt6_uni[24..26], 5, .big); // β -> GID 5

    const tt_uni = TrueTypeFont{
        .data = &.{},
        .units_per_em = 1000,
        .num_glyphs = 10,
        .number_of_h_metrics = 0,
        .hmtx = &.{},
        .cmap = &fmt6_uni,
        .post = &.{},
    };
    try std.testing.expectEqual(@as(?u16, 4), tt_uni.unicodeToGid(0x03B1));
    try std.testing.expectEqual(@as(?u16, 5), tt_uni.unicodeToGid(0x03B2));

    var rev_uni = try tt_uni.buildGidToUnicode(std.testing.allocator);
    defer rev_uni.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u21, 0x03B1), rev_uni.lookup(4));
    try std.testing.expectEqual(@as(?u21, 0x03B2), rev_uni.lookup(5));
}

test "TrueTypeFont.buildSimpleEncodingTable maps (3,0) Symbol -> (3,1) Unicode and (1,0) MacRoman" {
    // Subtable 0: (3, 0) Symbol Format 6: firstCode=0xF021, count=2 -> GID 5, 6
    // Subtable 1: (3, 1) Unicode Format 6: firstCode=0x03B1 (α), count=2 -> GID 5, 6
    var dual_cmap = [_]u8{0} ** (4 + 16 + 14 + 14);
    std.mem.writeInt(u16, dual_cmap[2..4], 2, .big); // numTables
    // Record 0: (3, 0) at offset 20
    std.mem.writeInt(u16, dual_cmap[4..6], 3, .big);
    std.mem.writeInt(u16, dual_cmap[6..8], 0, .big);
    std.mem.writeInt(u32, dual_cmap[8..12], 20, .big);
    // Record 1: (3, 1) at offset 34
    std.mem.writeInt(u16, dual_cmap[12..14], 3, .big);
    std.mem.writeInt(u16, dual_cmap[14..16], 1, .big);
    std.mem.writeInt(u32, dual_cmap[16..20], 34, .big);
    // Subtable 0 at 20: Format 6, 0xF021 -> 5, 0xF022 -> 6
    std.mem.writeInt(u16, dual_cmap[20..22], 6, .big);
    std.mem.writeInt(u16, dual_cmap[22..24], 14, .big);
    std.mem.writeInt(u16, dual_cmap[26..28], 0xF021, .big);
    std.mem.writeInt(u16, dual_cmap[28..30], 2, .big);
    std.mem.writeInt(u16, dual_cmap[30..32], 5, .big);
    std.mem.writeInt(u16, dual_cmap[32..34], 6, .big);
    // Subtable 1 at 34: Format 6, 0x03B1 -> 5, 0x03B2 -> 6
    std.mem.writeInt(u16, dual_cmap[34..36], 6, .big);
    std.mem.writeInt(u16, dual_cmap[36..38], 14, .big);
    std.mem.writeInt(u16, dual_cmap[40..42], 0x03B1, .big);
    std.mem.writeInt(u16, dual_cmap[42..44], 2, .big);
    std.mem.writeInt(u16, dual_cmap[44..46], 5, .big);
    std.mem.writeInt(u16, dual_cmap[46..48], 6, .big);

    const tt_dual = TrueTypeFont{
        .data = &.{},
        .units_per_em = 1000,
        .num_glyphs = 10,
        .number_of_h_metrics = 0,
        .hmtx = &.{},
        .cmap = &dual_cmap,
        .post = &.{},
    };
    const enc_dual = (try tt_dual.buildSimpleEncodingTable(std.testing.allocator)).?;
    try std.testing.expectEqualStrings("α", enc_dual.lookup(0x21).utf8Slice());
    try std.testing.expectEqualStrings("β", enc_dual.lookup(0x22).utf8Slice());
    try std.testing.expect(enc_dual.lookup(0x23).isEmpty());
}

test "TrueTypeFont collectFormat4 caps work on 500 overlapping 0..0xFFFF segments" {
    const seg_count: usize = 500;
    const seg_x2: usize = seg_count * 2;
    const total_len: usize = 14 + seg_x2 + 2 + seg_x2 + seg_x2 + seg_x2;
    const sub = try std.testing.allocator.alloc(u8, total_len);
    defer std.testing.allocator.free(sub);
    @memset(sub, 0);
    std.mem.writeInt(u16, sub[0..2], 4, .big);
    std.mem.writeInt(u16, sub[2..4], @intCast(total_len), .big);
    std.mem.writeInt(u16, sub[6..8], @intCast(seg_x2), .big);
    const end_off: usize = 14;
    const start_off: usize = end_off + seg_x2 + 2;
    const delta_off: usize = start_off + seg_x2;
    for (0..seg_count) |i| {
        if (i + 1 == seg_count) {
            std.mem.writeInt(u16, sub[end_off + i * 2 ..][0..2], 0xFFFF, .big);
            std.mem.writeInt(u16, sub[start_off + i * 2 ..][0..2], 0xFFFF, .big);
        } else {
            std.mem.writeInt(u16, sub[end_off + i * 2 ..][0..2], 0xFFFE, .big);
            std.mem.writeInt(u16, sub[start_off + i * 2 ..][0..2], 0x0000, .big);
            std.mem.writeInt(u16, sub[delta_off + i * 2 ..][0..2], 1, .big);
        }
    }
    var entries: std.ArrayListUnmanaged(GidUnicodeEntry) = .empty;
    defer entries.deinit(std.testing.allocator);
    var collector = SparseCollector{
        .allocator = std.testing.allocator,
        .list = &entries,
        .oom = false,
        .limit = 131_072,
    };
    const start_ns = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    collectFormat4(sub, false, &collector, SparseCollector.put);
    const end_ns = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    const elapsed_ns = start_ns.durationTo(end_ns).raw.nanoseconds;
    try std.testing.expect(elapsed_ns < 10_000_000);
}
