const std = @import("std");
const types = @import("types.zig");
const lexer_mod = @import("lexer.zig");
const parser_mod = @import("parser.zig");

const ByteSource = types.ByteSource;
const ByteView = types.ByteView;
const DictEntry = types.DictEntry;
const DictView = types.DictView;
const NameId = types.NameId;
const NameTable = types.NameTable;
const ObjRef = types.ObjRef;
const StreamDecoder = types.StreamDecoder;
const Value = types.Value;
const Version = types.Version;
const VisitedSet = types.VisitedSet;
const XRefEntry = types.XRefEntry;
const Lexer = lexer_mod.Lexer;

pub const max_header_scan_bytes: usize = 1024;
pub const max_startxref_tail_bytes: usize = 4096;
pub const max_prev_chain_depth: usize = 64;
pub const default_max_objects: u32 = 2_000_000;

pub const HeaderInfo = struct {
    version: Version,
    header_offset: u64,
};

pub const XRefOptions = struct {
    stream_decoder: ?StreamDecoder = null,
    max_objects: u32 = default_max_objects,
};

pub const XRefResult = struct {
    entries: []XRefEntry,
    trailer: DictView,
    /// Base byte offset to add to `in_file` XRef offsets (`header_offset` normally, or `0` after linear-scan recovery).
    xref_offset_base: u64,
    /// True if XRef was reconstructed via full-file linear scan fallback.
    reconstructed: bool,
};

pub const XRefError = error{
    MissingHeader,
    InvalidVersion,
    InvalidXRef,
    MissingRoot,
    MissingStreamDecoder,
    TooManyObjects,
    OutOfMemory,
};

/// Scans up to the first 1024 bytes of `source` for `%PDF-M.m` and returns version + byte offset.
pub fn parseHeader(source: ByteSource) anyerror!HeaderInfo {
    var buf: [max_header_scan_bytes]u8 = undefined;
    const got = try source.readRange(0, &buf);
    const slice = buf[0..got];

    const prefix = "%PDF-";
    const start = std.mem.indexOf(u8, slice, prefix) orelse return error.MissingHeader;
    const ver_start = start + prefix.len;
    if (ver_start + 3 > slice.len) return error.InvalidVersion;

    const major = slice[ver_start];
    const dot = slice[ver_start + 1];
    const minor = slice[ver_start + 2];
    if (dot != '.' or major < '0' or major > '9' or minor < '0' or minor > '9') {
        return error.InvalidVersion;
    }

    return .{
        .version = .{
            .major = major - '0',
            .minor = minor - '0',
        },
        .header_offset = start,
    };
}

/// Scans backwards from EOF (up to 4 KiB) for the last `startxref` marker and parses its offset.
pub fn findStartXRef(source: ByteSource) anyerror!?u64 {
    const total = source.len();
    if (total == 0) return null;

    const tail_len: usize = @intCast(@min(total, max_startxref_tail_bytes));
    const tail_start = total - tail_len;
    var buf: [max_startxref_tail_bytes]u8 = undefined;
    const got = try source.readRange(tail_start, buf[0..tail_len]);
    const tail = buf[0..got];

    const marker = "startxref";
    const idx = std.mem.lastIndexOf(u8, tail, marker) orelse return null;

    var lex = Lexer.initAt(tail, idx + marker.len);
    const tok = lex.next() catch return null;
    return switch (tok) {
        .int => |v| if (v >= 0) @intCast(v) else null,
        else => null,
    };
}

/// Loads the PDF cross-reference table (ASCII, PDF 1.5+ XRef stream, hybrid `/XRefStm`, and `/Prev` chains),
/// verifies offsets in O(1), and automatically falls back to full-file linear scan recovery if damaged.
pub fn loadXRef(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    header: HeaderInfo,
    opts: XRefOptions,
) anyerror!XRefResult {
    if (try findStartXRef(source)) |startxref_off| {
        if (try tryLoadStandardXRef(gpa, doc_arena, names, source, header.header_offset, startxref_off, opts)) |res| {
            return res;
        }
    }

    // Fallback: full-file linear scan reconstruction.
    return rebuildXRefLinearScan(gpa, doc_arena, names, source, opts);
}

fn ensureEntryCapacity(
    gpa: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    needed_len: usize,
    max_objects: u32,
) !void {
    if (needed_len > max_objects) return error.TooManyObjects;
    if (entries.items.len >= needed_len) return;
    const old_len = entries.items.len;
    try entries.resize(gpa, needed_len);
    @memset(entries.items[old_len..needed_len], XRefEntry{});
}

fn tryLoadStandardXRef(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    header_offset: u64,
    startxref_off: u64,
    opts: XRefOptions,
) anyerror!?XRefResult {
    var entries: std.ArrayListUnmanaged(XRefEntry) = .empty;
    errdefer entries.deinit(gpa);

    var visited: VisitedSet = .{};
    defer visited.deinit(gpa);

    var primary_trailer: ?DictView = null;
    var current_off: ?u64 = startxref_off;
    var chain_depth: usize = 0;

    // Determine whether offsets in this PDF are relative to `header_offset` or absolute (0).
    var xref_base: u64 = header_offset;
    if (header_offset > 0) {
        const at_rel = probeStartsXRefOrObj(source, header_offset + startxref_off);
        if (!at_rel and probeStartsXRefOrObj(source, startxref_off)) {
            xref_base = 0;
        }
    }

    while (current_off) |off| {
        if (chain_depth >= max_prev_chain_depth) break;
        if (!try visited.insert(gpa, off)) break; // Cycle in /Prev chain!
        chain_depth += 1;

        const abs_off = std.math.add(u64, xref_base, off) catch break;
        if (abs_off >= source.len()) {
            if (chain_depth == 1) {
                entries.deinit(gpa);
                return null;
            }
            break;
        }

        const section_res = parseXRefSection(
            gpa,
            doc_arena,
            names,
            source,
            xref_base,
            abs_off,
            &entries,
            &visited,
            opts,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.MissingStreamDecoder => return err,
            else => {
                if (chain_depth == 1) {
                    entries.deinit(gpa);
                    return null;
                }
                break;
            },
        };

        if (primary_trailer == null) {
            primary_trailer = section_res.trailer;
        }
        current_off = section_res.prev_offset;
    }

    const trailer = primary_trailer orelse {
        entries.deinit(gpa);
        return null;
    };

    if (trailer.get(.Root) == null or entries.items.len == 0) {
        entries.deinit(gpa);
        return null;
    }

    // O(1) entry verification against `N G obj` headers.
    if (!verifyXRefEntries(source, xref_base, entries.items, trailer)) {
        // If `header_offset > 0` and entries didn't match at `xref_base`, test the alternate base.
        const alt_base: u64 = if (xref_base == 0) header_offset else 0;
        if (alt_base != xref_base and verifyXRefEntries(source, alt_base, entries.items, trailer)) {
            xref_base = alt_base;
        } else {
            entries.deinit(gpa);
            return null;
        }
    }

    return XRefResult{
        .entries = try entries.toOwnedSlice(gpa),
        .trailer = trailer,
        .xref_offset_base = xref_base,
        .reconstructed = false,
    };
}

fn probeStartsXRefOrObj(source: ByteSource, abs_off: u64) bool {
    var probe: [64]u8 = undefined;
    const got = source.readRange(abs_off, &probe) catch return false;
    if (got == 0) return false;
    var lex = Lexer.init(probe[0..got]);
    const t1 = lex.next() catch return false;
    switch (t1) {
        .keyword => |kw| return std.mem.eql(u8, kw, "xref"),
        .int => |n| {
            if (n < 0) return false;
            const t2 = lex.next() catch return false;
            if (t2 != .int) return false;
            const t3 = lex.next() catch return false;
            return switch (t3) {
                .keyword => |kw| std.mem.eql(u8, kw, "obj"),
                else => false,
            };
        },
        else => return false,
    }
}

const SectionResult = struct {
    trailer: DictView,
    prev_offset: ?u64,
};

fn readSectionWindow(
    gpa: std.mem.Allocator,
    source: ByteSource,
    abs_off: u64,
    max_paged_bytes: usize,
) anyerror!ByteView {
    switch (source) {
        .memory => |m| {
            if (abs_off >= m.len) return .{ .bytes = &.{}, .owned = false };
            return .{ .bytes = m[@intCast(abs_off)..], .owned = false };
        },
        .paged => {
            return source.sliceAt(gpa, abs_off, max_paged_bytes);
        },
    }
}

fn parseXRefSection(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    xref_base: u64,
    abs_off: u64,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    visited: *VisitedSet,
    opts: XRefOptions,
) anyerror!SectionResult {
    // For `.memory` this is zero-copy over the whole remaining slice.
    // For `.paged`, start with 512 KiB (growing up to 16 MiB if an ASCII xref table is larger).
    var window_size: usize = 512 * 1024;
    while (true) {
        const view = try readSectionWindow(gpa, source, abs_off, window_size);
        defer view.deinit(gpa);
        if (view.bytes.len == 0) return error.InvalidXRef;

        var lex = Lexer.init(view.bytes);
        const first_tok = lex.peek() catch return error.InvalidXRef;

        switch (first_tok) {
            .keyword => |kw| {
                if (!std.mem.eql(u8, kw, "xref")) return error.InvalidXRef;
                const ascii_res = parseAsciiXRefTable(
                    gpa,
                    doc_arena,
                    names,
                    source,
                    abs_off,
                    &lex,
                    entries,
                    opts.max_objects,
                ) catch |err| {
                    if (source == .paged and err == error.UnexpectedEof and window_size < 16 * 1024 * 1024 and abs_off + window_size < source.len()) {
                        window_size *= 4;
                        continue;
                    }
                    return err;
                };

                // Hybrid PDF (ISO 32000-1 §7.5.8.4): register /XRefStm after main ASCII table
                // with first-writer-wins so main table takes priority and /XRefStm fills compressed entries.
                if (ascii_res.trailer.getInt(.XRefStm)) |xrefstm_i64| {
                    if (xrefstm_i64 >= 0) {
                        const xrefstm_off: u64 = @intCast(xrefstm_i64);
                        if (try visited.insert(gpa, xrefstm_off)) {
                            const stm_abs = std.math.add(u64, xref_base, xrefstm_off) catch null;
                            if (stm_abs) |s_abs| {
                                if (s_abs < source.len()) {
                                    const stm_view = try readSectionWindow(gpa, source, s_abs, 256 * 1024);
                                    defer stm_view.deinit(gpa);
                                    var stm_lex = Lexer.init(stm_view.bytes);
                                    _ = parseXRefStreamObject(
                                        gpa,
                                        doc_arena,
                                        names,
                                        source,
                                        s_abs,
                                        &stm_lex,
                                        entries,
                                        opts,
                                    ) catch |err| switch (err) {
                                        error.OutOfMemory, error.MissingStreamDecoder => return err,
                                        else => {},
                                    };
                                }
                            }
                        }
                    }
                }

                return ascii_res;
            },
            .int => {
                return parseXRefStreamObject(
                    gpa,
                    doc_arena,
                    names,
                    source,
                    abs_off,
                    &lex,
                    entries,
                    opts,
                );
            },
            else => return error.InvalidXRef,
        }
    }
}

fn parseAsciiXRefTable(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    abs_off: u64,
    lex: *Lexer,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    max_objects: u32,
) anyerror!SectionResult {
    // Consume `xref`.
    _ = try lex.next();

    while (true) {
        const tok = lex.next() catch return error.UnexpectedEof;
        switch (tok) {
            .eof => return error.UnexpectedEof,
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "trailer")) break;
                return error.InvalidXRef;
            },
            .int => |first_i64| {
                if (first_i64 < 0) return error.InvalidXRef;
                const count_tok = lex.next() catch return error.UnexpectedEof;
                const count_i64 = switch (count_tok) {
                    .int => |v| v,
                    else => return error.InvalidXRef,
                };
                if (count_i64 < 0) return error.InvalidXRef;

                const first_obj: usize = std.math.cast(usize, first_i64) orelse return error.TooManyObjects;
                const count: usize = std.math.cast(usize, count_i64) orelse return error.TooManyObjects;
                const needed = std.math.add(usize, first_obj, count) catch return error.TooManyObjects;
                try ensureEntryCapacity(gpa, entries, needed, max_objects);

                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const entry_saved = lex.pos;
                    const off_tok = lex.next() catch return error.UnexpectedEof;
                    switch (off_tok) {
                        .keyword => |kw| {
                            if (std.mem.eql(u8, kw, "trailer")) {
                                // Off-by-one subsection count ended early at `trailer`.
                                lex.pos = entry_saved;
                                break;
                            }
                            return error.InvalidXRef;
                        },
                        .int => |entry_off_i64| {
                            if (entry_off_i64 < 0) return error.InvalidXRef;

                            // Parse generation + flag (`n` or `f`), tolerating missing space like `00000n`.
                            const gen_tok = lex.next() catch return error.UnexpectedEof;
                            var gen_u16: u16 = 0;
                            var flag_char: u8 = 0;

                            switch (gen_tok) {
                                .int => |g_i64| {
                                    if (g_i64 < 0 or g_i64 > std.math.maxInt(u16)) return error.InvalidXRef;
                                    gen_u16 = @intCast(g_i64);
                                    const flag_tok = lex.next() catch return error.UnexpectedEof;
                                    switch (flag_tok) {
                                        .keyword => |fkw| {
                                            if (fkw.len == 1 and (fkw[0] == 'n' or fkw[0] == 'f')) {
                                                flag_char = fkw[0];
                                            } else {
                                                // Might be a premature new subsection or `trailer`; rewind!
                                                lex.pos = entry_saved;
                                                break;
                                            }
                                        },
                                        else => {
                                            lex.pos = entry_saved;
                                            break;
                                        },
                                    }
                                },
                                .keyword => |kw| {
                                    // Tolerate missing space between gen and flag, e.g. `00000n` or `65535f`.
                                    if (kw.len >= 2 and (kw[kw.len - 1] == 'n' or kw[kw.len - 1] == 'f')) {
                                        const parsed_gen = std.fmt.parseInt(u16, kw[0 .. kw.len - 1], 10) catch {
                                            return error.InvalidXRef;
                                        };
                                        gen_u16 = parsed_gen;
                                        flag_char = kw[kw.len - 1];
                                    } else {
                                        return error.InvalidXRef;
                                    }
                                },
                                else => return error.InvalidXRef,
                            }

                            const obj_idx = first_obj + i;
                            if (!entries.items[obj_idx].isPopulated()) {
                                entries.items[obj_idx] = .{
                                    .payload_a = @intCast(entry_off_i64),
                                    .payload_b = 0,
                                    .gen = gen_u16,
                                    .kind = if (flag_char == 'n') .in_file else .free,
                                    ._flags = XRefEntry.flag_populated,
                                };
                            }
                        },
                        else => return error.InvalidXRef,
                    }
                }
            },
            else => return error.InvalidXRef,
        }
    }

    // Parse trailer dictionary into `doc_arena`.
    var pctx = parser_mod.ParseContext{
        .allocator = doc_arena,
        .names = names,
        .base_offset = abs_off,
        .source = source,
    };
    const trailer_val = try parser_mod.parseValue(lex, &pctx);
    const trailer_dict = trailer_val.asDict() orelse return error.InvalidXRef;

    const prev_off: ?u64 = blk: {
        if (trailer_dict.getInt(.Prev)) |p| {
            if (p >= 0) break :blk @intCast(p);
        }
        break :blk null;
    };

    return .{
        .trailer = trailer_dict,
        .prev_offset = prev_off,
    };
}

fn readBigEndian(bytes: []const u8) u64 {
    var acc: u64 = 0;
    for (bytes) |b| {
        acc = (acc << 8) | b;
    }
    return acc;
}

fn parseXRefStreamObject(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    abs_off: u64,
    lex: *Lexer,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    opts: XRefOptions,
) anyerror!SectionResult {
    var pctx = parser_mod.ParseContext{
        .allocator = doc_arena,
        .names = names,
        .base_offset = abs_off,
        .source = source,
    };
    const obj = try parser_mod.parseIndirectObject(lex, &pctx);
    const st = obj.value.asStream() orelse return error.InvalidXRef;
    const dict = st.dict;

    // Validate `/W [w0 w1 w2]`.
    const w_arr = dict.getArray(.W) orelse return error.InvalidXRef;
    if (w_arr.len != 3) return error.InvalidXRef;

    var w: [3]usize = undefined;
    for (0..3) |k| {
        const wi = w_arr[k].asInt() orelse return error.InvalidXRef;
        if (wi < 0 or wi > 8) return error.InvalidXRef;
        w[k] = @intCast(wi);
    }
    const stride = w[0] + w[1] + w[2];
    if (stride == 0) return error.InvalidXRef;

    // Read raw stream bytes and decode if `/Filter` is present.
    const raw_len = std.math.cast(usize, st.data_len) orelse return error.InvalidXRef;
    const raw_view = try source.sliceAt(gpa, st.data_offset, raw_len);
    defer raw_view.deinit(gpa);

    var decoded_owned: ?[]u8 = null;
    defer if (decoded_owned) |d| gpa.free(d);

    const data: []const u8 = if (dict.contains(.Filter)) blk: {
        const decoder = opts.stream_decoder orelse return error.MissingStreamDecoder;
        const dec = try decoder.decode(decoder.ctx, gpa, dict, raw_view.bytes);
        decoded_owned = dec;
        break :blk dec;
    } else raw_view.bytes;

    // Build `/Index` subsection pairs (defaults to `[0, Size]`).
    var default_index: [2]Value = undefined;
    const index_arr: []const Value = if (dict.getArray(.Index)) |idx_a| idx_a else blk: {
        const sz = dict.getInt(.Size) orelse return error.InvalidXRef;
        if (sz < 0) return error.InvalidXRef;
        default_index = .{ .{ .int = 0 }, .{ .int = sz } };
        break :blk &default_index;
    };
    if (index_arr.len == 0 or (index_arr.len % 2) != 0) return error.InvalidXRef;

    var pos: usize = 0;
    var pair_idx: usize = 0;
    while (pair_idx < index_arr.len) : (pair_idx += 2) {
        const first_i64 = index_arr[pair_idx].asInt() orelse return error.InvalidXRef;
        const count_i64 = index_arr[pair_idx + 1].asInt() orelse return error.InvalidXRef;
        if (first_i64 < 0 or count_i64 < 0) return error.InvalidXRef;

        const first_obj = std.math.cast(usize, first_i64) orelse return error.TooManyObjects;
        const count = std.math.cast(usize, count_i64) orelse return error.TooManyObjects;
        const needed = std.math.add(usize, first_obj, count) catch return error.TooManyObjects;
        try ensureEntryCapacity(gpa, entries, needed, opts.max_objects);

        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (pos + stride > data.len) break;
            const entry_type: u64 = if (w[0] == 0) 1 else readBigEndian(data[pos .. pos + w[0]]);
            const field1: u64 = if (w[1] == 0) 0 else readBigEndian(data[pos + w[0] .. pos + w[0] + w[1]]);
            const field2: u64 = if (w[2] == 0) 0 else readBigEndian(data[pos + w[0] + w[1] .. pos + stride]);
            pos += stride;

            const obj_idx = first_obj + i;
            if (!entries.items[obj_idx].isPopulated()) {
                switch (entry_type) {
                    0 => {
                        entries.items[obj_idx] = .{
                            .payload_a = field1,
                            .payload_b = 0,
                            .gen = @truncate(field2),
                            .kind = .free,
                            ._flags = XRefEntry.flag_populated,
                        };
                    },
                    1 => {
                        entries.items[obj_idx] = .{
                            .payload_a = field1,
                            .payload_b = 0,
                            .gen = @truncate(field2),
                            .kind = .in_file,
                            ._flags = XRefEntry.flag_populated,
                        };
                    },
                    2 => {
                        entries.items[obj_idx] = .{
                            .payload_a = field1,
                            .payload_b = @truncate(field2),
                            .gen = 0,
                            .kind = .compressed,
                            ._flags = XRefEntry.flag_populated,
                        };
                    },
                    else => {
                        // ISO 32000-1 §7.5.8.2: unknown entry type treated as null/free.
                        entries.items[obj_idx] = .{
                            .kind = .free,
                            ._flags = XRefEntry.flag_populated,
                        };
                    },
                }
            }
        }
    }

    const prev_off: ?u64 = blk: {
        if (dict.getInt(.Prev)) |p| {
            if (p >= 0) break :blk @intCast(p);
        }
        break :blk null;
    };

    return .{
        .trailer = dict,
        .prev_offset = prev_off,
    };
}

/// O(1) verification that sampled `.in_file` entries point to `N G obj` at `xref_base + offset`.
pub fn verifyXRefEntries(
    source: ByteSource,
    xref_base: u64,
    entries: []const XRefEntry,
    trailer: DictView,
) bool {
    var verified_count: usize = 0;

    // Prioritize verifying `/Root` if it is an `.in_file` object (and reject if marked `.free`).
    if (trailer.getRef(.Root)) |root_ref| {
        if (root_ref.num < entries.len) {
            const e = entries[root_ref.num];
            if (e.kind == .free) return false;
            if (e.kind == .in_file) {
                if (!verifySingleObjHeader(source, xref_base, root_ref.num, e.gen, e.payload_a)) {
                    return false;
                }
                verified_count += 1;
            }
        } else {
            return false;
        }
    }

    // Verify up to 8 additional `.in_file` entries.
    for (entries, 0..) |e, idx| {
        if (verified_count >= 8) break;
        if (e.kind != .in_file) continue;
        if (!verifySingleObjHeader(source, xref_base, @intCast(idx), e.gen, e.payload_a)) {
            return false;
        }
        verified_count += 1;
    }

    return true;
}

fn verifySingleObjHeader(
    source: ByteSource,
    xref_base: u64,
    expected_num: u32,
    expected_gen: u16,
    pdf_offset: u64,
) bool {
    const abs_off = std.math.add(u64, xref_base, pdf_offset) catch return false;
    var probe: [48]u8 = undefined;
    const got = source.readRange(abs_off, &probe) catch return false;
    if (got == 0) return false;

    var lex = Lexer.init(probe[0..got]);
    const t1 = lex.next() catch return false;
    const n = switch (t1) {
        .int => |v| v,
        else => return false,
    };
    if (n != expected_num) return false;

    const t2 = lex.next() catch return false;
    const g = switch (t2) {
        .int => |v| v,
        else => return false,
    };
    if (g != expected_gen) return false;

    const t3 = lex.next() catch return false;
    return switch (t3) {
        .keyword => |kw| std.mem.eql(u8, kw, "obj"),
        else => false,
    };
}

/// Full-file linear scan XRef recovery for PDFs with missing/corrupt `startxref` or broken offsets.
pub fn rebuildXRefLinearScan(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    opts: XRefOptions,
) anyerror!XRefResult {
    var entries: std.ArrayListUnmanaged(XRefEntry) = .empty;
    errdefer entries.deinit(gpa);

    var found_trailer: ?DictView = null;
    var catalog_ref: ?ObjRef = null;

    const total_len = source.len();
    if (total_len == 0) return error.InvalidXRef;

    switch (source) {
        .memory => |mem| {
            try scanBufferForObjects(
                gpa,
                doc_arena,
                names,
                source,
                mem,
                0,
                &entries,
                &found_trailer,
                &catalog_ref,
                opts.max_objects,
            );
        },
        .paged => {
            // Chunked scan over paged ByteSource with 256-byte overlap so headers aren't split.
            const chunk_size: usize = 64 * 1024;
            const overlap: usize = 256;
            const buf = try gpa.alloc(u8, chunk_size + overlap);
            defer gpa.free(buf);

            var file_pos: u64 = 0;
            var carry: usize = 0;
            while (file_pos < total_len) {
                const got = try source.readRange(file_pos, buf[carry .. carry + chunk_size]);
                if (got == 0) break;
                const window = buf[0 .. carry + got];
                const window_base = file_pos - carry;
                try scanBufferForObjects(
                    gpa,
                    doc_arena,
                    names,
                    source,
                    window,
                    window_base,
                    &entries,
                    &found_trailer,
                    &catalog_ref,
                    opts.max_objects,
                );
                file_pos += got;
                const keep = @min(overlap, window.len);
                std.mem.copyForwards(u8, buf[0..keep], window[window.len - keep .. window.len]);
                carry = keep;
            }
        },
    }

    // If no trailer with `/Root` was found, synthesize one from detected `/Type /Catalog`!
    const final_trailer: DictView = blk: {
        if (found_trailer) |t| {
            if (t.get(.Root) != null) break :blk t;
        }
        const root = catalog_ref orelse return error.MissingRoot;
        const synth = try doc_arena.alloc(DictEntry, 2);
        synth[0] = .{ .key = .Root, .val = .{ .indirect = root } };
        synth[1] = .{ .key = .Size, .val = .{ .int = @intCast(entries.items.len) } };
        const sorted = parser_mod.sortAndDedupDictEntries(synth);
        break :blk DictView{ .entries = sorted };
    };

    return XRefResult{
        .entries = try entries.toOwnedSlice(gpa),
        .trailer = final_trailer,
        .xref_offset_base = 0,
        .reconstructed = true,
    };
}

fn scanBufferForObjects(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    buf: []const u8,
    base_offset: u64,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    found_trailer: *?DictView,
    catalog_ref: *?ObjRef,
    max_objects: u32,
) anyerror!void {
    var pos: usize = 0;
    while (pos < buf.len) {
        // Skip to next line/token start.
        while (pos < buf.len and lexer_mod.isWhitespace(buf[pos])) : (pos += 1) {}
        if (pos >= buf.len) break;

        // Check for `trailer` keyword.
        if (buf.len - pos >= 7 and std.mem.eql(u8, buf[pos .. pos + 7], "trailer")) {
            const after = pos + 7;
            if (after == buf.len or lexer_mod.isWhitespace(buf[after]) or lexer_mod.isDelimiter(buf[after])) {
                var tlex = Lexer.initAt(buf, after);
                var pctx = parser_mod.ParseContext{
                    .allocator = doc_arena,
                    .names = names,
                    .base_offset = base_offset,
                    .source = source,
                };
                if (parser_mod.parseValue(&tlex, &pctx)) |val| {
                    if (val.asDict()) |d| {
                        if (d.get(.Root) != null or found_trailer.* == null) {
                            found_trailer.* = d;
                        }
                    }
                    pos = tlex.pos;
                    continue;
                } else |_| {}
            }
        }

        // Check for `<num> <gen> obj` starting with an ASCII digit at a token boundary.
        if (buf[pos] >= '0' and buf[pos] <= '9') {
            if (matchObjHeaderAt(buf, pos)) |m| {
                if (m.num < max_objects) {
                    try ensureEntryCapacity(gpa, entries, m.num + 1, max_objects);
                    entries.items[m.num] = .{
                        .payload_a = base_offset + pos,
                        .payload_b = 0,
                        .gen = m.gen,
                        .kind = .in_file,
                        ._flags = XRefEntry.flag_populated,
                    };

                    // Peek dictionary to detect `/Type /Catalog` or `/Type /XRef` and skip streams!
                    var peek_lex = Lexer.initAt(buf, m.after_obj);
                    const next_tok = peek_lex.peek() catch .eof;
                    if (next_tok == .dict_start) {
                        var pctx = parser_mod.ParseContext{
                            .allocator = doc_arena,
                            .names = names,
                            .base_offset = base_offset,
                            .source = source,
                        };
                        if (parser_mod.parseValue(&peek_lex, &pctx)) |val| {
                            if (val.asDict()) |d| {
                                if (d.getName(.Type)) |ty| {
                                    if (ty == .Catalog) {
                                        catalog_ref.* = ObjRef.init(m.num, m.gen);
                                    } else if (ty == .XRef and d.get(.Root) != null) {
                                        found_trailer.* = d;
                                    }
                                }
                            }
                            pos = peek_lex.pos;

                            // If followed by `stream`, jump directly past `endstream` to avoid false positives in binary data.
                            const after_dict_tok = peek_lex.next() catch .eof;
                            if (after_dict_tok == .keyword and std.mem.eql(u8, after_dict_tok.keyword, "stream")) {
                                if (std.mem.indexOfPos(u8, buf, peek_lex.pos, "endstream")) |es_idx| {
                                    pos = es_idx + "endstream".len;
                                } else {
                                    // Stream extends past current chunk.
                                    return;
                                }
                            }
                            continue;
                        } else |_| {}
                    }
                    pos = m.after_obj;
                    continue;
                }
            }
        }

        // Skip comments to end of line.
        if (buf[pos] == '%') {
            if (std.mem.indexOfAnyPos(u8, buf, pos, "\r\n")) |eol| {
                pos = eol + 1;
            } else {
                break;
            }
            continue;
        }

        // Advance past current single token/delimiter so single-line compact PDFs are recovered too.
        if (lexer_mod.isDelimiter(buf[pos])) {
            pos += 1;
        } else {
            while (pos < buf.len and lexer_mod.isRegular(buf[pos])) : (pos += 1) {}
        }
    }
}

const ObjHeaderMatch = struct {
    num: u32,
    gen: u16,
    after_obj: usize,
};

fn matchObjHeaderAt(buf: []const u8, start: usize) ?ObjHeaderMatch {
    var i = start;
    // Parse object number digits.
    const num_start = i;
    while (i < buf.len and buf[i] >= '0' and buf[i] <= '9') : (i += 1) {}
    if (i == num_start or i >= buf.len or !lexer_mod.isWhitespace(buf[i])) return null;
    const num = std.fmt.parseInt(u32, buf[num_start..i], 10) catch return null;

    // Require whitespace between num and gen.
    while (i < buf.len and lexer_mod.isWhitespace(buf[i])) : (i += 1) {}
    const gen_start = i;
    while (i < buf.len and buf[i] >= '0' and buf[i] <= '9') : (i += 1) {}
    if (i == gen_start or i >= buf.len or !lexer_mod.isWhitespace(buf[i])) return null;
    const gen = std.fmt.parseInt(u16, buf[gen_start..i], 10) catch return null;

    // Require whitespace then `obj` followed by whitespace/delimiter/EOF.
    while (i < buf.len and lexer_mod.isWhitespace(buf[i])) : (i += 1) {}
    if (buf.len - i < 3 or !std.mem.eql(u8, buf[i .. i + 3], "obj")) return null;
    const after = i + 3;
    if (after < buf.len and !lexer_mod.isWhitespace(buf[after]) and !lexer_mod.isDelimiter(buf[after])) {
        return null;
    }

    return .{ .num = num, .gen = gen, .after_obj = after };
}

// =============================================================================
// Unit tests
// =============================================================================

test "parseHeader handles leading junk and header_offset" {
    const data = "LEADING_JUNK_12345%PDF-2.0\n";
    const h = try parseHeader(ByteSource.fromMemory(data));
    try std.testing.expectEqual(@as(u8, 2), h.version.major);
    try std.testing.expectEqual(@as(u8, 0), h.version.minor);
    try std.testing.expectEqual(@as(u64, 18), h.header_offset);
}

test "loadXRef parses ASCII xref with header_offset, missing spaces, and /Prev first-wins" {
    // Build a PDF with 10 bytes of leading junk and two incremental updates.
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    const junk = "0123456789"; // header_offset = 10
    try buf.appendSlice(alloc, junk);
    const pdf_start = buf.items.len;

    try buf.appendSlice(alloc, "%PDF-1.7\n");
    const off1_old = buf.items.len - pdf_start;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len - pdf_start;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    const xref1 = buf.items.len - pdf_start;
    try buf.appendSlice(alloc, "xref\n0 3\n0000000000 65535 f\r");
    try buf.print(alloc, "{d:0>10} 00000n\r", .{off1_old}); // missing space before `n` + `\r`!
    try buf.print(alloc, "{d:0>10} 00000 n\n", .{off2});
    try buf.appendSlice(alloc, "trailer\n<< /Size 3 /Root 1 0 R >>\n");

    // Incremental update: new version of object 1!
    const off1_new = buf.items.len - pdf_start;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R /Count 99 >>\nendobj\n");
    const xref2 = buf.items.len - pdf_start;
    try buf.appendSlice(alloc, "xref\n1 1\n");
    try buf.print(alloc, "{d:0>10} 00000 n \r\n", .{off1_new});
    try buf.print(alloc, "trailer\n<< /Size 3 /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ xref1, xref2 });

    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    try std.testing.expectEqual(@as(u64, 10), h.header_offset);

    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(@as(u64, 10), xr.xref_offset_base);
    // First-wins: object 1 must point to `off1_new`, NOT `off1_old`!
    try std.testing.expectEqual(@as(u64, off1_new), xr.entries[1].payload_a);
    try std.testing.expectEqual(@as(u64, off2), xr.entries[2].payload_a);
}

test "loadXRef parses PDF 1.5+ Cross-Reference Stream with /W and /Index plus Hybrid /XRefStm" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.5\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    // Uncompressed XRef stream (object 5) with /W [1 2 1] and /Index [3 2] (objects 3 and 4).
    // Object 3: type=2 (compressed in ObjStm 10, index 0)
    // Object 4: type=2 (compressed in ObjStm 10, index 1)
    const xrefstm_off = buf.items.len;
    const stm_bytes = [_]u8{
        2, 0, 10, 0, // obj 3 -> ObjStm 10, idx 0
        2, 0, 10, 1, // obj 4 -> ObjStm 10, idx 1
    };
    try buf.print(
        alloc,
        "5 0 obj\n<< /Type /XRef /Size 6 /W [1 2 1] /Index [3 2] /Length {d} >>\nstream\n",
        .{stm_bytes.len},
    );
    try buf.appendSlice(alloc, &stm_bytes);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");

    // Main ASCII xref covering objects 0..3 with /XRefStm pointing to object 5!
    const xref_off = buf.items.len;
    try buf.appendSlice(alloc, "xref\n0 3\n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off1});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off2});
    try buf.print(
        alloc,
        "trailer\n<< /Size 6 /Root 1 0 R /XRefStm {d} >>\nstartxref\n{d}\n%%EOF\n",
        .{ xrefstm_off, xref_off },
    );

    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[1].kind);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[3].kind);
    try std.testing.expectEqual(@as(u64, 10), xr.entries[3].payload_a);
    try std.testing.expectEqual(@as(u32, 0), xr.entries[3].payload_b);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[4].kind);
    try std.testing.expectEqual(@as(u64, 10), xr.entries[4].payload_a);
    try std.testing.expectEqual(@as(u32, 1), xr.entries[4].payload_b);
}

test "loadXRef breaks /Prev cycle without hanging" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.7\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog >>\nendobj\n");
    const xref_off = buf.items.len;
    try buf.appendSlice(alloc, "xref\n0 2\n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off1});
    // Self-referential /Prev cycle!
    try buf.print(alloc, "trailer\n<< /Size 2 /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ xref_off, xref_off });

    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(@as(u64, off1), xr.entries[1].payload_a);
}

test "loadXRef falls back to linear-scan recovery when xref is corrupt or missing" {
    const broken_pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>
        \\endobj
        \\xref
        \\0 4
        \\0000000000 65535 f 
        \\0000099999 00000 n 
        \\0000099999 00000 n 
        \\0000099999 00000 n 
        \\trailer
        \\<< /Size 4 /Root 1 0 R >>
        \\startxref
        \\999999
        \\%%EOF
    ;

    const src = ByteSource.fromMemory(broken_pdf);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer doc_arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    const xr = try loadXRef(std.testing.allocator, doc_arena.allocator(), &names, src, h, .{});
    defer std.testing.allocator.free(xr.entries);

    try std.testing.expect(xr.reconstructed);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[1].kind);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[2].kind);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[3].kind);
    try std.testing.expect(ObjRef.eql(ObjRef.init(1, 0), xr.trailer.getRef(.Root).?));
}

test "loadXRef decodes filtered XRef stream with injected StreamDecoder and w0=0 default type 1" {
    const MockXorDecoder = struct {
        calls: usize = 0,

        fn decode(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, dict: DictView, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.calls += 1;
            try std.testing.expectEqual(NameId.FlateDecode, dict.getName(.Filter).?);
            const out = try allocator.alloc(u8, raw.len);
            for (raw, 0..) |b, i| out[i] = b ^ 0xA5;
            return out;
        }
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.7\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    // `/W [0 2 0]` means w0=0 (implicit type 1!), w1=2 (2-byte big-endian offset), w2=0 (gen 0).
    const plain = [_]u8{
        @truncate(off1 >> 8), @truncate(off1 & 0xFF),
        @truncate(off2 >> 8), @truncate(off2 & 0xFF),
    };
    var encoded: [plain.len]u8 = undefined;
    for (plain, 0..) |b, i| encoded[i] = b ^ 0xA5;

    const xref_off = buf.items.len;
    try buf.print(
        alloc,
        "3 0 obj\n<< /Type /XRef /Filter /FlateDecode /Size 3 /Root 1 0 R /W [0 2 0] /Index [1 2] /Length {d} >>\nstream\n",
        .{encoded.len},
    );
    try buf.appendSlice(alloc, &encoded);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");
    try buf.print(alloc, "startxref\n{d}\n%%EOF\n", .{xref_off});

    var dec_ctx = MockXorDecoder{};
    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{
        .stream_decoder = .{ .ctx = &dec_ctx, .decode = MockXorDecoder.decode },
    });
    defer alloc.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(@as(usize, 1), dec_ctx.calls);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[1].kind);
    try std.testing.expectEqual(@as(u64, off1), xr.entries[1].payload_a);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[2].kind);
    try std.testing.expectEqual(@as(u64, off2), xr.entries[2].payload_a);
}

test "loadXRef linear scan recovers single-line compact PDF without trailer and handles MissingRoot cleanly" {
    const compact =
        "%PDF-1.7\n1 0 obj<< /Type /Catalog /Pages 2 0 R >>endobj 2 0 obj<< /Type /Pages /Kids [] /Count 0 >>endobj";
    const src = ByteSource.fromMemory(compact);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer doc_arena.deinit();
    var names = NameTable.init(std.testing.allocator);
    defer names.deinit();

    const xr = try loadXRef(std.testing.allocator, doc_arena.allocator(), &names, src, h, .{});
    defer std.testing.allocator.free(xr.entries);

    try std.testing.expect(xr.reconstructed);
    try std.testing.expect(ObjRef.eql(ObjRef.init(1, 0), xr.trailer.getRef(.Root).?));
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[2].kind);

    // Missing catalog/trailer returns error.MissingRoot with zero leaks or double-frees.
    const no_root = "%PDF-1.7\n1 0 obj << /Count 1 >> endobj\n";
    const h2 = try parseHeader(ByteSource.fromMemory(no_root));
    try std.testing.expectError(
        error.MissingRoot,
        loadXRef(std.testing.allocator, doc_arena.allocator(), &names, ByteSource.fromMemory(no_root), h2, .{}),
    );
}
