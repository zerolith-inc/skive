const std = @import("std");

/// PDF 1.7/2.0 whitespace bytes (ISO 32000-1 Table 1).
pub inline fn isWhitespace(c: u8) bool {
    return switch (c) {
        0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20 => true,
        else => false,
    };
}

/// PDF 1.7/2.0 delimiter bytes (ISO 32000-1 Table 2).
pub inline fn isDelimiter(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

pub inline fn isRegular(c: u8) bool {
    return !isWhitespace(c) and !isDelimiter(c);
}

pub inline fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub const Token = union(enum) {
    eof,
    dict_start,
    dict_end,
    array_start,
    array_end,
    int: i64,
    real: f64,
    bool_val: bool,
    null_val,
    /// Raw slice after `/` (may contain `#XX` hex escapes).
    name: []const u8,
    /// Raw slice inside `(...)` excluding outer parentheses.
    literal_string: []const u8,
    /// Raw slice inside `<...>` excluding outer angle brackets.
    hex_string: []const u8,
    /// Regular keyword token (`R`, `obj`, `endobj`, `stream`, `endstream`, `xref`, `trailer`, etc.).
    keyword: []const u8,
};

pub const LexError = error{
    UnterminatedString,
    UnterminatedHexString,
    UnexpectedToken,
};

/// Zero-allocation PDF 1.7/2.0 tokenizer over an in-memory byte slice.
pub const Lexer = struct {
    input: []const u8,
    pos: usize = 0,

    pub fn init(input: []const u8) Lexer {
        return .{ .input = input, .pos = 0 };
    }

    pub fn initAt(input: []const u8, pos: usize) Lexer {
        return .{ .input = input, .pos = @min(pos, input.len) };
    }

    pub fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (isWhitespace(c)) {
                self.pos += 1;
            } else if (c == '%') {
                self.pos += 1;
                while (self.pos < self.input.len) {
                    const ch = self.input[self.pos];
                    self.pos += 1;
                    if (ch == '\n') break;
                    if (ch == '\r') {
                        if (self.pos < self.input.len and self.input[self.pos] == '\n') {
                            self.pos += 1;
                        }
                        break;
                    }
                }
            } else {
                break;
            }
        }
    }

    /// Consumes the mandatory EOL right after a `stream` keyword (ISO 32000-1 §7.3.8.1).
    /// Tolerates trailing horizontal spaces before `\r\n` or `\n`, and bare `\r` in broken PDFs.
    pub fn consumeStreamEol(self: *Lexer) void {
        while (self.pos < self.input.len and (self.input[self.pos] == ' ' or self.input[self.pos] == '\t')) {
            self.pos += 1;
        }
        if (self.pos >= self.input.len) return;
        if (self.input[self.pos] == '\r') {
            self.pos += 1;
            if (self.pos < self.input.len and self.input[self.pos] == '\n') {
                self.pos += 1;
            }
        } else if (self.input[self.pos] == '\n') {
            self.pos += 1;
        }
    }

    pub fn peek(self: *Lexer) LexError!Token {
        const saved = self.pos;
        const tok = try self.next();
        self.pos = saved;
        return tok;
    }

    pub fn next(self: *Lexer) LexError!Token {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.input.len) return .eof;

        const c = self.input[self.pos];
        switch (c) {
            '[' => {
                self.pos += 1;
                return .array_start;
            },
            ']' => {
                self.pos += 1;
                return .array_end;
            },
            '<' => {
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '<') {
                    self.pos += 2;
                    return .dict_start;
                }
                return self.readHexString();
            },
            '>' => {
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '>') {
                    self.pos += 2;
                    return .dict_end;
                }
                // Stray single `>` in malformed PDF: consume to avoid infinite loop.
                self.pos += 1;
                return .{ .keyword = ">" };
            },
            '(' => return self.readLiteralString(),
            ')' => {
                self.pos += 1;
                return .{ .keyword = ")" };
            },
            '/' => {
                self.pos += 1;
                const start = self.pos;
                while (self.pos < self.input.len and isRegular(self.input[self.pos])) {
                    self.pos += 1;
                }
                return .{ .name = self.input[start..self.pos] };
            },
            '{', '}' => {
                const start = self.pos;
                self.pos += 1;
                return .{ .keyword = self.input[start..self.pos] };
            },
            else => return self.readNumberOrKeyword(),
        }
    }

    fn readLiteralString(self: *Lexer) LexError!Token {
        // Consume opening `(`.
        self.pos += 1;
        const start = self.pos;
        var depth: u32 = 1;

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == '\\') {
                self.pos += 1;
                if (self.pos < self.input.len) {
                    self.pos += 1;
                }
                continue;
            }
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
                if (depth == 0) {
                    const raw = self.input[start..self.pos];
                    self.pos += 1;
                    return .{ .literal_string = raw };
                }
            }
            self.pos += 1;
        }
        return error.UnterminatedString;
    }

    fn readHexString(self: *Lexer) LexError!Token {
        // Consume opening `<`.
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.input.len) {
            if (self.input[self.pos] == '>') {
                const raw = self.input[start..self.pos];
                self.pos += 1;
                return .{ .hex_string = raw };
            }
            self.pos += 1;
        }
        return error.UnterminatedHexString;
    }

    fn readNumberOrKeyword(self: *Lexer) Token {
        const start = self.pos;
        while (self.pos < self.input.len and isRegular(self.input[self.pos])) {
            self.pos += 1;
        }
        const slice = self.input[start..self.pos];

        if (parsePdfNumber(slice)) |num_tok| {
            return num_tok;
        }
        if (std.mem.eql(u8, slice, "true")) return .{ .bool_val = true };
        if (std.mem.eql(u8, slice, "false")) return .{ .bool_val = false };
        if (std.mem.eql(u8, slice, "null")) return .null_val;
        return .{ .keyword = slice };
    }
};

/// Parses a PDF integer or real token (`.5`, `-.5`, `+1`, `12.`, overflow fallback to `f64`).
pub fn parsePdfNumber(slice: []const u8) ?Token {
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
    var int_acc: u64 = 0;
    var int_overflow = false;

    while (i < slice.len) : (i += 1) {
        const c = slice[i];
        if (c >= '0' and c <= '9') {
            has_digits = true;
            if (!has_dot and !int_overflow) {
                const d: u64 = c - '0';
                const mul_res = @mulWithOverflow(int_acc, 10);
                if (mul_res[1] != 0) {
                    int_overflow = true;
                } else {
                    const add_res = @addWithOverflow(mul_res[0], d);
                    if (add_res[1] != 0) {
                        int_overflow = true;
                    } else {
                        int_acc = add_res[0];
                    }
                }
            }
        } else if (c == '.' and !has_dot) {
            has_dot = true;
        } else {
            return null;
        }
    }

    if (!has_digits) return null;

    if (!has_dot and !int_overflow) {
        if (negative) {
            if (int_acc == (@as(u64, std.math.maxInt(i64)) + 1)) {
                return .{ .int = std.math.minInt(i64) };
            }
            if (int_acc <= @as(u64, std.math.maxInt(i64))) {
                return .{ .int = -@as(i64, @intCast(int_acc)) };
            }
        } else {
            if (int_acc <= @as(u64, std.math.maxInt(i64))) {
                return .{ .int = @intCast(int_acc) };
            }
        }
    }

    // Real number or integer overflow fallback to f64.
    const val = std.fmt.parseFloat(f64, slice) catch return null;
    if (std.math.isNan(val)) return null;
    return .{ .real = val };
}

/// Unescapes `#XX` hex sequences inside a PDF name.
/// Returns `raw` directly (zero-copy) if no `#` escape is present.
pub fn unescapeName(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '#' and i + 2 < raw.len) {
            if (hexVal(raw[i + 1])) |hi| {
                if (hexVal(raw[i + 2])) |lo| {
                    out.appendAssumeCapacity((hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
        }
        out.appendAssumeCapacity(raw[i]);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

/// Unescapes a PDF literal string (ISO 32000-1 §7.3.4.2).
/// Returns `raw` directly (zero-copy) when no `\` or `\r` exists.
pub fn unescapeLiteralString(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, raw, "\\\r") == null) return raw;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\r') {
            out.appendAssumeCapacity('\n');
            i += 1;
            if (i < raw.len and raw[i] == '\n') i += 1;
            continue;
        }
        if (c != '\\') {
            out.appendAssumeCapacity(c);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) break;

        const esc = raw[i];
        switch (esc) {
            'n' => {
                out.appendAssumeCapacity('\n');
                i += 1;
            },
            'r' => {
                out.appendAssumeCapacity('\r');
                i += 1;
            },
            't' => {
                out.appendAssumeCapacity('\t');
                i += 1;
            },
            'b' => {
                out.appendAssumeCapacity(0x08);
                i += 1;
            },
            'f' => {
                out.appendAssumeCapacity(0x0C);
                i += 1;
            },
            '(', ')', '\\' => {
                out.appendAssumeCapacity(esc);
                i += 1;
            },
            '\r' => {
                // Line continuation `\\\r\n` or `\\\r`.
                i += 1;
                if (i < raw.len and raw[i] == '\n') i += 1;
            },
            '\n' => {
                // Line continuation `\\\n`.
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
                out.appendAssumeCapacity(@truncate(val));
            },
            else => {
                // Spec §7.3.4.2: reverse solidus before any other character is ignored.
                out.appendAssumeCapacity(esc);
                i += 1;
            },
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// Decodes a PDF hex string `<...>` ignoring whitespace and padding an odd trailing nibble with `0`.
pub fn decodeHexString(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, (raw.len + 1) / 2);

    var high: ?u8 = null;
    for (raw) |c| {
        if (isWhitespace(c)) continue;
        const nib = hexVal(c) orelse continue;
        if (high) |h| {
            out.appendAssumeCapacity((h << 4) | nib);
            high = null;
        } else {
            high = nib;
        }
    }
    if (high) |h| {
        out.appendAssumeCapacity(h << 4);
    }
    return try out.toOwnedSlice(allocator);
}

// =============================================================================
// Unit tests
// =============================================================================

test "Lexer handles whitespace, comments, numbers, and overflow to real" {
    const src =
        \\% comment line
        \\  +1 -42 .5 -.5 +.25 10. 99999999999999999999999 true false null
    ;
    var lex = Lexer.init(src);
    try std.testing.expectEqual(Token{ .int = 1 }, try lex.next());
    try std.testing.expectEqual(Token{ .int = -42 }, try lex.next());
    try std.testing.expectEqual(Token{ .real = 0.5 }, try lex.next());
    try std.testing.expectEqual(Token{ .real = -0.5 }, try lex.next());
    try std.testing.expectEqual(Token{ .real = 0.25 }, try lex.next());
    try std.testing.expectEqual(Token{ .real = 10.0 }, try lex.next());

    const big = try lex.next();
    switch (big) {
        .real => |v| try std.testing.expect(v > 1e20),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Token{ .bool_val = true }, try lex.next());
    try std.testing.expectEqual(Token{ .bool_val = false }, try lex.next());
    try std.testing.expectEqual(Token.null_val, try lex.next());
    try std.testing.expectEqual(Token.eof, try lex.next());
}

test "Lexer and unescape handle #XX names, nested parens, octal, continuations, and odd hex" {
    var lex = Lexer.init("/A#20B#23C (hello (nested \\(escaped\\)) \\101\\\r\nworld) <48 65 6C 6>");

    const name_tok = try lex.next();
    const unescaped_name = try unescapeName(std.testing.allocator, name_tok.name);
    defer std.testing.allocator.free(unescaped_name);
    try std.testing.expectEqualStrings("A B#C", unescaped_name);

    const lit_tok = try lex.next();
    const unescaped_lit = try unescapeLiteralString(std.testing.allocator, lit_tok.literal_string);
    defer std.testing.allocator.free(unescaped_lit);
    try std.testing.expectEqualStrings("hello (nested (escaped)) Aworld", unescaped_lit);

    const hex_tok = try lex.next();
    const decoded_hex = try decodeHexString(std.testing.allocator, hex_tok.hex_string);
    defer std.testing.allocator.free(decoded_hex);
    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x65, 0x6C, 0x60 }, decoded_hex);
}

test "Lexer zero-copy fast paths for plain names and literal strings" {
    const raw_name = "FlateDecode";
    const name_out = try unescapeName(std.testing.allocator, raw_name);
    try std.testing.expectEqual(raw_name.ptr, name_out.ptr);

    const raw_lit = "plain ascii (nested)";
    const lit_out = try unescapeLiteralString(std.testing.allocator, raw_lit);
    try std.testing.expectEqual(raw_lit.ptr, lit_out.ptr);
}
