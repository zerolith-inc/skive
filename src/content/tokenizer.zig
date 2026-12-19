const std = @import("std");
const core = @import("../core/core.zig");

const isWhitespace = core.lexer.isWhitespace;
const isDelimiter = core.lexer.isDelimiter;

const cls_ws: u8 = 1 << 0;
const cls_delim: u8 = 1 << 1;
const cls_regular: u8 = 1 << 2;
const cls_num_start: u8 = 1 << 3;

const char_class: [256]u8 = blk: {
    var tbl = [_]u8{0} ** 256;
    for (0..256) |i| {
        const c: u8 = @intCast(i);
        var flags: u8 = 0;
        const ws = switch (c) {
            0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20 => true,
            else => false,
        };
        const delim = switch (c) {
            '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
            else => false,
        };
        if (ws) flags |= cls_ws;
        if (delim) flags |= cls_delim;
        if (!ws and !delim) flags |= cls_regular;
        if ((c >= '0' and c <= '9') or c == '-' or c == '+' or c == '.') flags |= cls_num_start;
        tbl[i] = flags;
    }
    break :blk tbl;
};

const hex_nibble_tbl: [256]u8 = blk: {
    var tbl = [_]u8{0xFF} ** 256;
    for ('0'..'9' + 1) |c| tbl[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| tbl[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| tbl[c] = @intCast(c - 'A' + 10);
    break :blk tbl;
};

inline fn isWsFast(c: u8) bool {
    return (char_class[c] & cls_ws) != 0;
}

inline fn isRegularFast(c: u8) bool {
    return (char_class[c] & cls_regular) != 0;
}

/// Compact operand representation for PDF content stream execution.
pub const Operand = union(enum) {
    int: i64,
    real: f64,
    name: []const u8,
    string: []const u8,
    bool_val: bool,
    null_val,
    array: []const Operand,
    dict: []const DictPair,

    pub inline fn asNumber(self: Operand) ?f64 {
        return switch (self) {
            .int => |v| @floatFromInt(v),
            .real => |v| v,
            else => null,
        };
    }

    pub inline fn asInt(self: Operand) ?i64 {
        return switch (self) {
            .int => |v| v,
            .real => |v| blk: {
                if (!std.math.isFinite(v)) break :blk null;
                if (v < -9.0e18 or v > 9.0e18) break :blk null;
                break :blk @intFromFloat(v);
            },
            else => null,
        };
    }

    pub inline fn asName(self: Operand) ?[]const u8 {
        return switch (self) {
            .name => |s| s,
            else => null,
        };
    }

    pub inline fn asString(self: Operand) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub inline fn asArray(self: Operand) ?[]const Operand {
        return switch (self) {
            .array => |a| a,
            else => null,
        };
    }

    pub inline fn asDict(self: Operand) ?[]const DictPair {
        return switch (self) {
            .dict => |d| d,
            else => null,
        };
    }
};

pub const DictPair = struct {
    key: []const u8,
    val: Operand,
};

pub const Token = union(enum) {
    eof,
    operand: Operand,
    operator: []const u8,
};

/// Packs a 1..4 byte PDF operator name into a `u32` for O(1) switch dispatch.
pub inline fn packOp(op: []const u8) u32 {
    return switch (op.len) {
        1 => @as(u32, op[0]),
        2 => (@as(u32, op[0]) << 8) | @as(u32, op[1]),
        3 => (@as(u32, op[0]) << 16) | (@as(u32, op[1]) << 8) | @as(u32, op[2]),
        4 => (@as(u32, op[0]) << 24) | (@as(u32, op[1]) << 16) | (@as(u32, op[2]) << 8) | @as(u32, op[3]),
        else => 0,
    };
}

/// Reusable scratch pools cleared after every operator so `TJ` arrays, inline dicts,
/// and escaped/hex strings incur zero per-operator arena growth.
pub const ScratchPools = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    operands: std.ArrayListUnmanaged(Operand) = .empty,
    pairs: std.ArrayListUnmanaged(DictPair) = .empty,

    pub fn init(allocator: std.mem.Allocator) ScratchPools {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ScratchPools) void {
        self.bytes.deinit(self.allocator);
        self.operands.deinit(self.allocator);
        self.pairs.deinit(self.allocator);
    }

    pub fn clear(self: *ScratchPools) void {
        self.bytes.clearRetainingCapacity();
        self.operands.clearRetainingCapacity();
        self.pairs.clearRetainingCapacity();
    }
};

/// Fast PDF content stream tokenizer with inline array/dict parsing and `BI`..`EI` skipping.
pub const Tokenizer = struct {
    pub const max_nest_depth: u16 = 32;

    input: []const u8,
    pos: usize = 0,
    pools: *ScratchPools,

    pub fn init(input: []const u8, pools: *ScratchPools) Tokenizer {
        return .{
            .input = input,
            .pos = 0,
            .pools = pools,
        };
    }

    pub inline fn skipWhitespaceAndComments(self: *Tokenizer) void {
        const data = self.input;
        var p = self.pos;
        while (p < data.len) {
            const c = data[p];
            if (isWsFast(c)) {
                p += 1;
            } else if (c == '%') {
                p += 1;
                while (p < data.len) {
                    const ch = data[p];
                    p += 1;
                    if (ch == '\n') break;
                    if (ch == '\r') {
                        if (p < data.len and data[p] == '\n') p += 1;
                        break;
                    }
                }
            } else {
                break;
            }
        }
        self.pos = p;
    }

    pub fn next(self: *Tokenizer) std.mem.Allocator.Error!Token {
        return self.nextDepth(0);
    }

    fn nextDepth(self: *Tokenizer, depth: u16) std.mem.Allocator.Error!Token {
        self.skipWhitespaceAndComments();
        const data = self.input;
        if (self.pos >= data.len) return .eof;

        const c = data[self.pos];
        switch (c) {
            '0'...'9', '-', '+', '.' => {
                const start = self.pos;
                var p = start + 1;
                while (p < data.len and isRegularFast(data[p])) : (p += 1) {}
                self.pos = p;
                const word = data[start..p];
                if (parseFastNumber(word)) |num_op| {
                    return .{ .operand = num_op };
                }
                return .{ .operator = word };
            },
            '(' => {
                const scanned = self.scanLiteralString();
                if (!scanned.needs_unescape) {
                    return .{ .operand = .{ .string = scanned.raw } };
                }
                const s = try self.unescapeLiteralIntoPool(scanned.raw);
                return .{ .operand = .{ .string = s } };
            },
            '<' => {
                if (self.pos + 1 < data.len and data[self.pos + 1] == '<') {
                    self.pos += 2;
                    if (depth >= max_nest_depth) {
                        self.skipBalancedDict();
                        return .{ .operand = .{ .dict = &.{} } };
                    }
                    const d = try self.parseInlineDict(depth + 1);
                    return .{ .operand = .{ .dict = d } };
                }
                const raw = self.scanHexString();
                const s = try self.decodeHexIntoPool(raw);
                return .{ .operand = .{ .string = s } };
            },
            '>' => {
                // Stray `>` or `>>` in malformed content stream: skip tolerantly.
                self.pos += 1;
                if (self.pos < data.len and data[self.pos] == '>') self.pos += 1;
                return self.nextDepth(depth);
            },
            '[' => {
                self.pos += 1;
                if (depth >= max_nest_depth) {
                    self.skipBalancedArray();
                    return .{ .operand = .{ .array = &.{} } };
                }
                const arr = try self.parseArray(depth + 1);
                return .{ .operand = .{ .array = arr } };
            },
            ']' => {
                // Stray `]` in malformed stream: skip tolerantly.
                self.pos += 1;
                return self.nextDepth(depth);
            },
            '/' => {
                const scanned = self.scanName();
                if (!scanned.has_hash) {
                    return .{ .operand = .{ .name = scanned.raw } };
                }
                const name = try self.unescapeNameIntoPool(scanned.raw);
                return .{ .operand = .{ .name = name } };
            },
            '{', '}', ')' => {
                // Unexpected delimiter in malformed stream: skip tolerantly.
                self.pos += 1;
                return self.nextDepth(depth);
            },
            else => {
                const start = self.pos;
                var p = start + 1;
                while (p < data.len and isRegularFast(data[p])) : (p += 1) {}
                self.pos = p;
                const word = data[start..p];
                if (word.len == 4) {
                    if (c == 't' and std.mem.eql(u8, word, "true")) return .{ .operand = .{ .bool_val = true } };
                    if (c == 'n' and std.mem.eql(u8, word, "null")) return .{ .operand = .null_val };
                } else if (word.len == 5 and c == 'f') {
                    if (std.mem.eql(u8, word, "false")) return .{ .operand = .{ .bool_val = false } };
                }
                return .{ .operator = word };
            },
        }
    }

    const ScannedLiteral = struct {
        raw: []const u8,
        needs_unescape: bool,
    };

    fn scanLiteralString(self: *Tokenizer) ScannedLiteral {
        const data = self.input;
        var p = self.pos + 1; // skip '('
        const start = p;
        var paren_depth: usize = 1;
        var needs_unescape = false;
        while (p < data.len) {
            const ch = data[p];
            if (ch == ')') {
                paren_depth -= 1;
                if (paren_depth == 0) {
                    self.pos = p + 1;
                    return .{ .raw = data[start..p], .needs_unescape = needs_unescape };
                }
                p += 1;
            } else if (ch == '\\') {
                needs_unescape = true;
                p += 1;
                if (p < data.len) p += 1;
            } else if (ch == '(') {
                paren_depth += 1;
                p += 1;
            } else {
                if (ch == '\r') needs_unescape = true;
                p += 1;
            }
        }
        self.pos = p;
        return .{ .raw = data[start..p], .needs_unescape = needs_unescape };
    }

    fn scanHexString(self: *Tokenizer) []const u8 {
        const data = self.input;
        var p = self.pos + 1; // skip '<'
        const start = p;
        while (p < data.len) : (p += 1) {
            if (data[p] == '>') {
                self.pos = p + 1;
                return data[start..p];
            }
        }
        self.pos = p;
        return data[start..p];
    }

    const ScannedName = struct {
        raw: []const u8,
        has_hash: bool,
    };

    fn scanName(self: *Tokenizer) ScannedName {
        const data = self.input;
        var p = self.pos + 1; // skip '/'
        const start = p;
        var has_hash = false;
        while (p < data.len and isRegularFast(data[p])) : (p += 1) {
            if (data[p] == '#') has_hash = true;
        }
        self.pos = p;
        return .{ .raw = data[start..p], .has_hash = has_hash };
    }

    fn unescapeLiteralIntoPool(self: *Tokenizer, raw: []const u8) std.mem.Allocator.Error![]const u8 {
        if (std.mem.indexOfAny(u8, raw, "\\\r") == null) return raw;

        const base = self.pools.bytes.items.len;
        try self.pools.bytes.ensureUnusedCapacity(self.pools.allocator, raw.len);
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '\r') {
                self.pools.bytes.appendAssumeCapacity('\n');
                i += 1;
                if (i < raw.len and raw[i] == '\n') i += 1;
                continue;
            }
            if (c != '\\') {
                self.pools.bytes.appendAssumeCapacity(c);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= raw.len) break;
            const esc = raw[i];
            switch (esc) {
                'n' => {
                    self.pools.bytes.appendAssumeCapacity('\n');
                    i += 1;
                },
                'r' => {
                    self.pools.bytes.appendAssumeCapacity('\r');
                    i += 1;
                },
                't' => {
                    self.pools.bytes.appendAssumeCapacity('\t');
                    i += 1;
                },
                'b' => {
                    self.pools.bytes.appendAssumeCapacity(0x08);
                    i += 1;
                },
                'f' => {
                    self.pools.bytes.appendAssumeCapacity(0x0C);
                    i += 1;
                },
                '(', ')', '\\' => {
                    self.pools.bytes.appendAssumeCapacity(esc);
                    i += 1;
                },
                '\r' => {
                    i += 1;
                    if (i < raw.len and raw[i] == '\n') i += 1;
                },
                '\n' => {
                    i += 1;
                },
                '0'...'7' => {
                    var val: u16 = esc - '0';
                    i += 1;
                    var digits: usize = 1;
                    while (digits < 3 and i < raw.len and raw[i] >= '0' and raw[i] <= '7') : (digits += 1) {
                        val = val * 8 + (raw[i] - '0');
                        i += 1;
                    }
                    self.pools.bytes.appendAssumeCapacity(@truncate(val));
                },
                else => {
                    self.pools.bytes.appendAssumeCapacity(esc);
                    i += 1;
                },
            }
        }
        return self.pools.bytes.items[base..];
    }

    fn decodeHexIntoPool(self: *Tokenizer, raw: []const u8) std.mem.Allocator.Error![]const u8 {
        const base = self.pools.bytes.items.len;
        try self.pools.bytes.ensureUnusedCapacity(self.pools.allocator, (raw.len + 1) / 2);
        var high: u8 = 0xFF;
        for (raw) |c| {
            const nib = hex_nibble_tbl[c];
            if (nib == 0xFF) continue;
            if (high != 0xFF) {
                self.pools.bytes.appendAssumeCapacity((high << 4) | nib);
                high = 0xFF;
            } else {
                high = nib;
            }
        }
        if (high != 0xFF) {
            self.pools.bytes.appendAssumeCapacity(high << 4);
        }
        return self.pools.bytes.items[base..];
    }

    fn unescapeNameIntoPool(self: *Tokenizer, raw: []const u8) std.mem.Allocator.Error![]const u8 {
        const base = self.pools.bytes.items.len;
        try self.pools.bytes.ensureUnusedCapacity(self.pools.allocator, raw.len);
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '#' and i + 2 < raw.len) {
                const hi = hex_nibble_tbl[raw[i + 1]];
                const lo = hex_nibble_tbl[raw[i + 2]];
                if (hi != 0xFF and lo != 0xFF) {
                    self.pools.bytes.appendAssumeCapacity((hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
            self.pools.bytes.appendAssumeCapacity(raw[i]);
            i += 1;
        }
        return self.pools.bytes.items[base..];
    }

    fn parseArray(self: *Tokenizer, depth: u16) std.mem.Allocator.Error![]const Operand {
        var inline_buf: [64]Operand = undefined;
        var inline_len: usize = 0;
        var spilled = false;
        var temp: std.ArrayListUnmanaged(Operand) = .empty;
        defer if (spilled) temp.deinit(self.pools.allocator);

        while (true) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;
            if (self.input[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            const tok = try self.nextDepth(depth);
            switch (tok) {
                .eof => break,
                .operand => |op| {
                    if (!spilled) {
                        if (inline_len < inline_buf.len) {
                            inline_buf[inline_len] = op;
                            inline_len += 1;
                        } else {
                            try temp.ensureTotalCapacity(self.pools.allocator, inline_buf.len * 2);
                            temp.appendSliceAssumeCapacity(&inline_buf);
                            temp.appendAssumeCapacity(op);
                            spilled = true;
                        }
                    } else {
                        try temp.append(self.pools.allocator, op);
                    }
                },
                .operator => {},
            }
        }

        const slice: []const Operand = if (spilled) temp.items else inline_buf[0..inline_len];
        if (slice.len == 0) return &.{};
        const base = self.pools.operands.items.len;
        try self.pools.operands.appendSlice(self.pools.allocator, slice);
        return self.pools.operands.items[base..];
    }

    fn parseInlineDict(self: *Tokenizer, depth: u16) std.mem.Allocator.Error![]const DictPair {
        var inline_buf: [16]DictPair = undefined;
        var inline_len: usize = 0;
        var spilled = false;
        var temp: std.ArrayListUnmanaged(DictPair) = .empty;
        defer if (spilled) temp.deinit(self.pools.allocator);

        while (true) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;
            if (self.pos + 1 < self.input.len and self.input[self.pos] == '>' and self.input[self.pos + 1] == '>') {
                self.pos += 2;
                break;
            }
            const key_tok = try self.nextDepth(depth);
            const key = switch (key_tok) {
                .eof => break,
                .operand => |op| op.asName() orelse continue,
                .operator => continue,
            };

            self.skipWhitespaceAndComments();
            if (self.pos + 1 < self.input.len and self.input[self.pos] == '>' and self.input[self.pos + 1] == '>') {
                self.pos += 2;
                break;
            }
            const val_tok = try self.nextDepth(depth);
            switch (val_tok) {
                .eof => break,
                .operand => |val_op| {
                    const pair = DictPair{ .key = key, .val = val_op };
                    if (!spilled) {
                        if (inline_len < inline_buf.len) {
                            inline_buf[inline_len] = pair;
                            inline_len += 1;
                        } else {
                            try temp.ensureTotalCapacity(self.pools.allocator, inline_buf.len * 2);
                            temp.appendSliceAssumeCapacity(&inline_buf);
                            temp.appendAssumeCapacity(pair);
                            spilled = true;
                        }
                    } else {
                        try temp.append(self.pools.allocator, pair);
                    }
                },
                .operator => {},
            }
        }

        const slice: []const DictPair = if (spilled) temp.items else inline_buf[0..inline_len];
        if (slice.len == 0) return &.{};
        const base = self.pools.pairs.items.len;
        try self.pools.pairs.appendSlice(self.pools.allocator, slice);
        return self.pools.pairs.items[base..];
    }

    fn skipBalancedArray(self: *Tokenizer) void {
        var level: usize = 1;
        while (self.pos < self.input.len and level > 0) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;
            switch (self.input[self.pos]) {
                '[' => {
                    level += 1;
                    self.pos += 1;
                },
                ']' => {
                    level -= 1;
                    self.pos += 1;
                },
                '(' => _ = self.scanLiteralString(),
                '<' => {
                    if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '<') {
                        self.pos += 2;
                    } else {
                        _ = self.scanHexString();
                    }
                },
                else => self.pos += 1,
            }
        }
    }

    fn skipBalancedDict(self: *Tokenizer) void {
        var level: usize = 1;
        while (self.pos < self.input.len and level > 0) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;
            if (self.pos + 1 < self.input.len and self.input[self.pos] == '<' and self.input[self.pos + 1] == '<') {
                level += 1;
                self.pos += 2;
            } else if (self.pos + 1 < self.input.len and self.input[self.pos] == '>' and self.input[self.pos + 1] == '>') {
                level -= 1;
                self.pos += 2;
            } else if (self.input[self.pos] == '(') {
                _ = self.scanLiteralString();
            } else {
                self.pos += 1;
            }
        }
    }

    /// Skips an inline image block after `BI` (`BI ... ID <binary> EI`).
    pub fn skipInlineImage(self: *Tokenizer) std.mem.Allocator.Error!void {
        _ = try self.skipInlineImageWithDims();
    }

    /// Skips an inline image block after `BI` and returns parsed `[width, height]` pixel dims (`0` if omitted).
    pub fn skipInlineImageWithDims(self: *Tokenizer) std.mem.Allocator.Error![2]u32 {
        var dims: [2]u32 = .{ 0, 0 };
        var pending_dim: enum { none, w, h } = .none;
        // Scan inline dictionary entries until `ID` operator.
        while (true) {
            const tok = try self.next();
            switch (tok) {
                .eof => return dims,
                .operator => |op| {
                    if (std.mem.eql(u8, op, "ID")) break;
                    if (std.mem.eql(u8, op, "EI")) return dims;
                    pending_dim = .none;
                },
                .operand => |op| {
                    if (pending_dim != .none) {
                        if (op.asInt()) |iv| {
                            if (iv > 0) {
                                const uv: u32 = @intCast(@min(iv, std.math.maxInt(u32)));
                                if (pending_dim == .w) dims[0] = uv else dims[1] = uv;
                            }
                        }
                        pending_dim = .none;
                    } else if (op.asName()) |nm| {
                        if (std.mem.eql(u8, nm, "W") or std.mem.eql(u8, nm, "Width")) {
                            pending_dim = .w;
                        } else if (std.mem.eql(u8, nm, "H") or std.mem.eql(u8, nm, "Height")) {
                            pending_dim = .h;
                        }
                    }
                },
            }
        }

        // ISO 32000-1 §8.9.7: single whitespace byte separates `ID` from binary image data.
        if (self.pos < self.input.len) {
            if (self.input[self.pos] == '\r' and self.pos + 1 < self.input.len and self.input[self.pos + 1] == '\n') {
                self.pos += 2;
            } else if (isWhitespace(self.input[self.pos])) {
                self.pos += 1;
            }
        }

        // Scan forward for `<ws>EI<ws|delim|eof>` that is followed by plausible PDF tokens.
        const data = self.input;
        var p = self.pos;
        var first_candidate: ?usize = null;
        var search_end: usize = data.len;
        const max_post_candidate_lookahead: usize = 4096;

        while (p + 2 <= search_end) : (p += 1) {
            if (data[p] == 'E' and data[p + 1] == 'I') {
                const prev_ok = (p == self.pos) or isWhitespace(data[p - 1]);
                const after = p + 2;
                const next_ok = (after == data.len) or isWhitespace(data[after]) or isDelimiter(data[after]);
                if (prev_ok and next_ok) {
                    if (first_candidate == null) {
                        first_candidate = after;
                        search_end = @min(data.len, after + max_post_candidate_lookahead);
                    }
                    if (looksLikePdfContentAfter(data[after..])) {
                        self.pos = after;
                        return dims;
                    }
                }
            }
        }

        self.pos = first_candidate orelse data.len;
        return dims;
    }
};

fn looksLikePdfContentAfter(tail: []const u8) bool {
    var i: usize = 0;
    while (i < tail.len and isWhitespace(tail[i])) : (i += 1) {}
    if (i >= tail.len) return true;
    const check_end = @min(tail.len, i + 16);
    for (tail[i..check_end]) |b| {
        if (b == '(' or b == '<' or b == '%') return true;
        if (b < 0x09 or (b >= 0x0E and b <= 0x1F) or b >= 0x7F) return false;
    }
    return true;
}

/// Fast inline integer & decimal parser avoiding `std.fmt.parseFloat` on common numbers.
pub inline fn parseFastNumber(slice: []const u8) ?Operand {
    if (slice.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    const c0 = slice[0];
    if (c0 == '-') {
        negative = true;
        i = 1;
    } else if (c0 == '+') {
        i = 1;
    }
    if (i >= slice.len) return null;

    // Fast path for common <= 16-byte numbers (cannot overflow u64 / 53-bit mantissa).
    if (slice.len - i <= 15) {
        var int_part: u64 = 0;
        var has_digits = false;
        while (i < slice.len) : (i += 1) {
            const c = slice[i];
            if (c >= '0' and c <= '9') {
                has_digits = true;
                int_part = int_part * 10 + (c - '0');
            } else if (c == '.') {
                i += 1;
                var frac_part: u64 = 0;
                var frac_digits: u8 = 0;
                while (i < slice.len) : (i += 1) {
                    const fc = slice[i];
                    if (fc >= '0' and fc <= '9') {
                        has_digits = true;
                        frac_part = frac_part * 10 + (fc - '0');
                        frac_digits += 1;
                    } else {
                        return null;
                    }
                }
                if (!has_digits) return null;
                const pow10 = comptime blk: {
                    var tbl: [16]f64 = undefined;
                    var p: f64 = 1.0;
                    for (&tbl) |*slot| {
                        slot.* = p;
                        p *= 10.0;
                    }
                    break :blk tbl;
                };
                const val = @as(f64, @floatFromInt(int_part)) + @as(f64, @floatFromInt(frac_part)) / pow10[frac_digits];
                return .{ .real = if (negative) -val else val };
            } else {
                return null;
            }
        }
        if (!has_digits) return null;
        const signed: i64 = @intCast(int_part);
        return .{ .int = if (negative) -signed else signed };
    }

    return parseSlowNumber(slice, i, negative);
}

fn parseSlowNumber(slice: []const u8, start_i: usize, negative: bool) ?Operand {
    var i = start_i;
    var has_digits = false;
    var has_dot = false;
    var int_part: u64 = 0;
    var frac_part: u64 = 0;
    var frac_digits: u8 = 0;
    var overflow = false;

    while (i < slice.len) : (i += 1) {
        const c = slice[i];
        if (c >= '0' and c <= '9') {
            has_digits = true;
            const d: u64 = c - '0';
            if (!has_dot) {
                if (!overflow) {
                    const mul = @mulWithOverflow(int_part, 10);
                    if (mul[1] != 0) {
                        overflow = true;
                    } else {
                        const add = @addWithOverflow(mul[0], d);
                        if (add[1] != 0) {
                            overflow = true;
                        } else {
                            int_part = add[0];
                        }
                    }
                }
            } else {
                if (frac_digits < 15) {
                    frac_part = frac_part * 10 + d;
                    frac_digits += 1;
                }
            }
        } else if (c == '.' and !has_dot) {
            has_dot = true;
        } else {
            return null;
        }
    }

    if (!has_digits) return null;

    if (!has_dot and !overflow) {
        if (negative) {
            if (int_part == (@as(u64, std.math.maxInt(i64)) + 1)) {
                return .{ .int = std.math.minInt(i64) };
            }
            if (int_part <= @as(u64, std.math.maxInt(i64))) {
                return .{ .int = -@as(i64, @intCast(int_part)) };
            }
        } else if (int_part <= @as(u64, std.math.maxInt(i64))) {
            return .{ .int = @intCast(int_part) };
        }
    }

    if (!overflow and int_part < 9_007_199_254_740_992) {
        const pow10 = comptime blk: {
            var tbl: [16]f64 = undefined;
            var p: f64 = 1.0;
            for (&tbl) |*slot| {
                slot.* = p;
                p *= 10.0;
            }
            break :blk tbl;
        };
        const val = @as(f64, @floatFromInt(int_part)) + @as(f64, @floatFromInt(frac_part)) / pow10[frac_digits];
        return .{ .real = if (negative) -val else val };
    }

    const mag = core.parsePdfFloat(slice[start_i..]) orelse return null;
    return .{ .real = if (negative) -mag else mag };
}

test "Tokenizer handles numbers, names, literal/hex strings, TJ arrays, BDC inline dicts, and BI..EI" {
    var pools = ScratchPools.init(std.testing.allocator);
    defer pools.deinit();

    const stream =
        \\BT
        \\/F1 12.5 Tf
        \\[(Hel\050lo) -250 <576F726C64>] TJ
        \\/Span << /ActualText (fi) /MCID 3 >> BDC
        \\BI /W 1 /H 1 /CS /G /BPC 8 ID
        \\X EI
        \\EMC
        \\ET
    ;

    var tok = Tokenizer.init(stream, &pools);
    try std.testing.expectEqualStrings("BT", (try tok.next()).operator);
    try std.testing.expectEqualStrings("F1", (try tok.next()).operand.asName().?);
    try std.testing.expectApproxEqAbs(@as(f64, 12.5), (try tok.next()).operand.asNumber().?, 1e-6);
    try std.testing.expectEqualStrings("Tf", (try tok.next()).operator);

    const tj_arr = (try tok.next()).operand.asArray().?;
    try std.testing.expectEqual(@as(usize, 3), tj_arr.len);
    try std.testing.expectEqualStrings("Hel(lo", tj_arr[0].asString().?);
    try std.testing.expectEqual(@as(i64, -250), tj_arr[1].asInt().?);
    try std.testing.expectEqualStrings("World", tj_arr[2].asString().?);
    try std.testing.expectEqualStrings("TJ", (try tok.next()).operator);

    try std.testing.expectEqualStrings("Span", (try tok.next()).operand.asName().?);
    const dict = (try tok.next()).operand.asDict().?;
    try std.testing.expectEqual(@as(usize, 2), dict.len);
    try std.testing.expectEqualStrings("ActualText", dict[0].key);
    try std.testing.expectEqualStrings("fi", dict[0].val.asString().?);
    try std.testing.expectEqualStrings("BDC", (try tok.next()).operator);

    try std.testing.expectEqualStrings("BI", (try tok.next()).operator);
    try tok.skipInlineImage();
    try std.testing.expectEqualStrings("EMC", (try tok.next()).operator);
    try std.testing.expectEqualStrings("ET", (try tok.next()).operator);
    try std.testing.expectEqual(Token.eof, try tok.next());
}

test "Tokenizer skipInlineImageWithDims avoids O(N^2) blowup on invalid EI tails" {
    const gpa = std.testing.allocator;
    const unit = "BI /W 1 /H 1 /BPC 8 /CS /G /F /Fl ID \x80 EI \x81\n";
    const count: usize = 16000;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.ensureTotalCapacity(gpa, unit.len * count);
    for (0..count) |_| {
        buf.appendSliceAssumeCapacity(unit);
    }

    const start_ts = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    var pools = ScratchPools.init(gpa);
    defer pools.deinit();
    var tok = Tokenizer.init(buf.items, &pools);
    var bi_count: usize = 0;

    while (true) {
        const t = try tok.next();
        switch (t) {
            .eof => break,
            .operator => |op| {
                if (std.mem.eql(u8, op, "BI")) {
                    bi_count += 1;
                    _ = try tok.skipInlineImageWithDims();
                }
            },
            .operand => {},
        }
    }
    const end_ts = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    const elapsed_ns = start_ts.durationTo(end_ts).raw.nanoseconds;
    try std.testing.expectEqual(count, bi_count);
    try std.testing.expect(elapsed_ns < 3_000_000_000);
}
