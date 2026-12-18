const std = @import("std");
const types = @import("types.zig");
const lexer_mod = @import("lexer.zig");

const Lexer = lexer_mod.Lexer;
const Token = lexer_mod.Token;
const Value = types.Value;
const DictEntry = types.DictEntry;
const DictView = types.DictView;
const StreamRef = types.StreamRef;
const NameId = types.NameId;
const NameTable = types.NameTable;
const ObjRef = types.ObjRef;
const ByteSource = types.ByteSource;
const Decryptor = types.Decryptor;

pub const default_max_depth: u16 = 64;

pub const ParseError = error{
    UnexpectedEof,
    UnexpectedToken,
    InvalidDictKey,
    InvalidIndirectObject,
    MaxDepthExceeded,
    OutOfMemory,
} || lexer_mod.LexError;

/// Optional callback to resolve an indirect `/Length` reference while parsing a stream.
pub const LengthResolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, ref: ObjRef) anyerror!?u64,
};

pub const ParseContext = struct {
    allocator: std.mem.Allocator,
    names: *NameTable,
    max_depth: u16 = default_max_depth,
    /// Absolute byte offset in `source` corresponding to `lexer.input[0]`.
    base_offset: u64 = 0,
    /// Optional underlying `ByteSource` for O(1) `endstream` verification across large/paged streams.
    source: ?ByteSource = null,
    /// Optional indirect `/Length` resolver.
    length_resolver: ?LengthResolver = null,
    /// Optional string decryptor; must be `null` when parsing inside an `/ObjStm` to prevent double decryption.
    decryptor: ?Decryptor = null,
    /// Current enclosing indirect object reference (needed by `decryptor`).
    current_obj_ref: ?ObjRef = null,
    /// When true, copy unescaped literal strings into `allocator` instead of borrowing `lexer.input`.
    copy_strings: bool = false,
    /// When true, `lexer.input` is a prefix window of a larger paged source; boundary truncation
    /// signals `error.UnexpectedEof` so the caller can grow the window and retry.
    truncated_window: bool = false,
};

pub const ParsedIndirectObject = struct {
    ref: ObjRef,
    value: Value,
};

/// Parses a single PDF value starting at the lexer's current position.
pub fn parseValue(lexer: *Lexer, ctx: *ParseContext) ParseError!Value {
    return parseValueDepth(lexer, ctx, 0);
}

fn parseValueDepth(lexer: *Lexer, ctx: *ParseContext, depth: u16) ParseError!Value {
    if (depth >= ctx.max_depth) return error.MaxDepthExceeded;

    const tok = try lexer.next();
    return parseValueFromToken(lexer, ctx, tok, depth);
}

fn parseValueFromToken(
    lexer: *Lexer,
    ctx: *ParseContext,
    tok: Token,
    depth: u16,
) ParseError!Value {
    switch (tok) {
        .eof => return error.UnexpectedEof,
        .null_val => return .null_val,
        .bool_val => |b| return .{ .bool_val = b },
        .real => |r| return .{ .real = r },
        .int => |n| {
            // Look ahead for indirect reference `N G R`.
            if (n >= 0 and n <= std.math.maxInt(u32)) {
                const saved_pos = lexer.pos;
                if (lexer.next()) |tok2| {
                    switch (tok2) {
                        .int => |g| {
                            if (g >= 0 and g <= std.math.maxInt(u16)) {
                                if (lexer.next()) |tok3| {
                                    switch (tok3) {
                                        .keyword => |kw| {
                                            if (std.mem.eql(u8, kw, "R")) {
                                                return .{
                                                    .indirect = ObjRef.init(@intCast(n), @intCast(g)),
                                                };
                                            }
                                        },
                                        else => {},
                                    }
                                } else |_| {}
                            }
                        },
                        else => {},
                    }
                } else |_| {}
                lexer.pos = saved_pos;
            }
            return .{ .int = n };
        },
        .name => |raw| {
            const unescaped = try lexer_mod.unescapeName(ctx.allocator, raw);
            const id = try ctx.names.intern(unescaped);
            return .{ .name = id };
        },
        .literal_string => |raw| {
            const unescaped = try lexer_mod.unescapeLiteralString(ctx.allocator, raw);
            const owned: []const u8 = if (ctx.copy_strings and unescaped.ptr == raw.ptr)
                (if (unescaped.len == 0) "" else try ctx.allocator.dupe(u8, unescaped))
            else
                unescaped;
            const final_bytes = try maybeDecryptString(ctx, owned);
            return .{ .string = .{ .bytes = final_bytes, .is_hex = false } };
        },
        .hex_string => |raw| {
            const decoded = try lexer_mod.decodeHexString(ctx.allocator, raw);
            const final_bytes = try maybeDecryptString(ctx, decoded);
            return .{ .string = .{ .bytes = final_bytes, .is_hex = true } };
        },
        .array_start => return parseArray(lexer, ctx, depth + 1),
        .dict_start => return parseDict(lexer, ctx, depth + 1),
        .array_end, .dict_end, .keyword => return error.UnexpectedToken,
    }
}

fn maybeDecryptString(ctx: *ParseContext, bytes: []const u8) ParseError![]const u8 {
    const dec = ctx.decryptor orelse return bytes;
    const ref = ctx.current_obj_ref orelse return bytes;
    if (dec.encrypt_obj_ref) |enc_ref| {
        if (ObjRef.eql(ref, enc_ref)) return bytes;
    }
    return dec.decrypt_string(dec.ctx, ctx.allocator, ref, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return bytes,
    };
}

fn parseArray(lexer: *Lexer, ctx: *ParseContext, depth: u16) ParseError!Value {
    if (depth >= ctx.max_depth) return error.MaxDepthExceeded;

    var items: std.ArrayListUnmanaged(Value) = .empty;
    errdefer items.deinit(ctx.allocator);

    while (true) {
        const tok = try lexer.next();
        switch (tok) {
            .array_end => break,
            .eof => return error.UnexpectedEof,
            .keyword, .dict_end => continue,
            else => {
                const val = try parseValueFromToken(lexer, ctx, tok, depth);
                try items.append(ctx.allocator, val);
            },
        }
    }

    return .{ .array = try items.toOwnedSlice(ctx.allocator) };
}

fn parseDict(lexer: *Lexer, ctx: *ParseContext, depth: u16) ParseError!Value {
    if (depth >= ctx.max_depth) return error.MaxDepthExceeded;

    var entries: std.ArrayListUnmanaged(DictEntry) = .empty;
    errdefer entries.deinit(ctx.allocator);

    while (true) {
        const key_tok = try lexer.next();
        switch (key_tok) {
            .dict_end => break,
            .eof => return error.UnexpectedEof,
            .name => |raw_key| {
                const unescaped = try lexer_mod.unescapeName(ctx.allocator, raw_key);
                const key_id = try ctx.names.intern(unescaped);

                // Peek in case of malformed trailing key with no value before `>>`.
                const val_tok = try lexer.next();
                if (val_tok == .dict_end) {
                    try entries.append(ctx.allocator, .{ .key = key_id, .val = .null_val });
                    break;
                }
                if (val_tok == .eof) return error.UnexpectedEof;
                const val = switch (val_tok) {
                    .array_end, .keyword => Value.null_val,
                    else => try parseValueFromToken(lexer, ctx, val_tok, depth),
                };
                try entries.append(ctx.allocator, .{ .key = key_id, .val = val });
            },
            .dict_start, .array_start => {
                // Tolerate stray nested container in key position so remaining valid entries survive.
                _ = parseValueFromToken(lexer, ctx, key_tok, depth) catch |err| switch (err) {
                    error.OutOfMemory, error.MaxDepthExceeded, error.UnexpectedEof => return err,
                    else => {},
                };
            },
            else => continue,
        }
    }

    const slice = try entries.toOwnedSlice(ctx.allocator);
    const sorted = sortAndDedupDictEntries(slice);
    return .{ .dict = .{ .entries = sorted } };
}

/// Sorts dictionary entries by `NameId` ascending and deduplicates repeated keys (last-writer-wins).
pub fn sortAndDedupDictEntries(entries: []DictEntry) []DictEntry {
    if (entries.len <= 1) return entries;

    // Insertion sort preserves relative order of equal keys (stable), so last occurrence wins!
    var i: usize = 1;
    while (i < entries.len) : (i += 1) {
        const key_entry = entries[i];
        const key_ord = @intFromEnum(key_entry.key);
        var j: usize = i;
        while (j > 0 and @intFromEnum(entries[j - 1].key) > key_ord) : (j -= 1) {
            entries[j] = entries[j - 1];
        }
        entries[j] = key_entry;
    }

    // Deduplicate in-place keeping the last value for duplicate keys.
    var out_idx: usize = 0;
    for (entries) |e| {
        if (out_idx > 0 and entries[out_idx - 1].key == e.key) {
            entries[out_idx - 1].val = e.val;
        } else {
            entries[out_idx] = e;
            out_idx += 1;
        }
    }
    return entries[0..out_idx];
}

/// Parses a top-level indirect object definition: `N G obj <value> [stream ... endstream] endobj`.
pub fn parseIndirectObject(lexer: *Lexer, ctx: *ParseContext) ParseError!ParsedIndirectObject {
    const num_tok = try lexer.next();
    const num_i64 = switch (num_tok) {
        .int => |v| v,
        else => return error.InvalidIndirectObject,
    };
    if (num_i64 < 0 or num_i64 > std.math.maxInt(u32)) return error.InvalidIndirectObject;

    const gen_tok = try lexer.next();
    const gen_i64 = switch (gen_tok) {
        .int => |v| v,
        else => return error.InvalidIndirectObject,
    };
    if (gen_i64 < 0 or gen_i64 > std.math.maxInt(u16)) return error.InvalidIndirectObject;

    const obj_kw = try lexer.next();
    switch (obj_kw) {
        .keyword => |kw| if (!std.mem.eql(u8, kw, "obj")) return error.InvalidIndirectObject,
        else => return error.InvalidIndirectObject,
    }

    const ref = ObjRef.init(@intCast(num_i64), @intCast(gen_i64));
    const prev_ref = ctx.current_obj_ref;
    ctx.current_obj_ref = ref;
    defer ctx.current_obj_ref = prev_ref;

    // Handle empty object `N G obj endobj`.
    const next_tok = try lexer.peek();
    switch (next_tok) {
        .keyword => |kw| {
            if (std.mem.eql(u8, kw, "endobj")) {
                _ = try lexer.next();
                return .{ .ref = ref, .value = .null_val };
            }
        },
        else => {},
    }

    const val = try parseValue(lexer, ctx);

    // Check for `stream` immediately following a dictionary.
    if (val == .dict) {
        const saved = lexer.pos;
        if (lexer.next()) |after_tok| {
            switch (after_tok) {
                .eof => {
                    if (ctx.truncated_window) return error.UnexpectedEof;
                },
                .keyword => |kw| {
                    if (std.mem.eql(u8, kw, "stream")) {
                        if (ctx.truncated_window and lexer.pos >= lexer.input.len) return error.UnexpectedEof;
                        lexer.consumeStreamEol();
                        if (ctx.truncated_window and lexer.pos >= lexer.input.len) return error.UnexpectedEof;
                        const stream_rel_start = lexer.pos;
                        const stream_abs_start = ctx.base_offset + stream_rel_start;
                        const stream_len = try resolveStreamLength(lexer, ctx, val.dict, stream_rel_start, stream_abs_start);
                        return .{
                            .ref = ref,
                            .value = .{
                                .stream = StreamRef{
                                    .dict = val.dict,
                                    .data_offset = stream_abs_start,
                                    .data_len = stream_len,
                                    .obj_ref = ref,
                                },
                            },
                        };
                    }
                    if (std.mem.eql(u8, kw, "endobj")) {
                        return .{ .ref = ref, .value = val };
                    }
                    if (ctx.truncated_window and lexer.pos >= lexer.input.len) return error.UnexpectedEof;
                },
                else => {
                    if (ctx.truncated_window and lexer.pos >= lexer.input.len) return error.UnexpectedEof;
                },
            }
        } else |err| {
            if (ctx.truncated_window) return err;
        }
        lexer.pos = saved;
    } else if (ctx.truncated_window and lexer.pos >= lexer.input.len) {
        return error.UnexpectedEof;
    }

    return .{ .ref = ref, .value = val };
}

fn resolveStreamLength(
    lexer: *const Lexer,
    ctx: *const ParseContext,
    dict: DictView,
    stream_rel_start: usize,
    stream_abs_start: u64,
) ParseError!u64 {
    var candidate_len: ?u64 = null;
    if (dict.get(.Length)) |len_val| {
        switch (len_val) {
            .int => |n| {
                if (n >= 0) candidate_len = @intCast(n);
            },
            .indirect => |len_ref| {
                if (ctx.length_resolver) |resolver| {
                    if (resolver.resolve(resolver.ctx, len_ref)) |maybe_len| {
                        candidate_len = maybe_len;
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    // O(1) verification of `/Length` at `stream_abs_start + candidate_len`.
    if (candidate_len) |cand| {
        if (verifyEndstreamAt(lexer, ctx, stream_rel_start, stream_abs_start, cand)) {
            return cand;
        }
    }

    // Fallback forward scan for `endstream`.
    return scanForEndstream(lexer, ctx, stream_rel_start, stream_abs_start);
}

fn verifyEndstreamAt(
    lexer: *const Lexer,
    ctx: *const ParseContext,
    stream_rel_start: usize,
    stream_abs_start: u64,
    cand_len: u64,
) bool {
    if (ctx.source) |src| {
        const end_off = std.math.add(u64, stream_abs_start, cand_len) catch return false;
        if (end_off > src.len()) return false;
        var probe: [32]u8 = undefined;
        const got = src.readRange(end_off, &probe) catch return false;
        return startsWithEndstreamAfterWs(probe[0..got]);
    } else {
        const end_rel = std.math.add(usize, stream_rel_start, std.math.cast(usize, cand_len) orelse return false) catch return false;
        if (end_rel > lexer.input.len) return false;
        return startsWithEndstreamAfterWs(lexer.input[end_rel..]);
    }
}

fn startsWithEndstreamAfterWs(slice: []const u8) bool {
    var i: usize = 0;
    while (i < slice.len and lexer_mod.isWhitespace(slice[i])) : (i += 1) {}
    const kw = "endstream";
    if (slice.len - i < kw.len) return false;
    if (!std.mem.eql(u8, slice[i .. i + kw.len], kw)) return false;
    const after = i + kw.len;
    if (after == slice.len) return true;
    return lexer_mod.isWhitespace(slice[after]) or lexer_mod.isDelimiter(slice[after]);
}

fn trimSingleTrailingEol(data: []const u8) usize {
    var len = data.len;
    if (len >= 2 and data[len - 2] == '\r' and data[len - 1] == '\n') {
        len -= 2;
    } else if (len >= 1 and (data[len - 1] == '\n' or data[len - 1] == '\r')) {
        len -= 1;
    }
    return len;
}

fn scanForEndstream(
    lexer: *const Lexer,
    ctx: *const ParseContext,
    stream_rel_start: usize,
    stream_abs_start: u64,
) u64 {
    const marker = "endstream";

    if (ctx.source) |src| {
        switch (src) {
            .memory => |mem| {
                if (stream_abs_start >= mem.len) return 0;
                const start: usize = @intCast(stream_abs_start);
                const tail = mem[start..];
                if (std.mem.indexOf(u8, tail, marker)) |idx| {
                    return trimSingleTrailingEol(tail[0..idx]);
                }
                if (std.mem.indexOf(u8, tail, "endobj")) |idx| {
                    return trimSingleTrailingEol(tail[0..idx]);
                }
                return tail.len;
            },
            .paged => {
                // Chunked scan over paged ByteSource with 16-byte overlap so `endstream` is never split.
                const chunk_size: usize = 16 * 1024;
                const overlap: usize = 16;
                var buf: [chunk_size + overlap]u8 = undefined;
                var file_pos: u64 = stream_abs_start;
                var prev_tail_len: usize = 0;
                const total_len = src.len();

                while (file_pos < total_len) {
                    const got = src.readRange(file_pos, buf[prev_tail_len .. prev_tail_len + chunk_size]) catch break;
                    if (got == 0) break;
                    const window = buf[0 .. prev_tail_len + got];
                    if (std.mem.indexOf(u8, window, marker)) |idx| {
                        const match_abs = file_pos - prev_tail_len + idx;
                        var raw_len = match_abs - stream_abs_start;
                        // Trim single preceding EOL if present.
                        if (raw_len >= 2 and idx >= 2 and window[idx - 2] == '\r' and window[idx - 1] == '\n') {
                            raw_len -= 2;
                        } else if (raw_len >= 1 and idx >= 1 and (window[idx - 1] == '\n' or window[idx - 1] == '\r')) {
                            raw_len -= 1;
                        }
                        return raw_len;
                    }
                    file_pos += got;
                    const keep = @min(overlap, window.len);
                    std.mem.copyForwards(u8, buf[0..keep], window[window.len - keep .. window.len]);
                    prev_tail_len = keep;
                }
                return total_len -| stream_abs_start;
            },
        }
    }

    const tail = lexer.input[stream_rel_start..];
    if (std.mem.indexOf(u8, tail, marker)) |idx| {
        return trimSingleTrailingEol(tail[0..idx]);
    }
    if (std.mem.indexOf(u8, tail, "endobj")) |idx| {
        return trimSingleTrailingEol(tail[0..idx]);
    }
    return tail.len;
}

// =============================================================================
// Unit tests
// =============================================================================

test "Parser parses dicts (sorted + dedup), arrays, indirect refs, and nested structures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    var ctx = ParseContext{
        .allocator = arena.allocator(),
        .names = &names,
    };

    const src =
        \\<< /Size 10 /Root 1 0 R /Type /Catalog /Size 25 /MediaBox [0 0 612 792] /Custom#20Key (hi \(there\)) /Hex <41424> >>
    ;
    var lex = Lexer.init(src);
    const val = try parseValue(&lex, &ctx);

    const dict = val.asDict().?;
    // Duplicate /Size: last value (25) wins.
    try std.testing.expectEqual(@as(i64, 25), dict.getInt(.Size).?);
    try std.testing.expectEqual(NameId.Catalog, blk: {
        const id = try names.intern("Catalog");
        break :blk id;
    });
    _ = dict.getName(.Type).?;
    try std.testing.expect(ObjRef.eql(ObjRef.init(1, 0), dict.getRef(.Root).?));

    const mb = dict.getArray(.MediaBox).?;
    try std.testing.expectEqual(@as(usize, 4), mb.len);
    try std.testing.expectEqual(@as(i64, 612), mb[2].asInt().?);

    const custom_id = names.lookup("Custom Key").?;
    try std.testing.expectEqualStrings("hi (there)", dict.getString(custom_id).?.bytes);

    const hex_id = names.lookup("Hex").?;
    try std.testing.expectEqualSlices(u8, &.{ 0x41, 0x42, 0x40 }, dict.getString(hex_id).?.bytes);
}

test "Parser enforces recursion depth limit against deeply nested arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    var ctx = ParseContext{
        .allocator = arena.allocator(),
        .names = &names,
        .max_depth = 16,
    };

    const deep = "[" ** 32 ++ "]" ** 32;
    var lex = Lexer.init(deep);
    try std.testing.expectError(error.MaxDepthExceeded, parseValue(&lex, &ctx));
}

test "Parser handles streams with valid /Length, wrong /Length fallback, and indirect /Length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    // 1. Valid /Length with \r\n after `stream`, even when payload contains "endstream" inside!
    const valid_pdf = "5 0 obj\n<< /Length 15 >>\nstream\r\nabcendstreamxyz\r\nendstream\nendobj\n";
    var ctx = ParseContext{
        .allocator = arena.allocator(),
        .names = &names,
        .source = ByteSource.fromMemory(valid_pdf),
    };
    var lex1 = Lexer.init(valid_pdf);
    const obj1 = try parseIndirectObject(&lex1, &ctx);
    const st1 = obj1.value.asStream().?;
    try std.testing.expectEqual(@as(u64, 15), st1.data_len);
    try std.testing.expectEqualStrings(
        "abcendstreamxyz",
        valid_pdf[@intCast(st1.data_offset)..@intCast(st1.data_offset + st1.data_len)],
    );

    // 2. Broken /Length (says 2, real payload is 11 bytes "hello world"): falls back to forward scan!
    const bad_len_pdf = "6 0 obj\n<< /Length 2 >>\nstream\nhello world\nendstream\nendobj\n";
    ctx.source = ByteSource.fromMemory(bad_len_pdf);
    var lex2 = Lexer.init(bad_len_pdf);
    const obj2 = try parseIndirectObject(&lex2, &ctx);
    const st2 = obj2.value.asStream().?;
    try std.testing.expectEqual(@as(u64, 11), st2.data_len);
    try std.testing.expectEqualStrings(
        "hello world",
        bad_len_pdf[@intCast(st2.data_offset)..@intCast(st2.data_offset + st2.data_len)],
    );

    // 3. Indirect /Length resolved via callback.
    const MockResolver = struct {
        fn resolve(_: *anyopaque, ref: ObjRef) anyerror!?u64 {
            if (ref.num == 99 and ref.gen == 0) return 5;
            return null;
        }
    };
    var dummy: u8 = 0;
    const ind_len_pdf = "7 0 obj\n<< /Length 99 0 R >>\nstream\n12345\nendstream\nendobj\n";
    ctx.source = ByteSource.fromMemory(ind_len_pdf);
    ctx.length_resolver = .{ .ctx = &dummy, .resolve = MockResolver.resolve };
    var lex3 = Lexer.init(ind_len_pdf);
    const obj3 = try parseIndirectObject(&lex3, &ctx);
    const st3 = obj3.value.asStream().?;
    try std.testing.expectEqual(@as(u64, 5), st3.data_len);
    try std.testing.expectEqualStrings(
        "12345",
        ind_len_pdf[@intCast(st3.data_offset)..@intCast(st3.data_offset + st3.data_len)],
    );
}

test "Parser tolerates stray non-name tokens in dicts and stray keywords in arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    var ctx = ParseContext{
        .allocator = arena.allocator(),
        .names = &names,
    };

    // Mirrors 15390.fuzz catalog dict: `/N/RCames << /Dests 107 0 R >>` where `<< ... >>` appears in key position.
    const malformed_dict = "<< /Type /Catalog /Pages 3 0 R /N/RCames << /Dests 107 0 R >> /Count 5 >>";
    var lex1 = Lexer.init(malformed_dict);
    const val1 = try parseValue(&lex1, &ctx);
    const d1 = val1.asDict().?;
    try std.testing.expectEqual(NameId.Catalog, d1.getName(.Type).?);
    try std.testing.expect(ObjRef.eql(ObjRef.init(3, 0), d1.getRef(.Pages).?));
    try std.testing.expectEqual(@as(i64, 5), d1.getInt(.Count).?);

    // Mirrors 15390.fuzz `/Kids` array with stray keyword `OF`.
    const malformed_arr = "[ 6 0 R 7 0 R OF 33 0 R ]";
    var lex2 = Lexer.init(malformed_arr);
    const val2 = try parseValue(&lex2, &ctx);
    const arr = val2.asArray().?;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expect(ObjRef.eql(ObjRef.init(6, 0), arr[0].asRef().?));
    try std.testing.expect(ObjRef.eql(ObjRef.init(7, 0), arr[1].asRef().?));
    try std.testing.expect(ObjRef.eql(ObjRef.init(33, 0), arr[2].asRef().?));
}
