const std = @import("std");
const agl = @import("agl.zig");
const encoding = @import("encoding.zig");

/// Parse an embedded Type 1 (`FontFile` PFA/PFB) or CFF (`FontFile3` `/Type1C`) simple font
/// program to extract its built-in 256-entry `EncodingTable`. Returns `null` for CID-keyed
/// CFF fonts (`/CIDFontType0C`), unsupported formats, or programs with no `/Encoding`.
pub fn parseFontProgramEncoding(data: []const u8) ?encoding.EncodingTable {
    if (cffSlice(data)) |cff| {
        return parseCffEncoding(cff);
    }
    return parseType1Encoding(data);
}

fn isCffHeader(data: []const u8) bool {
    if (data.len < 4) return false;
    return data[0] == 1 and data[1] == 0 and data[2] >= 4 and data[2] <= data.len and data[3] >= 1 and data[3] <= 4;
}

fn cffSlice(data: []const u8) ?[]const u8 {
    if (isCffHeader(data)) return data;
    // OpenType CFF wrapper ('OTTO' sfnt header containing a 'CFF ' table).
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "OTTO")) {
        const num_tables: usize = std.mem.readInt(u16, data[4..6], .big);
        const dir_end = 12 + num_tables * 16;
        if (dir_end <= data.len) {
            var i: usize = 0;
            while (i < num_tables) : (i += 1) {
                const rec = 12 + i * 16;
                if (std.mem.eql(u8, data[rec .. rec + 4], "CFF ")) {
                    const off: usize = std.mem.readInt(u32, data[rec + 8 ..][0..4], .big);
                    const len: usize = std.mem.readInt(u32, data[rec + 12 ..][0..4], .big);
                    if (off <= data.len and len <= data.len - off) {
                        const sub = data[off .. off + len];
                        if (isCffHeader(sub)) return sub;
                    }
                    break;
                }
            }
        }
    }
    return null;
}

pub const RosStrings = struct {
    registry: []const u8,
    ordering: []const u8,
};

/// Extract the built-in `/Encoding` table from a PostScript Type 1 font program (PFA or PFB).
/// Handles:
/// - PFB binary segment header (`0x80 0x01 <u32le len>`) and plain PFA ASCII streams
/// - `/Encoding StandardEncoding def` and `/Encoding ISOLatin1Encoding def`
/// - `/Encoding 256 array ... dup <code> /<glyphname> put ... def`
/// - `/Encoding [ /name0 /name1 ... ] def`
pub fn parseType1Encoding(data: []const u8) ?encoding.EncodingTable {
    if (data.len < 16) return null;

    // Extract ASCII header portion (strip PFB segment header if present).
    var ascii: []const u8 = data;
    if (data[0] == 0x80 and data[1] == 0x01) {
        if (data.len < 6) return null;
        const seg_len: usize = std.mem.readInt(u32, data[2..6], .little);
        const end = @min(data.len, 6 + seg_len);
        ascii = data[6..end];
    }

    var lex = PsLexer{ .src = ascii };
    while (true) {
        const tok = lex.next();
        switch (tok.kind) {
            .eof => return null,
            .word => {
                if (std.mem.eql(u8, tok.slice, "eexec")) return null;
            },
            .name => {
                if (!std.mem.eql(u8, tok.slice, "Encoding")) continue;
                return parseType1EncodingBody(&lex);
            },
            else => {},
        }
    }
}

fn parseType1EncodingBody(lex: *PsLexer) ?encoding.EncodingTable {
    const first = lex.next();
    switch (first.kind) {
        .word => {
            if (std.mem.eql(u8, first.slice, "StandardEncoding")) {
                return encoding.EncodingTable.fromBase(.standard);
            }
            if (std.mem.eql(u8, first.slice, "ISOLatin1Encoding")) {
                return isoLatin1Encoding();
            }
            // Typical form: `256 array 0 1 255 {1 index exch /.notdef put} for dup <code> /<name> put ... readonly def`
            var table: encoding.EncodingTable = .{};
            var saw_array = false;
            var saw_entry = false;
            if (std.mem.eql(u8, first.slice, "256") or std.mem.eql(u8, first.slice, "array")) {
                saw_array = true;
            }
            while (true) {
                const tok = lex.next();
                switch (tok.kind) {
                    .eof => break,
                    .word => {
                        if (std.mem.eql(u8, tok.slice, "array")) {
                            saw_array = true;
                        } else if (std.mem.eql(u8, tok.slice, "def") or std.mem.eql(u8, tok.slice, "eexec")) {
                            break;
                        } else if (std.mem.eql(u8, tok.slice, "dup")) {
                            const code_tok = lex.next();
                            if (code_tok.kind != .word) continue;
                            const code = parsePsInt(code_tok.slice) orelse continue;
                            const name_tok = lex.next();
                            if (name_tok.kind != .name) continue;
                            if (code < 256) {
                                table.entries[code] = agl.lookupGlyphName(name_tok.slice);
                                saw_entry = true;
                            }
                        }
                    },
                    else => {},
                }
            }
            if (saw_array or saw_entry) return table;
            return null;
        },
        .array_begin => {
            var table: encoding.EncodingTable = .{};
            var code: usize = 0;
            while (true) {
                const tok = lex.next();
                switch (tok.kind) {
                    .eof, .array_end => break,
                    .name => {
                        if (code < 256) {
                            table.entries[code] = agl.lookupGlyphName(tok.slice);
                            code += 1;
                        }
                    },
                    else => {},
                }
            }
            return if (code > 0) table else null;
        },
        else => return null,
    }
}

fn isoLatin1Encoding() encoding.EncodingTable {
    var table: encoding.EncodingTable = .{};
    var i: usize = 0x20;
    while (i <= 0x7E) : (i += 1) {
        table.entries[i] = encoding.UnicodeMapping.fromCodepoint(@intCast(i));
    }
    var j: usize = 0xA0;
    while (j <= 0xFF) : (j += 1) {
        table.entries[j] = encoding.UnicodeMapping.fromCodepoint(@intCast(j));
    }
    table.entries[0x27] = encoding.UnicodeMapping.fromCodepoint(0x2019);
    table.entries[0x60] = encoding.UnicodeMapping.fromCodepoint(0x2018);
    return table;
}

fn parsePsInt(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    if (std.mem.indexOfScalar(u8, s, '#')) |hash_idx| {
        const base = std.fmt.parseInt(u8, s[0..hash_idx], 10) catch return null;
        if (base < 2 or base > 36) return null;
        return std.fmt.parseInt(u32, s[hash_idx + 1 ..], base) catch null;
    }
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const PsTokenKind = enum {
    eof,
    name,
    word,
    array_begin,
    array_end,
};

const PsToken = struct {
    kind: PsTokenKind,
    slice: []const u8 = &.{},
};

const PsLexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn isWs(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0C or c == 0x00;
    }

    fn isDelim(c: u8) bool {
        return switch (c) {
            '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
            else => false,
        };
    }

    fn skipWsCommentsAndStrings(self: *PsLexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (isWs(c)) {
                self.pos += 1;
            } else if (c == '%') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n' and self.src[self.pos] != '\r') {
                    self.pos += 1;
                }
            } else if (c == '(') {
                self.pos += 1;
                var depth: usize = 1;
                while (self.pos < self.src.len and depth > 0) {
                    const ch = self.src[self.pos];
                    if (ch == '\\' and self.pos + 1 < self.src.len) {
                        self.pos += 2;
                        continue;
                    }
                    if (ch == '(') depth += 1 else if (ch == ')') depth -= 1;
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn next(self: *PsLexer) PsToken {
        while (true) {
            self.skipWsCommentsAndStrings();
            if (self.pos >= self.src.len) return .{ .kind = .eof };

            const c = self.src[self.pos];
            switch (c) {
                '/' => {
                    self.pos += 1;
                    const start = self.pos;
                    while (self.pos < self.src.len and !isWs(self.src[self.pos]) and !isDelim(self.src[self.pos])) {
                        self.pos += 1;
                    }
                    return .{ .kind = .name, .slice = self.src[start..self.pos] };
                },
                '[' => {
                    self.pos += 1;
                    return .{ .kind = .array_begin };
                },
                ']' => {
                    self.pos += 1;
                    return .{ .kind = .array_end };
                },
                '{', '}', '<', '>', ')' => {
                    self.pos += 1;
                },
                else => {
                    const start = self.pos;
                    while (self.pos < self.src.len and !isWs(self.src[self.pos]) and !isDelim(self.src[self.pos])) {
                        self.pos += 1;
                    }
                    return .{ .kind = .word, .slice = self.src[start..self.pos] };
                },
            }
        }
    }
};

// ============================================================================
// CFF 1.0 (`FontFile3` `/Type1C`) Simple Font Encoding Parser (Adobe TN #5176)
// ============================================================================

const CffIndex = struct {
    data: []const u8,
    count: u16,
    off_size: u8,
    offsets_start: usize,
    data_base: usize,
    end_pos: usize,

    fn parse(data: []const u8, start: usize) ?CffIndex {
        if (start + 2 > data.len) return null;
        const count = std.mem.readInt(u16, data[start..][0..2], .big);
        if (count == 0) {
            return .{
                .data = data,
                .count = 0,
                .off_size = 0,
                .offsets_start = start + 2,
                .data_base = start + 2,
                .end_pos = start + 2,
            };
        }
        if (start + 3 > data.len) return null;
        const off_size = data[start + 2];
        if (off_size < 1 or off_size > 4) return null;
        const offsets_start = std.math.add(usize, start, 3) catch return null;
        const offsets_bytes = std.math.mul(usize, @as(usize, count) + 1, off_size) catch return null;
        const offsets_end = std.math.add(usize, offsets_start, offsets_bytes) catch return null;
        if (offsets_end > data.len) return null;

        const first_off = readBeVar(data, offsets_start, off_size);
        const last_off = readBeVar(data, offsets_start + @as(usize, count) * off_size, off_size);
        if (first_off < 1 or last_off < first_off) return null;
        const data_base = offsets_end - 1;
        const end_pos = std.math.add(usize, data_base, last_off) catch return null;
        if (end_pos > data.len) return null;

        return .{
            .data = data,
            .count = count,
            .off_size = off_size,
            .offsets_start = offsets_start,
            .data_base = data_base,
            .end_pos = end_pos,
        };
    }

    fn get(self: CffIndex, idx: usize) ?[]const u8 {
        if (idx >= self.count) return null;
        const o0 = readBeVar(self.data, self.offsets_start + idx * self.off_size, self.off_size);
        const o1 = readBeVar(self.data, self.offsets_start + (idx + 1) * self.off_size, self.off_size);
        if (o0 < 1 or o1 < o0) return null;
        const s = std.math.add(usize, self.data_base, o0) catch return null;
        const e = std.math.add(usize, self.data_base, o1) catch return null;
        if (e > self.data.len or s > e) return null;
        return self.data[s..e];
    }
};

fn readBeVar(data: []const u8, off: usize, size: u8) usize {
    var v: usize = 0;
    var i: usize = 0;
    while (i < size) : (i += 1) {
        v = (v << 8) | data[off + i];
    }
    return v;
}

const TopDictInfo = struct {
    is_cid: bool = false,
    ros_registry_sid: ?u16 = null,
    ros_ordering_sid: ?u16 = null,
    charset_offset: usize = 0,
    encoding_offset: usize = 0,
    charstrings_offset: ?usize = null,
};

fn parseTopDict(dict: []const u8) TopDictInfo {
    var info: TopDictInfo = .{};
    var stack: [48]i32 = undefined;
    var sp: usize = 0;

    var pos: usize = 0;
    while (pos < dict.len) {
        const b0 = dict[pos];
        if (b0 <= 21) {
            // Operator
            pos += 1;
            if (b0 == 12) {
                if (pos >= dict.len) break;
                const b1 = dict[pos];
                pos += 1;
                if (b1 == 30) {
                    // ROS operator => CID-keyed CFF font (operands: registry SID, ordering SID, supplement)
                    info.is_cid = true;
                    if (sp >= 3) {
                        const reg = stack[sp - 3];
                        const ord = stack[sp - 2];
                        if (reg >= 0 and reg <= std.math.maxInt(u16)) info.ros_registry_sid = @intCast(reg);
                        if (ord >= 0 and ord <= std.math.maxInt(u16)) info.ros_ordering_sid = @intCast(ord);
                    }
                }
            } else {
                if (sp >= 1) {
                    const val = stack[sp - 1];
                    if (val >= 0) {
                        switch (b0) {
                            15 => info.charset_offset = @intCast(val),
                            16 => info.encoding_offset = @intCast(val),
                            17 => info.charstrings_offset = @intCast(val),
                            else => {},
                        }
                    }
                }
            }
            sp = 0;
        } else if (b0 == 28) {
            if (pos + 3 > dict.len) break;
            const v: i16 = std.mem.readInt(i16, dict[pos + 1 ..][0..2], .big);
            pos += 3;
            if (sp < stack.len) {
                stack[sp] = v;
                sp += 1;
            }
        } else if (b0 == 29) {
            if (pos + 5 > dict.len) break;
            const v: i32 = std.mem.readInt(i32, dict[pos + 1 ..][0..4], .big);
            pos += 5;
            if (sp < stack.len) {
                stack[sp] = v;
                sp += 1;
            }
        } else if (b0 == 30) {
            // Real number nibble stream terminated by 0xF nibble
            pos += 1;
            while (pos < dict.len) {
                const nb = dict[pos];
                pos += 1;
                if ((nb >> 4) == 0x0F or (nb & 0x0F) == 0x0F) break;
            }
            if (sp < stack.len) {
                stack[sp] = 0;
                sp += 1;
            }
        } else if (b0 >= 32 and b0 <= 246) {
            pos += 1;
            if (sp < stack.len) {
                stack[sp] = @as(i32, b0) - 139;
                sp += 1;
            }
        } else if (b0 >= 247 and b0 <= 250) {
            if (pos + 2 > dict.len) break;
            const b1 = dict[pos + 1];
            pos += 2;
            if (sp < stack.len) {
                stack[sp] = (@as(i32, b0) - 247) * 256 + @as(i32, b1) + 108;
                sp += 1;
            }
        } else if (b0 >= 251 and b0 <= 254) {
            if (pos + 2 > dict.len) break;
            const b1 = dict[pos + 1];
            pos += 2;
            if (sp < stack.len) {
                stack[sp] = -(@as(i32, b0) - 251) * 256 - @as(i32, b1) - 108;
                sp += 1;
            }
        } else {
            // Reserved byte (22..27, 31, 255)
            break;
        }
    }
    return info;
}

/// Extract the `(Registry, Ordering)` strings from a CID-keyed CFF 1.0 (`CIDFontType0C` or OpenType `CFF `) ROS operator.
pub fn parseCffRos(data: []const u8) ?RosStrings {
    const cff = cffSlice(data) orelse return null;
    const hdr_size: usize = cff[2];

    const name_idx = CffIndex.parse(cff, hdr_size) orelse return null;
    const top_dict_idx = CffIndex.parse(cff, name_idx.end_pos) orelse return null;
    const string_idx = CffIndex.parse(cff, top_dict_idx.end_pos) orelse return null;

    const top_dict_bytes = top_dict_idx.get(0) orelse return null;
    const info = parseTopDict(top_dict_bytes);
    if (!info.is_cid) return null;
    const reg_sid = info.ros_registry_sid orelse return null;
    const ord_sid = info.ros_ordering_sid orelse return null;
    const reg = resolveSidName(string_idx, reg_sid) orelse return null;
    const ord = resolveSidName(string_idx, ord_sid) orelse return null;
    return .{ .registry = reg, .ordering = ord };
}

/// Extract the built-in 256-entry encoding from a non-CID CFF 1.0 (`FontFile3` `/Type1C` or OpenType `CFF `) program.
/// Returns `null` for CID-keyed CFF fonts or malformed CFF data.
pub fn parseCffEncoding(raw_data: []const u8) ?encoding.EncodingTable {
    const data = cffSlice(raw_data) orelse return null;
    const hdr_size: usize = data[2];

    const name_idx = CffIndex.parse(data, hdr_size) orelse return null;
    const top_dict_idx = CffIndex.parse(data, name_idx.end_pos) orelse return null;
    const string_idx = CffIndex.parse(data, top_dict_idx.end_pos) orelse return null;

    const top_dict_bytes = top_dict_idx.get(0) orelse return null;
    const info = parseTopDict(top_dict_bytes);
    if (info.is_cid) return null;

    // Predefined CFF encodings: 0 = StandardEncoding, 1 = ExpertEncoding.
    if (info.encoding_offset == 0) {
        return encoding.EncodingTable.fromBase(.standard);
    }
    if (info.encoding_offset == 1) {
        return buildExpertEncodingTable();
    }
    if (info.encoding_offset >= data.len) return null;

    const cs_off = info.charstrings_offset orelse return null;
    const cs_idx = CffIndex.parse(data, cs_off) orelse return null;
    const num_glyphs: usize = cs_idx.count;
    if (num_glyphs == 0) return null;

    var pos = info.encoding_offset;
    const enc_fmt = data[pos];
    pos += 1;
    const base_fmt = enc_fmt & 0x7F;
    const has_supplement = (enc_fmt & 0x80) != 0;

    var table: encoding.EncodingTable = .{};
    switch (base_fmt) {
        0 => {
            if (pos >= data.len) return null;
            const n_codes: usize = data[pos];
            pos += 1;
            if (pos + n_codes > data.len) return null;
            var i: usize = 0;
            while (i < n_codes) : (i += 1) {
                const code = data[pos + i];
                const gid = i + 1;
                if (charsetLookupSid(data, info.charset_offset, num_glyphs, gid)) |sid| {
                    if (resolveSidName(string_idx, sid)) |gname| {
                        table.entries[code] = agl.lookupGlyphName(gname);
                    }
                }
            }
            pos += n_codes;
        },
        1 => {
            if (pos >= data.len) return null;
            const n_ranges: usize = data[pos];
            pos += 1;
            if (pos + n_ranges * 2 > data.len) return null;
            var gid: usize = 1;
            var r: usize = 0;
            while (r < n_ranges) : (r += 1) {
                const first_code: usize = data[pos];
                const n_left: usize = data[pos + 1];
                pos += 2;
                var j: usize = 0;
                while (j <= n_left) : (j += 1) {
                    const code = first_code + j;
                    if (code < 256) {
                        if (charsetLookupSid(data, info.charset_offset, num_glyphs, gid)) |sid| {
                            if (resolveSidName(string_idx, sid)) |gname| {
                                table.entries[code] = agl.lookupGlyphName(gname);
                            }
                        }
                    }
                    gid += 1;
                }
            }
        },
        else => return null,
    }

    if (has_supplement and pos < data.len) {
        const n_sups: usize = data[pos];
        pos += 1;
        var s: usize = 0;
        while (s < n_sups and pos + 3 <= data.len) : (s += 1) {
            const code = data[pos];
            const sid = std.mem.readInt(u16, data[pos + 1 ..][0..2], .big);
            pos += 3;
            if (resolveSidName(string_idx, sid)) |gname| {
                table.entries[code] = agl.lookupGlyphName(gname);
            }
        }
    }

    return table;
}

fn charsetLookupSid(data: []const u8, charset_offset: usize, num_glyphs: usize, target_gid: usize) ?u16 {
    if (target_gid == 0 or target_gid >= num_glyphs) return null;
    if (charset_offset == 0) {
        // ISOAdobe predefined charset: GID 1..228 -> SID 1..228
        return if (target_gid <= 228) @intCast(target_gid) else null;
    }
    if (charset_offset == 1) {
        return if (target_gid - 1 < cff_expert_charset.len) cff_expert_charset[target_gid - 1] else null;
    }
    if (charset_offset == 2) {
        return if (target_gid - 1 < cff_expert_subset_charset.len) cff_expert_subset_charset[target_gid - 1] else null;
    }
    if (charset_offset >= data.len) return null;

    const fmt = data[charset_offset];
    var pos = charset_offset + 1;
    switch (fmt) {
        0 => {
            const entry_off = pos + (target_gid - 1) * 2;
            if (entry_off + 2 > data.len) return null;
            return std.mem.readInt(u16, data[entry_off..][0..2], .big);
        },
        1 => {
            var gid: usize = 1;
            while (gid < num_glyphs and pos + 3 <= data.len) {
                const first_sid: u16 = std.mem.readInt(u16, data[pos..][0..2], .big);
                const n_left: usize = data[pos + 2];
                pos += 3;
                if (target_gid >= gid and target_gid <= gid + n_left) {
                    const delta = target_gid - gid;
                    const sid = @as(usize, first_sid) + delta;
                    return if (sid <= 0xFFFF) @intCast(sid) else null;
                }
                gid += n_left + 1;
            }
            return null;
        },
        2 => {
            var gid: usize = 1;
            while (gid < num_glyphs and pos + 4 <= data.len) {
                const first_sid: u16 = std.mem.readInt(u16, data[pos..][0..2], .big);
                const n_left: usize = std.mem.readInt(u16, data[pos + 2 ..][0..2], .big);
                pos += 4;
                if (target_gid >= gid and target_gid <= gid + n_left) {
                    const delta = target_gid - gid;
                    const sid = @as(usize, first_sid) + delta;
                    return if (sid <= 0xFFFF) @intCast(sid) else null;
                }
                gid += n_left + 1;
            }
            return null;
        },
        else => return null,
    }
}

fn resolveSidName(string_idx: CffIndex, sid: u16) ?[]const u8 {
    if (sid < cff_std_string_count) {
        return CffStdStrings.get(sid);
    }
    return string_idx.get(sid - cff_std_string_count);
}

fn buildExpertEncodingTable() encoding.EncodingTable {
    var table: encoding.EncodingTable = .{};
    for (cff_expert_encoding_entries) |entry| {
        if (entry.sid < cff_std_string_count) {
            table.entries[entry.code] = agl.lookupGlyphName(CffStdStrings.get(entry.sid));
        }
    }
    return table;
}

const cff_std_string_count: usize = 391;

// Adobe Technical Note #5176 Appendix A: CFF Standard Strings (SIDs 0..390).
const cff_std_strings_blob =
    ".notdef\x00space\x00exclam\x00quotedbl\x00numbersign\x00dollar\x00percent\x00ampersand\x00" ++
    "quoteright\x00parenleft\x00parenright\x00asterisk\x00plus\x00comma\x00hyphen\x00period\x00" ++
    "slash\x00zero\x00one\x00two\x00three\x00four\x00five\x00six\x00seven\x00eight\x00nine\x00" ++
    "colon\x00semicolon\x00less\x00equal\x00greater\x00question\x00at\x00A\x00B\x00C\x00D\x00" ++
    "E\x00F\x00G\x00H\x00I\x00J\x00K\x00L\x00M\x00N\x00O\x00P\x00Q\x00R\x00S\x00T\x00U\x00V\x00" ++
    "W\x00X\x00Y\x00Z\x00bracketleft\x00backslash\x00bracketright\x00asciicircum\x00" ++
    "underscore\x00quoteleft\x00a\x00b\x00c\x00d\x00e\x00f\x00g\x00h\x00i\x00j\x00k\x00l\x00" ++
    "m\x00n\x00o\x00p\x00q\x00r\x00s\x00t\x00u\x00v\x00w\x00x\x00y\x00z\x00braceleft\x00bar\x00" ++
    "braceright\x00asciitilde\x00exclamdown\x00cent\x00sterling\x00fraction\x00yen\x00" ++
    "florin\x00section\x00currency\x00quotesingle\x00quotedblleft\x00guillemotleft\x00" ++
    "guilsinglleft\x00guilsinglright\x00fi\x00fl\x00endash\x00dagger\x00daggerdbl\x00" ++
    "periodcentered\x00paragraph\x00bullet\x00quotesinglbase\x00quotedblbase\x00" ++
    "quotedblright\x00guillemotright\x00ellipsis\x00perthousand\x00questiondown\x00grave\x00" ++
    "acute\x00circumflex\x00tilde\x00macron\x00breve\x00dotaccent\x00dieresis\x00ring\x00" ++
    "cedilla\x00hungarumlaut\x00ogonek\x00caron\x00emdash\x00AE\x00ordfeminine\x00Lslash\x00" ++
    "Oslash\x00OE\x00ordmasculine\x00ae\x00dotlessi\x00lslash\x00oslash\x00oe\x00germandbls\x00" ++
    "onesuperior\x00logicalnot\x00mu\x00trademark\x00Eth\x00onehalf\x00plusminus\x00Thorn\x00" ++
    "onequarter\x00divide\x00brokenbar\x00degree\x00thorn\x00threequarters\x00twosuperior\x00" ++
    "registered\x00minus\x00eth\x00multiply\x00threesuperior\x00copyright\x00Aacute\x00" ++
    "Acircumflex\x00Adieresis\x00Agrave\x00Aring\x00Atilde\x00Ccedilla\x00Eacute\x00" ++
    "Ecircumflex\x00Edieresis\x00Egrave\x00Iacute\x00Icircumflex\x00Idieresis\x00Igrave\x00" ++
    "Ntilde\x00Oacute\x00Ocircumflex\x00Odieresis\x00Ograve\x00Otilde\x00Scaron\x00Uacute\x00" ++
    "Ucircumflex\x00Udieresis\x00Ugrave\x00Yacute\x00Ydieresis\x00Zcaron\x00aacute\x00" ++
    "acircumflex\x00adieresis\x00agrave\x00aring\x00atilde\x00ccedilla\x00eacute\x00" ++
    "ecircumflex\x00edieresis\x00egrave\x00iacute\x00icircumflex\x00idieresis\x00igrave\x00" ++
    "ntilde\x00oacute\x00ocircumflex\x00odieresis\x00ograve\x00otilde\x00scaron\x00uacute\x00" ++
    "ucircumflex\x00udieresis\x00ugrave\x00yacute\x00ydieresis\x00zcaron\x00exclamsmall\x00" ++
    "Hungarumlautsmall\x00dollaroldstyle\x00dollarsuperior\x00ampersandsmall\x00Acutesmall\x00" ++
    "parenleftsuperior\x00parenrightsuperior\x00twodotenleader\x00onedotenleader\x00" ++
    "zerooldstyle\x00oneoldstyle\x00twooldstyle\x00threeoldstyle\x00fouroldstyle\x00" ++
    "fiveoldstyle\x00sixoldstyle\x00sevenoldstyle\x00eightoldstyle\x00nineoldstyle\x00" ++
    "commasuperior\x00threequartersemdash\x00periodsuperior\x00questionsmall\x00asuperior\x00" ++
    "bsuperior\x00centsuperior\x00dsuperior\x00esuperior\x00isuperior\x00lsuperior\x00" ++
    "msuperior\x00nsuperior\x00osuperior\x00rsuperior\x00ssuperior\x00tsuperior\x00ff\x00" ++
    "ffi\x00ffl\x00parenleftinferior\x00parenrightinferior\x00Circumflexsmall\x00" ++
    "hyphensuperior\x00Gravesmall\x00Asmall\x00Bsmall\x00Csmall\x00Dsmall\x00Esmall\x00" ++
    "Fsmall\x00Gsmall\x00Hsmall\x00Ismall\x00Jsmall\x00Ksmall\x00Lsmall\x00Msmall\x00Nsmall\x00" ++
    "Osmall\x00Psmall\x00Qsmall\x00Rsmall\x00Ssmall\x00Tsmall\x00Usmall\x00Vsmall\x00Wsmall\x00" ++
    "Xsmall\x00Ysmall\x00Zsmall\x00colonmonetary\x00onefitted\x00rupiah\x00Tildesmall\x00" ++
    "exclamdownsmall\x00centoldstyle\x00Lslashsmall\x00Scaronsmall\x00Zcaronsmall\x00" ++
    "Dieresissmall\x00Brevesmall\x00Caronsmall\x00Dotaccentsmall\x00Macronsmall\x00" ++
    "figuredash\x00hypheninferior\x00Ogoneksmall\x00Ringsmall\x00Cedillasmall\x00" ++
    "questiondownsmall\x00oneeighth\x00threeeighths\x00fiveeighths\x00seveneighths\x00" ++
    "onethird\x00twothirds\x00zerosuperior\x00foursuperior\x00fivesuperior\x00sixsuperior\x00" ++
    "sevensuperior\x00eightsuperior\x00ninesuperior\x00zeroinferior\x00oneinferior\x00" ++
    "twoinferior\x00threeinferior\x00fourinferior\x00fiveinferior\x00sixinferior\x00" ++
    "seveninferior\x00eightinferior\x00nineinferior\x00centinferior\x00dollarinferior\x00" ++
    "periodinferior\x00commainferior\x00Agravesmall\x00Aacutesmall\x00Acircumflexsmall\x00" ++
    "Atildesmall\x00Adieresissmall\x00Aringsmall\x00AEsmall\x00Ccedillasmall\x00Egravesmall\x00" ++
    "Eacutesmall\x00Ecircumflexsmall\x00Edieresissmall\x00Igravesmall\x00Iacutesmall\x00" ++
    "Icircumflexsmall\x00Idieresissmall\x00Ethsmall\x00Ntildesmall\x00Ogravesmall\x00" ++
    "Oacutesmall\x00Ocircumflexsmall\x00Otildesmall\x00Odieresissmall\x00OEsmall\x00" ++
    "Oslashsmall\x00Ugravesmall\x00Uacutesmall\x00Ucircumflexsmall\x00Udieresissmall\x00" ++
    "Yacutesmall\x00Thornsmall\x00Ydieresissmall\x00001.000\x00001.001\x00001.002\x00" ++
    "001.003\x00Black\x00Bold\x00Book\x00Light\x00Medium\x00Regular\x00Roman\x00Semibold\x00";

const CffStdStrings = blk: {
    @setEvalBranchQuota(50_000);
    var starts: [cff_std_string_count]u16 = undefined;
    var lens: [cff_std_string_count]u8 = undefined;
    var idx: usize = 0;
    var pos: usize = 0;
    while (idx < cff_std_string_count) : (idx += 1) {
        const s = pos;
        while (cff_std_strings_blob[pos] != 0) : (pos += 1) {}
        starts[idx] = @intCast(s);
        lens[idx] = @intCast(pos - s);
        pos += 1;
    }
    const s_final = starts;
    const l_final = lens;
    break :blk struct {
        fn get(sid: u16) []const u8 {
            const off = s_final[sid];
            return cff_std_strings_blob[off .. off + l_final[sid]];
        }
    };
};

// Adobe TN #5176 Appendix C: Predefined Expert Charset (165 entries for GID 1..165).
const cff_expert_charset = [_]u16{
    1,   229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 13,  14,  15,  99,  239,
    240, 241, 242, 243, 244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 252, 253,
    254, 255, 256, 257, 258, 259, 260, 261, 262, 263, 264, 265, 266, 109, 110, 267,
    268, 269, 270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283,
    284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299,
    300, 301, 302, 303, 304, 305, 306, 307, 308, 309, 310, 311, 312, 313, 314, 315,
    316, 317, 318, 158, 155, 163, 319, 320, 321, 322, 323, 324, 325, 326, 150, 164,
    169, 327, 328, 329, 330, 331, 332, 333, 334, 335, 336, 337, 338, 339, 340, 341,
    342, 343, 344, 345, 346, 347, 348, 349, 350, 351, 352, 353, 354, 355, 356, 357,
    358, 359, 360, 361, 362, 363, 364, 365, 366, 367, 368, 369, 370, 371, 372, 373,
    374, 375, 376, 377, 378,
};

// Adobe TN #5176 Appendix C: Predefined Expert Subset Charset (86 entries for GID 1..86).
const cff_expert_subset_charset = [_]u16{
    1,   231, 232, 235, 236, 237, 238, 13,  14,  15,  99,  239, 240, 241, 242, 243,
    244, 245, 246, 247, 248, 27,  28,  249, 250, 251, 253, 254, 255, 256, 257, 258,
    259, 260, 261, 262, 263, 264, 265, 266, 109, 110, 267, 268, 269, 270, 272, 300,
    301, 302, 305, 314, 315, 158, 155, 163, 320, 321, 322, 323, 324, 325, 326, 150,
    164, 169, 327, 328, 329, 330, 331, 332, 333, 334, 335, 336, 337, 338, 339, 340,
    341, 342, 343, 344, 345, 346,
};

const ExpertEncEntry = struct { code: u8, sid: u16 };
// Adobe TN #5176 Appendix B: Predefined Expert Encoding (full code -> SID table).
const cff_expert_encoding_entries = [_]ExpertEncEntry{
    .{ .code = 32, .sid = 1 }, // space
    .{ .code = 33, .sid = 229 }, // exclamsmall
    .{ .code = 34, .sid = 230 }, // Hungarumlautsmall
    .{ .code = 36, .sid = 231 }, // dollaroldstyle
    .{ .code = 37, .sid = 232 }, // dollarsuperior
    .{ .code = 38, .sid = 233 }, // ampersandsmall
    .{ .code = 39, .sid = 234 }, // Acutesmall
    .{ .code = 40, .sid = 235 }, // parenleftsuperior
    .{ .code = 41, .sid = 236 }, // parenrightsuperior
    .{ .code = 42, .sid = 237 }, // twodotenleader
    .{ .code = 43, .sid = 238 }, // onedotenleader
    .{ .code = 44, .sid = 13 }, // comma
    .{ .code = 45, .sid = 14 }, // hyphen
    .{ .code = 46, .sid = 15 }, // period
    .{ .code = 47, .sid = 99 }, // fraction
    .{ .code = 48, .sid = 239 }, // zerooldstyle
    .{ .code = 49, .sid = 240 }, // oneoldstyle
    .{ .code = 50, .sid = 241 }, // twooldstyle
    .{ .code = 51, .sid = 242 }, // threeoldstyle
    .{ .code = 52, .sid = 243 }, // fouroldstyle
    .{ .code = 53, .sid = 244 }, // fiveoldstyle
    .{ .code = 54, .sid = 245 }, // sixoldstyle
    .{ .code = 55, .sid = 246 }, // sevenoldstyle
    .{ .code = 56, .sid = 247 }, // eightoldstyle
    .{ .code = 57, .sid = 248 }, // nineoldstyle
    .{ .code = 58, .sid = 27 }, // colon
    .{ .code = 59, .sid = 28 }, // semicolon
    .{ .code = 60, .sid = 249 }, // commasuperior
    .{ .code = 61, .sid = 250 }, // threequartersemdash
    .{ .code = 62, .sid = 251 }, // periodsuperior
    .{ .code = 63, .sid = 252 }, // questionsmall
    .{ .code = 65, .sid = 253 }, // asuperior
    .{ .code = 66, .sid = 254 }, // bsuperior
    .{ .code = 68, .sid = 255 }, // dsuperior
    .{ .code = 69, .sid = 256 }, // esuperior
    .{ .code = 73, .sid = 257 }, // isuperior
    .{ .code = 76, .sid = 258 }, // lsuperior
    .{ .code = 77, .sid = 259 }, // msuperior
    .{ .code = 78, .sid = 260 }, // nsuperior
    .{ .code = 79, .sid = 261 }, // osuperior
    .{ .code = 82, .sid = 262 }, // rsuperior
    .{ .code = 83, .sid = 263 }, // ssuperior
    .{ .code = 84, .sid = 264 }, // tsuperior
    .{ .code = 86, .sid = 266 }, // ff
    .{ .code = 87, .sid = 109 }, // fi
    .{ .code = 88, .sid = 110 }, // fl
    .{ .code = 89, .sid = 267 }, // ffi
    .{ .code = 90, .sid = 268 }, // ffl
    .{ .code = 91, .sid = 269 }, // parenleftinferior
    .{ .code = 93, .sid = 270 }, // parenrightinferior
    .{ .code = 94, .sid = 271 }, // Circumflexsmall
    .{ .code = 95, .sid = 272 }, // hyphensuperior
    .{ .code = 96, .sid = 273 }, // Gravesmall
    .{ .code = 97, .sid = 274 }, // Asmall
    .{ .code = 98, .sid = 275 }, // Bsmall
    .{ .code = 99, .sid = 276 }, // Csmall
    .{ .code = 100, .sid = 277 }, // Dsmall
    .{ .code = 101, .sid = 278 }, // Esmall
    .{ .code = 102, .sid = 279 }, // Fsmall
    .{ .code = 103, .sid = 280 }, // Gsmall
    .{ .code = 104, .sid = 281 }, // Hsmall
    .{ .code = 105, .sid = 282 }, // Ismall
    .{ .code = 106, .sid = 283 }, // Jsmall
    .{ .code = 107, .sid = 284 }, // Ksmall
    .{ .code = 108, .sid = 285 }, // Lsmall
    .{ .code = 109, .sid = 286 }, // Msmall
    .{ .code = 110, .sid = 287 }, // Nsmall
    .{ .code = 111, .sid = 288 }, // Osmall
    .{ .code = 112, .sid = 289 }, // Psmall
    .{ .code = 113, .sid = 290 }, // Qsmall
    .{ .code = 114, .sid = 291 }, // Rsmall
    .{ .code = 115, .sid = 292 }, // Ssmall
    .{ .code = 116, .sid = 293 }, // Tsmall
    .{ .code = 117, .sid = 294 }, // Usmall
    .{ .code = 118, .sid = 295 }, // Vsmall
    .{ .code = 119, .sid = 296 }, // Wsmall
    .{ .code = 120, .sid = 297 }, // Xsmall
    .{ .code = 121, .sid = 298 }, // Ysmall
    .{ .code = 122, .sid = 299 }, // Zsmall
    .{ .code = 123, .sid = 300 }, // colonmonetary
    .{ .code = 124, .sid = 301 }, // onefitted
    .{ .code = 125, .sid = 302 }, // rupiah
    .{ .code = 126, .sid = 303 }, // Tildesmall
    .{ .code = 161, .sid = 304 }, // exclamdownsmall
    .{ .code = 162, .sid = 305 }, // centoldstyle
    .{ .code = 163, .sid = 306 }, // Lslashsmall
    .{ .code = 166, .sid = 307 }, // Scaronsmall
    .{ .code = 167, .sid = 308 }, // Zcaronsmall
    .{ .code = 168, .sid = 309 }, // Dieresissmall
    .{ .code = 169, .sid = 310 }, // Brevesmall
    .{ .code = 170, .sid = 311 }, // Caronsmall
    .{ .code = 172, .sid = 312 }, // Dotaccentsmall
    .{ .code = 175, .sid = 313 }, // Macronsmall
    .{ .code = 178, .sid = 314 }, // figuredash
    .{ .code = 179, .sid = 315 }, // hypheninferior
    .{ .code = 182, .sid = 316 }, // Ogoneksmall
    .{ .code = 183, .sid = 317 }, // Ringsmall
    .{ .code = 184, .sid = 318 }, // Cedillasmall
    .{ .code = 188, .sid = 158 }, // onequarter
    .{ .code = 189, .sid = 155 }, // onehalf
    .{ .code = 190, .sid = 163 }, // threequarters
    .{ .code = 191, .sid = 319 }, // questiondownsmall
    .{ .code = 192, .sid = 320 }, // oneeighth
    .{ .code = 193, .sid = 321 }, // threeeighths
    .{ .code = 194, .sid = 322 }, // fiveeighths
    .{ .code = 195, .sid = 323 }, // seveneighths
    .{ .code = 196, .sid = 324 }, // onethird
    .{ .code = 197, .sid = 325 }, // twothirds
    .{ .code = 200, .sid = 326 }, // zerosuperior
    .{ .code = 201, .sid = 150 }, // onesuperior
    .{ .code = 202, .sid = 164 }, // twosuperior
    .{ .code = 203, .sid = 169 }, // threesuperior
    .{ .code = 204, .sid = 327 }, // foursuperior
    .{ .code = 205, .sid = 328 }, // fivesuperior
    .{ .code = 206, .sid = 329 }, // sixsuperior
    .{ .code = 207, .sid = 330 }, // sevensuperior
    .{ .code = 208, .sid = 331 }, // eightsuperior
    .{ .code = 209, .sid = 332 }, // ninesuperior
    .{ .code = 210, .sid = 333 }, // zeroinferior
    .{ .code = 211, .sid = 334 }, // oneinferior
    .{ .code = 212, .sid = 335 }, // twoinferior
    .{ .code = 213, .sid = 336 }, // threeinferior
    .{ .code = 214, .sid = 337 }, // fourinferior
    .{ .code = 215, .sid = 338 }, // fiveinferior
    .{ .code = 216, .sid = 339 }, // sixinferior
    .{ .code = 217, .sid = 340 }, // seveninferior
    .{ .code = 218, .sid = 341 }, // eightinferior
    .{ .code = 219, .sid = 342 }, // nineinferior
    .{ .code = 220, .sid = 343 }, // centinferior
    .{ .code = 221, .sid = 344 }, // dollarinferior
    .{ .code = 222, .sid = 345 }, // periodinferior
    .{ .code = 223, .sid = 346 }, // commainferior
    .{ .code = 224, .sid = 347 }, // Agravesmall
    .{ .code = 225, .sid = 348 }, // Aacutesmall
    .{ .code = 226, .sid = 349 }, // Acircumflexsmall
    .{ .code = 227, .sid = 350 }, // Atildesmall
    .{ .code = 228, .sid = 351 }, // Adieresissmall
    .{ .code = 229, .sid = 352 }, // Aringsmall
    .{ .code = 230, .sid = 353 }, // AEsmall
    .{ .code = 231, .sid = 354 }, // Ccedillasmall
    .{ .code = 232, .sid = 355 }, // Egravesmall
    .{ .code = 233, .sid = 356 }, // Eacutesmall
    .{ .code = 234, .sid = 357 }, // Ecircumflexsmall
    .{ .code = 235, .sid = 358 }, // Edieresissmall
    .{ .code = 236, .sid = 359 }, // Igravesmall
    .{ .code = 237, .sid = 360 }, // Iacutesmall
    .{ .code = 238, .sid = 361 }, // Icircumflexsmall
    .{ .code = 239, .sid = 362 }, // Idieresissmall
    .{ .code = 240, .sid = 363 }, // Ethsmall
    .{ .code = 241, .sid = 364 }, // Ntildesmall
    .{ .code = 242, .sid = 365 }, // Ogravesmall
    .{ .code = 243, .sid = 366 }, // Oacutesmall
    .{ .code = 244, .sid = 367 }, // Ocircumflexsmall
    .{ .code = 245, .sid = 368 }, // Otildesmall
    .{ .code = 246, .sid = 369 }, // Odieresissmall
    .{ .code = 247, .sid = 370 }, // OEsmall
    .{ .code = 248, .sid = 371 }, // Oslashsmall
    .{ .code = 249, .sid = 372 }, // Ugravesmall
    .{ .code = 250, .sid = 373 }, // Uacutesmall
    .{ .code = 251, .sid = 374 }, // Ucircumflexsmall
    .{ .code = 252, .sid = 375 }, // Udieresissmall
    .{ .code = 253, .sid = 376 }, // Yacutesmall
    .{ .code = 254, .sid = 377 }, // Thornsmall
    .{ .code = 255, .sid = 378 }, // Ydieresissmall
};

test "parseType1Encoding parses PFA custom array, comments, Notice string traps, and TeX glyphs" {
    const pfa =
        \\%!PS-AdobeFont-1.0: CMR10 003.002
        \\% Comment with /Encoding StandardEncoding def
        \\11 dict begin
        \\/FontName /RFIBRI+CMR10 def
        \\/FontInfo 2 dict dup begin
        \\/Notice (Copyright \050c\051 /Encoding StandardEncoding def) readonly def
        \\end readonly def
        \\/Encoding 256 array
        \\0 1 255 {1 index exch /.notdef put} for
        \\dup 11 /ff put
        \\dup 12 /fi put
        \\dup 13 /fl put
        \\dup 14 /ffi put
        \\dup 15 /bullet put
        \\dup 65 /A put
        \\dup 8#102 /B put
        \\dup 16#43 /C put
        \\dup 1 /Delta put
        \\dup 24 /similar put
        \\dup 48 /prime put
        \\readonly def
        \\currentdict end
        \\currentfile eexec
        \\binaryjunk...
    ;
    const enc = parseType1Encoding(pfa) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u21, 0xFB00), enc.lookup(11).firstCodepoint()); // ff
    try std.testing.expectEqual(@as(?u21, 0xFB01), enc.lookup(12).firstCodepoint()); // fi
    try std.testing.expectEqual(@as(?u21, 0xFB02), enc.lookup(13).firstCodepoint()); // fl
    try std.testing.expectEqual(@as(?u21, 0xFB03), enc.lookup(14).firstCodepoint()); // ffi
    try std.testing.expectEqual(@as(?u21, 0x2022), enc.lookup(15).firstCodepoint()); // bullet
    try std.testing.expectEqualStrings("A", enc.lookup(65).utf8Slice());
    try std.testing.expectEqualStrings("B", enc.lookup(66).utf8Slice());
    try std.testing.expectEqualStrings("C", enc.lookup(67).utf8Slice());
    try std.testing.expectEqual(@as(?u21, 0x0394), enc.lookup(1).firstCodepoint()); // Delta
    try std.testing.expectEqual(@as(?u21, 0x223C), enc.lookup(24).firstCodepoint()); // similar
    try std.testing.expectEqual(@as(?u21, 0x2032), enc.lookup(48).firstCodepoint()); // prime
    try std.testing.expect(enc.lookup(0).isEmpty());
}

test "parseType1Encoding parses PFB binary segment header and StandardEncoding" {
    const body =
        \\%!PS-AdobeFont-1.0: TestStd
        \\11 dict begin
        \\/Encoding StandardEncoding def
        \\currentdict end
        \\currentfile eexec
    ;
    var pfb: [6 + body.len + 6]u8 = undefined;
    pfb[0] = 0x80;
    pfb[1] = 0x01;
    std.mem.writeInt(u32, pfb[2..6], @intCast(body.len), .little);
    @memcpy(pfb[6 .. 6 + body.len], body);
    pfb[6 + body.len] = 0x80;
    pfb[6 + body.len + 1] = 0x02;
    @memset(pfb[6 + body.len + 2 ..], 0xAA);

    const enc = parseFontProgramEncoding(&pfb) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("A", enc.lookup('A').utf8Slice());
    try std.testing.expectEqual(@as(?u21, 0xFB01), enc.lookup(0xAE).firstCodepoint()); // StandardEncoding fi
    try std.testing.expectEqual(@as(?u21, 0x2019), enc.lookup(0x27).firstCodepoint()); // quoteright
}

test "parseCffEncoding parses custom Format 0/1 encodings, custom charset, String INDEX, and rejects CID CFF" {
    // Build a minimal valid CFF 1.0 binary with:
    // - Name INDEX: 1 entry "T"
    // - Top DICT INDEX: charset=<off>, encoding=<off>, charstrings=<off>
    // - String INDEX: 1 custom string (SID 391 = "prime")
    // - Global Subr INDEX: empty (count = 0)
    // - CharStrings INDEX: 4 glyphs (GID 0=.notdef, GID 1=SID 34('A'), GID 2=SID 109('fi'), GID 3=SID 391('prime'))
    // - Custom Charset Format 0: [34, 109, 391]
    // - Custom Encoding Format 0 + Supplement (0x80): nCodes=2 [0x10 (GID 1->A), 0x11 (GID 2->fi)], nSups=1 [(0x12, SID 391->prime)]
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    // Header (4 bytes)
    try buf.appendSlice(alloc, &.{ 1, 0, 4, 1 });
    // Name INDEX: count=1, offSize=1, offs=[1, 2], data="T"
    try buf.appendSlice(alloc, &.{ 0, 1, 1, 1, 2, 'T' });
    // Top DICT INDEX: count=1, offSize=1, offs=[1, 13], data=12 bytes (3x (28 i16be + op))
    const td_off = buf.items.len + 5;
    try buf.appendSlice(alloc, &.{ 0, 1, 1, 1, 13 });
    try buf.appendNTimes(alloc, 0, 12);
    // String INDEX: count=1, offSize=1, offs=[1, 6], data="prime" (SID 391)
    try buf.appendSlice(alloc, &.{ 0, 1, 1, 1, 6 });
    try buf.appendSlice(alloc, "prime");
    // Global Subr INDEX: count=0
    try buf.appendSlice(alloc, &.{ 0, 0 });
    // CharStrings INDEX: count=4
    const cs_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 0, 4, 1, 1, 2, 3, 4, 5, 14, 14, 14, 14 });
    // Charset Format 0: GID 1=34 ('A'), GID 2=109 ('fi'), GID 3=391 ('prime')
    const ch_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 0, 0, 34, 0, 109, 1, 135 });
    // Encoding Format 0 | 0x80 (supplement): nCodes=2, codes=[0x10, 0x11], nSups=1, sup=(0x12, 391)
    const en_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 0x80, 2, 0x10, 0x11, 1, 0x12, 1, 135 });

    buf.items[td_off + 0] = 28;
    std.mem.writeInt(i16, buf.items[td_off + 1 ..][0..2], ch_o, .big);
    buf.items[td_off + 3] = 15;
    buf.items[td_off + 4] = 28;
    std.mem.writeInt(i16, buf.items[td_off + 5 ..][0..2], en_o, .big);
    buf.items[td_off + 7] = 16;
    buf.items[td_off + 8] = 28;
    std.mem.writeInt(i16, buf.items[td_off + 9 ..][0..2], cs_o, .big);
    buf.items[td_off + 11] = 17;

    const enc = parseFontProgramEncoding(buf.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("A", enc.lookup(0x10).utf8Slice());
    try std.testing.expectEqual(@as(?u21, 0xFB01), enc.lookup(0x11).firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2032), enc.lookup(0x12).firstCodepoint());
    try std.testing.expect(enc.lookup(0x20).isEmpty());

    // Also test Encoding Format 1 (range: first=0x41, nLeft=2 -> GID 1..3) with Charset Format 1 (SID 34..36 = A..C).
    buf.clearRetainingCapacity();
    try buf.appendSlice(alloc, &.{ 1, 0, 4, 1 });
    try buf.appendSlice(alloc, &.{ 0, 1, 1, 1, 2, 'R' });
    const td2_off = buf.items.len + 5;
    try buf.appendSlice(alloc, &.{ 0, 1, 1, 1, 13 });
    try buf.appendNTimes(alloc, 0, 12);
    try buf.appendSlice(alloc, &.{ 0, 0 }); // String INDEX empty
    try buf.appendSlice(alloc, &.{ 0, 0 }); // Global Subr INDEX empty
    const cs2_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 0, 4, 1, 1, 2, 3, 4, 5, 14, 14, 14, 14 });
    const ch2_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 1, 0, 34, 2 }); // Format 1: SID 34 ('A'), nLeft=2 ('A','B','C')
    const en2_o: i16 = @intCast(buf.items.len);
    try buf.appendSlice(alloc, &.{ 1, 1, 0x41, 2 }); // Format 1: 1 range, code 0x41, nLeft=2

    buf.items[td2_off + 0] = 28;
    std.mem.writeInt(i16, buf.items[td2_off + 1 ..][0..2], ch2_o, .big);
    buf.items[td2_off + 3] = 15;
    buf.items[td2_off + 4] = 28;
    std.mem.writeInt(i16, buf.items[td2_off + 5 ..][0..2], en2_o, .big);
    buf.items[td2_off + 7] = 16;
    buf.items[td2_off + 8] = 28;
    std.mem.writeInt(i16, buf.items[td2_off + 9 ..][0..2], cs2_o, .big);
    buf.items[td2_off + 11] = 17;

    const enc2 = parseCffEncoding(buf.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("A", enc2.lookup(0x41).utf8Slice());
    try std.testing.expectEqualStrings("B", enc2.lookup(0x42).utf8Slice());
    try std.testing.expectEqualStrings("C", enc2.lookup(0x43).utf8Slice());

    // CID-keyed CFF (ROS operator 12 30 in Top DICT) must return null.
    const cid_cff = [_]u8{
        1, 0, 4, 1, // header
        0, 1, 1, 1, 2, 'C', // Name INDEX
        0, 1, 1, 1, 6, 139, 139, 139, 12, 30, // Top DICT with ROS (0, 0, 0, 12 30)
        0, 0, // String INDEX
    };
    try std.testing.expectEqual(@as(?encoding.EncodingTable, null), parseCffEncoding(&cid_cff));

    // Malformed / truncated inputs return null without panicking.
    try std.testing.expectEqual(@as(?encoding.EncodingTable, null), parseFontProgramEncoding("short"));
    try std.testing.expectEqual(@as(?encoding.EncodingTable, null), parseCffEncoding(&.{ 1, 0, 4, 1, 0, 1 }));
}

test "parseCffRos extracts Registry and Ordering from CIDFontType0C and tolerates malformed input" {
    const cff = [_]u8{
        // Header
        1, 0,   4, 1,
        // Name INDEX (1 entry: "F")
        0, 1,   1, 1,
        2, 'F',
        // Top DICT INDEX (1 entry: SID 391="Adobe", SID 392="Japan1", supp=6, op 12 30)
        0, 1,
        1, 1,   8,
        0xF8, 0x1B, // 391 = (248-247)*256 + 27 + 108
        0xF8, 0x1C, // 392
        139 + 6, // 6
        12,  30, // ROS
        // String INDEX (2 entries: "Adobe", "Japan1")
        0,   2,
        1,   1,
        6,   12,
        'A', 'd',
        'o', 'b',
        'e', 'J',
        'a', 'p',
        'a', 'n',
        '1',
    };
    const ros = parseCffRos(&cff) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Adobe", ros.registry);
    try std.testing.expectEqualStrings("Japan1", ros.ordering);
    try std.testing.expect(parseCffEncoding(&cff) == null);
    try std.testing.expect(parseCffRos(&.{}) == null);
    try std.testing.expect(parseCffRos(&.{ 1, 0, 4, 9 }) == null);
    try std.testing.expect(parseCffRos("OTTO\x00\x01\x00\x00\x00\x00\x00\x00CFF \x00\x00\x00\x00\xff\xff\xff\xff\x00\x00\x00\x10") == null);
}
