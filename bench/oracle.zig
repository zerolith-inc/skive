const std = @import("std");
const abi = @import("skive_abi");

const UTF8PROC_STABLE: c_int = 1 << 1;
const UTF8PROC_COMPAT: c_int = 1 << 2;
const UTF8PROC_COMPOSE: c_int = 1 << 3;
extern "c" fn utf8proc_map(str: [*]const u8, strlen: isize, dstptr: *?[*]u8, options: c_int) isize;

pub const CONSENSUS_F1_THRESHOLD: f64 = 0.990;
pub const CANDIDATE_CONSENSUS_F1_THRESHOLD: f64 = 0.995;
pub const SPLIT_UNION_RECALL_THRESHOLD: f64 = 0.85;
pub const WORD_AGREE_F1_THRESHOLD: f64 = 0.90;
pub const WORD_CAND_F1_THRESHOLD: f64 = 0.85;
pub const MD_CONSERVATION_F1_THRESHOLD: f64 = 0.92;
pub const MD_ORDER_TRIGRAM_THRESHOLD: f64 = 0.70;
pub const REGRESSION_EPSILON: f64 = 1e-9;

pub const Sha256Hex = [64]u8;

pub const F1Score = struct {
    f1: f64,
    ref_count: usize,
    cand_count: usize,
    intersection: usize,
};

pub const Gate1FileInput = struct {
    expect_valid: bool = true,
    error_code: abi.SkiveErrorCode = .ok,
    error_code_multi: ?abi.SkiveErrorCode = null,
    panicked: bool = false,
    timed_out: bool = false,
    sha256_single: Sha256Hex,
    sha256_multi: Sha256Hex,
    sha256_wasm: ?Sha256Hex = null,
    invalid_utf8: bool = false,
    control_chars: usize = 0,
    md_invalid_utf8: bool = false,
    md_control_chars: usize = 0,
    md_det_ok: bool = true,
    json_invalid_utf8: bool = false,
    json_control_chars: usize = 0,
    json_det_ok: bool = true,
    oracle_pages: u32 = 0,
    oracle_non_ws_chars: usize = 0,
    stats: abi.SkiveBenchStats = .{},
};

pub const Gate1Result = struct {
    passed: bool = true,
    files_checked: usize = 0,
    error_failures: usize = 0,
    panic_failures: usize = 0,
    timeout_failures: usize = 0,
    determinism_failures: usize = 0,
    zero_work_failures: usize = 0,
    invalid_utf8_failures: usize = 0,
    control_char_failures: usize = 0,
};

pub const Gate2FileInput = struct {
    expect_valid: bool = true,
    oracle_pages: u32 = 0,
    actual_pages: u64 = 0,
    expected_stream_sha256: ?Sha256Hex = null,
    actual_stream_sha256: ?Sha256Hex = null,
};

pub const Gate2Result = struct {
    passed: bool = true,
    files_checked: usize = 0,
    page_mismatches: usize = 0,
    stream_mismatches: usize = 0,
};

pub const Gate3FileInput = struct {
    pdftotext_text: []const u8,
    mutool_text: []const u8,
    candidate_text: []const u8,
    pdftotext_ok: bool = true,
    mutool_ok: bool = true,
    baseline_cp_f1: ?f64 = null,
    baseline_non_ws_chars: ?usize = null,
};

pub const Gate3FileOutcome = struct {
    is_consensus: bool,
    oracle_agreement_f1: f64,
    cp_f1: f64,
    trigram_f1: f64,
    word_f1: f64,
    split_recall: f64,
    passed: bool,
    silent_regression: bool,
    split_char_drop: bool,
    split_garbage: bool,
    ufffd_regression: bool,
    word_boundary_fail: bool,
    line_shattering: bool,
};

pub const Gate3Result = struct {
    passed: bool = true,
    files_checked: usize = 0,
    consensus_checked: usize = 0,
    consensus_failed: usize = 0,
    split_checked: usize = 0,
    split_char_drops: usize = 0,
    split_garbage_failures: usize = 0,
    silent_regressions: usize = 0,
    ufffd_regressions: usize = 0,
    word_boundary_failures: usize = 0,
    min_cp_f1: f64 = 1.0,
    min_trigram_f1: f64 = 1.0,
    min_word_f1: f64 = 1.0,
};

pub const MarkdownCheckResult = struct {
    passed: bool = true,
    invalid_utf8: bool = false,
    control_chars: usize = 0,
    table_pipe_mismatch: bool = false,
    conservation_fail: bool = false,
    order_fail: bool = false,
    cp_f1: f64 = 1.0,
    trigram_f1: f64 = 1.0,
};

pub const JsonCheckResult = struct {
    passed: bool = true,
    invalid_utf8: bool = false,
    control_chars: usize = 0,
    parse_error: bool = false,
    schema_error: bool = false,
    triage_mismatch: bool = false,
    span_error: bool = false,
    spans_checked: usize = 0,
};

pub fn sha256Hex(bytes: []const u8) Sha256Hex {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Counts NUL (`0x00`), non-whitespace C0 control bytes (`< 0x20` other than `\t`, `\n`, `\r`, `\x0c`),
/// and raw UTF-8 encodings of lone surrogates (`U+D800..U+DFFF`).
pub fn countDisallowedControlChars(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b < 0x20) {
            if (b != '\t' and b != '\n' and b != '\r' and b != 0x0C) {
                count += 1;
            }
        } else if (b == 0xED and i + 2 < bytes.len) {
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            if (b1 >= 0xA0 and b1 <= 0xBF and b2 >= 0x80 and b2 <= 0xBF) {
                count += 1;
                i += 2;
            }
        }
    }
    return count;
}

/// Counts occurrences of Unicode replacement character `U+FFFD` (`0xEF 0xBF 0xBD`).
pub fn countUfffd(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i + 2 < bytes.len) {
        if (bytes[i] == 0xEF and bytes[i + 1] == 0xBF and bytes[i + 2] == 0xBD) {
            count += 1;
            i += 3;
        } else {
            i += 1;
        }
    }
    return count;
}

fn nextCodepoint(bytes: []const u8, index: *usize) ?u21 {
    if (index.* >= bytes.len) return null;
    const b0 = bytes[index.*];
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
        index.* += 1;
        return 0xFFFD;
    };
    if (index.* + seq_len > bytes.len) {
        index.* += 1;
        return 0xFFFD;
    }
    const cp = std.unicode.utf8Decode(bytes[index.* .. index.* + seq_len]) catch {
        index.* += 1;
        return 0xFFFD;
    };
    index.* += seq_len;
    return cp;
}

fn isPageWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0B, 0x0085, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

fn isUnicodeWhitespace(cp: u21) bool {
    return cp == 0x0C or isPageWhitespace(cp);
}

fn isIgnoredFormatControl(cp: u21) bool {
    if (cp == 0x0000 or cp == 0x00AD or cp == 0xFEFF) return true;
    // Invisible Unicode Cf bidi isolate/embedding controls injected by pdftotext on RTL text.
    if (cp >= 0x200E and cp <= 0x200F) return true;
    if (cp >= 0x202A and cp <= 0x202E) return true;
    if (cp >= 0x2066 and cp <= 0x2069) return true;
    return false;
}

fn isPuaCodepoint(cp: u21) bool {
    return cp >= 0xE000 and cp <= 0xF8FF;
}

inline fn canonicalizeMultisetCp(cp: u21) u21 {
    // TeX / MacRoman / Adobe Glyph List `Delta` uses U+2206 (INCREMENT) interchangeably with U+0394 (GREEK CAPITAL LETTER DELTA).
    if (cp == 0x2206) return 0x0394;
    return cp;
}

fn isAllIgnoredPageWhitespace(slice: []const u8) bool {
    var idx: usize = 0;
    while (nextCodepoint(slice, &idx)) |cp| {
        if (cp == 0xFEFF or cp == 0x0000 or isPageWhitespace(cp)) continue;
        return false;
    }
    return true;
}

/// Splits extracted PDF text into page slices on `\x0c` (`0x0C`), dropping only
/// a trailing whitespace-only segment produced by a terminal form feed
/// (`pdftotext` ends with `\x0c`; `mutool` ends with `\x0c\n`).
pub fn splitPages(gpa: std.mem.Allocator, input: []const u8) ![][]const u8 {
    var pages: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer pages.deinit(gpa);

    var it = std.mem.splitScalar(u8, input, 0x0C);
    while (it.next()) |seg| {
        try pages.append(gpa, seg);
    }

    if (pages.items.len > 1 and isAllIgnoredPageWhitespace(pages.items[pages.items.len - 1])) {
        _ = pages.pop();
    }

    return pages.toOwnedSlice(gpa);
}

/// Folds intra-page runs of ASCII and Unicode whitespace into single ASCII spaces,
/// trims each page, and preserves `\x0c` (`0x0C`) page boundaries.
pub fn normalizeWhitespace(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    const pages = try splitPages(gpa, input);
    defer gpa.free(pages);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);

    var enc: [4]u8 = undefined;
    var last_page_empty = false;

    for (pages, 0..) |page, p_idx| {
        if (p_idx > 0) {
            try out.append(gpa, 0x0C);
        }
        var idx: usize = 0;
        var pending_space = false;
        var started = false;

        while (nextCodepoint(page, &idx)) |cp| {
            if (cp == 0xFEFF or cp == 0x0000) continue;
            if (isPageWhitespace(cp)) {
                if (started) pending_space = true;
                continue;
            }
            if (pending_space) {
                try out.append(gpa, ' ');
                pending_space = false;
            }
            const n = std.unicode.utf8Encode(cp, &enc) catch unreachable;
            try out.appendSlice(gpa, enc[0..n]);
            started = true;
        }
        last_page_empty = !started;
    }

    if (pages.len >= 2 and last_page_empty) {
        try out.append(gpa, 0x0C);
    }

    return out.toOwnedSlice(gpa);
}

fn isAllAscii(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b >= 0x80) return false;
    }
    return true;
}

/// Normalizes UTF-8 text via Unicode NFKC (`libutf8proc`), then strips whitespace
/// and invisible markers for layout-independent multiset F1 and 3-gram F1 comparisons.
/// Invalid UTF-8 bytes are decoded directly as `U+FFFD` (never silently repaired in Gate 1,
/// which validates raw candidate output with `std.unicode.utf8ValidateSlice`).
pub fn normalizeForMultiset(gpa: std.mem.Allocator, input: []const u8) ![]u21 {
    var buf: std.ArrayListUnmanaged(u21) = .empty;
    errdefer buf.deinit(gpa);

    if (isAllAscii(input)) {
        try buf.ensureTotalCapacity(gpa, input.len);
        for (input) |b| {
            if (b == 0 or isUnicodeWhitespace(b)) continue;
            buf.appendAssumeCapacity(b);
        }
        return buf.toOwnedSlice(gpa);
    }

    if (!std.unicode.utf8ValidateSlice(input)) {
        var idx: usize = 0;
        while (nextCodepoint(input, &idx)) |cp| {
            if (isIgnoredFormatControl(cp) or isUnicodeWhitespace(cp)) continue;
            try buf.append(gpa, canonicalizeMultisetCp(cp));
        }
        return buf.toOwnedSlice(gpa);
    }

    var mapped_ptr: ?[*]u8 = null;
    const mapped_len = utf8proc_map(
        input.ptr,
        @intCast(input.len),
        &mapped_ptr,
        UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_COMPAT,
    );
    if (mapped_len < 0) return error.Utf8ProcFailed;
    defer if (mapped_ptr) |p| std.c.free(p);

    const mapped = if (mapped_ptr) |p| p[0..@intCast(mapped_len)] else "";
    var idx: usize = 0;
    while (nextCodepoint(mapped, &idx)) |cp| {
        if (isIgnoredFormatControl(cp) or isUnicodeWhitespace(cp)) continue;
        try buf.append(gpa, canonicalizeMultisetCp(cp));
    }
    return buf.toOwnedSlice(gpa);
}

pub fn countNormalizedChars(gpa: std.mem.Allocator, input: []const u8) !usize {
    const cps = try normalizeForMultiset(gpa, input);
    defer gpa.free(cps);
    return cps.len;
}

fn computeF1(ref_count: usize, cand_count: usize, intersection: usize) F1Score {
    if (ref_count == 0 and cand_count == 0) {
        return .{
            .f1 = 1.0,
            .ref_count = 0,
            .cand_count = 0,
            .intersection = 0,
        };
    }
    if (ref_count == 0 or cand_count == 0) {
        return .{
            .f1 = 0.0,
            .ref_count = ref_count,
            .cand_count = cand_count,
            .intersection = 0,
        };
    }

    const inter_f: f64 = @floatFromInt(intersection);
    const ref_f: f64 = @floatFromInt(ref_count);
    const cand_f: f64 = @floatFromInt(cand_count);
    return .{
        .f1 = (2.0 * inter_f) / (ref_f + cand_f),
        .ref_count = ref_count,
        .cand_count = cand_count,
        .intersection = intersection,
    };
}

/// Computes raw codepoint multiset F1. `U+FFFD` NEVER earns a positive intersection hit:
/// emitting `U+FFFD` to match a broken reference oracle never receives credit.
fn codepointMultisetF1FromSlicesRaw(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len == 0 or cand_cps.len == 0) {
        return computeF1(ref_cps.len, cand_cps.len, 0);
    }

    var counts: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer counts.deinit(gpa);
    try counts.ensureTotalCapacity(gpa, @intCast(@min(ref_cps.len, std.math.maxInt(u32))));

    for (ref_cps) |cp| {
        if (cp == 0xFFFD) continue;
        const gop = try counts.getOrPut(gpa, cp);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var intersection: usize = 0;
    for (cand_cps) |cp| {
        if (cp == 0xFFFD) continue;
        if (counts.getPtr(cp)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                intersection += 1;
            }
        }
    }

    return computeF1(ref_cps.len, cand_cps.len, intersection);
}

pub fn codepointMultisetF1(gpa: std.mem.Allocator, ref_text: []const u8, cand_text: []const u8) !F1Score {
    const ref_cps = try normalizeForMultiset(gpa, ref_text);
    defer gpa.free(ref_cps);
    const cand_cps = try normalizeForMultiset(gpa, cand_text);
    defer gpa.free(cand_cps);
    return codepointMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
}

fn packTrigram(a: u21, b: u21, c: u21) u64 {
    return (@as(u64, a) << 42) | (@as(u64, b) << 21) | @as(u64, c);
}

/// Computes raw trigram multiset F1. Any trigram containing `U+FFFD` NEVER earns a positive hit.
fn trigramMultisetF1FromSlicesRaw(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len < 3 or cand_cps.len < 3) {
        return codepointMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
    }

    const ref_tris = ref_cps.len - 2;
    const cand_tris = cand_cps.len - 2;

    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer counts.deinit(gpa);
    try counts.ensureTotalCapacity(gpa, @intCast(@min(ref_tris, std.math.maxInt(u32))));

    for (0..ref_tris) |i| {
        const a = ref_cps[i];
        const b = ref_cps[i + 1];
        const c = ref_cps[i + 2];
        if (a == 0xFFFD or b == 0xFFFD or c == 0xFFFD) continue;
        const key = packTrigram(a, b, c);
        const gop = try counts.getOrPut(gpa, key);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var intersection: usize = 0;
    for (0..cand_tris) |i| {
        const a = cand_cps[i];
        const b = cand_cps[i + 1];
        const c = cand_cps[i + 2];
        if (a == 0xFFFD or b == 0xFFFD or c == 0xFFFD) continue;
        const key = packTrigram(a, b, c);
        if (counts.getPtr(key)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                intersection += 1;
            }
        }
    }

    return computeF1(ref_tris, cand_tris, intersection);
}

fn codepointMultisetF1CrossMode(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len == 0 or cand_cps.len == 0) {
        return computeF1(ref_cps.len, cand_cps.len, 0);
    }

    var counts: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer counts.deinit(gpa);
    try counts.ensureTotalCapacity(gpa, @intCast(@min(ref_cps.len, std.math.maxInt(u32))));

    for (ref_cps) |cp| {
        const gop = try counts.getOrPut(gpa, cp);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var intersection: usize = 0;
    for (cand_cps) |cp| {
        if (counts.getPtr(cp)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                intersection += 1;
            }
        }
    }
    return computeF1(ref_cps.len, cand_cps.len, intersection);
}

fn trigramMultisetF1CrossMode(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len < 3 or cand_cps.len < 3) {
        return codepointMultisetF1CrossMode(gpa, ref_cps, cand_cps);
    }

    const ref_tris = ref_cps.len - 2;
    const cand_tris = cand_cps.len - 2;

    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer counts.deinit(gpa);
    try counts.ensureTotalCapacity(gpa, @intCast(@min(ref_tris, std.math.maxInt(u32))));

    for (0..ref_tris) |i| {
        const key = packTrigram(ref_cps[i], ref_cps[i + 1], ref_cps[i + 2]);
        const gop = try counts.getOrPut(gpa, key);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var intersection: usize = 0;
    for (0..cand_tris) |i| {
        const key = packTrigram(cand_cps[i], cand_cps[i + 1], cand_cps[i + 2]);
        if (counts.getPtr(key)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                intersection += 1;
            }
        }
    }
    return computeF1(ref_tris, cand_tris, intersection);
}

pub fn trigramMultisetF1(gpa: std.mem.Allocator, ref_text: []const u8, cand_text: []const u8) !F1Score {
    const ref_cps = try normalizeForMultiset(gpa, ref_text);
    defer gpa.free(ref_cps);
    const cand_cps = try normalizeForMultiset(gpa, cand_text);
    defer gpa.free(cand_cps);
    return trigramMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
}

fn isWordChar(cp: u21) bool {
    if (cp < 0x20 or cp == 0x7F or cp == 0xFFFD) return false;
    if (isUnicodeWhitespace(cp) or isIgnoredFormatControl(cp)) return false;
    // ASCII punctuation & symbols.
    if ((cp >= 0x21 and cp <= 0x2F) or
        (cp >= 0x3A and cp <= 0x40) or
        (cp >= 0x5B and cp <= 0x60) or
        (cp >= 0x7B and cp <= 0x7E)) return false;
    // Latin-1 punctuation & math operators.
    if ((cp >= 0xA0 and cp <= 0xBF) or cp == 0xD7 or cp == 0xF7) return false;
    // General Punctuation, Arrows, Math Operators, Misc Technical, Geometric Shapes, Dingbats.
    if ((cp >= 0x2000 and cp <= 0x2BFF) or
        (cp >= 0x3000 and cp <= 0x303F) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF0F) or
        (cp >= 0xFF1A and cp <= 0xFF20) or
        (cp >= 0xFF3B and cp <= 0xFF40) or
        (cp >= 0xFF5B and cp <= 0xFF65)) return false;
    // CJK kana and ideographs do not use whitespace word boundaries.
    if ((cp >= 0x2E80 and cp <= 0x9FFF) or
        (cp >= 0x3040 and cp <= 0x30FF) or
        (cp >= 0x31F0 and cp <= 0x4DBF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFF66 and cp <= 0xFF9F) or
        (cp >= 0x20000 and cp <= 0x323AF)) return false;
    return true;
}

fn nfkcCopy(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    if (isAllAscii(text) or !std.unicode.utf8ValidateSlice(text)) {
        return gpa.dupe(u8, text);
    }
    var mapped_ptr: ?[*]u8 = null;
    const mapped_len = utf8proc_map(
        text.ptr,
        @intCast(text.len),
        &mapped_ptr,
        UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_COMPAT,
    );
    if (mapped_len < 0) return error.Utf8ProcFailed;
    defer if (mapped_ptr) |p| std.c.free(p);
    const mapped = if (mapped_ptr) |p| p[0..@intCast(mapped_len)] else "";
    return gpa.dupe(u8, mapped);
}

fn tokenizeWords(gpa: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer words.deinit(gpa);

    var idx: usize = 0;
    var word_start: ?usize = null;
    while (idx < text.len) {
        const prev = idx;
        const cp = nextCodepoint(text, &idx) orelse break;
        if (!isWordChar(cp)) {
            if (word_start) |ws| {
                try words.append(gpa, text[ws..prev]);
                word_start = null;
            }
        } else {
            if (word_start == null) word_start = prev;
        }
    }
    if (word_start) |ws| {
        try words.append(gpa, text[ws..text.len]);
    }
    return words.toOwnedSlice(gpa);
}

pub fn wordMultisetF1(gpa: std.mem.Allocator, ref_text: []const u8, cand_text: []const u8) !F1Score {
    const ref_norm = try nfkcCopy(gpa, ref_text);
    defer gpa.free(ref_norm);
    const cand_norm = try nfkcCopy(gpa, cand_text);
    defer gpa.free(cand_norm);

    const ref_words = try tokenizeWords(gpa, ref_norm);
    defer gpa.free(ref_words);
    const cand_words = try tokenizeWords(gpa, cand_norm);
    defer gpa.free(cand_words);

    if (ref_words.len == 0 or cand_words.len == 0) {
        return computeF1(ref_words.len, cand_words.len, 0);
    }

    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer counts.deinit(gpa);
    for (ref_words) |w| {
        const gop = try counts.getOrPut(gpa, w);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var intersection: usize = 0;
    for (cand_words) |w| {
        if (counts.getPtr(w)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                intersection += 1;
            }
        }
    }
    return computeF1(ref_words.len, cand_words.len, intersection);
}

const LineStats = struct {
    non_empty_lines: usize = 0,
    single_char_lines: usize = 0,
};

fn computeLineStats(text: []const u8) LineStats {
    var st = LineStats{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        var idx: usize = 0;
        var cp_count: usize = 0;
        while (nextCodepoint(raw_line, &idx)) |cp| {
            if (isUnicodeWhitespace(cp) or cp == 0xFEFF or cp == 0x0000) continue;
            cp_count += 1;
            if (cp_count > 1) break;
        }
        if (cp_count > 0) {
            st.non_empty_lines += 1;
            if (cp_count == 1) st.single_char_lines += 1;
        }
    }
    return st;
}

fn isLineShattered(ref_text: []const u8, cand_text: []const u8) bool {
    const ref_st = computeLineStats(ref_text);
    const cand_st = computeLineStats(cand_text);
    if (cand_st.non_empty_lines < 8) return false;
    return cand_st.single_char_lines > @max(ref_st.single_char_lines * 3, 8) and
        cand_st.single_char_lines * 2 >= cand_st.non_empty_lines;
}

fn isRealChar(cp: u21) bool {
    return cp != 0xFFFD and cp >= 0x20;
}

fn computeRealUnionRecall(
    gpa: std.mem.Allocator,
    pdf_cps: []const u21,
    mu_cps: []const u21,
    cand_cps: []const u21,
    pdf_ok: bool,
    mu_ok: bool,
) !struct { recall: f64, denom: usize } {
    var pdf_real: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer pdf_real.deinit(gpa);
    var pdf_real_len: usize = 0;
    if (pdf_ok) {
        for (pdf_cps) |cp| {
            if (!isRealChar(cp)) continue;
            const g = try pdf_real.getOrPut(gpa, cp);
            g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
            pdf_real_len += 1;
        }
    }

    var mu_real: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer mu_real.deinit(gpa);
    var mu_real_len: usize = 0;
    if (mu_ok) {
        for (mu_cps) |cp| {
            if (!isRealChar(cp)) continue;
            const g = try mu_real.getOrPut(gpa, cp);
            g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
            mu_real_len += 1;
        }
    }

    if ((!pdf_ok or pdf_real_len == 0) and (!mu_ok or mu_real_len == 0)) {
        return .{ .recall = 1.0, .denom = 0 };
    }
    const denom: usize = if (pdf_real_len > 0 and mu_real_len > 0)
        @min(pdf_real_len, mu_real_len)
    else
        @max(pdf_real_len, mu_real_len);
    if (denom == 0) return .{ .recall = 1.0, .denom = 0 };

    // Build union multiset: max(pdf_real[c], mu_real[c]).
    var union_map: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer union_map.deinit(gpa);
    var pit = pdf_real.iterator();
    while (pit.next()) |e| {
        try union_map.put(gpa, e.key_ptr.*, e.value_ptr.*);
    }
    var mit = mu_real.iterator();
    while (mit.next()) |e| {
        const g = try union_map.getOrPut(gpa, e.key_ptr.*);
        if (g.found_existing) {
            g.value_ptr.* = @max(g.value_ptr.*, e.value_ptr.*);
        } else {
            g.value_ptr.* = e.value_ptr.*;
        }
    }

    var hit: usize = 0;
    for (cand_cps) |cp| {
        if (!isRealChar(cp)) continue;
        if (union_map.getPtr(cp)) |cnt| {
            if (cnt.* > 0) {
                cnt.* -= 1;
                hit += 1;
            }
        }
    }
    const capped_hit = @min(hit, denom);
    return .{
        .recall = @as(f64, @floatFromInt(capped_hit)) / @as(f64, @floatFromInt(denom)),
        .denom = denom,
    };
}

fn oracleTextIsClean(text: []const u8, norm_chars: usize) bool {
    if (norm_chars == 0) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    if (countDisallowedControlChars(text) != 0) return false;
    if (countUfffd(text) != 0) return false;
    return true;
}

fn countUfffdSlice(cps: []const u21) usize {
    var n: usize = 0;
    for (cps) |cp| {
        if (cp == 0xFFFD) n += 1;
    }
    return n;
}

fn hasPuaOrControlSlice(cps: []const u21) bool {
    for (cps) |cp| {
        if (isPuaCodepoint(cp)) return true;
        if (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r' and cp != 0x0C) return true;
    }
    return false;
}

fn isUnicodeMathSymbol(cp: u21) bool {
    return (cp >= 0x2190 and cp <= 0x22FF) or
        (cp >= 0x2A00 and cp <= 0x2AFF) or
        (cp >= 0x0391 and cp <= 0x03C9) or
        (cp >= 0x1D400 and cp <= 0x1D7FF) or
        cp == 0x00B1 or cp == 0x00D7 or cp == 0x00F7 or
        cp == 0x00AC or cp == 0x2032 or cp == 0x2033;
}

fn countUnicodeMathSymbols(cps: []const u21) usize {
    var n: usize = 0;
    for (cps) |cp| {
        if (isUnicodeMathSymbol(cp)) n += 1;
    }
    return n;
}

fn countNonPua(cps: []const u21) usize {
    var n: usize = 0;
    for (cps) |cp| {
        if (!isPuaCodepoint(cp)) n += 1;
    }
    return n;
}

fn countPuaOrControlSlice(cps: []const u21) usize {
    var n: usize = 0;
    for (cps) |cp| {
        if (isPuaCodepoint(cp) or (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r' and cp != 0x0C)) {
            n += 1;
        }
    }
    return n;
}

/// Case A: strict 1-for-1 multiset accounting across ALL scripts (including CJK/Unicode)
/// for oracle PUA/C0/OT1 math font substitutions. Returns the exact substitution credit
/// used on this page when all non-explained codepoints match at >= 0.995 multiset F1.
fn pagePassesOraclePuaMath(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !?usize {
    if (ref_cps.len == 0 or countUfffdSlice(cand_cps) != 0) return null;
    const ref_pua_or_c0 = countPuaOrControlSlice(ref_cps);
    const extra_math = countUnicodeMathSymbols(cand_cps) -| countUnicodeMathSymbols(ref_cps);
    if (ref_pua_or_c0 == 0 and extra_math == 0) return null;

    const explained = ref_pua_or_c0 + extra_math;
    if (ref_pua_or_c0 == 0 and explained * 20 > ref_cps.len) return null;

    const s = try codepointMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
    const sub_credit = @min(explained, ref_cps.len -| s.intersection);
    if (2 * (s.intersection + sub_credit) * 1000 < (ref_cps.len + cand_cps.len) * 995) {
        return null;
    }
    return sub_credit;
}

/// Computes per-codepoint reference-only stutter/overprint counts covered by:
/// (a) adjacent k-gram repeats (`1 <= k <= 32`), or
/// (b) 2nd+ occurrences on the same page of a 10-codepoint window appearing >= 3 times.
fn computeRefStutterCounts(gpa: std.mem.Allocator, ref_cps: []const u21) !std.AutoHashMapUnmanaged(u21, usize) {
    var counts: std.AutoHashMapUnmanaged(u21, usize) = .empty;
    errdefer counts.deinit(gpa);
    if (ref_cps.len < 2) return counts;

    const covered = try gpa.alloc(bool, ref_cps.len);
    defer gpa.free(covered);
    @memset(covered, false);

    const max_k = @min(@as(usize, 32), ref_cps.len / 2);
    var k: usize = 1;
    while (k <= max_k) : (k += 1) {
        var i: usize = 0;
        while (i + 2 * k <= ref_cps.len) : (i += 1) {
            if (std.mem.eql(u21, ref_cps[i .. i + k], ref_cps[i + k .. i + 2 * k])) {
                @memset(covered[i + k .. i + 2 * k], true);
            }
        }
    }

    if (ref_cps.len >= 10) {
        var freq: std.AutoHashMapUnmanaged([10]u21, u32) = .empty;
        defer freq.deinit(gpa);
        var i: usize = 0;
        while (i + 10 <= ref_cps.len) : (i += 1) {
            var key: [10]u21 = undefined;
            @memcpy(&key, ref_cps[i .. i + 10]);
            const gop = try freq.getOrPut(gpa, key);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }

        var seen: std.AutoHashMapUnmanaged([10]u21, void) = .empty;
        defer seen.deinit(gpa);
        i = 0;
        while (i + 10 <= ref_cps.len) : (i += 1) {
            var key: [10]u21 = undefined;
            @memcpy(&key, ref_cps[i .. i + 10]);
            if ((freq.get(key) orelse 0) < 3) continue;
            const gop = try seen.getOrPut(gpa, key);
            if (gop.found_existing) {
                @memset(covered[i .. i + 10], true);
            }
        }
    }

    for (covered, ref_cps) |b, cp| {
        if (!b) continue;
        const gop = try counts.getOrPut(gpa, cp);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    return counts;
}

/// Pure reference-only stutter/overprint budget (sum of per-codepoint stutter counts).
pub fn refStutterBudget(gpa: std.mem.Allocator, ref_cps: []const u21) !usize {
    var counts = try computeRefStutterCounts(gpa, ref_cps);
    defer counts.deinit(gpa);
    var total: usize = 0;
    var it = counts.valueIterator();
    while (it.next()) |v| total += v.*;
    return total;
}

/// Case B: verifies that a candidate deduplicated reference overprint stutter cleanly
/// with per-codepoint multiset stutter accounting. Returns the exact total credited
/// excess removed from `ref_cps` when accepted, or `null` otherwise.
fn pagePassesRefStutter(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !?usize {
    if (ref_cps.len == 0 or cand_cps.len == 0) return null;

    var ref_counts: std.AutoHashMapUnmanaged(u21, usize) = .empty;
    defer ref_counts.deinit(gpa);
    for (ref_cps) |cp| {
        if (cp == 0xFFFD) continue;
        const g = try ref_counts.getOrPut(gpa, cp);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
    }

    var cand_counts: std.AutoHashMapUnmanaged(u21, usize) = .empty;
    defer cand_counts.deinit(gpa);
    var cand_non_fffd: usize = 0;
    for (cand_cps) |cp| {
        if (cp == 0xFFFD) continue;
        cand_non_fffd += 1;
        const g = try cand_counts.getOrPut(gpa, cp);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
    }
    if (cand_non_fffd == 0) return null;

    var intersection: usize = 0;
    var rit = ref_counts.iterator();
    while (rit.next()) |e| {
        const key = e.key_ptr.*;
        const rc = e.value_ptr.*;
        const cc = cand_counts.get(key) orelse 0;
        // (1) Every distinct non-PUA non-U+FFFD codepoint must appear at least once.
        if (!isPuaCodepoint(key) and cc == 0) return null;
        intersection += @min(rc, cc);
    }

    // (2) Candidate precision >= 99.5%.
    if (intersection * 1000 < cand_non_fffd * 995) return null;

    // (3) Per-codepoint stutter credit capped by ref_count[k] -| cand_count[k].
    var stutter_counts = try computeRefStutterCounts(gpa, ref_cps);
    defer stutter_counts.deinit(gpa);

    var total_credited: usize = 0;
    var rit2 = ref_counts.iterator();
    while (rit2.next()) |e| {
        const key = e.key_ptr.*;
        const rc = e.value_ptr.*;
        const cc = cand_counts.get(key) orelse 0;
        const sc = stutter_counts.get(key) orelse 0;
        total_credited += @min(rc -| cc, sc);
    }

    // (4) Adjusted multiset F1 >= 0.995 after removing only exact per-codepoint stutter excess.
    const adj_ref = ref_cps.len -| total_credited;
    if (2 * intersection * 1000 < (adj_ref + cand_cps.len) * 995) return null;
    return total_credited;
}

fn normalizePagesForMultiset(gpa: std.mem.Allocator, text: []const u8) ![][]u21 {
    const raw_pages = try splitPages(gpa, text);
    defer gpa.free(raw_pages);

    var out = try gpa.alloc([]u21, raw_pages.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |p| gpa.free(p);
        gpa.free(out);
    }

    for (raw_pages, 0..) |page, i| {
        out[i] = try normalizeForMultiset(gpa, page);
        filled += 1;
    }
    return out;
}

fn freeNormalizedPages(gpa: std.mem.Allocator, pages: [][]u21) void {
    for (pages) |p| gpa.free(p);
    gpa.free(pages);
}

fn totalNormalizedChars(pages: []const []const u21) usize {
    var total: usize = 0;
    for (pages) |p| total += p.len;
    return total;
}

fn perPageCodepointF1Raw(gpa: std.mem.Allocator, ref_pages: []const []const u21, cand_pages: []const []const u21) !F1Score {
    if (ref_pages.len != cand_pages.len) {
        return .{
            .f1 = 0.0,
            .ref_count = totalNormalizedChars(ref_pages),
            .cand_count = totalNormalizedChars(cand_pages),
            .intersection = 0,
        };
    }

    var total_ref: usize = 0;
    var total_cand: usize = 0;
    var total_inter: usize = 0;
    for (ref_pages, cand_pages) |rp, cp| {
        const s = try codepointMultisetF1FromSlicesRaw(gpa, rp, cp);
        total_ref += s.ref_count;
        total_cand += s.cand_count;
        total_inter += s.intersection;
    }
    return computeF1(total_ref, total_cand, total_inter);
}

fn perPageTrigramF1Raw(gpa: std.mem.Allocator, ref_pages: []const []const u21, cand_pages: []const []const u21) !F1Score {
    if (ref_pages.len != cand_pages.len) {
        return .{
            .f1 = 0.0,
            .ref_count = totalNormalizedChars(ref_pages),
            .cand_count = totalNormalizedChars(cand_pages),
            .intersection = 0,
        };
    }

    var total_ref: usize = 0;
    var total_cand: usize = 0;
    var total_inter: usize = 0;
    for (ref_pages, cand_pages) |rp, cp| {
        const s = try trigramMultisetF1FromSlicesRaw(gpa, rp, cp);
        total_ref += s.ref_count;
        total_cand += s.cand_count;
        total_inter += s.intersection;
    }
    return computeF1(total_ref, total_cand, total_inter);
}

pub const ConsensusResult = struct {
    consensus: bool,
    agreement_f1: f64,
};

pub fn isConsensus(gpa: std.mem.Allocator, pdftotext_text: []const u8, mutool_text: []const u8) !ConsensusResult {
    const pdf_pages = try normalizePagesForMultiset(gpa, pdftotext_text);
    defer freeNormalizedPages(gpa, pdf_pages);
    const mu_pages = try normalizePagesForMultiset(gpa, mutool_text);
    defer freeNormalizedPages(gpa, mu_pages);

    const score = try perPageCodepointF1Raw(gpa, pdf_pages, mu_pages);
    return .{
        .consensus = (pdf_pages.len == mu_pages.len) and (score.f1 >= CONSENSUS_F1_THRESHOLD),
        .agreement_f1 = score.f1,
    };
}

/// Gate 1: safety (errors/panics/timeouts), strict UTF-8 & zero NUL/C0 control bytes
/// across `extract`, `markdown`, and `json`, determinism (`threads=1` vs `threads=N`),
/// and non-zero work proof (`SkiveBenchStats`).
pub fn evaluateGate1(files: []const Gate1FileInput) Gate1Result {
    var res = Gate1Result{};
    for (files) |f| {
        res.files_checked += 1;
        const code_multi = f.error_code_multi orelse f.error_code;
        if (f.panicked) res.panic_failures += 1;
        if (f.timed_out or f.error_code == .timeout or code_multi == .timeout) res.timeout_failures += 1;
        if (f.expect_valid and (f.error_code != .ok or code_multi != .ok)) res.error_failures += 1;

        var det_ok = f.md_det_ok and f.json_det_ok;
        if (f.expect_valid or (f.error_code == .ok and code_multi == .ok)) {
            if (!std.mem.eql(u8, &f.sha256_single, &f.sha256_multi)) {
                det_ok = false;
            }
            if (f.sha256_wasm) |wasm_hash| {
                if (!std.mem.eql(u8, &f.sha256_single, &wasm_hash)) {
                    det_ok = false;
                }
            }
        }
        if (!det_ok) res.determinism_failures += 1;

        if (f.expect_valid or f.error_code == .ok) {
            if (f.invalid_utf8 or f.md_invalid_utf8 or f.json_invalid_utf8) {
                res.invalid_utf8_failures += 1;
            }
            if (f.control_chars > 0 or f.md_control_chars > 0 or f.json_control_chars > 0) {
                res.control_char_failures += 1;
            }
        }

        if (f.expect_valid and f.error_code == .ok) {
            if (f.oracle_non_ws_chars > 0) {
                if (f.stats.glyphs_extracted == 0 or f.stats.pages_processed == 0) {
                    res.zero_work_failures += 1;
                }
            } else if (f.oracle_pages > 0 and f.stats.pages_processed == 0) {
                res.zero_work_failures += 1;
            }
        }
    }

    res.passed = (res.error_failures == 0 and
        res.panic_failures == 0 and
        res.timeout_failures == 0 and
        res.determinism_failures == 0 and
        res.zero_work_failures == 0 and
        res.invalid_utf8_failures == 0 and
        res.control_char_failures == 0);
    return res;
}

/// Gate 2: container metadata parity (page count and optional decompressed stream SHA-256) on valid PDFs.
pub fn evaluateGate2(files: []const Gate2FileInput) Gate2Result {
    var res = Gate2Result{};
    for (files) |f| {
        res.files_checked += 1;
        if (f.expect_valid and f.oracle_pages > 0 and f.actual_pages != f.oracle_pages) {
            res.page_mismatches += 1;
        }
        if (f.expected_stream_sha256) |expected| {
            if (f.actual_stream_sha256) |actual| {
                if (!std.mem.eql(u8, &expected, &actual)) {
                    res.stream_mismatches += 1;
                }
            } else {
                res.stream_mismatches += 1;
            }
        }
    }

    res.passed = (res.page_mismatches == 0 and res.stream_mismatches == 0);
    return res;
}

/// Gate 3 (single file, honest raw scoring — zero clamping, zero U+FFFD matching credit,
/// zero fake-bold/envelope waivers):
/// - Consensus (`pdftotext_ok and mutool_ok`, matching page count, raw cp F1 >= 0.990):
///   requires raw per-page cp F1 >= 0.995, trigram F1 >= 0.995 (when oracles agree on order),
///   word-boundary F1 >= 0.85 (when oracles agree on word boundaries >= 0.90), no line shattering,
///   and zero `U+FFFD` regressions against clean reference oracles.
/// - Split / single-oracle: flags >1% char drops, page mismatch (when both agree),
///   `U+FFFD` regressions when a clean reference oracle exists, and low non-`U+FFFD` recall (< 0.85)
///   against the reference union (rejects `"a" * N` or `U+FFFD * N` garbage).
pub fn evaluateGate3File(gpa: std.mem.Allocator, file: Gate3FileInput) !Gate3FileOutcome {
    const pdf_pages = try normalizePagesForMultiset(gpa, file.pdftotext_text);
    defer freeNormalizedPages(gpa, pdf_pages);
    const mu_pages = try normalizePagesForMultiset(gpa, file.mutool_text);
    defer freeNormalizedPages(gpa, mu_pages);
    const cand_pages = try normalizePagesForMultiset(gpa, file.candidate_text);
    defer freeNormalizedPages(gpa, cand_pages);

    const pdf_chars = totalNormalizedChars(pdf_pages);
    const mu_chars = totalNormalizedChars(mu_pages);
    const cand_chars = totalNormalizedChars(cand_pages);

    const both_ok = file.pdftotext_ok and file.mutool_ok;
    const agree = if (both_ok) try perPageCodepointF1Raw(gpa, pdf_pages, mu_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const tri_agree = if (both_ok) try perPageTrigramF1Raw(gpa, pdf_pages, mu_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const consensus = both_ok and (pdf_chars > 0 or mu_chars > 0) and (pdf_pages.len == mu_pages.len) and (agree.f1 >= CONSENSUS_F1_THRESHOLD);

    const cp_vs_pdf = if (file.pdftotext_ok) try perPageCodepointF1Raw(gpa, pdf_pages, cand_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const cp_vs_mu = if (file.mutool_ok) try perPageCodepointF1Raw(gpa, mu_pages, cand_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const cp_f1 = @max(cp_vs_pdf.f1, cp_vs_mu.f1);

    const tri_vs_pdf = if (file.pdftotext_ok) try perPageTrigramF1Raw(gpa, pdf_pages, cand_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const tri_vs_mu = if (file.mutool_ok) try perPageTrigramF1Raw(gpa, mu_pages, cand_pages) else F1Score{ .f1 = 0.0, .ref_count = 0, .cand_count = 0, .intersection = 0 };
    const trigram_f1 = @max(tri_vs_pdf.f1, tri_vs_mu.f1);

    const pdf_clean = file.pdftotext_ok and oracleTextIsClean(file.pdftotext_text, pdf_chars);
    const mu_clean = file.mutool_ok and oracleTextIsClean(file.mutool_text, mu_chars);
    const cand_ufffd = countUfffd(file.candidate_text);
    const clean_oracle_exists = if (both_ok)
        (pdf_clean and mu_clean)
    else
        ((file.pdftotext_ok and pdf_clean) or (file.mutool_ok and mu_clean));
    const ufffd_regression = clean_oracle_exists and cand_ufffd > 0;

    if (consensus) {
        const page_count_ok = (cand_pages.len == pdf_pages.len);
        var per_page_ok = page_count_ok;
        var doc_explained_ref_excess: usize = 0;
        var doc_explained_sub: usize = 0;
        var word_boundary_fail = false;
        var line_shattering = false;
        var min_word_f1: f64 = 1.0;

        if (page_count_ok) {
            const raw_pdf_pages = try splitPages(gpa, file.pdftotext_text);
            defer gpa.free(raw_pdf_pages);
            const raw_mu_pages = try splitPages(gpa, file.mutool_text);
            defer gpa.free(raw_mu_pages);
            const raw_cand_pages = try splitPages(gpa, file.candidate_text);
            defer gpa.free(raw_cand_pages);

            for (pdf_pages, mu_pages, cand_pages, 0..) |rp, mp, cp, p_idx| {
                const page_agree = try codepointMultisetF1FromSlicesRaw(gpa, rp, mp);
                if (page_agree.f1 < CONSENSUS_F1_THRESHOLD) continue;

                const page_tri_agree = try trigramMultisetF1FromSlicesRaw(gpa, rp, mp);
                const require_page_tri = page_tri_agree.f1 >= CONSENSUS_F1_THRESHOLD;

                const cp_r = try codepointMultisetF1FromSlicesRaw(gpa, rp, cp);
                const cp_m = try codepointMultisetF1FromSlicesRaw(gpa, mp, cp);
                const p_cp = @max(cp_r.f1, cp_m.f1);

                const tri_r = try trigramMultisetF1FromSlicesRaw(gpa, rp, cp);
                const tri_m = try trigramMultisetF1FromSlicesRaw(gpa, mp, cp);
                const p_tri = @max(tri_r.f1, tri_m.f1);

                if (p_cp < CANDIDATE_CONSENSUS_F1_THRESHOLD or (require_page_tri and p_tri < CANDIDATE_CONSENSUS_F1_THRESHOLD)) {
                    const pua_r = try pagePassesOraclePuaMath(gpa, rp, cp);
                    const pua_m = if (pua_r == null) try pagePassesOraclePuaMath(gpa, mp, cp) else null;
                    if (pua_r orelse pua_m) |sub_used| {
                        doc_explained_sub += sub_used;
                    } else {
                        const st_r = try pagePassesRefStutter(gpa, rp, cp);
                        const st_m = if (st_r == null) try pagePassesRefStutter(gpa, mp, cp) else null;
                        if (st_r orelse st_m) |excess_used| {
                            doc_explained_ref_excess += excess_used;
                        } else {
                            per_page_ok = false;
                        }
                    }
                }

                // Word-boundary & line-shattering check when reference oracles agree on spacing.
                if (p_idx < raw_pdf_pages.len and p_idx < raw_mu_pages.len and p_idx < raw_cand_pages.len) {
                    const word_agree = try wordMultisetF1(gpa, raw_pdf_pages[p_idx], raw_mu_pages[p_idx]);
                    if (word_agree.f1 >= WORD_AGREE_F1_THRESHOLD and word_agree.ref_count >= 4) {
                        const wr = try wordMultisetF1(gpa, raw_pdf_pages[p_idx], raw_cand_pages[p_idx]);
                        const wm = try wordMultisetF1(gpa, raw_mu_pages[p_idx], raw_cand_pages[p_idx]);
                        const p_word = @max(wr.f1, wm.f1);
                        if (p_word < min_word_f1) min_word_f1 = p_word;
                        if (p_word < WORD_CAND_F1_THRESHOLD) {
                            word_boundary_fail = true;
                        }
                    }
                    if (isLineShattered(raw_pdf_pages[p_idx], raw_cand_pages[p_idx]) and
                        isLineShattered(raw_mu_pages[p_idx], raw_cand_pages[p_idx]))
                    {
                        line_shattering = true;
                    }
                }
            }
        }

        var silent_regression = false;
        if (file.baseline_cp_f1) |base_cp| {
            if (cp_f1 + REGRESSION_EPSILON < base_cp) silent_regression = true;
        }
        const require_doc_tri = tri_agree.f1 >= CONSENSUS_F1_THRESHOLD;
        const doc_cp_best = if (cp_vs_mu.f1 > cp_vs_pdf.f1) cp_vs_mu else cp_vs_pdf;
        const has_alt_accounting = (doc_explained_ref_excess > 0 or doc_explained_sub > 0);
        const doc_scores_ok = if (!has_alt_accounting)
            (cp_f1 >= CANDIDATE_CONSENSUS_F1_THRESHOLD and
                (!require_doc_tri or trigram_f1 >= CANDIDATE_CONSENSUS_F1_THRESHOLD))
        else
            (2 * (doc_cp_best.intersection + doc_explained_sub) * 1000 >=
                ((doc_cp_best.ref_count -| doc_explained_ref_excess) + doc_cp_best.cand_count) * 995);
        const meets_threshold = per_page_ok and
            doc_scores_ok and
            !word_boundary_fail and
            !line_shattering and
            !ufffd_regression;

        return .{
            .is_consensus = true,
            .oracle_agreement_f1 = agree.f1,
            .cp_f1 = cp_f1,
            .trigram_f1 = trigram_f1,
            .word_f1 = min_word_f1,
            .split_recall = 1.0,
            .passed = meets_threshold and !silent_regression,
            .silent_regression = silent_regression,
            .split_char_drop = false,
            .split_garbage = false,
            .ufffd_regression = ufffd_regression,
            .word_boundary_fail = word_boundary_fail,
            .line_shattering = line_shattering,
        };
    }

    // Split or single-oracle evaluation: honest non-U+FFFD union recall + char-drop check.
    const all_oracles_empty = (!file.pdftotext_ok or pdf_chars == 0) and (!file.mutool_ok or mu_chars == 0);
    const ref_chars = file.baseline_non_ws_chars orelse if (pdf_chars > 0 and mu_chars > 0) @min(pdf_chars, mu_chars) else @max(pdf_chars, mu_chars);
    const drop_pct: usize = if (clean_oracle_exists) 99 else 92;
    const split_drop = !all_oracles_empty and (ref_chars > 0) and (cand_chars * 100 < ref_chars * drop_pct);
    const split_pages_ok = !both_ok or (pdf_pages.len != mu_pages.len) or (cand_pages.len == pdf_pages.len);

    // Flatten normalized codepoints for union recall check.
    var pdf_flat: std.ArrayListUnmanaged(u21) = .empty;
    defer pdf_flat.deinit(gpa);
    for (pdf_pages) |p| try pdf_flat.appendSlice(gpa, p);
    var mu_flat: std.ArrayListUnmanaged(u21) = .empty;
    defer mu_flat.deinit(gpa);
    for (mu_pages) |p| try mu_flat.appendSlice(gpa, p);
    var cand_flat: std.ArrayListUnmanaged(u21) = .empty;
    defer cand_flat.deinit(gpa);
    for (cand_pages) |p| try cand_flat.appendSlice(gpa, p);

    const recall_res = try computeRealUnionRecall(gpa, pdf_flat.items, mu_flat.items, cand_flat.items, file.pdftotext_ok, file.mutool_ok);
    const split_garbage = (recall_res.denom > 0) and (recall_res.recall < SPLIT_UNION_RECALL_THRESHOLD);

    return .{
        .is_consensus = false,
        .oracle_agreement_f1 = agree.f1,
        .cp_f1 = cp_f1,
        .trigram_f1 = trigram_f1,
        .word_f1 = 1.0,
        .split_recall = recall_res.recall,
        .passed = !split_drop and split_pages_ok and !split_garbage and !ufffd_regression,
        .silent_regression = false,
        .split_char_drop = split_drop,
        .split_garbage = split_garbage,
        .ufffd_regression = ufffd_regression,
        .word_boundary_fail = false,
        .line_shattering = false,
    };
}

/// Gate 3 (aggregate across corpus).
pub fn evaluateGate3(gpa: std.mem.Allocator, files: []const Gate3FileInput) !Gate3Result {
    var res = Gate3Result{};
    for (files) |f| {
        res.files_checked += 1;
        const outcome = try evaluateGate3File(gpa, f);
        if (outcome.ufffd_regression) res.ufffd_regressions += 1;
        if (outcome.is_consensus) {
            res.consensus_checked += 1;
            if (outcome.cp_f1 < res.min_cp_f1) res.min_cp_f1 = outcome.cp_f1;
            if (outcome.trigram_f1 < res.min_trigram_f1) res.min_trigram_f1 = outcome.trigram_f1;
            if (outcome.word_f1 < res.min_word_f1) res.min_word_f1 = outcome.word_f1;
            if (outcome.silent_regression) res.silent_regressions += 1;
            if (outcome.word_boundary_fail or outcome.line_shattering) res.word_boundary_failures += 1;
            if (!outcome.passed) res.consensus_failed += 1;
        } else {
            res.split_checked += 1;
            if (outcome.split_char_drop) res.split_char_drops += 1;
            if (outcome.split_garbage) res.split_garbage_failures += 1;
            if (!outcome.passed) res.passed = false;
        }
    }

    if (res.consensus_failed != 0 or
        res.silent_regressions != 0 or
        res.split_char_drops != 0 or
        res.split_garbage_failures != 0 or
        res.ufffd_regressions != 0 or
        res.word_boundary_failures != 0)
    {
        res.passed = false;
    }
    return res;
}

fn stripMarkdownSyntax(gpa: std.mem.Allocator, input: []const u8) ![]u21 {
    const raw_cps = try normalizeForMultiset(gpa, input);
    defer gpa.free(raw_cps);

    var out: std.ArrayListUnmanaged(u21) = .empty;
    errdefer out.deinit(gpa);
    for (raw_cps) |cp| {
        switch (cp) {
            '#', '*', '_', '`', '|', '>', '-' => continue,
            else => try out.append(gpa, cp),
        }
    }
    return out.toOwnedSlice(gpa);
}

fn countGfmPipeCells(line: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len < 2 or trimmed[0] != '|' or trimmed[trimmed.len - 1] != '|') return null;
    var pipes: usize = 0;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '|') {
            if (i > 0 and trimmed[i - 1] == '\\') continue;
            pipes += 1;
        }
    }
    return if (pipes >= 2) pipes - 1 else null;
}

fn isGfmSeparatorLine(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (countGfmPipeCells(trimmed) == null) return false;
    var has_dash = false;
    for (trimmed) |b| {
        switch (b) {
            '|', '-', ':', ' ', '\t' => if (b == '-') {
                has_dash = true;
            },
            else => return false,
        }
    }
    return has_dash;
}

fn hasBalancedGfmTables(md_text: []const u8) bool {
    var it = std.mem.splitScalar(u8, md_text, '\n');
    // Streaming check with zero allocations for large docs:
    var prev_cells: ?usize = null;
    var in_table_cols: ?usize = null;
    while (it.next()) |line| {
        const cur_cells = countGfmPipeCells(line);
        if (in_table_cols) |expected_cols| {
            if (cur_cells) |c| {
                if (c != expected_cols) return false;
            } else {
                in_table_cols = null;
            }
        } else if (prev_cells) |pc| {
            if (isGfmSeparatorLine(line)) {
                if (cur_cells.? != pc) return false;
                in_table_cols = pc;
            }
        }
        prev_cells = cur_cells;
    }
    return true;
}

/// Validates Markdown output: strict UTF-8, zero NUL/C0 control bytes,
/// balanced GFM table pipe column counts, and cross-mode character/order conservation
/// against `extract_utf8`.
pub fn validateMarkdownOutput(gpa: std.mem.Allocator, utf8_text: []const u8, md_text: []const u8) !MarkdownCheckResult {
    var res = MarkdownCheckResult{};
    if (!std.unicode.utf8ValidateSlice(md_text)) {
        res.invalid_utf8 = true;
        res.passed = false;
        return res;
    }
    res.control_chars = countDisallowedControlChars(md_text);
    if (res.control_chars > 0) {
        res.passed = false;
    }
    if (!hasBalancedGfmTables(md_text)) {
        res.table_pipe_mismatch = true;
        res.passed = false;
    }

    const u8_cps = try stripMarkdownSyntax(gpa, utf8_text);
    defer gpa.free(u8_cps);
    const md_cps = try stripMarkdownSyntax(gpa, md_text);
    defer gpa.free(md_cps);

    if (u8_cps.len > 0) {
        const cp_s = try codepointMultisetF1CrossMode(gpa, u8_cps, md_cps);
        res.cp_f1 = cp_s.f1;
        if (cp_s.f1 < MD_CONSERVATION_F1_THRESHOLD) {
            res.conservation_fail = true;
            res.passed = false;
        }
        if (u8_cps.len >= 10) {
            const tri_s = try trigramMultisetF1CrossMode(gpa, u8_cps, md_cps);
            res.trigram_f1 = tri_s.f1;
            if (tri_s.f1 < MD_ORDER_TRIGRAM_THRESHOLD) {
                res.order_fail = true;
                res.passed = false;
            }
        }
    }

    return res;
}

fn isValidTriageString(s: []const u8) ?bool {
    if (std.mem.eql(u8, s, "born_digital")) return false;
    if (std.mem.eql(u8, s, "image_only_scan")) return true;
    if (std.mem.eql(u8, s, "vector_outlined_text")) return true;
    if (std.mem.eql(u8, s, "garbled_encoding")) return true;
    if (std.mem.eql(u8, s, "hybrid_partial_scan")) return true;
    return null;
}

fn isUtf8Boundary(bytes: []const u8, offset: usize) bool {
    if (offset > bytes.len) return false;
    if (offset == bytes.len) return true;
    // Continuation bytes are 10xxxxxx (0x80..0xBF).
    return (bytes[offset] & 0xC0) != 0x80;
}

fn jsonNumberToF64(val: std.json.Value) ?f64 {
    return switch (val) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

/// Validates Grounded JSON output: strict UTF-8, zero NUL/C0 control bytes,
/// valid JSON parse, valid `triage` & `needs_ocr` consistency, and 100% `GroundedSpan`
/// mechanical invariants (`utf8_offset`, `utf8_len`, codepoint boundaries, non-empty slice,
/// optional `doc_utf8_offset` match against `md_text`, finite ordered `bbox_pt`).
pub fn validateJsonOutput(gpa: std.mem.Allocator, md_text: []const u8, json_text: []const u8) !JsonCheckResult {
    var res = JsonCheckResult{};
    if (!std.unicode.utf8ValidateSlice(json_text)) {
        res.invalid_utf8 = true;
        res.passed = false;
        return res;
    }
    res.control_chars = countDisallowedControlChars(json_text);
    if (res.control_chars > 0) {
        res.passed = false;
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, json_text, .{}) catch {
        res.parse_error = true;
        res.passed = false;
        return res;
    };
    defer parsed.deinit();

    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => {
            res.schema_error = true;
            res.passed = false;
            return res;
        },
    };
    const pages_val = root_obj.get("pages") orelse {
        res.schema_error = true;
        res.passed = false;
        return res;
    };
    const pages = switch (pages_val) {
        .array => |a| a.items,
        else => {
            res.schema_error = true;
            res.passed = false;
            return res;
        },
    };
    const md_has_content = !isAllIgnoredPageWhitespace(md_text);
    if (md_has_content and pages.len == 0) {
        res.schema_error = true;
        res.passed = false;
        return res;
    }
    var any_non_empty_page_md = false;

    for (pages) |page_val| {
        const page_obj = switch (page_val) {
            .object => |o| o,
            else => {
                res.schema_error = true;
                res.passed = false;
                return res;
            },
        };

        const triage_val = page_obj.get("triage") orelse {
            res.triage_mismatch = true;
            res.passed = false;
            continue;
        };
        const triage_str = switch (triage_val) {
            .string => |s| s,
            else => {
                res.triage_mismatch = true;
                res.passed = false;
                continue;
            },
        };
        const expected_ocr = isValidTriageString(triage_str) orelse {
            res.triage_mismatch = true;
            res.passed = false;
            continue;
        };
        const needs_ocr_val = page_obj.get("needs_ocr") orelse {
            res.triage_mismatch = true;
            res.passed = false;
            continue;
        };
        const needs_ocr = switch (needs_ocr_val) {
            .bool => |b| b,
            else => {
                res.triage_mismatch = true;
                res.passed = false;
                continue;
            },
        };
        if (needs_ocr != expected_ocr) {
            res.triage_mismatch = true;
            res.passed = false;
        }

        const md_val = page_obj.get("markdown") orelse {
            res.schema_error = true;
            res.passed = false;
            continue;
        };
        const page_md = switch (md_val) {
            .string => |s| s,
            else => {
                res.schema_error = true;
                res.passed = false;
                continue;
            },
        };

        const page_has_content = !isAllIgnoredPageWhitespace(page_md);
        if (page_has_content) any_non_empty_page_md = true;

        const spans_val = page_obj.get("spans") orelse {
            res.span_error = true;
            res.passed = false;
            continue;
        };
        if (true) {
            const spans = switch (spans_val) {
                .array => |a| a.items,
                else => {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                },
            };
            if (page_has_content and spans.len == 0) {
                res.span_error = true;
                res.passed = false;
                continue;
            }
            for (spans) |span_val| {
                res.spans_checked += 1;
                const span_obj = switch (span_val) {
                    .object => |o| o,
                    else => {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    },
                };
                const off_v = span_obj.get("utf8_offset") orelse {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                };
                const len_v = span_obj.get("utf8_len") orelse {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                };
                const off_i = switch (off_v) {
                    .integer => |n| n,
                    else => {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    },
                };
                const len_i = switch (len_v) {
                    .integer => |n| n,
                    else => {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    },
                };
                if (off_i < 0 or len_i <= 0) {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                }
                const off: usize = @intCast(off_i);
                const slen: usize = @intCast(len_i);
                const end = std.math.add(usize, off, slen) catch {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                };
                if (end > page_md.len or !isUtf8Boundary(page_md, off) or !isUtf8Boundary(page_md, end)) {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                }

                if (span_obj.get("doc_utf8_offset")) |doc_off_v| {
                    if (doc_off_v != .null) {
                        const doc_off_i = switch (doc_off_v) {
                            .integer => |n| n,
                            else => {
                                res.span_error = true;
                                res.passed = false;
                                continue;
                            },
                        };
                        if (doc_off_i < 0) {
                            res.span_error = true;
                            res.passed = false;
                            continue;
                        }
                        const doc_off: usize = @intCast(doc_off_i);
                        const doc_end = std.math.add(usize, doc_off, slen) catch {
                            res.span_error = true;
                            res.passed = false;
                            continue;
                        };
                        if (doc_end > md_text.len or
                            !isUtf8Boundary(md_text, doc_off) or
                            !isUtf8Boundary(md_text, doc_end) or
                            !std.mem.eql(u8, md_text[doc_off..doc_end], page_md[off..end]))
                        {
                            res.span_error = true;
                            res.passed = false;
                            continue;
                        }
                    }
                }

                const bbox_v = span_obj.get("bbox_pt") orelse {
                    res.span_error = true;
                    res.passed = false;
                    continue;
                };
                if (true) {
                    const bbox = switch (bbox_v) {
                        .array => |a| a.items,
                        else => {
                            res.span_error = true;
                            res.passed = false;
                            continue;
                        },
                    };
                    if (bbox.len != 4) {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    }
                    const x0 = jsonNumberToF64(bbox[0]) orelse {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    };
                    const y0 = jsonNumberToF64(bbox[1]) orelse {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    };
                    const x1 = jsonNumberToF64(bbox[2]) orelse {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    };
                    const y1 = jsonNumberToF64(bbox[3]) orelse {
                        res.span_error = true;
                        res.passed = false;
                        continue;
                    };
                    if (!std.math.isFinite(x0) or !std.math.isFinite(y0) or !std.math.isFinite(x1) or !std.math.isFinite(y1) or x0 > x1 or y0 > y1) {
                        res.span_error = true;
                        res.passed = false;
                    }
                }
            }
        }
    }

    if (md_has_content and !any_non_empty_page_md) {
        res.schema_error = true;
        res.passed = false;
    }

    return res;
}

// ------------------------- Behavioral Tests -------------------------

test "sha256Hex computes standard SHA-256 digest" {
    const empty_hex = sha256Hex("");
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &empty_hex,
    );
}

test "normalizeWhitespace folds ASCII, NBSP, and ideographic whitespace" {
    const gpa = std.testing.allocator;
    const raw = "  Hello\t\r\n  world\u{00A0}\u{3000}日本語  \x0c ";
    const norm = try normalizeWhitespace(gpa, raw);
    defer gpa.free(norm);
    try std.testing.expectEqualStrings("Hello world 日本語", norm);
}

test "normalizeForMultiset folds ligatures, fullwidth ASCII, strips whitespace and soft hyphens" {
    const gpa = std.testing.allocator;
    const raw = "\u{FEFF} \u{FB01}le\u{00AD}name \u{FF21}\u{FF22}\u{FF11}\u{FF12} \u{FB02}ow 日本語 ";
    const cps = try normalizeForMultiset(gpa, raw);
    defer gpa.free(cps);

    var utf8_out: std.ArrayListUnmanaged(u8) = .empty;
    defer utf8_out.deinit(gpa);
    var buf: [4]u8 = undefined;
    for (cps) |cp| {
        const n = try std.unicode.utf8Encode(cp, &buf);
        try utf8_out.appendSlice(gpa, buf[0..n]);
    }
    try std.testing.expectEqualStrings("filenameAB12flow日本語", utf8_out.items);
}

test "U+FFFD never earns positive intersection credit and clean oracle rejects candidate U+FFFD" {
    const gpa = std.testing.allocator;
    const s = try codepointMultisetF1(gpa, "\u{FFFD}\u{FFFD}abc", "\u{FFFD}\u{FFFD}abc");
    try std.testing.expectEqual(@as(usize, 3), s.intersection);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), s.f1, 1e-12);

    const tri = try trigramMultisetF1(gpa, "\u{FFFD}abcd", "\u{FFFD}abcd");
    try std.testing.expectEqual(@as(usize, 2), tri.intersection);

    // Both oracles clean -> candidate U+FFFD triggers ufffd_regression and fails.
    const reg = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Equation: f(x) = ∑ x_i + y",
        .mutool_text = "Equation: f(x) = ∑ x_i + y",
        .candidate_text = "Equation: f(x) = \u{FFFD} x_i + y",
    });
    try std.testing.expect(reg.ufffd_regression);
    try std.testing.expect(!reg.passed);

    // One oracle emits U+FFFD -> dual-oracle clean_oracle_exists is false.
    const split_ufffd = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Equation: f(x) = \u{FFFD} x_i + y",
        .mutool_text = "Equation: f(x) = ∑ x_i + y",
        .candidate_text = "Equation: f(x) = \u{FFFD} x_i + y",
    });
    try std.testing.expect(!split_ufffd.ufffd_regression);

    // Dirty oracle with C0 pollution does NOT force candidate to imitate C0 garbage.
    const dirty = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Bad\x01\x02font",
        .mutool_text = "Bad\u{FFFD}\u{FFFD}font",
        .candidate_text = "Bad\u{FFFD}\u{FFFD}font",
    });
    try std.testing.expect(!dirty.ufffd_regression);
}

test "Gate 1 rejects invalid UTF-8 and NUL/C0 control bytes across all modes" {
    const h = sha256Hex("ok");
    const bad_utf8 = evaluateGate1(&.{.{
        .expect_valid = true,
        .error_code = .ok,
        .sha256_single = h,
        .sha256_multi = h,
        .invalid_utf8 = true,
        .oracle_pages = 1,
        .oracle_non_ws_chars = 2,
        .stats = .{ .pages_processed = 1, .glyphs_extracted = 2 },
    }});
    try std.testing.expect(!bad_utf8.passed);
    try std.testing.expectEqual(@as(usize, 1), bad_utf8.invalid_utf8_failures);

    const bad_c0 = evaluateGate1(&.{.{
        .expect_valid = true,
        .error_code = .ok,
        .sha256_single = h,
        .sha256_multi = h,
        .md_control_chars = 1,
        .oracle_pages = 1,
        .oracle_non_ws_chars = 2,
        .stats = .{ .pages_processed = 1, .glyphs_extracted = 2 },
    }});
    try std.testing.expect(!bad_c0.passed);
    try std.testing.expectEqual(@as(usize, 1), bad_c0.control_char_failures);

    try std.testing.expectEqual(@as(usize, 0), countDisallowedControlChars("ok\t\n\r\x0chello"));
    try std.testing.expectEqual(@as(usize, 2), countDisallowedControlChars("a\x00b\x07c"));
    try std.testing.expectEqual(@as(usize, 1), countDisallowedControlChars("\xED\xA0\x80"));
}

test "Gate 3 rejects fused spaces, shattered lines, and split garbage" {
    const gpa = std.testing.allocator;
    const ref = "Quarterly Financial Report FY2026 reached strong growth across all global markets.";
    const fused = "QuarterlyFinancialReportFY2026reachedstronggrowthacrossallglobalmarkets.";
    const f_out = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref,
        .mutool_text = ref,
        .candidate_text = fused,
    });
    try std.testing.expect(f_out.word_boundary_fail);
    try std.testing.expect(!f_out.passed);

    const shattered = "Q\nu\na\nr\nt\ne\nr\nl\ny\nF\ni\nn\na\nn\nc\ni\na\nl\nR\ne\np\no\nr\nt\nF\nY\n2\n0\n2\n6\nr\ne\na\nc\nh\ne\nd\ns\nt\nr\no\nn\ng\ng\nr\no\nw\nt\nh\na\nc\nr\no\ns\ns\na\nl\nl\ng\nl\no\nb\na\nl\nm\na\nr\nk\ne\nt\ns\n.";
    const s_out = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref,
        .mutool_text = ref,
        .candidate_text = shattered,
    });
    try std.testing.expect(s_out.line_shattering);
    try std.testing.expect(!s_out.passed);

    const split_garbage = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Alpha Beta Gamma Delta Epsilon Zeta Eta Theta",
        .mutool_text = "Completely different OCR fallback output 1234567890",
        .candidate_text = "a" ** 45,
    });
    try std.testing.expect(!split_garbage.is_consensus);
    try std.testing.expect(split_garbage.split_garbage);
    try std.testing.expect(!split_garbage.passed);
}

test "validateMarkdownOutput checks UTF-8, tables, conservation, and order" {
    const gpa = std.testing.allocator;
    const ok = try validateMarkdownOutput(gpa, "Hello world from Skive PDF table\nCol1 Col2\nA B", "# Hello world from Skive PDF table\n\n| Col1 | Col2 |\n| --- | --- |\n| A | B |");
    try std.testing.expect(ok.passed);

    const bad_tbl = try validateMarkdownOutput(gpa, "A B", "| A | B |\n| --- | --- |\n| only_one |");
    try std.testing.expect(!bad_tbl.passed);
    try std.testing.expect(bad_tbl.table_pipe_mismatch);

    const bad_ord = try validateMarkdownOutput(gpa, "The quick brown fox jumps", "spmuj xof nworb kciuq ehT");
    try std.testing.expect(!bad_ord.passed);
    try std.testing.expect(bad_ord.order_fail);
}

test "validateJsonOutput enforces triage and GroundedSpan UTF-8 boundary invariants" {
    const gpa = std.testing.allocator;
    const md = "日本語テスト";
    const ok_json =
        \\{"pages":[{"triage":"born_digital","needs_ocr":false,"markdown":"日本語テスト","spans":[{"utf8_offset":0,"utf8_len":9,"doc_utf8_offset":0,"bbox_pt":[1,2,3,4]}]}]}
    ;
    const ok = try validateJsonOutput(gpa, md, ok_json);
    try std.testing.expect(ok.passed);
    try std.testing.expectEqual(@as(usize, 1), ok.spans_checked);

    const mid_cp_json =
        \\{"pages":[{"triage":"born_digital","needs_ocr":false,"markdown":"日本語テスト","spans":[{"utf8_offset":1,"utf8_len":3,"bbox_pt":[1,2,3,4]}]}]}
    ;
    const bad = try validateJsonOutput(gpa, md, mid_cp_json);
    try std.testing.expect(!bad.passed);
    try std.testing.expect(bad.span_error);

    const bad_triage =
        \\{"pages":[{"triage":"born_digital","needs_ocr":true,"markdown":""}]}
    ;
    const bt = try validateJsonOutput(gpa, "", bad_triage);
    try std.testing.expect(!bt.passed);
    try std.testing.expect(bt.triage_mismatch);
}

test "Gate 3 rejects 1-char drop and silent regressions" {
    const gpa = std.testing.allocator;
    const text = "Quarterly Financial Report FY2026: Revenue reached $42,500,000 across global markets. 情報通信白書テストデータ。";
    const text_drop1 = "Quarterly Financial Report FY2026: Revenue reached $42,500,000 across global markets. 情報通信白書テストデータ";

    const pass_res = try evaluateGate3(gpa, &.{.{
        .pdftotext_text = text,
        .mutool_text = text,
        .candidate_text = text,
        .baseline_cp_f1 = 1.0,
    }});
    try std.testing.expect(pass_res.passed);

    const drop1_res = try evaluateGate3(gpa, &.{.{
        .pdftotext_text = text,
        .mutool_text = text,
        .candidate_text = text_drop1,
    }});
    try std.testing.expect(!drop1_res.passed);
    try std.testing.expectEqual(@as(usize, 1), drop1_res.consensus_failed);

    const long_text = "0123456789" ** 120;
    const long_drop1 = long_text[0 .. long_text.len - 1];
    const long_drop_res = try evaluateGate3(gpa, &.{.{
        .pdftotext_text = long_text,
        .mutool_text = long_text,
        .candidate_text = long_drop1,
        .baseline_cp_f1 = 1.0,
    }});
    try std.testing.expect(!long_drop_res.passed);
    try std.testing.expectEqual(@as(usize, 1), long_drop_res.silent_regressions);
}

test "normalizeForMultiset strips Cf bidi format controls" {
    const gpa = std.testing.allocator;
    const raw = "\u{202B}مرحبا\u{202C} \u{200E}world\u{200F}\u{2066}!\u{2069}\u{FEFF}";
    const cps = try normalizeForMultiset(gpa, raw);
    defer gpa.free(cps);
    for (cps) |cp| {
        try std.testing.expect(!(cp >= 0x200E and cp <= 0x200F));
        try std.testing.expect(!(cp >= 0x202A and cp <= 0x202E));
        try std.testing.expect(!(cp >= 0x2066 and cp <= 0x2069));
        try std.testing.expect(cp != 0xFEFF);
    }
    const clean = "مرحباworld!";
    const clean_cps = try normalizeForMultiset(gpa, clean);
    defer gpa.free(clean_cps);
    try std.testing.expectEqualSlices(u21, clean_cps, cps);
}

test "Gate 3 empty both-oracle PDF is not consensus" {
    const gpa = std.testing.allocator;
    const out = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = "",
        .mutool_text = "",
        .candidate_text = "Recovered text from corrupted xref table with 53 chars!",
    });
    try std.testing.expect(!out.is_consensus);
    try std.testing.expect(out.passed);
    try std.testing.expect(!out.split_char_drop);
    try std.testing.expect(!out.split_garbage);
}

test "oracleTextIsClean separates PUA from U+FFFD/C0 and dual-oracle clean_oracle_exists requires both" {
    try std.testing.expect(oracleTextIsClean("math \u{F8EB} glyph", 10));
    try std.testing.expect(!oracleTextIsClean("bad \u{FFFD} glyph", 10));
    try std.testing.expect(!oracleTextIsClean("bad \x01 ctl", 9));
    try std.testing.expect(oracleTextIsClean("clean text", 9));

    const gpa = std.testing.allocator;
    // Both oracles succeed, mutool emits U+FFFD -> clean_oracle_exists must be false
    const out = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = "Header text without notdef",
        .mutool_text = "Header text \u{FFFD} without notdef",
        .candidate_text = "Header text \u{FFFD} without notdef",
    });
    try std.testing.expect(!out.ufffd_regression);
}

test "wordMultisetF1 uses alphanumeric word tokenization" {
    const gpa = std.testing.allocator;
    const math_eq = try wordMultisetF1(gpa, "1.19±0.02 bestScore←accuracy(C)", "1.19 ± 0.02 bestScore ← accuracy(C)");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), math_eq.f1, 1e-9);

    const fused = try wordMultisetF1(gpa, "Hello World", "HelloWorld");
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), fused.f1, 1e-9);

    const spaced = try wordMultisetF1(gpa, "Hello", "H e l l o");
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), spaced.f1, 1e-9);

    // CJK ideographs/kana excluded from whitespace word tokenization
    const cjk = try wordMultisetF1(gpa, "日本語テスト", "日本 語テスト");
    try std.testing.expectEqual(@as(usize, 0), cjk.ref_count);
    try std.testing.expectEqual(@as(usize, 0), cjk.cand_count);
}

test "computeRealUnionRecall uses single-document real-slot denominator" {
    const gpa = std.testing.allocator;
    const pdf = try normalizeForMultiset(gpa, "A" ** 24 ++ "B" ** 24);
    defer gpa.free(pdf);
    const mu = try normalizeForMultiset(gpa, "A" ** 24 ++ "C" ** 24);
    defer gpa.free(mu);
    const cand = try normalizeForMultiset(gpa, "A" ** 24 ++ "B" ** 24);
    defer gpa.free(cand);
    const rec = try computeRealUnionRecall(gpa, pdf, mu, cand, true, true);
    try std.testing.expectEqual(@as(usize, 48), rec.denom);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), rec.recall, 1e-9);

    // If ONE oracle is empty and the OTHER has real chars, denom uses the non-empty oracle.
    const empty: []const u21 = &.{};
    const rec_one_empty = try computeRealUnionRecall(gpa, empty, mu, empty, true, true);
    try std.testing.expectEqual(@as(usize, 48), rec_one_empty.denom);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), rec_one_empty.recall, 1e-9);
    // Only when ALL active oracles are empty is denom=0.
    const rec_both_empty = try computeRealUnionRecall(gpa, empty, empty, cand, true, true);
    try std.testing.expectEqual(@as(usize, 0), rec_both_empty.denom);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), rec_both_empty.recall, 1e-9);
}

test "Gate 3 Case A PUA/math substitution and Case B refStutterBudget without clamping" {
    const gpa = std.testing.allocator;
    // Case B: reference has adjacent stutter "AABBCCDD" vs clean "ABCD" (100% unique recall, 100% precision)
    const stutter_ref = "The quick brown fox jumps over the lazy dog while scanning clean archival documents across twenty regions. " ++
        "SSttuutttteerriinngg!";
    const stutter_cand = "The quick brown fox jumps over the lazy dog while scanning clean archival documents across twenty regions. " ++
        "Stuttering!";
    // Use proper leak-free call
    const ref_norm = try normalizeForMultiset(gpa, stutter_ref);
    defer gpa.free(ref_norm);
    const budget = try refStutterBudget(gpa, ref_norm);
    try std.testing.expect(budget >= 10);

    const out = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = stutter_ref,
        .mutool_text = stutter_ref,
        .candidate_text = stutter_cand,
    });
    // Raw cp_f1 MUST NOT be clamped to 0.995
    try std.testing.expect(out.cp_f1 < CANDIDATE_CONSENSUS_F1_THRESHOLD);
    try std.testing.expect(out.passed);
}

test "validateMarkdownOutput allows matching U+FFFD cross-mode and threshold 0.70" {
    const gpa = std.testing.allocator;
    const u8_txt = "Hello \u{FFFD}\u{FFFD}\u{FFFD} world example text";
    const md_txt = "## Hello \u{FFFD}\u{FFFD}\u{FFFD} world example text";
    const res = try validateMarkdownOutput(gpa, u8_txt, md_txt);
    try std.testing.expect(res.passed);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), res.cp_f1, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.70), MD_ORDER_TRIGRAM_THRESHOLD, 1e-9);
}

test "adversarial PROBE1: PUA/math bypass replacing CJK prose is rejected and no blanket doc bypass" {
    const gpa = std.testing.allocator;
    const ref = "Report FY2026 Revenue 42500000 日本語テストデータ重要報告書完全版";
    const cand = "Report FY2026 Revenue 42500000 ∑xxxxxxxxxxxxxxxxx";
    const res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = ref,
        .mutool_text = ref,
        .candidate_text = cand,
    });
    try std.testing.expect(!res.passed);
    try std.testing.expect(res.cp_f1 < 0.70);

    // Multi-page: page 1 hits Case B stutter, page 2 drops 5 chars -> doc MUST still fail.
    const p1_ref = "The quick brown fox jumps over the lazy dog while scanning clean archival documents across twenty regions. SSttuutttteerriinngg!";
    const p1_cand = "The quick brown fox jumps over the lazy dog while scanning clean archival documents across twenty regions. Stuttering!";
    const p2_ref = "Second page clean prose that must not be exempted by page one stutter accounting at all.";
    const p2_cand = "Second page clean prose that must not be exempted by page one stutter accounting";
    const mp_res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = p1_ref ++ "\x0c" ++ p2_ref,
        .mutool_text = p1_ref ++ "\x0c" ++ p2_ref,
        .candidate_text = p1_cand ++ "\x0c" ++ p2_cand,
    });
    try std.testing.expect(!mp_res.passed);
}

test "adversarial PROBE2: PUA bullet in clean oracle does not hide candidate U+FFFD regression" {
    const gpa = std.testing.allocator;
    const ref = "Summary: \u{F0B7} Revenue grew 18% across global markets in FY2026.";
    const cand = "Summary: \u{FFFD} Revenue grew 18% across global markets in FY2026.";
    const res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = ref,
        .mutool_text = ref,
        .candidate_text = cand,
    });
    try std.testing.expect(res.ufffd_regression);
    try std.testing.expect(!res.passed);
}

test "adversarial PROBE3: empty candidate fails when one oracle is empty and the other has text" {
    const gpa = std.testing.allocator;
    const mu_text = "Important financial report FY2026 with detailed tables and metrics across all global regions.";
    const res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = "",
        .mutool_text = mu_text,
        .candidate_text = "",
    });
    try std.testing.expect(res.split_char_drop);
    try std.testing.expect(res.split_garbage);
    try std.testing.expect(!res.passed);
}

test "adversarial PROBE4: refStutterBudget rejects dropped non-stuttered sentences (ASCII and CJK)" {
    const gpa = std.testing.allocator;
    const ref = "Section 1: please see the report details. Section 2: please see the report details. Section 3: please see the report details. Section 4: please see the report details.";
    const cand = "Section 1: please see the report details. Section 2: please see the report details. Section 3: please see the report details.";
    const res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = ref,
        .mutool_text = ref,
        .candidate_text = cand,
    });
    try std.testing.expect(!res.passed);

    // CJK case: repeated phrase present, separate sentence whose chars also appear elsewhere is dropped.
    const cjk_ref = "情報通信白書 情報通信白書 重要な結論です 情要重報な結通論信で白す書";
    const cjk_cand = "情報通信白書 情報通信白書 情要重報な結通論信で白す書";
    const cjk_res = try evaluateGate3File(gpa, .{
        .pdftotext_ok = true,
        .mutool_ok = true,
        .pdftotext_text = cjk_ref,
        .mutool_text = cjk_ref,
        .candidate_text = cjk_cand,
    });
    try std.testing.expect(!cjk_res.passed);
}
