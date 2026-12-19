const std = @import("std");

pub const WritingMode = enum(u8) {
    horizontal = 0,
    vertical = 1,
};

pub const CodeSpaceRange = struct {
    byte_len: u8,
    low: [4]u8,
    high: [4]u8,

    pub fn matches(self: CodeSpaceRange, bytes: []const u8) bool {
        if (self.byte_len == 0 or bytes.len < self.byte_len) return false;
        var i: usize = 0;
        while (i < self.byte_len) : (i += 1) {
            if (bytes[i] < self.low[i] or bytes[i] > self.high[i]) return false;
        }
        return true;
    }
};

pub const CodeStep = struct {
    code: u32,
    byte_len: u8,
    matched: bool,
};

pub const BfSingleEntry = struct {
    code: u32,
    /// When pool_len == 0, stores a Unicode scalar value (u21).
    /// When pool_len > 0, stores a byte offset into CMap.utf8_pool.
    payload: u32,
    pool_len: u16,
    code_len: u8,
};

pub const BfRangeEntry = struct {
    start_code: u32,
    end_code: u32,
    max_end: u32 = 0,
    seq: u32 = 0,
    base_cp: u21,
    code_len: u8,
};

pub const CidSingleEntry = struct {
    code: u32,
    cid: u32,
    code_len: u8,
};

pub const CidRangeEntry = struct {
    start_code: u32,
    end_code: u32,
    max_end: u32 = 0,
    start_cid: u32,
    seq: u32 = 0,
    code_len: u8,
};

const identity_codespaces = [_]CodeSpaceRange{
    .{
        .byte_len = 2,
        .low = .{ 0x00, 0x00, 0x00, 0x00 },
        .high = .{ 0xFF, 0xFF, 0x00, 0x00 },
    },
};

pub const CMap = struct {
    writing_mode: WritingMode = .horizontal,
    has_explicit_wmode: bool = false,
    is_identity: bool = false,
    use_cmap_name: []const u8 = &.{},
    codespaces: []const CodeSpaceRange = &.{},
    bf_single: []const BfSingleEntry = &.{},
    bf_ranges: []const BfRangeEntry = &.{},
    utf8_pool: []const u8 = &.{},
    cid_single: []const CidSingleEntry = &.{},
    cid_ranges: []const CidRangeEntry = &.{},
    owns_memory: bool = false,

    pub fn identity(mode: WritingMode) CMap {
        return .{
            .writing_mode = mode,
            .is_identity = true,
            .codespaces = &identity_codespaces,
            .owns_memory = false,
        };
    }

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!CMap {
        var codespaces: std.ArrayListUnmanaged(CodeSpaceRange) = .empty;
        errdefer codespaces.deinit(allocator);
        var bf_single: std.ArrayListUnmanaged(BfSingleEntry) = .empty;
        errdefer bf_single.deinit(allocator);
        var bf_ranges: std.ArrayListUnmanaged(BfRangeEntry) = .empty;
        errdefer bf_ranges.deinit(allocator);
        var utf8_pool: std.ArrayListUnmanaged(u8) = .empty;
        errdefer utf8_pool.deinit(allocator);
        var cid_single: std.ArrayListUnmanaged(CidSingleEntry) = .empty;
        errdefer cid_single.deinit(allocator);
        var cid_ranges: std.ArrayListUnmanaged(CidRangeEntry) = .empty;
        errdefer cid_ranges.deinit(allocator);

        var writing_mode: WritingMode = .horizontal;
        var has_explicit_wmode = false;
        var is_identity = false;
        var use_cmap_raw: []const u8 = &.{};
        var prev_name: []const u8 = &.{};

        var lex = Lexer{ .src = data };
        while (true) {
            const tok = lex.next();
            switch (tok.kind) {
                .eof => break,
                .name => {
                    if (std.mem.eql(u8, tok.slice, "WMode")) {
                        prev_name = &.{};
                        const val = lex.next();
                        if (val.kind == .word) {
                            if (parseDecimal(val.slice)) |w| {
                                writing_mode = if (w == 1) .vertical else .horizontal;
                                has_explicit_wmode = true;
                            }
                        }
                    } else if (std.mem.eql(u8, tok.slice, "CMapName")) {
                        prev_name = &.{};
                        const val = lex.next();
                        if (val.kind == .name) {
                            if (std.mem.eql(u8, val.slice, "Identity-H")) {
                                is_identity = true;
                                if (!has_explicit_wmode) writing_mode = .horizontal;
                            } else if (std.mem.eql(u8, val.slice, "Identity-V")) {
                                is_identity = true;
                                if (!has_explicit_wmode) writing_mode = .vertical;
                            }
                        }
                    } else if (std.mem.eql(u8, tok.slice, "UseCMap")) {
                        prev_name = &.{};
                        const val = lex.next();
                        if (val.kind == .name) {
                            use_cmap_raw = val.slice;
                            applyBaseCMapName(val.slice, has_explicit_wmode, &writing_mode, &is_identity);
                        }
                    } else {
                        prev_name = tok.slice;
                    }
                },
                .word => {
                    if (std.mem.eql(u8, tok.slice, "usecmap")) {
                        if (prev_name.len > 0) {
                            use_cmap_raw = prev_name;
                            applyBaseCMapName(prev_name, has_explicit_wmode, &writing_mode, &is_identity);
                        }
                    } else if (std.mem.eql(u8, tok.slice, "begincodespacerange")) {
                        try parseCodeSpaceRanges(&lex, allocator, &codespaces);
                    } else if (std.mem.eql(u8, tok.slice, "beginbfchar")) {
                        try parseBfChar(&lex, allocator, &bf_single, &utf8_pool);
                    } else if (std.mem.eql(u8, tok.slice, "beginbfrange")) {
                        try parseBfRange(&lex, allocator, &bf_single, &bf_ranges, &utf8_pool);
                    } else if (std.mem.eql(u8, tok.slice, "begincidchar")) {
                        try parseCidChar(&lex, allocator, &cid_single);
                    } else if (std.mem.eql(u8, tok.slice, "begincidrange")) {
                        try parseCidRange(&lex, allocator, &cid_ranges);
                    } else if (std.mem.eql(u8, tok.slice, "beginnotdefchar")) {
                        skipUntilWord(&lex, "endnotdefchar");
                    } else if (std.mem.eql(u8, tok.slice, "beginnotdefrange")) {
                        skipUntilWord(&lex, "endnotdefrange");
                    }
                    prev_name = &.{};
                },
                else => {
                    prev_name = &.{};
                },
            }
        }

        // Sort codespaces by byte_len ascending (stable order preserved within each length).
        std.sort.insertion(CodeSpaceRange, codespaces.items, {}, struct {
            fn lt(_: void, a: CodeSpaceRange, b: CodeSpaceRange) bool {
                return a.byte_len < b.byte_len;
            }
        }.lt);

        try finalizeCMapTables(allocator, &bf_single, &bf_ranges, &cid_single, &cid_ranges);

        const owned_use_name: []const u8 = if (use_cmap_raw.len > 0)
            try allocator.dupe(u8, use_cmap_raw)
        else
            &.{};
        errdefer if (owned_use_name.len > 0) allocator.free(owned_use_name);

        const cs_slice: []const CodeSpaceRange = if (codespaces.items.len == 0 and is_identity) blk: {
            codespaces.deinit(allocator);
            break :blk &identity_codespaces;
        } else try codespaces.toOwnedSlice(allocator);
        errdefer if (cs_slice.len > 0 and cs_slice.ptr != (&identity_codespaces).ptr) allocator.free(cs_slice);

        const bf_single_slice = try bf_single.toOwnedSlice(allocator);
        errdefer if (bf_single_slice.len > 0) allocator.free(bf_single_slice);

        const bf_ranges_slice = try bf_ranges.toOwnedSlice(allocator);
        errdefer if (bf_ranges_slice.len > 0) allocator.free(bf_ranges_slice);

        const utf8_pool_slice = try utf8_pool.toOwnedSlice(allocator);
        errdefer if (utf8_pool_slice.len > 0) allocator.free(utf8_pool_slice);

        const cid_single_slice = try cid_single.toOwnedSlice(allocator);
        errdefer if (cid_single_slice.len > 0) allocator.free(cid_single_slice);

        const cid_ranges_slice = try cid_ranges.toOwnedSlice(allocator);
        errdefer if (cid_ranges_slice.len > 0) allocator.free(cid_ranges_slice);

        return .{
            .writing_mode = writing_mode,
            .has_explicit_wmode = has_explicit_wmode,
            .is_identity = is_identity,
            .use_cmap_name = owned_use_name,
            .codespaces = cs_slice,
            .bf_single = bf_single_slice,
            .bf_ranges = bf_ranges_slice,
            .utf8_pool = utf8_pool_slice,
            .cid_single = cid_single_slice,
            .cid_ranges = cid_ranges_slice,
            .owns_memory = true,
        };
    }

    /// Inherits codespaces, WMode, identity flag, and base mappings from `base` (`/UseCMap` / `usecmap`),
    /// giving entries defined directly in `self` override precedence over `base`.
    pub fn inheritBase(self: *CMap, allocator: std.mem.Allocator, base: *const CMap) std.mem.Allocator.Error!void {
        if (!self.owns_memory) return;
        if (!self.has_explicit_wmode) {
            self.writing_mode = base.writing_mode;
        }
        if (base.is_identity) {
            self.is_identity = true;
        }
        if (base.codespaces.len > 0) {
            if (self.codespaces.len == 0 or self.codespaces.ptr == (&identity_codespaces).ptr) {
                if (base.codespaces.ptr == (&identity_codespaces).ptr) {
                    self.codespaces = &identity_codespaces;
                } else {
                    self.codespaces = try allocator.dupe(CodeSpaceRange, base.codespaces);
                }
            } else if (base.codespaces.ptr != (&identity_codespaces).ptr) {
                const merged = try allocator.alloc(CodeSpaceRange, base.codespaces.len + self.codespaces.len);
                @memcpy(merged[0..base.codespaces.len], base.codespaces);
                @memcpy(merged[base.codespaces.len..], self.codespaces);
                std.sort.insertion(CodeSpaceRange, merged, {}, struct {
                    fn lt(_: void, a: CodeSpaceRange, b: CodeSpaceRange) bool {
                        return a.byte_len < b.byte_len;
                    }
                }.lt);
                allocator.free(self.codespaces);
                self.codespaces = merged;
            }
        } else if (self.codespaces.len == 0 and self.is_identity) {
            self.codespaces = &identity_codespaces;
        }

        if (base.bf_single.len == 0 and base.bf_ranges.len == 0 and base.cid_single.len == 0 and base.cid_ranges.len == 0) {
            return;
        }

        var pool: std.ArrayListUnmanaged(u8) = .empty;
        errdefer pool.deinit(allocator);
        try pool.appendSlice(allocator, self.utf8_pool);
        const base_pool_off: u32 = @intCast(pool.items.len);
        if (base.utf8_pool.len > 0) {
            try pool.appendSlice(allocator, base.utf8_pool);
        }

        var bfs: std.ArrayListUnmanaged(BfSingleEntry) = .empty;
        errdefer bfs.deinit(allocator);
        try bfs.ensureTotalCapacity(allocator, base.bf_single.len + self.bf_single.len);
        for (base.bf_single) |e| {
            var copy = e;
            if (copy.pool_len > 0) copy.payload += base_pool_off;
            bfs.appendAssumeCapacity(copy);
        }
        bfs.appendSliceAssumeCapacity(self.bf_single);

        var bfr: std.ArrayListUnmanaged(BfRangeEntry) = .empty;
        errdefer bfr.deinit(allocator);
        try bfr.ensureTotalCapacity(allocator, base.bf_ranges.len + self.bf_ranges.len);
        bfr.appendSliceAssumeCapacity(base.bf_ranges);
        bfr.appendSliceAssumeCapacity(self.bf_ranges);

        var cids: std.ArrayListUnmanaged(CidSingleEntry) = .empty;
        errdefer cids.deinit(allocator);
        try cids.ensureTotalCapacity(allocator, base.cid_single.len + self.cid_single.len);
        cids.appendSliceAssumeCapacity(base.cid_single);
        cids.appendSliceAssumeCapacity(self.cid_single);

        var cidr: std.ArrayListUnmanaged(CidRangeEntry) = .empty;
        errdefer cidr.deinit(allocator);
        try cidr.ensureTotalCapacity(allocator, base.cid_ranges.len + self.cid_ranges.len);
        cidr.appendSliceAssumeCapacity(base.cid_ranges);
        cidr.appendSliceAssumeCapacity(self.cid_ranges);

        try finalizeCMapTables(allocator, &bfs, &bfr, &cids, &cidr);

        const new_pool = try pool.toOwnedSlice(allocator);
        errdefer allocator.free(new_pool);
        const new_bfs = try bfs.toOwnedSlice(allocator);
        errdefer allocator.free(new_bfs);
        const new_bfr = try bfr.toOwnedSlice(allocator);
        errdefer allocator.free(new_bfr);
        const new_cids = try cids.toOwnedSlice(allocator);
        errdefer allocator.free(new_cids);
        const new_cidr = try cidr.toOwnedSlice(allocator);

        allocator.free(self.utf8_pool);
        allocator.free(self.bf_single);
        allocator.free(self.bf_ranges);
        allocator.free(self.cid_single);
        allocator.free(self.cid_ranges);

        self.utf8_pool = new_pool;
        self.bf_single = new_bfs;
        self.bf_ranges = new_bfr;
        self.cid_single = new_cids;
        self.cid_ranges = new_cidr;
    }

    pub fn deinit(self: *CMap, allocator: std.mem.Allocator) void {
        if (!self.owns_memory) return;
        if (self.use_cmap_name.len > 0) allocator.free(self.use_cmap_name);
        if (self.codespaces.len > 0 and self.codespaces.ptr != (&identity_codespaces).ptr) {
            allocator.free(self.codespaces);
        }
        allocator.free(self.bf_single);
        allocator.free(self.bf_ranges);
        allocator.free(self.utf8_pool);
        allocator.free(self.cid_single);
        allocator.free(self.cid_ranges);
        self.* = .{};
    }

    /// Returns true when this CMap has no Unicode or CID mappings and is not an Identity CMap.
    pub fn isEmpty(self: *const CMap) bool {
        return !self.is_identity and
            self.bf_single.len == 0 and
            self.bf_ranges.len == 0 and
            self.cid_single.len == 0 and
            self.cid_ranges.len == 0;
    }

    /// Returns true when this CMap has at least one `bfchar` or `bfrange` Unicode mapping.
    pub fn hasUnicodeMappings(self: *const CMap) bool {
        return self.bf_single.len > 0 or self.bf_ranges.len > 0;
    }

    /// Consume the next variable-length character code (1..4 bytes) from `bytes`
    /// using byte-wise `codespacerange` matching per Adobe TN #5014 / ISO 32000-1.
    pub fn nextCode(self: *const CMap, bytes: []const u8) CodeStep {
        if (bytes.len == 0) return .{ .code = 0, .byte_len = 0, .matched = false };

        for (self.codespaces) |cs| {
            if (cs.matches(bytes)) {
                return .{
                    .code = readBigEndianCode(bytes[0..cs.byte_len]),
                    .byte_len = cs.byte_len,
                    .matched = true,
                };
            }
        }

        // Unmatched fallback: consume shortest codespace byte length that fits, or 1 byte.
        var fallback_len: u8 = 1;
        if (self.codespaces.len > 0) {
            const shortest = self.codespaces[0].byte_len;
            if (shortest >= 1 and shortest <= bytes.len) {
                fallback_len = shortest;
            }
        } else if (self.is_identity and bytes.len >= 2) {
            fallback_len = 2;
        }
        return .{
            .code = readBigEndianCode(bytes[0..fallback_len]),
            .byte_len = fallback_len,
            .matched = false,
        };
    }

    /// Look up Unicode UTF-8 output for `(code_len, code)`.
    /// Single scalar mappings are encoded into `scratch`; multi-codepoint mappings
    /// return a zero-copy slice into `self.utf8_pool`.
    pub fn lookupUnicode(self: *const CMap, code_len: u8, code: u32, scratch: *[4]u8) ?[]const u8 {
        // 1. Check bf_single (bfchar / array bfrange) first via O(log N) binary search.
        if (binarySearchBfSingle(self.bf_single, code_len, code)) |entry| {
            if (entry.pool_len == 0) {
                if (entry.payload == 0xFFFE or entry.payload == 0xFFFF) return null;
                const cp: u21 = @intCast(entry.payload);
                const n = std.unicode.utf8Encode(cp, scratch) catch return null;
                return scratch[0..n];
            }
            const start: usize = entry.payload;
            const end: usize = start + entry.pool_len;
            if (end <= self.utf8_pool.len) {
                const slice = self.utf8_pool[start..end];
                if (std.mem.eql(u8, slice, "\xEF\xBF\xBE") or std.mem.eql(u8, slice, "\xEF\xBF\xBF")) return null;
                return slice;
            }
            return null;
        }

        // 2. Check bf_ranges via O(log N) binary search with prefix-max interval pruning.
        if (binarySearchBfRange(self.bf_ranges, code_len, code)) |entry| {
            const delta: u32 = code - entry.start_code;
            const cp_u32 = @as(u32, entry.base_cp) + delta;
            if (cp_u32 > 0x10FFFF or (cp_u32 >= 0xD800 and cp_u32 <= 0xDFFF) or cp_u32 == 0xFFFE or cp_u32 == 0xFFFF) return null;
            const cp: u21 = @intCast(cp_u32);
            const n = std.unicode.utf8Encode(cp, scratch) catch return null;
            return scratch[0..n];
        }

        return null;
    }

    /// Look up CID for `(code_len, code)`. Returns `code` directly for Identity CMaps.
    pub fn lookupCid(self: *const CMap, code_len: u8, code: u32) ?u32 {
        if (self.is_identity) return code;

        if (binarySearchCidSingle(self.cid_single, code_len, code)) |cid| {
            return cid;
        }
        if (binarySearchCidRange(self.cid_ranges, code_len, code)) |entry| {
            return entry.start_cid + (code - entry.start_code);
        }
        return null;
    }
};

fn readBigEndianCode(bytes: []const u8) u32 {
    var v: u32 = 0;
    for (bytes) |b| {
        v = (v << 8) | b;
    }
    return v;
}

fn binarySearchBfSingle(entries: []const BfSingleEntry, code_len: u8, code: u32) ?BfSingleEntry {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = entries[mid];
        if (e.code_len == code_len and e.code == code) return e;
        if (e.code_len < code_len or (e.code_len == code_len and e.code < code)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return null;
}

fn applyBaseCMapName(name: []const u8, has_explicit_wmode: bool, writing_mode: *WritingMode, is_identity: *bool) void {
    if (std.mem.eql(u8, name, "Identity-H")) {
        is_identity.* = true;
        if (!has_explicit_wmode) writing_mode.* = .horizontal;
    } else if (std.mem.eql(u8, name, "Identity-V")) {
        is_identity.* = true;
        if (!has_explicit_wmode) writing_mode.* = .vertical;
    } else if (!has_explicit_wmode and (std.mem.endsWith(u8, name, "-V") or std.mem.eql(u8, name, "V"))) {
        writing_mode.* = .vertical;
    }
}

fn finalizeCMapTables(
    allocator: std.mem.Allocator,
    bf_single: *std.ArrayListUnmanaged(BfSingleEntry),
    bf_ranges: *std.ArrayListUnmanaged(BfRangeEntry),
    cid_single: *std.ArrayListUnmanaged(CidSingleEntry),
    cid_ranges: *std.ArrayListUnmanaged(CidRangeEntry),
) std.mem.Allocator.Error!void {
    try sortAndDedupSingle(BfSingleEntry, allocator, bf_single);
    for (bf_ranges.items, 0..) |*e, idx| e.seq = @intCast(idx);
    std.sort.heap(BfRangeEntry, bf_ranges.items, {}, struct {
        fn lt(_: void, a: BfRangeEntry, b: BfRangeEntry) bool {
            if (a.code_len != b.code_len) return a.code_len < b.code_len;
            if (a.start_code != b.start_code) return a.start_code < b.start_code;
            return a.seq < b.seq;
        }
    }.lt);
    var cur_len: u8 = 0;
    var cur_max: u32 = 0;
    for (bf_ranges.items) |*e| {
        if (e.code_len != cur_len) {
            cur_len = e.code_len;
            cur_max = e.end_code;
        } else if (e.end_code > cur_max) {
            cur_max = e.end_code;
        }
        e.max_end = cur_max;
    }

    try sortAndDedupSingle(CidSingleEntry, allocator, cid_single);
    for (cid_ranges.items, 0..) |*e, idx| e.seq = @intCast(idx);
    std.sort.heap(CidRangeEntry, cid_ranges.items, {}, struct {
        fn lt(_: void, a: CidRangeEntry, b: CidRangeEntry) bool {
            if (a.code_len != b.code_len) return a.code_len < b.code_len;
            if (a.start_code != b.start_code) return a.start_code < b.start_code;
            return a.seq < b.seq;
        }
    }.lt);
    cur_len = 0;
    cur_max = 0;
    for (cid_ranges.items) |*e| {
        if (e.code_len != cur_len) {
            cur_len = e.code_len;
            cur_max = e.end_code;
        } else if (e.end_code > cur_max) {
            cur_max = e.end_code;
        }
        e.max_end = cur_max;
    }
}

fn binarySearchBfRange(entries: []const BfRangeEntry, code_len: u8, code: u32) ?BfRangeEntry {
    if (entries.len == 0) return null;
    // Find first index with (e.code_len, e.start_code) > (code_len, code).
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = entries[mid];
        if (e.code_len < code_len or (e.code_len == code_len and e.start_code <= code)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var best: ?BfRangeEntry = null;
    while (lo > 0) {
        lo -= 1;
        const e = entries[lo];
        if (e.code_len != code_len) break;
        if (e.max_end != 0 and e.max_end < code) break;
        if (code >= e.start_code and code <= e.end_code) {
            if (best == null or e.seq > best.?.seq) {
                best = e;
            }
        }
    }
    return best;
}

fn binarySearchCidSingle(entries: []const CidSingleEntry, code_len: u8, code: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = entries[mid];
        if (e.code_len == code_len and e.code == code) return e.cid;
        if (e.code_len < code_len or (e.code_len == code_len and e.code < code)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return null;
}

fn binarySearchCidRange(entries: []const CidRangeEntry, code_len: u8, code: u32) ?CidRangeEntry {
    if (entries.len == 0) return null;
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = entries[mid];
        if (e.code_len < code_len or (e.code_len == code_len and e.start_code <= code)) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var best: ?CidRangeEntry = null;
    while (lo > 0) {
        lo -= 1;
        const e = entries[lo];
        if (e.code_len != code_len) break;
        if (e.max_end != 0 and e.max_end < code) break;
        if (code >= e.start_code and code <= e.end_code) {
            if (best == null or e.seq > best.?.seq) {
                best = e;
            }
        }
    }
    return best;
}

fn sortAndDedupSingle(
    comptime T: type,
    allocator: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(T),
) std.mem.Allocator.Error!void {
    const items = list.items;
    if (items.len <= 1) return;

    var strictly_sorted = true;
    for (1..items.len) |i| {
        const prev = items[i - 1];
        const cur = items[i];
        if (prev.code_len > cur.code_len or (prev.code_len == cur.code_len and prev.code >= cur.code)) {
            strictly_sorted = false;
            break;
        }
    }
    if (strictly_sorted) return;

    const order = try allocator.alloc(u32, items.len);
    defer allocator.free(order);
    for (order, 0..) |*o, idx| o.* = @intCast(idx);

    std.sort.heap(u32, order, items, struct {
        fn lt(its: []const T, a: u32, b: u32) bool {
            const ea = its[a];
            const eb = its[b];
            if (ea.code_len != eb.code_len) return ea.code_len < eb.code_len;
            if (ea.code != eb.code) return ea.code < eb.code;
            return a < b;
        }
    }.lt);

    const compacted = try allocator.alloc(T, items.len);
    defer allocator.free(compacted);
    var write: usize = 0;
    for (order, 0..) |idx, pos| {
        if (pos + 1 < order.len) {
            const next_e = items[order[pos + 1]];
            if (items[idx].code_len == next_e.code_len and items[idx].code == next_e.code) {
                continue;
            }
        }
        compacted[write] = items[idx];
        write += 1;
    }
    @memcpy(list.items[0..write], compacted[0..write]);
    list.items.len = write;
}

const TokenKind = enum {
    eof,
    hex_string,
    name,
    word,
    array_begin,
    array_end,
    dict_begin,
    dict_end,
    literal_string,
};

const Token = struct {
    kind: TokenKind,
    slice: []const u8 = &.{},
};

const Lexer = struct {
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

    fn skipWsAndComments(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (isWs(c)) {
                self.pos += 1;
            } else if (c == '%') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n' and self.src[self.pos] != '\r') {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn next(self: *Lexer) Token {
        self.skipWsAndComments();
        if (self.pos >= self.src.len) return .{ .kind = .eof };

        const c = self.src[self.pos];
        switch (c) {
            '<' => {
                if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '<') {
                    self.pos += 2;
                    return .{ .kind = .dict_begin };
                }
                self.pos += 1;
                const start = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != '>') {
                    self.pos += 1;
                }
                const end = self.pos;
                if (self.pos < self.src.len) self.pos += 1;
                return .{ .kind = .hex_string, .slice = self.src[start..end] };
            },
            '>' => {
                if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '>') {
                    self.pos += 2;
                    return .{ .kind = .dict_end };
                }
                self.pos += 1;
                return self.next();
            },
            '[' => {
                self.pos += 1;
                return .{ .kind = .array_begin };
            },
            ']' => {
                self.pos += 1;
                return .{ .kind = .array_end };
            },
            '(' => {
                self.pos += 1;
                const start = self.pos;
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
                const end = if (self.pos > start and self.src[self.pos - 1] == ')') self.pos - 1 else self.pos;
                return .{ .kind = .literal_string, .slice = self.src[start..end] };
            },
            '/' => {
                self.pos += 1;
                const start = self.pos;
                while (self.pos < self.src.len and !isWs(self.src[self.pos]) and !isDelim(self.src[self.pos])) {
                    self.pos += 1;
                }
                return .{ .kind = .name, .slice = self.src[start..self.pos] };
            },
            '{', '}', ')' => {
                self.pos += 1;
                return self.next();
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
};

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'A'...'F' => c - 'A' + 10,
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

const ParsedCode = struct {
    code: u32,
    byte_len: u8,
    bytes: [4]u8,
};

fn parseHexCode(raw: []const u8) ?ParsedCode {
    var bytes = [_]u8{0} ** 4;
    var count: usize = 0;
    var hi: ?u8 = null;

    for (raw) |c| {
        if (Lexer.isWs(c)) continue;
        const nib = hexNibble(c) orelse return null;
        if (hi) |h| {
            if (count >= 4) return null;
            bytes[count] = (h << 4) | nib;
            count += 1;
            hi = null;
        } else {
            hi = nib;
        }
    }
    if (hi) |h| {
        if (count >= 4) return null;
        bytes[count] = h << 4;
        count += 1;
    }
    if (count == 0) return null;
    return .{
        .code = readBigEndianCode(bytes[0..count]),
        .byte_len = @intCast(count),
        .bytes = bytes,
    };
}

fn parseDecimal(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const DecodedDest = struct {
    /// Non-null when the destination decodes to exactly one Unicode scalar value.
    single_cp: ?u21 = null,
    /// Multi-codepoint UTF-8 slice appended into `utf8_pool`.
    pool_offset: u32 = 0,
    pool_len: u16 = 0,
    valid: bool = false,
};

fn decodeHexUtf16Be(
    raw_hex: []const u8,
    allocator: std.mem.Allocator,
    utf8_pool: *std.ArrayListUnmanaged(u8),
) std.mem.Allocator.Error!DecodedDest {
    var raw_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer raw_bytes.deinit(allocator);

    var hi: ?u8 = null;
    for (raw_hex) |c| {
        if (Lexer.isWs(c)) continue;
        const nib = hexNibble(c) orelse return .{};
        if (hi) |h| {
            try raw_bytes.append(allocator, (h << 4) | nib);
            hi = null;
        } else {
            hi = nib;
        }
    }
    if (hi) |h| {
        try raw_bytes.append(allocator, h << 4);
    }

    const bytes = raw_bytes.items;
    if (bytes.len == 0) return .{};

    // Single-byte destination hex string (tolerant real-world PDF quirk, e.g. <20>).
    if (bytes.len == 1) {
        return .{ .single_cp = bytes[0], .valid = true };
    }

    // Decode UTF-16BE units (including surrogate pairs).
    const pool_start = utf8_pool.items.len;
    var first_cp: u21 = 0;
    var cp_count: usize = 0;

    var i: usize = 0;
    while (i + 1 < bytes.len) {
        const unit = (@as(u16, bytes[i]) << 8) | bytes[i + 1];
        i += 2;

        var cp: u21 = undefined;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (i + 1 < bytes.len) {
                const lo = (@as(u16, bytes[i]) << 8) | bytes[i + 1];
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    i += 2;
                    cp = 0x10000 + ((@as(u21, unit - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                } else {
                    cp = 0xFFFD;
                }
            } else {
                cp = 0xFFFD;
            }
        } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
            cp = 0xFFFD;
        } else {
            cp = unit;
        }

        if (cp_count == 0) {
            first_cp = cp;
        } else {
            if (cp_count == 1) {
                var tmp: [4]u8 = undefined;
                const n0 = std.unicode.utf8Encode(first_cp, &tmp) catch 0;
                try utf8_pool.appendSlice(allocator, tmp[0..n0]);
            }
            var tmp: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &tmp) catch 0;
            try utf8_pool.appendSlice(allocator, tmp[0..n]);
        }
        cp_count += 1;
    }

    if (cp_count == 0) return .{};
    if (cp_count == 1) {
        return .{ .single_cp = first_cp, .valid = true };
    }

    const total_len = utf8_pool.items.len - pool_start;
    if (total_len > std.math.maxInt(u16)) {
        utf8_pool.items.len = pool_start;
        return .{};
    }
    return .{
        .single_cp = null,
        .pool_offset = @intCast(pool_start),
        .pool_len = @intCast(total_len),
        .valid = true,
    };
}

fn parseCodeSpaceRanges(
    lex: *Lexer,
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CodeSpaceRange),
) std.mem.Allocator.Error!void {
    while (true) {
        const t1 = lex.next();
        if (t1.kind == .eof) break;
        if (t1.kind == .word and std.mem.eql(u8, t1.slice, "endcodespacerange")) break;
        if (t1.kind != .hex_string) continue;
        const t2 = lex.next();
        if (t2.kind == .eof) break;
        if (t2.kind == .word and std.mem.eql(u8, t2.slice, "endcodespacerange")) break;
        if (t2.kind != .hex_string) continue;

        const lo = parseHexCode(t1.slice) orelse continue;
        const hi = parseHexCode(t2.slice) orelse continue;
        if (lo.byte_len != hi.byte_len) continue;
        try out.append(allocator, .{
            .byte_len = lo.byte_len,
            .low = lo.bytes,
            .high = hi.bytes,
        });
    }
}

fn parseBfChar(
    lex: *Lexer,
    allocator: std.mem.Allocator,
    bf_single: *std.ArrayListUnmanaged(BfSingleEntry),
    utf8_pool: *std.ArrayListUnmanaged(u8),
) std.mem.Allocator.Error!void {
    while (true) {
        const t1 = lex.next();
        if (t1.kind == .eof) break;
        if (t1.kind == .word and std.mem.eql(u8, t1.slice, "endbfchar")) break;
        if (t1.kind != .hex_string) continue;
        const t2 = lex.next();
        if (t2.kind == .eof) break;
        if (t2.kind == .word and std.mem.eql(u8, t2.slice, "endbfchar")) break;
        if (t2.kind != .hex_string) continue;

        const src = parseHexCode(t1.slice) orelse continue;
        const dst = try decodeHexUtf16Be(t2.slice, allocator, utf8_pool);
        if (!dst.valid) continue;

        if (dst.single_cp) |cp| {
            try bf_single.append(allocator, .{
                .code = src.code,
                .payload = cp,
                .pool_len = 0,
                .code_len = src.byte_len,
            });
        } else {
            try bf_single.append(allocator, .{
                .code = src.code,
                .payload = dst.pool_offset,
                .pool_len = dst.pool_len,
                .code_len = src.byte_len,
            });
        }
    }
}

fn parseBfRange(
    lex: *Lexer,
    allocator: std.mem.Allocator,
    bf_single: *std.ArrayListUnmanaged(BfSingleEntry),
    bf_ranges: *std.ArrayListUnmanaged(BfRangeEntry),
    utf8_pool: *std.ArrayListUnmanaged(u8),
) std.mem.Allocator.Error!void {
    while (true) {
        const t1 = lex.next();
        if (t1.kind == .eof) break;
        if (t1.kind == .word and std.mem.eql(u8, t1.slice, "endbfrange")) break;
        if (t1.kind != .hex_string) continue;

        const t2 = lex.next();
        if (t2.kind == .eof) break;
        if (t2.kind == .word and std.mem.eql(u8, t2.slice, "endbfrange")) break;
        if (t2.kind != .hex_string) continue;

        const t3 = lex.next();
        if (t3.kind == .eof) break;
        if (t3.kind == .word and std.mem.eql(u8, t3.slice, "endbfrange")) break;

        const lo = parseHexCode(t1.slice) orelse continue;
        const hi = parseHexCode(t2.slice) orelse continue;
        if (lo.byte_len != hi.byte_len or hi.code < lo.code) {
            if (t3.kind == .array_begin) {
                while (true) {
                    const elem = lex.next();
                    if (elem.kind == .eof or elem.kind == .array_end) break;
                }
            }
            continue;
        }

        if (t3.kind == .hex_string) {
            const dst = try decodeHexUtf16Be(t3.slice, allocator, utf8_pool);
            if (!dst.valid) continue;
            if (dst.single_cp) |base_cp| {
                try bf_ranges.append(allocator, .{
                    .start_code = lo.code,
                    .end_code = hi.code,
                    .base_cp = base_cp,
                    .code_len = lo.byte_len,
                });
            } else {
                // Rare multi-codepoint scalar bfrange: increment last Unicode scalar value.
                const span: u32 = @intCast(@min(@as(u64, hi.code) - @as(u64, lo.code) + 1, 256));
                const prefix_bytes = utf8_pool.items[dst.pool_offset .. dst.pool_offset + dst.pool_len];
                // Find start of last UTF-8 codepoint in prefix_bytes.
                var last_idx = prefix_bytes.len;
                while (last_idx > 0) {
                    last_idx -= 1;
                    if ((prefix_bytes[last_idx] & 0xC0) != 0x80) break;
                }
                const last_cp = std.unicode.utf8Decode(prefix_bytes[last_idx..]) catch continue;
                var idx: u32 = 0;
                while (idx < span) : (idx += 1) {
                    if (idx == 0) {
                        try bf_single.append(allocator, .{
                            .code = lo.code,
                            .payload = dst.pool_offset,
                            .pool_len = dst.pool_len,
                            .code_len = lo.byte_len,
                        });
                    } else {
                        const next_cp_u32 = @as(u32, last_cp) + idx;
                        if (next_cp_u32 > 0x10FFFF or (next_cp_u32 >= 0xD800 and next_cp_u32 <= 0xDFFF)) break;
                        const entry_start = utf8_pool.items.len;
                        // Re-slice prefix because appendSlice may reallocate utf8_pool.
                        try utf8_pool.ensureUnusedCapacity(allocator, last_idx + 4);
                        utf8_pool.appendSliceAssumeCapacity(utf8_pool.items[dst.pool_offset .. dst.pool_offset + last_idx]);
                        var tmp: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(@intCast(next_cp_u32), &tmp) catch break;
                        utf8_pool.appendSliceAssumeCapacity(tmp[0..n]);
                        const entry_len = utf8_pool.items.len - entry_start;
                        if (entry_len <= std.math.maxInt(u16)) {
                            try bf_single.append(allocator, .{
                                .code = lo.code + idx,
                                .payload = @intCast(entry_start),
                                .pool_len = @intCast(entry_len),
                                .code_len = lo.byte_len,
                            });
                        }
                    }
                }
            }
        } else if (t3.kind == .array_begin) {
            var cur_code: u64 = lo.code;
            while (true) {
                const elem = lex.next();
                if (elem.kind == .eof or elem.kind == .array_end) break;
                if (elem.kind != .hex_string) continue;
                if (cur_code > hi.code) continue;
                const dst = try decodeHexUtf16Be(elem.slice, allocator, utf8_pool);
                if (dst.valid) {
                    if (dst.single_cp) |cp| {
                        try bf_single.append(allocator, .{
                            .code = @intCast(cur_code),
                            .payload = cp,
                            .pool_len = 0,
                            .code_len = lo.byte_len,
                        });
                    } else {
                        try bf_single.append(allocator, .{
                            .code = @intCast(cur_code),
                            .payload = dst.pool_offset,
                            .pool_len = dst.pool_len,
                            .code_len = lo.byte_len,
                        });
                    }
                }
                cur_code += 1;
            }
        }
    }
}

fn parseCidChar(
    lex: *Lexer,
    allocator: std.mem.Allocator,
    cid_single: *std.ArrayListUnmanaged(CidSingleEntry),
) std.mem.Allocator.Error!void {
    while (true) {
        const t1 = lex.next();
        if (t1.kind == .eof) break;
        if (t1.kind == .word and std.mem.eql(u8, t1.slice, "endcidchar")) break;
        if (t1.kind != .hex_string) continue;
        const t2 = lex.next();
        if (t2.kind == .eof) break;
        if (t2.kind == .word and std.mem.eql(u8, t2.slice, "endcidchar")) break;
        if (t2.kind != .word) continue;

        const src = parseHexCode(t1.slice) orelse continue;
        const cid = parseDecimal(t2.slice) orelse continue;
        try cid_single.append(allocator, .{
            .code = src.code,
            .cid = cid,
            .code_len = src.byte_len,
        });
    }
}

fn parseCidRange(
    lex: *Lexer,
    allocator: std.mem.Allocator,
    cid_ranges: *std.ArrayListUnmanaged(CidRangeEntry),
) std.mem.Allocator.Error!void {
    while (true) {
        const t1 = lex.next();
        if (t1.kind == .eof) break;
        if (t1.kind == .word and std.mem.eql(u8, t1.slice, "endcidrange")) break;
        if (t1.kind != .hex_string) continue;
        const t2 = lex.next();
        if (t2.kind == .eof) break;
        if (t2.kind == .word and std.mem.eql(u8, t2.slice, "endcidrange")) break;
        if (t2.kind != .hex_string) continue;
        const t3 = lex.next();
        if (t3.kind == .eof) break;
        if (t3.kind == .word and std.mem.eql(u8, t3.slice, "endcidrange")) break;
        if (t3.kind != .word) continue;

        const lo = parseHexCode(t1.slice) orelse continue;
        const hi = parseHexCode(t2.slice) orelse continue;
        const start_cid = parseDecimal(t3.slice) orelse continue;
        if (lo.byte_len != hi.byte_len or hi.code < lo.code) continue;
        try cid_ranges.append(allocator, .{
            .start_code = lo.code,
            .end_code = hi.code,
            .start_cid = start_cid,
            .code_len = lo.byte_len,
        });
    }
}

fn skipUntilWord(lex: *Lexer, end_word: []const u8) void {
    while (true) {
        const tok = lex.next();
        if (tok.kind == .eof) break;
        if (tok.kind == .word and std.mem.eql(u8, tok.slice, end_word)) break;
    }
}

test "CMap parses codespacerange, bfchar, bfrange scalar and array, and surrogate pairs" {
    const src =
        \\/CIDInit /ProcSet findresource begin
        \\12 dict begin
        \\begincmap
        \\/CMapName /Test-ToUnicode def
        \\/WMode 0 def
        \\2 begincodespacerange
        \\<00> <7F>
        \\<8140> <9FFC>
        \\endcodespacerange
        \\3 beginbfchar
        \\<41> <0041>
        \\<8140> <D842DFB7>
        \\<8141> <00660069>
        \\endbfchar
        \\2 beginbfrange
        \\<8150> <8152> <3042>
        \\<8160> <8161> [<30A2> <0066006C>]
        \\endbfrange
        \\endcmap
    ;
    var cm = try CMap.parse(std.testing.allocator, src);
    defer cm.deinit(std.testing.allocator);

    try std.testing.expectEqual(WritingMode.horizontal, cm.writing_mode);
    try std.testing.expectEqual(@as(usize, 2), cm.codespaces.len);

    // Mixed 1-byte and 2-byte codespace matching (including Shift-JIS byte-wise check)
    const s1 = cm.nextCode(&.{ 0x41, 0x81, 0x40 });
    try std.testing.expectEqual(@as(u8, 1), s1.byte_len);
    try std.testing.expectEqual(@as(u32, 0x41), s1.code);
    try std.testing.expect(s1.matched);

    const s2 = cm.nextCode(&.{ 0x81, 0x40 });
    try std.testing.expectEqual(@as(u8, 2), s2.byte_len);
    try std.testing.expectEqual(@as(u32, 0x8140), s2.code);
    try std.testing.expect(s2.matched);

    // 0x8200 fails byte-wise check because 0x00 < 0x40
    const s_bad = cm.nextCode(&.{ 0x82, 0x00 });
    try std.testing.expect(!s_bad.matched);

    var scratch: [4]u8 = undefined;
    try std.testing.expectEqualStrings("A", cm.lookupUnicode(1, 0x41, &scratch).?);
    // UTF-16BE surrogate pair D842 DFB7 -> U+20BB7 (𠮷)
    try std.testing.expectEqualStrings("\xF0\xA0\xAE\xB7", cm.lookupUnicode(2, 0x8140, &scratch).?);
    // Multi-codepoint bfchar
    try std.testing.expectEqualStrings("fi", cm.lookupUnicode(2, 0x8141, &scratch).?);
    // Scalar bfrange increment: 0x8150 -> U+3042 (あ), 0x8151 -> U+3043 (ぃ), 0x8152 -> U+3044 (い)
    try std.testing.expectEqualStrings("あ", cm.lookupUnicode(2, 0x8150, &scratch).?);
    try std.testing.expectEqualStrings("い", cm.lookupUnicode(2, 0x8152, &scratch).?);
    // Array bfrange
    try std.testing.expectEqualStrings("ア", cm.lookupUnicode(2, 0x8160, &scratch).?);
    try std.testing.expectEqualStrings("fl", cm.lookupUnicode(2, 0x8161, &scratch).?);
}

test "CMap parses WMode 1 vertical CID CMap and Identity-H/V" {
    const src =
        \\/CMapName /Adobe-Japan1-V def
        \\/WMode 1 def
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\1 begincidchar
        \\<0010> 500
        \\endcidchar
        \\1 begincidrange
        \\<0020> <0025> 1000
        \\endcidrange
    ;
    var cm = try CMap.parse(std.testing.allocator, src);
    defer cm.deinit(std.testing.allocator);

    try std.testing.expectEqual(WritingMode.vertical, cm.writing_mode);
    try std.testing.expectEqual(@as(?u32, 500), cm.lookupCid(2, 0x0010));
    try std.testing.expectEqual(@as(?u32, 1003), cm.lookupCid(2, 0x0023));
    try std.testing.expectEqual(@as(?u32, null), cm.lookupCid(2, 0x0030));

    const id_h = CMap.identity(.horizontal);
    const step = id_h.nextCode(&.{ 0x12, 0x34 });
    try std.testing.expectEqual(@as(u8, 2), step.byte_len);
    try std.testing.expectEqual(@as(u32, 0x1234), step.code);
    try std.testing.expectEqual(@as(?u32, 0x1234), id_h.lookupCid(2, 0x1234));

    const id_v = CMap.identity(.vertical);
    try std.testing.expectEqual(WritingMode.vertical, id_v.writing_mode);
}

test "CMap handles whitespace in hex, comments, lone surrogates, and override precedence" {
    const src =
        \\% Comment with <FFFF> fake hex
        \\/CIDSystemInfo << /Registry (Adobe \(Test\)) /Ordering (Japan1) /Supplement 6 >> def
        \\1 begincodespacerange
        \\<00 00> <FF FF>
        \\endcodespacerange
        \\1 beginbfrange
        \\<0001> <0003> <0041>
        \\endbfrange
        \\3 beginbfchar
        \\<0002> <3042>
        \\<0004> <D800>
        \\<0005> <20>
        \\endbfchar
    ;
    var cm = try CMap.parse(std.testing.allocator, src);
    defer cm.deinit(std.testing.allocator);

    var scratch: [4]u8 = undefined;
    try std.testing.expectEqualStrings("A", cm.lookupUnicode(2, 0x0001, &scratch).?);
    // bfchar overrides bfrange
    try std.testing.expectEqualStrings("あ", cm.lookupUnicode(2, 0x0002, &scratch).?);
    try std.testing.expectEqualStrings("C", cm.lookupUnicode(2, 0x0003, &scratch).?);
    // Lone high surrogate emits U+FFFD cleanly
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", cm.lookupUnicode(2, 0x0004, &scratch).?);
    // Single-byte destination hex <20> -> ASCII space
    try std.testing.expectEqualStrings(" ", cm.lookupUnicode(2, 0x0005, &scratch).?);
    try std.testing.expect(!cm.isEmpty());
    try std.testing.expect(cm.hasUnicodeMappings());

    // Empty /ToUnicode stream (e.g. tracemonkey Calibri) reports isEmpty() == true
    const empty_src =
        \\/CIDInit /ProcSet findresource begin
        \\begincmap
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\endcmap
    ;
    var empty_cm = try CMap.parse(std.testing.allocator, empty_src);
    defer empty_cm.deinit(std.testing.allocator);
    try std.testing.expect(empty_cm.isEmpty());
    try std.testing.expect(!empty_cm.hasUnicodeMappings());
}

test "Regression: CMap supports usecmap, >8 inner range overrides, 32-bit full-span bfrange, and filters FFFE/FFFF noncharacters" {
    const use_v_src =
        \\/CIDInit /ProcSet findresource begin
        \\12 dict begin begincmap
        \\/Identity-V usecmap
        \\/CMapName /CustomVert-V def
        \\endcmap
    ;
    var cm_v = try CMap.parse(std.testing.allocator, use_v_src);
    defer cm_v.deinit(std.testing.allocator);
    try std.testing.expectEqual(WritingMode.vertical, cm_v.writing_mode);
    try std.testing.expect(cm_v.is_identity);
    const step_v = cm_v.nextCode(&.{ 0x12, 0x34 });
    try std.testing.expectEqual(@as(u8, 2), step_v.byte_len);
    try std.testing.expectEqual(@as(?u32, 0x1234), cm_v.lookupCid(2, 0x1234));

    const range_src =
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\14 beginbfrange
        \\<0001> <00FF> <0001>
        \\<0010> <0010> <3042>
        \\<0011> <0011> <3043>
        \\<0012> <0012> <3044>
        \\<0013> <0013> <3045>
        \\<0014> <0014> <3046>
        \\<0015> <0015> <3047>
        \\<0016> <0016> <3048>
        \\<0017> <0017> <3049>
        \\<0018> <0018> <304A>
        \\<0019> <0019> <304B>
        \\<001A> <001A> <304C>
        \\<1971> <1971> <FFFF>
        \\<1972> <1972> <FFFE>
        \\endbfrange
        \\1 beginbfchar
        \\<1973> <FFFF>
        \\endbfchar
        \\12 begincidrange
        \\<0001> <00FF> 1
        \\<0010> <0010> 500
        \\<0011> <0011> 501
        \\<0012> <0012> 502
        \\<0013> <0013> 503
        \\<0014> <0014> 504
        \\<0015> <0015> 505
        \\<0016> <0016> 506
        \\<0017> <0017> 507
        \\<0018> <0018> 508
        \\<0019> <0019> 509
        \\<001A> <001A> 510
        \\endcidrange
    ;
    var cm_r = try CMap.parse(std.testing.allocator, range_src);
    defer cm_r.deinit(std.testing.allocator);

    var scratch: [4]u8 = undefined;
    try std.testing.expectEqualStrings("H", cm_r.lookupUnicode(2, 0x0048, &scratch).?);
    try std.testing.expectEqualStrings("あ", cm_r.lookupUnicode(2, 0x0010, &scratch).?);
    try std.testing.expect(cm_r.lookupUnicode(2, 0x1971, &scratch) == null);
    try std.testing.expect(cm_r.lookupUnicode(2, 0x1972, &scratch) == null);
    try std.testing.expect(cm_r.lookupUnicode(2, 0x1973, &scratch) == null);
    try std.testing.expectEqual(@as(?u32, 0x0048), cm_r.lookupCid(2, 0x0048));
    try std.testing.expectEqual(@as(?u32, 500), cm_r.lookupCid(2, 0x0010));

    // Full 32-bit range <00000000> <FFFFFFFF> multi-codepoint bfrange must not overflow u32.
    const full32_src =
        \\1 begincodespacerange
        \\<00000000> <FFFFFFFF>
        \\endcodespacerange
        \\1 beginbfrange
        \\<00000000> <FFFFFFFF> <00660069>
        \\endbfrange
    ;
    var cm32 = try CMap.parse(std.testing.allocator, full32_src);
    defer cm32.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fi", cm32.lookupUnicode(4, 0, &scratch).?);
}

test "CMap.inheritBase merges base codespaces with child extension codespaces" {
    const gpa = std.testing.allocator;
    const base_data =
        \\1 begincodespacerange
        \\<00> <80>
        \\<8140> <9FFC>
        \\endcodespacerange
        \\2 beginbfchar
        \\<41> <0041>
        \\<829F> <3041>
        \\endbfchar
    ;
    const child_data =
        \\1 begincodespacerange
        \\<F040> <F0FC>
        \\endcodespacerange
        \\1 beginbfchar
        \\<F040> <3043>
        \\endbfchar
    ;
    var base = try CMap.parse(gpa, base_data);
    defer base.deinit(gpa);
    var child = try CMap.parse(gpa, child_data);
    defer child.deinit(gpa);
    try child.inheritBase(gpa, &base);

    const s1 = child.nextCode(&.{ 0x41, 0x82, 0x9F, 0xF0, 0x40 });
    try std.testing.expect(s1.matched);
    try std.testing.expectEqual(@as(u8, 1), s1.byte_len);
    const s2 = child.nextCode(&.{ 0x82, 0x9F, 0xF0, 0x40 });
    try std.testing.expect(s2.matched);
    try std.testing.expectEqual(@as(u8, 2), s2.byte_len);
    const s3 = child.nextCode(&.{ 0xF0, 0x40 });
    try std.testing.expect(s3.matched);
    try std.testing.expectEqual(@as(u8, 2), s3.byte_len);
}

test "CMap.parse does not leak under any allocation failure" {
    const sample =
        \\/CMapName /TestUseCMap def
        \\/BaseCMap usecmap
        \\1 begincodespacerange
        \\<0000> <FFFF>
        \\endcodespacerange
        \\2 beginbfchar
        \\<0041> <0041>
        \\<0042> <00420043>
        \\endbfchar
        \\1 beginbfrange
        \\<0050> <0055> <0061>
        \\endbfrange
        \\1 begincidchar
        \\<0010> 100
        \\endcidchar
        \\1 begincidrange
        \\<0020> <0025> 200
        \\endcidrange
    ;
    const Runner = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cm = try CMap.parse(allocator, sample);
            defer cm.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Runner.run, .{});
}
