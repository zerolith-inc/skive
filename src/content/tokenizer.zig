const std = @import("std");
const core = @import("../core/core.zig");

const isWhitespace = core.lexer.isWhitespace;
const isDelimiter = core.lexer.isDelimiter;
const hexVal = core.lexer.hexVal;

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

    pub fn skipWhitespaceAndComments(self: *Tokenizer) void {
        const data = self.input;
        var p = self.pos;
        while (p < data.len) {
            const c = data[p];
            if (isWhitespace(c)) {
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
        if (self.pos >= self.input.len) return .eof;

        const c = self.input[self.pos];
        switch (c) {
            '(' => {
                const raw = self.scanLiteralString();
                const s = try self.unescapeLiteralIntoPool(raw);
                return .{ .operand = .{ .string = s } };
            },
            '<' => {
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '<') {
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
                if (self.pos < self.input.len and self.input[self.pos] == '>') self.pos += 1;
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
                const raw = self.scanName();
                const name = try self.unescapeNameIntoPool(raw);
                return .{ .operand = .{ .name = name } };
            },
            '{', '}' => {
                // Unexpected PostScript brace delimiter: skip tolerantly.
                self.pos += 1;
                return self.nextDepth(depth);
            },
            ')' => {
                self.pos += 1;
                return self.nextDepth(depth);
            },
            else => {
                const start = self.pos;
                self.pos += 1;
                while (self.pos < self.input.len and !isWhitespace(self.input[self.pos]) and !isDelimiter(self.input[self.pos])) {
                    self.pos += 1;
                }
                const word = self.input[start..self.pos];
                if (parseFastNumber(word)) |num_op| {
                    return .{ .operand = num_op };
                }
                if (std.mem.eql(u8, word, "true")) return .{ .operand = .{ .bool_val = true } };
                if (std.mem.eql(u8, word, "false")) return .{ .operand = .{ .bool_val = false } };
                if (std.mem.eql(u8, word, "null")) return .{ .operand = .null_val };
                return .{ .operator = word };
            },
        }
    }

    fn scanLiteralString(self: *Tokenizer) []const u8 {
        self.pos += 1; // skip '('
        const start = self.pos;
        var paren_depth: usize = 1;
        while (self.pos < self.input.len) {
            const ch = self.input[self.pos];
            if (ch == '\\') {
                self.pos += 1;
                if (self.pos < self.input.len) self.pos += 1;
            } else if (ch == '(') {
                paren_depth += 1;
                self.pos += 1;
            } else if (ch == ')') {
                paren_depth -= 1;
                if (paren_depth == 0) {
                    const end = self.pos;
                    self.pos += 1;
                    return self.input[start..end];
                }
                self.pos += 1;
            } else {
                self.pos += 1;
            }
        }
        return self.input[start..self.pos];
    }

    fn scanHexString(self: *Tokenizer) []const u8 {
        self.pos += 1; // skip '<'
        const start = self.pos;
        while (self.pos < self.input.len) {
            if (self.input[self.pos] == '>') {
                const end = self.pos;
                self.pos += 1;
                return self.input[start..end];
            }
            self.pos += 1;
        }
        return self.input[start..self.pos];
    }

    fn scanName(self: *Tokenizer) []const u8 {
        self.pos += 1; // skip '/'
        const start = self.pos;
        while (self.pos < self.input.len and !isWhitespace(self.input[self.pos]) and !isDelimiter(self.input[self.pos])) {
            self.pos += 1;
        }
        return self.input[start..self.pos];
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
        var high: ?u8 = null;
        for (raw) |c| {
            if (isWhitespace(c)) continue;
            const nib = hexVal(c) orelse continue;
            if (high) |h| {
                self.pools.bytes.appendAssumeCapacity((h << 4) | nib);
                high = null;
            } else {
                high = nib;
            }
        }
        if (high) |h| {
            self.pools.bytes.appendAssumeCapacity(h << 4);
        }
        return self.pools.bytes.items[base..];
    }

    fn unescapeNameIntoPool(self: *Tokenizer, raw: []const u8) std.mem.Allocator.Error![]const u8 {
        if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
        const base = self.pools.bytes.items.len;
        try self.pools.bytes.ensureUnusedCapacity(self.pools.allocator, raw.len);
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '#' and i + 2 < raw.len) {
                if (hexVal(raw[i + 1])) |hi| {
                    if (hexVal(raw[i + 2])) |lo| {
                        self.pools.bytes.appendAssumeCapacity((hi << 4) | lo);
                        i += 3;
                        continue;
                    }
                }
            }
            self.pools.bytes.appendAssumeCapacity(raw[i]);
            i += 1;
        }
        return self.pools.bytes.items[base..];
    }

    fn parseArray(self: *Tokenizer, depth: u16) std.mem.Allocator.Error![]const Operand {
        var temp: std.ArrayListUnmanaged(Operand) = .empty;
        defer temp.deinit(self.pools.allocator);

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
                .operand => |op| try temp.append(self.pools.allocator, op),
                .operator => {},
            }
        }

        if (temp.items.len == 0) return &.{};
        const base = self.pools.operands.items.len;
        try self.pools.operands.appendSlice(self.pools.allocator, temp.items);
        return self.pools.operands.items[base..];
    }

    fn parseInlineDict(self: *Tokenizer, depth: u16) std.mem.Allocator.Error![]const DictPair {
        var temp: std.ArrayListUnmanaged(DictPair) = .empty;
        defer temp.deinit(self.pools.allocator);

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
                .operand => |val_op| try temp.append(self.pools.allocator, .{ .key = key, .val = val_op }),
                .operator => {},
            }
        }

        if (temp.items.len == 0) return &.{};
        const base = self.pools.pairs.items.len;
        try self.pools.pairs.appendSlice(self.pools.allocator, temp.items);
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
        // Scan inline dictionary entries until `ID` operator.
        while (true) {
            const tok = try self.next();
            switch (tok) {
                .eof => return,
                .operator => |op| {
                    if (std.mem.eql(u8, op, "ID")) break;
                    if (std.mem.eql(u8, op, "EI")) return;
                },
                .operand => {},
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

        while (p + 2 <= data.len) : (p += 1) {
            if (data[p] == 'E' and data[p + 1] == 'I') {
                const prev_ok = (p == self.pos) or isWhitespace(data[p - 1]);
                const after = p + 2;
                const next_ok = (after == data.len) or isWhitespace(data[after]) or isDelimiter(data[after]);
                if (prev_ok and next_ok) {
                    if (first_candidate == null) first_candidate = after;
                    if (looksLikePdfContentAfter(data[after..])) {
                        self.pos = after;
                        return;
                    }
                }
            }
        }

        self.pos = first_candidate orelse data.len;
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
pub fn parseFastNumber(slice: []const u8) ?Operand {
    if (slice.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    if (slice[i] == '+') {
        i += 1;
    } else if (slice[i] == '-') {
        negative = true;
        i += 1;
    }
    if (i >= slice.len) return null;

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

    const parsed = std.fmt.parseFloat(f64, slice) catch return null;
    if (std.math.isNan(parsed)) return null;
    return .{ .real = parsed };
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
