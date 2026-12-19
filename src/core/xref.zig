const std = @import("std");
const types = @import("types.zig");
const lexer_mod = @import("lexer.zig");
const parser_mod = @import("parser.zig");
const objstm_mod = @import("objstm.zig");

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
pub const max_fallback_header_scan_bytes: usize = 64 * 1024;
pub const max_startxref_tail_bytes: usize = 4096;
pub const max_prev_chain_depth: usize = 16_384;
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

/// Scans up to the first 1024 bytes of `source` for `%PDF-M.m` (with lenient support for
/// malformed headers like `%PDF-1`, multi-digit versions, `PDF-1.5`, `%/LRPDF-1.3`, and
/// headerless PDFs that contain indirect object / xref / trailer markers).
pub fn parseHeader(source: ByteSource) anyerror!HeaderInfo {
    var buf: [max_header_scan_bytes]u8 = undefined;
    const got = try source.readRange(0, &buf);
    const slice = buf[0..got];
    if (slice.len == 0) return error.MissingHeader;

    var saw_pdf_prefix = false;

    // Pass 1: standard `%PDF-` in first 1024 bytes.
    if (findHeaderWithPrefix(slice, "%PDF-", &saw_pdf_prefix)) |info| {
        return info;
    }

    // Pass 2: scan up to 64 KiB for a delayed `%PDF-` (e.g. PJL / print-job wrappers > 1024 bytes
    // whose comments may mention `PDF-2.0` before the real `%PDF-` header) while recording any
    // structural markers (`N G obj`, `xref`, `trailer <<`) for headerless recovery.
    const scan_limit: u64 = @min(source.len(), max_fallback_header_scan_bytes);
    var saw_structural_marker = false;
    var chunk_buf: [8192 + 64]u8 = undefined;
    var file_pos: u64 = 0;
    var carry: usize = 0;
    while (file_pos < scan_limit) {
        const want: usize = @intCast(@min(scan_limit - file_pos, 8192));
        const n = try source.readRange(file_pos, chunk_buf[carry .. carry + want]);
        if (n == 0) break;
        const win = chunk_buf[0 .. carry + n];
        const win_base = file_pos - carry;

        var dummy_prefix = false;
        if (findHeaderWithPrefix(win, "%PDF-", &dummy_prefix)) |info| {
            return .{
                .version = info.version,
                .header_offset = win_base + info.header_offset,
            };
        }
        saw_pdf_prefix = saw_pdf_prefix or dummy_prefix;
        if (!saw_structural_marker and hasPdfStructuralMarker(win)) {
            saw_structural_marker = true;
        }

        file_pos += n;
        const keep = @min(64, win.len);
        std.mem.copyForwards(u8, chunk_buf[0..keep], win[win.len - keep .. win.len]);
        carry = keep;
    }

    // Pass 3: lenient `PDF-` without leading `%` in first 1024 bytes (e.g. `\nPDF-1.5`, `%/LRPDF-1.3`).
    if (findHeaderWithPrefix(slice, "PDF-", &saw_pdf_prefix)) |info| {
        return info;
    }

    if (saw_structural_marker) {
        return .{
            .version = .{ .major = 1, .minor = 4 },
            .header_offset = 0,
        };
    }

    return if (saw_pdf_prefix) error.InvalidVersion else error.MissingHeader;
}

fn findHeaderWithPrefix(slice: []const u8, prefix: []const u8, saw_prefix: *bool) ?HeaderInfo {
    var search_pos: usize = 0;
    while (std.mem.indexOfPos(u8, slice, search_pos, prefix)) |start| {
        saw_prefix.* = true;
        const ver_start = start + prefix.len;
        if (tryParseVersionAt(slice, ver_start)) |ver| {
            return .{
                .version = ver,
                .header_offset = start,
            };
        }
        search_pos = start + prefix.len;
    }
    return null;
}

fn tryParseVersionAt(slice: []const u8, start: usize) ?Version {
    if (start >= slice.len) return null;
    if (slice[start] < '0' or slice[start] > '9') return null;

    var p = start;
    var major: u8 = 0;
    while (p < slice.len and slice[p] >= '0' and slice[p] <= '9') : (p += 1) {
        const next: u16 = @as(u16, major) * 10 + (slice[p] - '0');
        major = @intCast(@min(next, 255));
    }

    if (p == slice.len or lexer_mod.isWhitespace(slice[p])) {
        // Missing minor (e.g. `%PDF-1\n`): default minor to 0.
        return .{ .major = major, .minor = 0 };
    }

    if (slice[p] != '.') {
        // e.g. `%PDF-1x7`: reject as invalid version.
        return null;
    }
    p += 1;

    if (p == slice.len or lexer_mod.isWhitespace(slice[p])) {
        return .{ .major = major, .minor = 0 };
    }
    if (slice[p] < '0' or slice[p] > '9') {
        return null;
    }

    var minor: u8 = 0;
    while (p < slice.len and slice[p] >= '0' and slice[p] <= '9') : (p += 1) {
        const next: u16 = @as(u16, minor) * 10 + (slice[p] - '0');
        minor = @intCast(@min(next, 255));
    }

    return .{ .major = major, .minor = minor };
}

fn hasPdfStructuralMarker(buf: []const u8) bool {
    var pos: usize = 0;
    while (pos < buf.len) {
        while (pos < buf.len and lexer_mod.isWhitespace(buf[pos])) : (pos += 1) {}
        if (pos >= buf.len) break;

        if (buf[pos] >= '0' and buf[pos] <= '9') {
            if (matchObjHeaderAt(buf, pos) != null) return true;
        } else if (buf.len - pos >= 4 and std.mem.eql(u8, buf[pos .. pos + 4], "xref")) {
            var q = pos + 4;
            if (q < buf.len and lexer_mod.isWhitespace(buf[q])) {
                while (q < buf.len and lexer_mod.isWhitespace(buf[q])) : (q += 1) {}
                if (q < buf.len and buf[q] >= '0' and buf[q] <= '9') return true;
            }
        } else if (buf.len - pos >= 7 and std.mem.eql(u8, buf[pos .. pos + 7], "trailer")) {
            var q = pos + 7;
            if (q < buf.len and (lexer_mod.isWhitespace(buf[q]) or buf[q] == '<')) {
                while (q < buf.len and lexer_mod.isWhitespace(buf[q])) : (q += 1) {}
                if (q + 1 < buf.len and buf[q] == '<' and buf[q + 1] == '<') return true;
            }
        }

        if (lexer_mod.isDelimiter(buf[pos])) {
            pos += 1;
        } else {
            while (pos < buf.len and lexer_mod.isRegular(buf[pos])) : (pos += 1) {}
        }
    }
    return false;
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

/// Scans the tail of `source` (up to 4 KiB) backwards for the last standalone `xref` table keyword
/// (excluding `startxref`), returning its absolute byte offset when present.
fn findLastXRefInTail(source: ByteSource) anyerror!?u64 {
    const total = source.len();
    if (total == 0) return null;

    const tail_len: usize = @intCast(@min(total, max_startxref_tail_bytes));
    const tail_start = total - tail_len;
    var buf: [max_startxref_tail_bytes]u8 = undefined;
    const got = try source.readRange(tail_start, buf[0..tail_len]);
    const tail = buf[0..got];

    var end_pos: usize = tail.len;
    while (std.mem.lastIndexOf(u8, tail[0..end_pos], "xref")) |idx| {
        const prev_ok = (idx == 0) or lexer_mod.isWhitespace(tail[idx - 1]);
        const after = idx + 4;
        const next_ok = (after < tail.len) and lexer_mod.isWhitespace(tail[after]);
        if (prev_ok and next_ok) {
            return tail_start + idx;
        }
        if (idx == 0) break;
        end_pos = idx;
    }
    return null;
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
    const startxref_opt = try findStartXRef(source);
    if (startxref_opt) |startxref_off| {
        if (try tryLoadStandardXRef(gpa, doc_arena, names, source, header.header_offset, startxref_off, opts)) |res| {
            return res;
        }
    }

    // Secondary recovery: if `startxref` was missing or pointed to a corrupt offset, check for a
    // standalone `xref` keyword near EOF (still verified via `verifyXRefEntries`).
    if (try findLastXRefInTail(source)) |tail_xref_abs| {
        const already_tried = if (startxref_opt) |s|
            (s == tail_xref_abs or (std.math.add(u64, header.header_offset, s) catch 0) == tail_xref_abs)
        else
            false;
        if (!already_tried) {
            const rel_off = if (tail_xref_abs >= header.header_offset) tail_xref_abs - header.header_offset else tail_xref_abs;
            if (try tryLoadStandardXRef(gpa, doc_arena, names, source, header.header_offset, rel_off, opts)) |res| {
                return res;
            }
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
            @intCast(chain_depth),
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
    section_gen: u32,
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
                    xref_base,
                    abs_off,
                    section_gen,
                    &lex,
                    entries,
                    opts.max_objects,
                ) catch |err| {
                    const retryable = switch (err) {
                        error.UnexpectedEof,
                        error.UnterminatedString,
                        error.UnterminatedHexString,
                        => true,
                        else => false,
                    };
                    if (source == .paged and retryable and window_size < 16 * 1024 * 1024 and abs_off + view.bytes.len < source.len()) {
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
                                    var stm_window_size: usize = 256 * 1024;
                                    while (true) {
                                        const stm_view = try readSectionWindow(gpa, source, s_abs, stm_window_size);
                                        defer stm_view.deinit(gpa);
                                        var stm_lex = Lexer.init(stm_view.bytes);
                                        _ = parseXRefStreamObject(
                                            gpa,
                                            doc_arena,
                                            names,
                                            source,
                                            s_abs,
                                            section_gen,
                                            &stm_lex,
                                            entries,
                                            opts,
                                        ) catch |err| {
                                            switch (err) {
                                                error.OutOfMemory,
                                                error.MemoryBudgetExceeded,
                                                error.MissingStreamDecoder,
                                                => return err,
                                                error.UnexpectedEof,
                                                error.UnterminatedString,
                                                error.UnterminatedHexString,
                                                error.InvalidXRef,
                                                => {
                                                    if (source == .paged and stm_window_size < 16 * 1024 * 1024 and s_abs + stm_view.bytes.len < source.len()) {
                                                        stm_window_size *= 4;
                                                        continue;
                                                    }
                                                    break;
                                                },
                                                else => break,
                                            }
                                        };
                                        break;
                                    }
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
                    null,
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
    xref_base: u64,
    abs_off: u64,
    section_gen: u32,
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

                var effective_first_obj = first_obj;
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
                                    if (g_i64 < 0) return error.InvalidXRef;
                                    gen_u16 = @intCast(@min(g_i64, std.math.maxInt(u16)));
                                    const flag_tok = lex.next() catch return error.UnexpectedEof;
                                    switch (flag_tok) {
                                        .keyword => |fkw| {
                                            if (fkw.len == 1 and (fkw[0] == 'n' or fkw[0] == 'f')) {
                                                flag_char = if (entry_off_i64 == 0 and g_i64 >= 65535) 'f' else fkw[0];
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
                                        const parsed_gen = std.fmt.parseInt(u32, kw[0 .. kw.len - 1], 10) catch {
                                            return error.InvalidXRef;
                                        };
                                        gen_u16 = @intCast(@min(parsed_gen, std.math.maxInt(u16)));
                                        flag_char = if (entry_off_i64 == 0 and parsed_gen >= 65535) 'f' else kw[kw.len - 1];
                                    } else {
                                        return error.InvalidXRef;
                                    }
                                },
                                else => return error.InvalidXRef,
                            }

                            // Classic PDF producer bug: subsection header written as `1 N` instead of `0 N`,
                            // starting with object 0's `0000000000 65535 f` entry. Verify against real file headers.
                            if (i == 0 and first_obj == 1 and count >= 2 and entry_off_i64 == 0 and gen_u16 == 65535 and flag_char == 'f') {
                                if (isOffByOneAsciiSubsection(source, xref_base, lex.*, count - 1)) {
                                    effective_first_obj = 0;
                                }
                            }

                            const obj_idx = effective_first_obj + i;
                            if (!entries.items[obj_idx].isPopulated()) {
                                entries.items[obj_idx] = .{
                                    .payload_a = @intCast(entry_off_i64),
                                    .payload_b = if (flag_char == 'n') 0 else section_gen,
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
        .copy_strings = source == .paged,
    };
    const trailer_val = try parser_mod.parseValue(lex, &pctx);
    const trailer_dict = trailer_val.asDict() orelse return error.InvalidXRef;

    return .{
        .trailer = trailer_dict,
        .prev_offset = extractPrevOffset(trailer_dict),
    };
}

fn extractPrevOffset(dict: DictView) ?u64 {
    const val = dict.get(.Prev) orelse return null;
    return switch (val) {
        .int => |p| if (p >= 0) @intCast(p) else null,
        // Tolerate broken generators (e.g. old tiff2pdf / JHOVE PDF-HUL-157) that emit `/Prev <off> 0 R`.
        .indirect => |ref| if (ref.gen == 0) ref.num else null,
        else => null,
    };
}

fn isOffByOneAsciiSubsection(
    source: ByteSource,
    xref_base: u64,
    lex_copy: Lexer,
    remaining: usize,
) bool {
    var lex = lex_copy;
    const probe_limit = @min(remaining, 8);
    var k: usize = 1;
    while (k <= probe_limit) : (k += 1) {
        const off_tok = lex.next() catch return false;
        const entry_off_i64 = switch (off_tok) {
            .int => |v| v,
            else => return false,
        };
        if (entry_off_i64 < 0) return false;

        const gen_tok = lex.next() catch return false;
        var gen_u16: u16 = 0;
        var flag_char: u8 = 0;
        switch (gen_tok) {
            .int => |g_i64| {
                if (g_i64 < 0 or g_i64 > std.math.maxInt(u16)) return false;
                gen_u16 = @intCast(g_i64);
                const flag_tok = lex.next() catch return false;
                switch (flag_tok) {
                    .keyword => |fkw| {
                        if (fkw.len == 1 and (fkw[0] == 'n' or fkw[0] == 'f')) {
                            flag_char = fkw[0];
                        } else return false;
                    },
                    else => return false,
                }
            },
            .keyword => |kw| {
                if (kw.len >= 2 and (kw[kw.len - 1] == 'n' or kw[kw.len - 1] == 'f')) {
                    gen_u16 = std.fmt.parseInt(u16, kw[0 .. kw.len - 1], 10) catch return false;
                    flag_char = kw[kw.len - 1];
                } else return false;
            },
            else => return false,
        }

        if (flag_char == 'n' and entry_off_i64 > 0) {
            const off: u64 = @intCast(entry_off_i64);
            const matches_zero_based = verifySingleObjHeader(source, xref_base, @intCast(k), gen_u16, off);
            const matches_one_based = verifySingleObjHeader(source, xref_base, @intCast(k + 1), gen_u16, off);
            return matches_zero_based and !matches_one_based;
        }
    }
    return false;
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
    hybrid_section_gen: ?u32,
    lex: *Lexer,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    opts: XRefOptions,
) anyerror!SectionResult {
    var pctx = parser_mod.ParseContext{
        .allocator = doc_arena,
        .names = names,
        .base_offset = abs_off,
        .source = source,
        .copy_strings = source == .paged,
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
            const cur = entries.items[obj_idx];
            // ISO 32000-1 §7.5.8.4: in a hybrid-reference section, objects hidden as `f` (free) in the
            // same section's ASCII xref table are populated by that section's `/XRefStm`.
            const can_write = !cur.isPopulated() or
                (hybrid_section_gen != null and cur.kind == .free and cur.payload_b == hybrid_section_gen.? and (entry_type == 1 or entry_type == 2));
            if (can_write) {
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

    return .{
        .trailer = dict,
        .prev_offset = extractPrevOffset(dict),
    };
}

/// O(1) verification that sampled `.in_file` entries point to `N G obj` at `xref_base + offset`.
/// Strictly verifies `/Root` when `.in_file`, ignores offset-0 placeholder entries, and requires
/// a majority of sampled non-zero `.in_file` entries to match so a single stale/placeholder entry
/// does not discard an otherwise valid XRef stream (preserving compressed `/ObjStm` entries).
pub fn verifyXRefEntries(
    source: ByteSource,
    xref_base: u64,
    entries: []const XRefEntry,
    trailer: DictView,
) bool {
    var checked: usize = 0;
    var matched: usize = 0;
    var root_idx: ?usize = null;

    // Prioritize verifying `/Root` if it is an `.in_file` object (and reject if marked `.free`).
    if (trailer.getRef(.Root)) |root_ref| {
        if (root_ref.num < entries.len) {
            const e = entries[root_ref.num];
            if (e.kind == .free) return false;
            if (e.kind == .in_file) {
                if (!verifySingleObjHeader(source, xref_base, root_ref.num, e.gen, e.payload_a)) {
                    return false;
                }
                root_idx = root_ref.num;
                checked += 1;
                matched += 1;
            }
        } else {
            return false;
        }
    }

    // Also verify `/Encrypt` if present as an `.in_file` object so shifted/corrupt
    // encryption dicts trigger linear-scan recovery instead of failing open/corrupt.
    if (trailer.getRef(.Encrypt)) |enc_ref| {
        if (enc_ref.num < entries.len) {
            const e = entries[enc_ref.num];
            if (e.kind == .free) return false;
            if (e.kind == .in_file) {
                if (!verifySingleObjHeader(source, xref_base, enc_ref.num, e.gen, e.payload_a)) {
                    return false;
                }
            }
        } else {
            return false;
        }
    }

    // Verify up to 8 additional non-zero `.in_file` entries.
    for (entries, 0..) |e, idx| {
        if (checked >= 8) break;
        if (e.kind != .in_file) continue;
        if (root_idx != null and idx == root_idx.?) continue;
        // Skip offset-0 placeholder slots (common in Word/Acrobat XRef streams for unused IDs).
        if (e.payload_a == 0) continue;
        checked += 1;
        if (verifySingleObjHeader(source, xref_base, @intCast(idx), e.gen, e.payload_a)) {
            matched += 1;
        }
    }

    if (checked == 0) return true;
    return matched * 2 >= checked;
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

const ObjStmCandidate = struct {
    num: u32,
    abs_offset: u64,
};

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

    var objstm_candidates: std.ArrayListUnmanaged(ObjStmCandidate) = .empty;
    defer objstm_candidates.deinit(gpa);

    var found_trailer: ?DictView = null;
    var catalog_ref: ?ObjRef = null;
    var pages_holder_ref: ?ObjRef = null;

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
                true,
                &entries,
                &objstm_candidates,
                &found_trailer,
                &catalog_ref,
                &pages_holder_ref,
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
                const is_final_chunk = (file_pos + got >= total_len);
                try scanBufferForObjects(
                    gpa,
                    doc_arena,
                    names,
                    source,
                    window,
                    window_base,
                    is_final_chunk,
                    &entries,
                    &objstm_candidates,
                    &found_trailer,
                    &catalog_ref,
                    &pages_holder_ref,
                    opts.max_objects,
                );
                file_pos += got;
                const keep = @min(overlap, window.len);
                std.mem.copyForwards(u8, buf[0..keep], window[window.len - keep .. window.len]);
                carry = keep;
            }
        },
    }

    // Index compressed objects inside any detected `/Type /ObjStm` streams so pages/catalogs
    // stored in object streams survive XRef reconstruction.
    if (objstm_candidates.items.len > 0) {
        try indexObjStmCandidates(
            gpa,
            names,
            source,
            &entries,
            objstm_candidates.items,
            &catalog_ref,
            found_trailer != null and found_trailer.?.get(.Root) != null,
            opts,
        );
    }

    // If no trailer with `/Root` was found, synthesize one from detected `/Type /Catalog`
    // (or a dict holding `/Pages <ref>` when `/Type` itself was corrupted).
    const final_trailer: DictView = blk: {
        if (found_trailer) |t| {
            if (t.get(.Root) != null) break :blk t;
        }
        const root = catalog_ref orelse pages_holder_ref orelse return error.MissingRoot;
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

fn indexObjStmCandidates(
    gpa: std.mem.Allocator,
    names: *const NameTable,
    source: ByteSource,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    candidates: []const ObjStmCandidate,
    catalog_ref: *?ObjRef,
    has_trailer_root: bool,
    opts: XRefOptions,
) anyerror!void {
    var temp_arena = std.heap.ArenaAllocator.init(gpa);
    defer temp_arena.deinit();

    var local_names = NameTable.initOverlay(gpa, names);
    defer local_names.deinit();

    var seen_stm: VisitedSet = .{};
    defer seen_stm.deinit(gpa);

    const InFileLenResolver = struct {
        entries: []const XRefEntry,
        source: ByteSource,
        arena: std.mem.Allocator,
        names: *NameTable,

        fn parseRefValue(self: *const @This(), ref: ObjRef) std.mem.Allocator.Error!?Value {
            if (ref.num >= self.entries.len) return null;
            const e = self.entries[ref.num];
            if (e.kind != .in_file) return null;
            const v = readSectionWindow(self.arena, self.source, e.payload_a, 4096) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            var lex = Lexer.init(v.bytes);
            var pctx = parser_mod.ParseContext{
                .allocator = self.arena,
                .names = self.names,
                .base_offset = e.payload_a,
                .source = self.source,
            };
            const parsed = parser_mod.parseIndirectObject(&lex, &pctx) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            return parsed.value;
        }

        fn resolveInt(self: *const @This(), val: Value) std.mem.Allocator.Error!?u64 {
            var cur = val;
            var hops: u8 = 0;
            while (cur == .indirect) : (hops += 1) {
                if (hops >= 8) return null;
                cur = (try self.parseRefValue(cur.indirect)) orelse return null;
            }
            const n = cur.asInt() orelse return null;
            return if (n >= 0) @intCast(n) else null;
        }

        pub fn onBudgetExceeded(_: *const @This()) std.mem.Allocator.Error!Value {
            return .null_val;
        }

        pub fn resolveDirect(
            self: *const @This(),
            val: Value,
            _: u8,
            chain_anc: *[32]u64,
            chain_len: *u8,
        ) std.mem.Allocator.Error!Value {
            var cur = val;
            while (cur == .indirect) {
                const target_key = cur.indirect.toKey();
                for (chain_anc[0..chain_len.*]) |seen| {
                    if (seen == target_key) return .null_val;
                }
                if (chain_len.* >= chain_anc.len) return .null_val;
                chain_anc[chain_len.*] = target_key;
                chain_len.* += 1;
                cur = (try self.parseRefValue(cur.indirect)) orelse return .null_val;
            }
            return cur;
        }

        fn resolveCallback(ctx_ptr: *anyopaque, ref: ObjRef) anyerror!?u64 {
            const self: *const @This() = @ptrCast(@alignCast(ctx_ptr));
            return try self.resolveInt(.{ .indirect = ref });
        }
    };

    for (candidates) |cand| {
        if (cand.num >= entries.items.len) continue;
        const entry = entries.items[cand.num];
        if (entry.kind != .in_file or entry.payload_a != cand.abs_offset) continue;
        if (!try seen_stm.insert(gpa, cand.num)) continue;

        _ = temp_arena.reset(.retain_capacity);
        local_names.clearRetainingCapacity();

        const view = readSectionWindow(gpa, source, cand.abs_offset, 64 * 1024) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer view.deinit(gpa);
        if (view.bytes.len == 0) continue;

        var len_resolver = InFileLenResolver{
            .entries = entries.items,
            .source = source,
            .arena = temp_arena.allocator(),
            .names = &local_names,
        };
        var lex = Lexer.init(view.bytes);
        var pctx = parser_mod.ParseContext{
            .allocator = temp_arena.allocator(),
            .names = &local_names,
            .base_offset = cand.abs_offset,
            .source = source,
            .length_resolver = .{ .ctx = &len_resolver, .resolve = InFileLenResolver.resolveCallback },
        };
        const parsed = parser_mod.parseIndirectObject(&lex, &pctx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const st = parsed.value.asStream() orelse continue;
        if (st.dict.getName(.Type) != .ObjStm and !(st.dict.contains(.First) and st.dict.contains(.N))) continue;

        const n_u64 = (try len_resolver.resolveInt(st.dict.get(.N) orelse continue)) orelse continue;
        const first_u64 = (try len_resolver.resolveInt(st.dict.get(.First) orelse continue)) orelse continue;
        const n_objects = std.math.cast(u32, n_u64) orelse continue;
        const first_offset = std.math.cast(u32, first_u64) orelse continue;
        if (n_objects == 0 or n_objects > opts.max_objects) continue;

        const raw_len = std.math.cast(usize, st.data_len) orelse continue;
        const raw_view = source.sliceAt(gpa, st.data_offset, raw_len) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer raw_view.deinit(gpa);

        var decoded_owned: ?[]u8 = null;
        defer if (decoded_owned) |d| gpa.free(d);

        const effective_dict = try types.resolveFilterDict(len_resolver.arena, st.dict, &len_resolver);
        const data: []const u8 = if (effective_dict.contains(.Filter)) blk: {
            const decoder = opts.stream_decoder orelse continue;
            const dec = decoder.decode(decoder.ctx, gpa, effective_dict, raw_view.bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            decoded_owned = dec;
            break :blk dec;
        } else raw_view.bytes;

        const stm_entries = objstm_mod.parseObjStmHeader(gpa, data, n_objects, first_offset) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(stm_entries);

        for (stm_entries, 0..) |se, idx_in_stm| {
            const obj_num = se.obj_num.toInt();
            if (obj_num == 0 or obj_num == cand.num or obj_num >= opts.max_objects) continue;
            try ensureEntryCapacity(gpa, entries, obj_num + 1, opts.max_objects);
            if (!entries.items[obj_num].isPopulated()) {
                entries.items[obj_num] = .{
                    .payload_a = cand.num,
                    .payload_b = @intCast(idx_in_stm),
                    .gen = 0,
                    .kind = .compressed,
                    ._flags = XRefEntry.flag_populated,
                };
            }

            if (!has_trailer_root and catalog_ref.* == null) {
                const start = std.math.add(usize, first_offset, se.rel_offset) catch continue;
                if (start < data.len) {
                    var obj_lex = Lexer.init(data[start..]);
                    var obj_ctx = parser_mod.ParseContext{
                        .allocator = temp_arena.allocator(),
                        .names = &local_names,
                    };
                    if (parser_mod.parseValue(&obj_lex, &obj_ctx)) |val| {
                        if (val.asDict()) |d| {
                            if (d.getName(.Type) == .Catalog) {
                                catalog_ref.* = ObjRef.init(obj_num, 0);
                            }
                        }
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {},
                    }
                }
            }
        }
    }
}

fn scanBufferForObjects(
    gpa: std.mem.Allocator,
    doc_arena: std.mem.Allocator,
    names: *NameTable,
    source: ByteSource,
    buf: []const u8,
    base_offset: u64,
    is_final_chunk: bool,
    entries: *std.ArrayListUnmanaged(XRefEntry),
    objstm_candidates: *std.ArrayListUnmanaged(ObjStmCandidate),
    found_trailer: *?DictView,
    catalog_ref: *?ObjRef,
    pages_holder_ref: *?ObjRef,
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
                    .copy_strings = source == .paged,
                };
                if (parser_mod.parseValue(&tlex, &pctx)) |val| {
                    if (val.asDict()) |d| {
                        if (d.get(.Root) != null or found_trailer.* == null) {
                            found_trailer.* = d;
                        }
                    }
                    pos = tlex.pos;
                    continue;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
            }
        }

        // Check for `<num> <gen> obj` starting with an ASCII digit at a non-NUL token boundary.
        if (buf[pos] >= '0' and buf[pos] <= '9' and (pos == 0 or buf[pos - 1] != 0)) {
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
                            .copy_strings = source == .paged,
                        };
                        if (parser_mod.parseValue(&peek_lex, &pctx)) |val| {
                            if (val.asDict()) |d| {
                                const ty = d.getName(.Type);
                                if (ty == .Catalog) {
                                    catalog_ref.* = ObjRef.init(m.num, m.gen);
                                } else if (ty == .XRef and d.get(.Root) != null) {
                                    found_trailer.* = d;
                                } else if (ty == .ObjStm or (d.contains(.First) and d.contains(.N))) {
                                    try objstm_candidates.append(gpa, .{
                                        .num = m.num,
                                        .abs_offset = base_offset + pos,
                                    });
                                }
                                if (ty != .Pages and ty != .Page and d.getRef(.Pages) != null) {
                                    pages_holder_ref.* = ObjRef.init(m.num, m.gen);
                                }
                            }
                            pos = peek_lex.pos;

                            // If followed by `stream`, jump past `endstream` (or `endobj` if `endstream` is missing/corrupted).
                            const after_dict_tok = peek_lex.next() catch .eof;
                            if (after_dict_tok == .keyword and std.mem.eql(u8, after_dict_tok.keyword, "stream")) {
                                var body_start = peek_lex.pos;
                                if (body_start < buf.len and buf[body_start] == '\r') {
                                    body_start += 1;
                                    if (body_start < buf.len and buf[body_start] == '\n') body_start += 1;
                                } else if (body_start < buf.len and buf[body_start] == '\n') {
                                    body_start += 1;
                                }

                                // Fast path: if direct integer `/Length` lands right before `endstream` or `endobj`, jump directly.
                                var jumped = false;
                                if (val.asDict()) |sd| {
                                    if (sd.getInt(.Length)) |len_i64| {
                                        if (len_i64 >= 0) {
                                            if (std.math.cast(usize, len_i64)) |len_u| {
                                                if (std.math.add(usize, body_start, len_u)) |after_len| {
                                                    if (after_len <= buf.len) {
                                                        const probe_end = @min(buf.len, after_len + 64);
                                                        const probe_slice = buf[after_len..probe_end];
                                                        if (findKeywordAtBoundary(probe_slice, 0, "endstream")) |rel| {
                                                            pos = after_len + rel + "endstream".len;
                                                            jumped = true;
                                                        } else if (findKeywordAtBoundary(probe_slice, 0, "endobj")) |rel| {
                                                            pos = after_len + rel + "endobj".len;
                                                            jumped = true;
                                                        }
                                                    }
                                                } else |_| {}
                                            }
                                        }
                                    }
                                }

                                if (!jumped) {
                                    if (findEndstreamFollowedByEndobj(buf, body_start)) |after_endobj| {
                                        pos = after_endobj;
                                    } else {
                                        const es_opt = findKeywordAtBoundary(buf, body_start, "endstream");
                                        const eo_opt = findKeywordAtBoundary(buf, body_start, "endobj");
                                        if (es_opt) |es_idx| {
                                            if (eo_opt != null and eo_opt.? < es_idx) {
                                                pos = eo_opt.? + "endobj".len;
                                            } else {
                                                pos = es_idx + "endstream".len;
                                            }
                                        } else if (eo_opt) |eo_idx| {
                                            pos = eo_idx + "endobj".len;
                                        } else if (is_final_chunk) {
                                            pos = body_start;
                                        } else {
                                            // Stream extends past current chunk.
                                            return;
                                        }
                                    }
                                }
                            }
                            continue;
                        } else |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {},
                        }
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

fn skipPdfWsAndComments(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len) {
        if (lexer_mod.isWhitespace(buf[i])) {
            i += 1;
            continue;
        }
        if (buf[i] == '%') {
            while (i < buf.len and buf[i] != '\r' and buf[i] != '\n') : (i += 1) {}
            continue;
        }
        break;
    }
    return i;
}

/// Finds a token-boundary `endstream` immediately followed (after optional PDF
/// whitespace/comments) by a token-boundary `endobj`, returning the offset right
/// after `endobj`. Prevents embedded literal `endstream` bytes inside a stream
/// payload from prematurely terminating linear-scan recovery.
fn findEndstreamFollowedByEndobj(buf: []const u8, start: usize) ?usize {
    var search = start;
    while (findKeywordAtBoundary(buf, search, "endstream")) |es_idx| {
        const after_es = es_idx + "endstream".len;
        const next_tok = skipPdfWsAndComments(buf, after_es);
        const eo_kw = "endobj";
        if (next_tok + eo_kw.len <= buf.len and std.mem.eql(u8, buf[next_tok .. next_tok + eo_kw.len], eo_kw)) {
            const after_eo = next_tok + eo_kw.len;
            if (after_eo == buf.len or lexer_mod.isWhitespace(buf[after_eo]) or lexer_mod.isDelimiter(buf[after_eo])) {
                return after_eo;
            }
        }
        search = after_es;
    }
    return null;
}

fn findKeywordAtBoundary(buf: []const u8, start: usize, kw: []const u8) ?usize {
    var search = start;
    while (std.mem.indexOfPos(u8, buf, search, kw)) |idx| {
        const prev_ok = (idx == 0) or lexer_mod.isWhitespace(buf[idx - 1]);
        const after = idx + kw.len;
        const next_ok = (after == buf.len) or lexer_mod.isWhitespace(buf[after]) or lexer_mod.isDelimiter(buf[after]);
        if (prev_ok and next_ok) return idx;
        search = idx + kw.len;
    }
    return null;
}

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

test "parseHeader accepts lenient malformed headers and headerless PDFs while rejecting garbage" {
    // Missing minor: %PDF-1
    const h1 = try parseHeader(ByteSource.fromMemory("%PDF-1\n1 0 obj << /Type /Catalog >> endobj\n"));
    try std.testing.expectEqual(@as(u8, 1), h1.version.major);
    try std.testing.expectEqual(@as(u8, 0), h1.version.minor);

    // Multi-digit major clamped to u8: %PDF-429497296.0s
    const h2 = try parseHeader(ByteSource.fromMemory("junk%PDF-429497296.0staype\n"));
    try std.testing.expectEqual(@as(u8, 255), h2.version.major);
    try std.testing.expectEqual(@as(u8, 0), h2.version.minor);

    // Missing leading %: \nPDF-1.5
    const h3 = try parseHeader(ByteSource.fromMemory("\nPDF-1.5\n1 0 obj << /Type /Catalog >> endobj\n"));
    try std.testing.expectEqual(@as(u8, 1), h3.version.major);
    try std.testing.expectEqual(@as(u8, 5), h3.version.minor);

    // Prefixed comment junk before PDF-: %/LRPDF-1.3
    const h4 = try parseHeader(ByteSource.fromMemory("%/LRPDF-1.3\n1 0 obj << /Type /Catalog >> endobj\n"));
    try std.testing.expectEqual(@as(u8, 1), h4.version.major);
    try std.testing.expectEqual(@as(u8, 3), h4.version.minor);

    // Headerless PDF containing indirect objects: fallback to header_offset=0, version 1.4.
    const h5 = try parseHeader(ByteSource.fromMemory("5 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"));
    try std.testing.expectEqual(@as(u8, 1), h5.version.major);
    try std.testing.expectEqual(@as(u8, 4), h5.version.minor);
    try std.testing.expectEqual(@as(u64, 0), h5.header_offset);

    // Truly non-PDF garbage must still fail cleanly with MissingHeader / InvalidVersion.
    try std.testing.expectError(error.MissingHeader, parseHeader(ByteSource.fromMemory("not a pdf at all")));
    try std.testing.expectError(error.InvalidVersion, parseHeader(ByteSource.fromMemory("%PDF-1x7\n")));
}

test "verifyXRefEntries tolerates offset-0 placeholder and isolated stale entry while rejecting corrupt XRef" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.5\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off3 = buf.items.len;
    try buf.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n");

    // XRef stream where obj 1 & 3 are valid in_file, obj 2 is compressed in ObjStm 5,
    // and obj 4 is a placeholder in_file entry with offset 0 (like annotation-caret-ink.pdf).
    const xref_off = buf.items.len;
    const stm_bytes = [_]u8{
        0, 0, 0, 0, // obj 0: free
        1, @truncate(off1 >> 8), @truncate(off1 & 0xFF), 0, // obj 1: valid
        2, 0, 5, 0, // obj 2: compressed in ObjStm 5
        1, @truncate(off3 >> 8), @truncate(off3 & 0xFF), 0, // obj 3: valid
        1, 0, 0, 0, // obj 4: offset-0 placeholder!
    };
    try buf.print(
        alloc,
        "6 0 obj\n<< /Type /XRef /Size 7 /Root 1 0 R /W [1 2 1] /Index [0 5] /Length {d} >>\nstream\n",
        .{stm_bytes.len},
    );
    try buf.appendSlice(alloc, &stm_bytes);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");
    try buf.print(alloc, "startxref\n{d}\n%%EOF\n", .{xref_off});

    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    // Must accept the valid XRef stream directly without falling back to linear scan!
    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[2].kind);
    try std.testing.expectEqual(@as(u64, 5), xr.entries[2].payload_a);
}

test "rebuildXRefLinearScan indexes compressed objects inside /ObjStm streams" {
    const MockXorDecoder = struct {
        fn decode(_: *anyopaque, allocator: std.mem.Allocator, _: DictView, raw: []const u8) anyerror![]u8 {
            const out = try allocator.alloc(u8, raw.len);
            for (raw, 0..) |b, i| out[i] = b ^ 0x33;
            return out;
        }
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.5\n");
    // Obj 1 is top-level Catalog referencing /Pages 2 0 R (which lives inside ObjStm 10!).
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    // Obj 3 is top-level Page (also appears in ObjStm 10 — top-level must NOT be overwritten!).
    try buf.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n");

    // Filtered ObjStm 10 containing obj 2 (/Pages), obj 4 (/Font), and stale obj 3.
    const objstm_plain = "2 0 4 42 3 70 << /Type /Pages /Kids [3 0 R] /Count 1 >> << /Type /Font /BaseFont /Helvetica >> (stale)";
    const objstm_enc = try alloc.alloc(u8, objstm_plain.len);
    defer alloc.free(objstm_enc);
    for (objstm_plain, 0..) |b, i| objstm_enc[i] = b ^ 0x33;

    try buf.print(
        alloc,
        "10 0 obj\n<< /Type /ObjStm /Filter /FlateDecode /N 3 /First 14 /Length {d} >>\nstream\n",
        .{objstm_enc.len},
    );
    try buf.appendSlice(alloc, objstm_enc);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");
    // No xref/startxref at all -> forces rebuildXRefLinearScan!
    try buf.appendSlice(alloc, "%%EOF\n");

    var dec_ctx: u8 = 0;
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

    try std.testing.expect(xr.reconstructed);
    // Obj 2 and Obj 4 recovered as compressed inside ObjStm 10!
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[2].kind);
    try std.testing.expectEqual(@as(u64, 10), xr.entries[2].payload_a);
    try std.testing.expectEqual(@as(u32, 0), xr.entries[2].payload_b);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[4].kind);
    try std.testing.expectEqual(@as(u64, 10), xr.entries[4].payload_a);
    try std.testing.expectEqual(@as(u32, 1), xr.entries[4].payload_b);
    // Top-level Obj 3 stays .in_file (not overwritten by ObjStm)!
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[3].kind);

    // Also verify /ObjStm with corrupted /Type key still gets indexed via /First + /N,
    // and /Catalog with corrupted /Type still recovers /Root via /Pages <ref>.
    const corrupted_type_pdf =
        \\%PDF-1.6
        \\1 0 obj
        \\<< /Pages 2 0 R /Type /Broken >>
        \\endobj
        \\5 0 obj
        \\<< /N 1 /First 4 /Length 43 >>
        \\stream
        \\2 0 << /Type /Pages /Kids [] /Count 0 >>
        \\endstream
        \\endobj
        \\%%EOF
    ;
    const src2 = ByteSource.fromMemory(corrupted_type_pdf);
    const h2 = try parseHeader(src2);
    const xr2 = try loadXRef(alloc, doc_arena.allocator(), &names, src2, h2, .{});
    defer alloc.free(xr2.entries);
    try std.testing.expect(xr2.reconstructed);
    try std.testing.expect(ObjRef.eql(ObjRef.init(1, 0), xr2.trailer.getRef(.Root).?));
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr2.entries[2].kind);
    try std.testing.expectEqual(@as(u64, 5), xr2.entries[2].payload_a);
}

test "rebuildXRefLinearScan recovers catalog after stream with missing endstream keyword" {
    const pdf =
        \\%PDF-1.4
        \\1 0 obj
        \\<< /Type /Pages /Kids [2 0 R] /Count 1 >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Page /Parent 1 0 R /MediaBox [0 0 612 792] /Contents 3 0 R >>
        \\endobj
        \\3 0 obj
        \\<< /Length 13 >>
        \\stream
        \\BT (Hi) Tj ET
        \\
        \\endobj
        \\4 0 obj
        \\<< /Type /Catalog /Pages 1 0 R >>
        \\endobj
        \\%%EOF
    ;
    const alloc = std.testing.allocator;
    const src = ByteSource.fromMemory(pdf);
    const h = try parseHeader(src);
    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(xr.reconstructed);
    try std.testing.expect(ObjRef.eql(ObjRef.init(4, 0), xr.trailer.getRef(.Root).?));
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[4].kind);
}

test "loadXRef follows indirect /Prev reference and fixes off-by-one 1-based ASCII xref subsection" {
    const alloc = std.testing.allocator;

    // 1. /Prev written as `N 0 R` indirect ref (JHOVE PDF-HUL-157 / old tiff2pdf).
    var buf1: std.ArrayListUnmanaged(u8) = .empty;
    defer buf1.deinit(alloc);
    try buf1.appendSlice(alloc, "%PDF-1.3\n");
    const p1_off1 = buf1.items.len;
    try buf1.appendSlice(alloc, "1 0 obj\n<< /Type /Page /Parent 3 0 R >>\nendobj\n");
    const p1_off2 = buf1.items.len;
    try buf1.appendSlice(alloc, "2 0 obj\n<< /Type /Catalog /Pages 3 0 R >>\nendobj\n");
    const p1_off3 = buf1.items.len;
    try buf1.appendSlice(alloc, "3 0 obj\n<< /Type /Pages /Kids [1 0 R] /Count 1 >>\nendobj\n");
    const p1_prev_xref = buf1.items.len;
    try buf1.appendSlice(alloc, "xref\n0 2\n0000000000 65535 f \n");
    try buf1.print(alloc, "{d:0>10} 00000 n \n", .{p1_off1});
    try buf1.appendSlice(alloc, "trailer\n<< /Size 2 >>\n");
    const p1_main_xref = buf1.items.len;
    try buf1.appendSlice(alloc, "xref\n2 2\n");
    try buf1.print(alloc, "{d:0>10} 00000 n \n", .{p1_off2});
    try buf1.print(alloc, "{d:0>10} 00000 n \n", .{p1_off3});
    try buf1.print(alloc, "trailer\n<< /Size 4 /Root 2 0 R /Prev {d} 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ p1_prev_xref, p1_main_xref });

    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const src1 = ByteSource.fromMemory(buf1.items);
    const h1 = try parseHeader(src1);
    const xr1 = try loadXRef(alloc, doc_arena.allocator(), &names, src1, h1, .{});
    defer alloc.free(xr1.entries);
    try std.testing.expect(!xr1.reconstructed);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr1.entries[1].kind);
    try std.testing.expectEqual(@as(u64, p1_off1), xr1.entries[1].payload_a);

    // 2. Off-by-one ASCII xref subsection `1 4` starting with `0000000000 65535 f` (like issue7229.pdf).
    var buf2: std.ArrayListUnmanaged(u8) = .empty;
    defer buf2.deinit(alloc);
    try buf2.appendSlice(alloc, "%PDF-1.4\n");
    const p2_off1 = buf2.items.len;
    try buf2.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const p2_off2 = buf2.items.len;
    try buf2.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const p2_off3 = buf2.items.len;
    try buf2.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n");
    const p2_prev_xref = buf2.items.len;
    try buf2.appendSlice(alloc, "xref\n1 4\n0000000000 65535 f \n");
    try buf2.print(alloc, "{d:0>10} 00000 n \n", .{p2_off1});
    try buf2.print(alloc, "{d:0>10} 00000 n \n", .{p2_off2});
    try buf2.print(alloc, "{d:0>10} 00000 n \n", .{p2_off3});
    try buf2.appendSlice(alloc, "trailer\n<< /Size 4 /Root 1 0 R >>\n");
    const p2_top_xref = buf2.items.len;
    try buf2.appendSlice(alloc, "xref\n0 1\n0000000000 65535 f \n1 2\n");
    try buf2.print(alloc, "{d:0>10} 00000 n \n", .{p2_off1});
    try buf2.print(alloc, "{d:0>10} 00000 n \n", .{p2_off2});
    try buf2.print(alloc, "trailer\n<< /Size 4 /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ p2_prev_xref, p2_top_xref });

    const src2 = ByteSource.fromMemory(buf2.items);
    const h2 = try parseHeader(src2);
    const xr2 = try loadXRef(alloc, doc_arena.allocator(), &names, src2, h2, .{});
    defer alloc.free(xr2.entries);
    try std.testing.expect(!xr2.reconstructed);
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr2.entries[3].kind);
    try std.testing.expectEqual(@as(u64, p2_off3), xr2.entries[3].payload_a);
}

test "loadXRef recovers valid tail xref table when startxref offset is corrupt" {
    const alloc = std.testing.allocator;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);

    try buf.appendSlice(alloc, "%PDF-1.4\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const off3 = buf.items.len;
    try buf.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n");
    // Duplicate/corrupt trailing object 3 that linear scan would overwrite obj 3 with if xref wasn't recovered!
    try buf.appendSlice(alloc, "3 0 obj\n<< /Length 0 >>\nstream\n\nendstream\nendobj\n");

    try buf.appendSlice(alloc, "xref\n0 4\n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off1});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off2});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off3});
    // Corrupt startxref pointing to bogus offset 99999 while valid xref is right above it in tail!
    try buf.appendSlice(alloc, "trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n99999\n%%EOF\n");

    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expectEqual(@as(u64, off3), xr.entries[3].payload_a);
}

test "rebuildXRefLinearScan ignores NUL-prefixed object headers inside binary garbage" {
    const alloc = std.testing.allocator;
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n" ++
        "2 0 obj\n<< /Type /Pages /Kids [5 0 R] /Count 1 >>\nendobj\n" ++
        "5 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n" ++
        "\xff\xfe\x00\x005 0 obj\n<< /Length 0 >>\nstream\n\nendstream\nendobj\n" ++
        "%%EOF\n";

    var doc_arena = std.heap.ArenaAllocator.init(alloc);
    defer doc_arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();

    const src = ByteSource.fromMemory(pdf);
    const h = try parseHeader(src);
    const xr = try loadXRef(alloc, doc_arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);

    try std.testing.expect(xr.reconstructed);
    const real_off5 = std.mem.indexOf(u8, pdf, "\n5 0 obj").? + 1;
    try std.testing.expectEqual(@as(u64, real_off5), xr.entries[5].payload_a);
}

test "rebuildXRefLinearScan propagates OutOfMemory and resolves indirect Filter and DecodeParms on ObjStm" {
    var linear_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer linear_buf.deinit(std.testing.allocator);
    try linear_buf.appendSlice(std.testing.allocator, "%PDF-1.7\n");
    for (1..25) |idx| {
        try linear_buf.print(std.testing.allocator, "{d} 0 obj\n<< /DummyKey (aaaaaaaaaaaaaaaaaaaa) /Arr [1 2 3 4] >>\nendobj\n", .{idx});
    }
    try linear_buf.appendSlice(std.testing.allocator, "25 0 obj\n<< /Type /Catalog /Pages 26 0 R >>\nendobj\n%%EOF\n");

    const linear_src = ByteSource.fromMemory(linear_buf.items);
    const h = try parseHeader(linear_src);

    var succeeded = false;
    var fi: usize = 0;
    while (fi < 300) : (fi += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fi });
        const falloc = failing.allocator();
        var doc_arena = std.heap.ArenaAllocator.init(falloc);
        defer doc_arena.deinit();
        var names = NameTable.init(falloc);
        defer names.deinit();

        const xr = loadXRef(falloc, doc_arena.allocator(), &names, linear_src, h, .{}) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer falloc.free(xr.entries);
        try std.testing.expect(ObjRef.eql(ObjRef.init(25, 0), xr.trailer.getRef(.Root).?));
        succeeded = true;
        break;
    }
    try std.testing.expect(succeeded);

    const MockObjStmDecoder = struct {
        saw_flate: bool = false,
        saw_pred: i64 = 0,
        saw_cols: i64 = 0,
        fn decode(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, dict: DictView, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.saw_flate = (dict.getName(.Filter) == .FlateDecode);
            if (dict.getDict(.DecodeParms)) |pd| {
                self.saw_pred = pd.getInt(.Predictor) orelse -1;
                self.saw_cols = pd.getInt(.Columns) orelse -1;
            }
            return allocator.dupe(u8, raw);
        }
    };
    const objstm_pdf =
        "%PDF-1.6\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "6 0 obj /FlateDecode endobj\n" ++
        "7 0 obj 12 endobj\n" ++
        "8 0 obj 5 endobj\n" ++
        "10 0 obj\n<< /Type /ObjStm /Filter 6 0 R /DecodeParms << /Predictor 7 0 R /Columns 8 0 R >> /N 1 /First 4 /Length 43 >>\nstream\n" ++
        "2 0 << /Type /Pages /Kids [] /Count 0 >>\nendstream\nendobj\n%%EOF\n";
    var mdec = MockObjStmDecoder{};
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    var names2 = NameTable.init(std.testing.allocator);
    defer names2.deinit();
    const src2 = ByteSource.fromMemory(objstm_pdf);
    const h2 = try parseHeader(src2);
    const xr2 = try loadXRef(std.testing.allocator, arena2.allocator(), &names2, src2, h2, .{
        .stream_decoder = .{ .ctx = &mdec, .decode = MockObjStmDecoder.decode },
    });
    defer std.testing.allocator.free(xr2.entries);
    try std.testing.expect(mdec.saw_flate);
    try std.testing.expectEqual(@as(i64, 12), mdec.saw_pred);
    try std.testing.expectEqual(@as(i64, 5), mdec.saw_cols);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr2.entries[2].kind);
}

test "loadXRef populates hybrid /XRefStm entries marked free in same ASCII xref and prefers real %PDF- past 1024 bytes" {
    const alloc = std.testing.allocator;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "%PDF-1.6\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");
    const stm_off = buf.items.len;
    const stm_bytes = [_]u8{
        2, 0, 10, 0,
        2, 0, 10, 1,
    };
    try buf.print(alloc, "5 0 obj\n<< /Type /XRef /Size 6 /W [1 2 1] /Index [3 2] /Length {d} >>\nstream\n", .{stm_bytes.len});
    try buf.appendSlice(alloc, &stm_bytes);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");
    const xref_off = buf.items.len;
    try buf.appendSlice(alloc, "xref\n0 6\n0000000003 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off1});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off2});
    try buf.appendSlice(alloc, "0000000004 65535 f \n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{stm_off});
    try buf.print(alloc, "trailer\n<< /Size 6 /Root 1 0 R /XRefStm {d} >>\nstartxref\n{d}\n%%EOF\n", .{ stm_off, xref_off });

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();
    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    const xr = try loadXRef(alloc, arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[3].kind);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[4].kind);

    var wrap: std.ArrayListUnmanaged(u8) = .empty;
    defer wrap.deinit(alloc);
    try wrap.appendSlice(alloc, "# Wrapper targeting PDF-2.0 processor\n");
    try wrap.appendNTimes(alloc, 'x', 1200);
    const expected_hdr_off = wrap.items.len;
    try wrap.appendSlice(alloc, "%PDF-2.0\n1 0 obj << /Type /Catalog >> endobj\n");
    const wh = try parseHeader(ByteSource.fromMemory(wrap.items));
    try std.testing.expectEqual(@as(u64, expected_hdr_off), wh.header_offset);
    try std.testing.expectEqual(@as(u8, 2), wh.version.major);
}

test "loadXRef follows /Prev chain deeper than 64 updates" {
    const alloc = std.testing.allocator;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "%PDF-1.7\n");

    const obj1_off = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    const obj2_off = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n");

    var prev_xref: ?usize = null;
    const total_updates: usize = 100;
    for (0..total_updates) |i| {
        const obj_num = 3 + i;
        const obj_off = buf.items.len;
        try buf.print(alloc, "{d} 0 obj {d} endobj\n", .{ obj_num, i });
        const xref_off = buf.items.len;
        if (i == 0) {
            try buf.appendSlice(alloc, "xref\n0 4\n0000000000 65535 f \n");
            try buf.print(alloc, "{d:0>10} 00000 n \n", .{obj1_off});
            try buf.print(alloc, "{d:0>10} 00000 n \n", .{obj2_off});
            try buf.print(alloc, "{d:0>10} 00000 n \n", .{obj_off});
            try buf.print(alloc, "trailer << /Size 4 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});
        } else {
            try buf.print(alloc, "xref\n{d} 1\n{d:0>10} 00000 n \n", .{ obj_num, obj_off });
            try buf.print(alloc, "trailer << /Size {d} /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ obj_num + 1, prev_xref.?, xref_off });
        }
        prev_xref = xref_off;
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();
    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    const xr = try loadXRef(alloc, arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);
    try std.testing.expect(!xr.reconstructed);
    // Earliest update object (3) must be loaded even though depth is 100 > 64.
    try std.testing.expectEqual(XRefEntry.Kind.in_file, xr.entries[3].kind);
}

test "loadXRef reconstructs when /Encrypt XRef entry offset is shifted even if >=50% entries match" {
    const alloc = std.testing.allocator;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "%PDF-1.4\n");
    const o1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    const o2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n");
    const o3 = buf.items.len;
    try buf.appendSlice(alloc, "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n");
    const o4 = buf.items.len;
    try buf.appendSlice(alloc, "4 0 obj << /Length 0 >> stream\n\nendstream endobj\n");
    const o5 = buf.items.len;
    try buf.appendSlice(alloc, "5 0 obj << /Filter /Standard /V 1 /R 2 >> endobj\n");
    const xref_off = buf.items.len;
    try buf.appendSlice(alloc, "xref\n0 6\n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{o1});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{o2});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{o3});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{o4});
    // Intentionally corrupt /Encrypt offset by +2 bytes (4/5 entries still match!).
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{o5 + 2});
    try buf.print(alloc, "trailer << /Size 6 /Root 1 0 R /Encrypt 5 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var names = NameTable.init(alloc);
    defer names.deinit();
    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    const xr = try loadXRef(alloc, arena.allocator(), &names, src, h, .{});
    defer alloc.free(xr.entries);
    try std.testing.expect(xr.reconstructed);
    try std.testing.expectEqual(@as(u64, o5), xr.entries[5].payload_a);
    try std.testing.expect(xr.trailer.getRef(.Encrypt) != null);
}

test "loadXRef tolerates 65536 generation overflow in free/zero-offset ASCII XRef entries (InDesign quirk)" {
    const gpa = std.testing.allocator;
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [4 0 R] /Count 1 >> endobj\n" ++
        "4 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj\n";
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, pdf);
    const off1 = std.mem.indexOf(u8, buf.items, "1 0 obj").?;
    const off2 = std.mem.indexOf(u8, buf.items, "2 0 obj").?;
    const off4 = std.mem.indexOf(u8, buf.items, "4 0 obj").?;
    const xref1 = buf.items.len;
    try buf.print(
        gpa,
        "xref\n0 5\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n0000000000 65536 n \n{d:0>10} 00000 n \n" ++
            "trailer << /Size 5 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, off4, xref1 },
    );
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var names = NameTable.init(gpa);
    defer names.deinit();
    const src = ByteSource.fromMemory(buf.items);
    const h = try parseHeader(src);
    const xr = try loadXRef(gpa, arena.allocator(), &names, src, h, .{});
    defer gpa.free(xr.entries);
    try std.testing.expect(!xr.reconstructed);
    try std.testing.expect(xr.entries[3].kind == .free);
    try std.testing.expect(xr.entries[4].kind == .in_file);
    try std.testing.expectEqual(@as(u64, off4), xr.entries[4].payload_a);
}

test "loadXRef reads hybrid /XRefStm larger than 256 KiB from paged ByteSource" {
    const gpa = std.testing.allocator;
    const MockPaged = struct {
        data: []const u8,
        fn readAt(ctx: *anyopaque, offset: u64, dest: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (offset >= self.data.len) return 0;
            const start: usize = @intCast(offset);
            const n = @min(dest.len, self.data.len - start);
            @memcpy(dest[0..n], self.data[start .. start + n]);
            return n;
        }
    };

    const RawDecoder = struct {
        fn decode(_: *anyopaque, alloc: std.mem.Allocator, _: DictView, raw: []const u8) anyerror![]u8 {
            return alloc.dupe(u8, raw);
        }
    };

    var pdf: std.ArrayListUnmanaged(u8) = .empty;
    defer pdf.deinit(gpa);
    try pdf.appendSlice(gpa, "%PDF-1.5\n");
    const off1 = pdf.items.len;
    try pdf.appendSlice(gpa, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    const off2 = pdf.items.len;
    try pdf.appendSlice(gpa, "2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n");

    // Build an uncompressed /XRefStm object padded with >260 KiB of leading comment/padding inside the dict header
    //? No, a >260 KiB stream body (using many /Index entries or padding bytes before `stream`) forces window > 256 KiB.
    const stm_off = pdf.items.len;
    const raw_xref = [_]u8{
        // obj 0: free
        0, 0, 0, 0, 0xFF, 0xFF,
        // obj 4: compressed inside ObjStm 3 at index 0
        2, 0, 0, 3, 0, 0,
    };
    const pad_len: usize = 270 * 1024;
    try pdf.appendSlice(gpa, "5 0 obj << /Type /XRef /Size 5 /W [1 3 2] /Index [0 1 4 1] /Length ");
    try pdf.print(gpa, "{d} /Pad (", .{raw_xref.len});
    try pdf.appendNTimes(gpa, 'A', pad_len);
    try pdf.appendSlice(gpa, ") >>\nstream\n");
    try pdf.appendSlice(gpa, &raw_xref);
    try pdf.appendSlice(gpa, "\nendstream\nendobj\n");

    const xref_off = pdf.items.len;
    try pdf.print(
        gpa,
        "xref\n0 3\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n" ++
            "trailer << /Size 5 /Root 1 0 R /XRefStm {d} >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, stm_off, xref_off },
    );

    var mock = MockPaged{ .data = pdf.items };
    const cache = try gpa.create(types.BlockCache);
    defer gpa.destroy(cache);
    cache.initInPlace();
    const src = ByteSource{ .paged = .{
        .ctx = &mock,
        .len = pdf.items.len,
        .read_at = MockPaged.readAt,
        .cache = cache,
    } };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var names = NameTable.init(gpa);
    defer names.deinit();
    var dummy_dec: u8 = 0;

    const h = try parseHeader(src);
    const xr = try loadXRef(gpa, arena.allocator(), &names, src, h, .{
        .stream_decoder = .{ .ctx = &dummy_dec, .decode = RawDecoder.decode },
    });
    defer gpa.free(xr.entries);

    try std.testing.expect(!xr.reconstructed);
    try std.testing.expect(xr.entries.len >= 5);
    try std.testing.expectEqual(XRefEntry.Kind.compressed, xr.entries[4].kind);
    try std.testing.expectEqual(@as(u64, 3), xr.entries[4].payload_a);
}

test "scanBufferForObjects ignores embedded endstream and prefers real endstream endobj" {
    const gpa = std.testing.allocator;
    const real_obj3 = "3 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n";
    // Object 4 has NO /Length, contains literal `endstream` + spoofed `3 0 obj` + `endobj` inside its payload,
    // followed later by the real `endstream\nendobj`.
    const pdf =
        "%PDF-1.4\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\n" ++
        real_obj3 ++
        "4 0 obj << /Fake 1 >>\nstream\n" ++
        "literal endstream\n3 0 obj << /Spoofed true >> endobj\nmore data\n" ++
        "endstream\nendobj\n" ++
        "xref\n0 0\ntrailer << /Size 5 /Root 1 0 R >>\nstartxref\n999999\n%%EOF\n";

    const expected_off3 = std.mem.indexOf(u8, pdf, real_obj3).?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var names = NameTable.init(gpa);
    defer names.deinit();
    const src = ByteSource.fromMemory(pdf);
    const h = try parseHeader(src);
    const xr = try loadXRef(gpa, arena.allocator(), &names, src, h, .{});
    defer gpa.free(xr.entries);

    try std.testing.expect(xr.reconstructed);
    try std.testing.expectEqual(@as(u64, expected_off3), xr.entries[3].payload_a);
}
