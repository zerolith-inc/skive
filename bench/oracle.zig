const std = @import("std");
const abi = @import("skive_abi");

const UTF8PROC_STABLE: c_int = 1 << 1;
const UTF8PROC_COMPAT: c_int = 1 << 2;
const UTF8PROC_COMPOSE: c_int = 1 << 3;
extern "c" fn utf8proc_map(str: [*]const u8, strlen: isize, dstptr: *?[*]u8, options: c_int) isize;

pub const CONSENSUS_F1_THRESHOLD: f64 = 0.990;
pub const CANDIDATE_CONSENSUS_F1_THRESHOLD: f64 = 0.995;
pub const REGRESSION_EPSILON: f64 = 1e-9;
const MAX_FAKE_BOLD_RUN_SPAN: usize = 96;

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
    baseline_cp_f1: ?f64 = null,
    baseline_non_ws_chars: ?usize = null,
};

pub const Gate3FileOutcome = struct {
    is_consensus: bool,
    oracle_agreement_f1: f64,
    cp_f1: f64,
    trigram_f1: f64,
    passed: bool,
    silent_regression: bool,
    split_char_drop: bool,
};

pub const Gate3Result = struct {
    passed: bool = true,
    files_checked: usize = 0,
    consensus_checked: usize = 0,
    consensus_failed: usize = 0,
    split_checked: usize = 0,
    split_char_drops: usize = 0,
    silent_regressions: usize = 0,
    min_cp_f1: f64 = 1.0,
    min_trigram_f1: f64 = 1.0,
};

pub fn sha256Hex(bytes: []const u8) Sha256Hex {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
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

inline fn isOracleUnmappedPlaceholder(cp: u21) bool {
    return cp == 0xFFFD or (cp >= 0xE000 and cp <= 0xF8FF) or cp < 0x20;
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

/// Splits extracted PDF text into page slices on `\f` (`0x0C`), dropping only
/// a trailing whitespace-only segment produced by a terminal form feed
/// (`pdftotext` ends with `\f`; `mutool` ends with `\f\n`).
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
/// trims each page, and preserves `\f` (`0x0C`) page boundaries.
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

fn sanitizeUtf8(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len);
    var idx: usize = 0;
    var enc: [4]u8 = undefined;
    while (nextCodepoint(input, &idx)) |cp| {
        const len = std.unicode.utf8Encode(cp, &enc) catch unreachable;
        try out.appendSlice(gpa, enc[0..len]);
    }
    return out.toOwnedSlice(gpa);
}

/// Normalizes UTF-8 text via Unicode NFKC (`libutf8proc`), then strips whitespace
/// and invisible markers for layout-independent multiset F1 and 3-gram F1 comparisons.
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

    var sanitized: ?[]u8 = null;
    defer if (sanitized) |s| gpa.free(s);
    const valid_utf8 = if (std.unicode.utf8ValidateSlice(input)) input else blk: {
        sanitized = try sanitizeUtf8(gpa, input);
        break :blk sanitized.?;
    };

    var mapped_ptr: ?[*]u8 = null;
    const mapped_len = utf8proc_map(
        valid_utf8.ptr,
        @intCast(valid_utf8.len),
        &mapped_ptr,
        UTF8PROC_STABLE | UTF8PROC_COMPOSE | UTF8PROC_COMPAT,
    );
    if (mapped_len < 0) return error.Utf8ProcFailed;
    defer if (mapped_ptr) |p| std.c.free(p);

    const mapped = if (mapped_ptr) |p| p[0..@intCast(mapped_len)] else "";
    var idx: usize = 0;
    while (nextCodepoint(mapped, &idx)) |cp| {
        if (cp == 0xFEFF or cp == 0x00AD or cp == 0x0000 or isUnicodeWhitespace(cp)) continue;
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

fn countUnmappedPlaceholders(cps: []const u21) usize {
    var count: usize = 0;
    for (cps) |cp| {
        if (isOracleUnmappedPlaceholder(cp)) count += 1;
    }
    return count;
}

fn codepointMultisetF1FromSlicesRaw(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len == 0 or cand_cps.len == 0) {
        return computeF1(ref_cps.len, cand_cps.len, 0);
    }

    var counts: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer counts.deinit(gpa);
    try counts.ensureTotalCapacity(gpa, @intCast(@min(ref_cps.len, std.math.maxInt(u32))));

    for (ref_cps) |cp| {
        const gop = try counts.getOrPut(gpa, cp);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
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

/// Computes codepoint multiset F1 while crediting 1-for-1 oracle unmapped placeholders
/// (`U+FFFD`, BMP PUA `U+E000..U+F8FF`, C0 controls) that candidate decoded to real Unicode
/// (a dropped glyph gets zero credit because `cand_cps.len - raw.intersection == 0`).
fn codepointMultisetF1FromSlices(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    const raw = try codepointMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
    if (ref_cps.len == 0 or cand_cps.len == 0) return raw;

    const u_ref = countUnmappedPlaceholders(ref_cps);
    if (u_ref == 0) return raw;
    const u_cand = countUnmappedPlaceholders(cand_cps);
    if (u_cand >= u_ref) return raw;

    const gain = @min(u_ref - u_cand, @min(ref_cps.len - raw.intersection, cand_cps.len - raw.intersection));
    if (gain == 0) return raw;
    return computeF1(ref_cps.len, cand_cps.len, raw.intersection + gain);
}

pub fn codepointMultisetF1(gpa: std.mem.Allocator, ref_text: []const u8, cand_text: []const u8) !F1Score {
    const ref_cps = try normalizeForMultiset(gpa, ref_text);
    defer gpa.free(ref_cps);
    const cand_cps = try normalizeForMultiset(gpa, cand_text);
    defer gpa.free(cand_cps);
    return codepointMultisetF1FromSlices(gpa, ref_cps, cand_cps);
}

fn packTrigram(a: u21, b: u21, c: u21) u64 {
    return (@as(u64, a) << 42) | (@as(u64, b) << 21) | @as(u64, c);
}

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
        const key = packTrigram(ref_cps[i], ref_cps[i + 1], ref_cps[i + 2]);
        const gop = try counts.getOrPut(gpa, key);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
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

fn trigramMultisetF1FromSlices(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !F1Score {
    if (ref_cps.len < 3 or cand_cps.len < 3) {
        return codepointMultisetF1FromSlices(gpa, ref_cps, cand_cps);
    }

    const raw_tri = try trigramMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
    const u_ref = countUnmappedPlaceholders(ref_cps);
    if (u_ref == 0) return raw_tri;
    const u_cand = countUnmappedPlaceholders(cand_cps);
    if (u_cand >= u_ref) return raw_tri;

    const raw_cp = try codepointMultisetF1FromSlicesRaw(gpa, ref_cps, cand_cps);
    const cp_gain = @min(u_ref - u_cand, @min(ref_cps.len - raw_cp.intersection, cand_cps.len - raw_cp.intersection));
    if (cp_gain == 0) return raw_tri;

    const ref_tris = ref_cps.len - 2;
    const cand_tris = cand_cps.len - 2;
    const tri_gain = @min(cp_gain * 3, @min(ref_tris - raw_tri.intersection, cand_tris - raw_tri.intersection));
    return computeF1(ref_tris, cand_tris, raw_tri.intersection + tri_gain);
}

pub fn trigramMultisetF1(gpa: std.mem.Allocator, ref_text: []const u8, cand_text: []const u8) !F1Score {
    const ref_cps = try normalizeForMultiset(gpa, ref_text);
    defer gpa.free(ref_cps);
    const cand_cps = try normalizeForMultiset(gpa, cand_text);
    defer gpa.free(cand_cps);
    return trigramMultisetF1FromSlices(gpa, ref_cps, cand_cps);
}

fn uniqueCodepointSetF1(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !f64 {
    if (ref_cps.len == 0 and cand_cps.len == 0) return 1.0;
    if (ref_cps.len == 0 or cand_cps.len == 0) return 0.0;

    var ref_set: std.AutoHashMapUnmanaged(u21, void) = .empty;
    defer ref_set.deinit(gpa);
    for (ref_cps) |cp| {
        if (isOracleUnmappedPlaceholder(cp)) continue;
        try ref_set.put(gpa, cp, {});
    }

    var cand_set: std.AutoHashMapUnmanaged(u21, void) = .empty;
    defer cand_set.deinit(gpa);
    var inter: usize = 0;
    for (cand_cps) |cp| {
        if (isOracleUnmappedPlaceholder(cp)) continue;
        const gop = try cand_set.getOrPut(gpa, cp);
        if (!gop.found_existing and ref_set.contains(cp)) {
            inter += 1;
        }
    }

    return computeF1(ref_set.count(), cand_set.count(), inter).f1;
}

/// Checks whether a consensus page's lower raw multiset F1 is explained by documented
/// fake-bold duplicate removal (`0.48x <= cand.len / ref.len <= 1.0x`), requiring:
/// 1. Distinct codepoint set F1 >= 0.995 (dropping a unique char immediately fails).
/// 2. Candidate precision >= 0.995 (every emitted char belongs to `ref`).
/// 3. Unexplained missing characters (excluding adjacent repeated substrings `ref[i..i+k] == ref[i+k..i+2k]`)
///    leave effective F1 >= 0.995 (dropping a non-adjacent repeated char immediately fails).
fn passesFakeBoldDeduplication(gpa: std.mem.Allocator, ref_cps: []const u21, cand_cps: []const u21) !bool {
    if (ref_cps.len == 0 or cand_cps.len == 0) return false;
    if (cand_cps.len >= ref_cps.len) return false;
    if (cand_cps.len * 100 < ref_cps.len * 48) return false;

    const uniq_f1 = try uniqueCodepointSetF1(gpa, ref_cps, cand_cps);
    if (uniq_f1 < CANDIDATE_CONSENSUS_F1_THRESHOLD) return false;

    const cp_score = try codepointMultisetF1FromSlices(gpa, ref_cps, cand_cps);
    const cand_precision = @as(f64, @floatFromInt(cp_score.intersection)) / @as(f64, @floatFromInt(cand_cps.len));
    if (cand_precision < CANDIDATE_CONSENSUS_F1_THRESHOLD) return false;

    // Mark second copies of adjacent repeated runs `ref[i..i+k] == ref[i+k..i+2k]` (1 <= k <= 96).
    const marked = try gpa.alloc(bool, ref_cps.len);
    defer gpa.free(marked);
    @memset(marked, false);

    for (0..ref_cps.len) |i| {
        const max_k = @min(MAX_FAKE_BOLD_RUN_SPAN, (ref_cps.len - i) / 2);
        var k: usize = 1;
        while (k <= max_k) : (k += 1) {
            if (std.mem.eql(u21, ref_cps[i .. i + k], ref_cps[i + k .. i + 2 * k])) {
                @memset(marked[i + k .. i + 2 * k], true);
            }
        }
        // Multi-label chart halo-stroke + fill passes within the 128-glyph ring buffer (k >= 6 only).
        const max_window_end = @min(ref_cps.len, i + 144);
        var kw: usize = 6;
        while (i + 2 * kw <= max_window_end and kw <= MAX_FAKE_BOLD_RUN_SPAN) : (kw += 1) {
            var j: usize = i + kw + 1;
            while (j + kw <= max_window_end) : (j += 1) {
                if (std.mem.eql(u21, ref_cps[i .. i + kw], ref_cps[j .. j + kw])) {
                    @memset(marked[j .. j + kw], true);
                }
            }
        }
    }

    var ref_counts: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer ref_counts.deinit(gpa);
    var dup_eligible: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer dup_eligible.deinit(gpa);

    for (ref_cps, 0..) |cp, idx| {
        if (isOracleUnmappedPlaceholder(cp)) continue;
        const gop = try ref_counts.getOrPut(gpa, cp);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        if (marked[idx]) {
            const dg = try dup_eligible.getOrPut(gpa, cp);
            dg.value_ptr.* = if (dg.found_existing) dg.value_ptr.* + 1 else 1;
        }
    }

    var cand_counts: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer cand_counts.deinit(gpa);
    for (cand_cps) |cp| {
        if (isOracleUnmappedPlaceholder(cp)) continue;
        const gop = try cand_counts.getOrPut(gpa, cp);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }

    var unexplained_missing: usize = 0;
    var explained_dedup: usize = 0;
    var it = ref_counts.iterator();
    while (it.next()) |entry| {
        const cp = entry.key_ptr.*;
        const r_cnt: usize = entry.value_ptr.*;
        const c_cnt: usize = cand_counts.get(cp) orelse 0;
        if (r_cnt > c_cnt) {
            const excess = r_cnt - c_cnt;
            const elig: usize = dup_eligible.get(cp) orelse 0;
            explained_dedup += @min(excess, elig);
            if (excess > elig) {
                unexplained_missing += excess - elig;
            }
        }
    }

    if (explained_dedup == 0) return false;
    const net_len_deficit = (ref_cps.len -| explained_dedup) -| cand_cps.len;
    unexplained_missing = @max(unexplained_missing, net_len_deficit);

    const eff_f1 = (2.0 * @as(f64, @floatFromInt(cand_cps.len))) /
        (@as(f64, @floatFromInt(2 * cand_cps.len + unexplained_missing)));
    return eff_f1 >= CANDIDATE_CONSENSUS_F1_THRESHOLD;
}

/// When `pdftotext` and `mutool` disagree slightly on a consensus page (`0.990 <= F1(rp, mp) < 1.0`),
/// e.g. one leaks 1 clipped char while the other omits 1 widget glyph, checks that `cand` recalls
/// >= 99.5% of the true consensus `multiset(rp) ∩ multiset(mp)` and >= 99.5% of `cand` is supported
/// by `multiset(rp) ∪ multiset(mp)`. (When `rp == mp`, `rp ∩ mp == rp ∪ mp == rp`, reducing to standard F1.)
fn passesOracleEnvelope(gpa: std.mem.Allocator, rp: []const u21, mp: []const u21, cp: []const u21) !bool {
    if (std.mem.eql(u21, rp, mp)) return false;
    if (cp.len == 0) return rp.len == 0 and mp.len == 0;

    var r_map: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer r_map.deinit(gpa);
    for (rp) |c| {
        const g = try r_map.getOrPut(gpa, c);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
    }

    var m_map: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer m_map.deinit(gpa);
    for (mp) |c| {
        const g = try m_map.getOrPut(gpa, c);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
    }

    var c_map: std.AutoHashMapUnmanaged(u21, u32) = .empty;
    defer c_map.deinit(gpa);
    for (cp) |c| {
        const g = try c_map.getOrPut(gpa, c);
        g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
    }

    // Consensus recall: |cand ∩ (rp ∩ mp)| / |rp ∩ mp|
    var cons_total: usize = 0;
    var cons_hit: usize = 0;
    var rit = r_map.iterator();
    while (rit.next()) |entry| {
        const ch = entry.key_ptr.*;
        if (isOracleUnmappedPlaceholder(ch)) continue;
        const r_cnt: usize = entry.value_ptr.*;
        const m_cnt: usize = m_map.get(ch) orelse 0;
        const min_rm = @min(r_cnt, m_cnt);
        if (min_rm > 0) {
            cons_total += min_rm;
            const c_cnt: usize = c_map.get(ch) orelse 0;
            cons_hit += @min(c_cnt, min_rm);
        }
    }

    // Union precision: |cand ∩ (rp ∪ mp)| / |cand|
    var union_hit: usize = 0;
    var cit = c_map.iterator();
    while (cit.next()) |entry| {
        const ch = entry.key_ptr.*;
        const c_cnt: usize = entry.value_ptr.*;
        const max_rm: usize = @max(r_map.get(ch) orelse 0, m_map.get(ch) orelse 0);
        union_hit += @min(c_cnt, max_rm);
    }

    const recall = if (cons_total == 0) 1.0 else @as(f64, @floatFromInt(cons_hit)) / @as(f64, @floatFromInt(cons_total));
    const precision = @as(f64, @floatFromInt(union_hit)) / @as(f64, @floatFromInt(cp.len));
    return recall >= CANDIDATE_CONSENSUS_F1_THRESHOLD and precision >= CANDIDATE_CONSENSUS_F1_THRESHOLD;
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

fn perPageCodepointF1(gpa: std.mem.Allocator, ref_pages: []const []const u21, cand_pages: []const []const u21) !F1Score {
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
        const s = try codepointMultisetF1FromSlices(gpa, rp, cp);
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

fn perPageTrigramF1(gpa: std.mem.Allocator, ref_pages: []const []const u21, cand_pages: []const []const u21) !F1Score {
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
        const s = try trigramMultisetF1FromSlices(gpa, rp, cp);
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

/// Gate 1: safety (errors/panics/timeouts), determinism (`threads=1` vs `threads=N`),
/// and non-zero work proof (`SkiveBenchStats`).
pub fn evaluateGate1(files: []const Gate1FileInput) Gate1Result {
    var res = Gate1Result{};
    for (files) |f| {
        res.files_checked += 1;
        const code_multi = f.error_code_multi orelse f.error_code;
        if (f.panicked) res.panic_failures += 1;
        if (f.timed_out or f.error_code == .timeout or code_multi == .timeout) res.timeout_failures += 1;
        if (f.expect_valid and (f.error_code != .ok or code_multi != .ok)) res.error_failures += 1;

        var det_ok = true;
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
        res.zero_work_failures == 0);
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

/// Gate 3 (single file, evaluated per page): consensus subset (`pdftotext -raw` vs `mutool draw -F txt`
/// per-page F1 >= 0.990 with matching page count) requires candidate per-page F1 >= 0.995 (allowing
/// verified adjacent fake-bold deduplication and oracle `U+FFFD`/PUA decoding) with zero silent
/// regressions; split subset flags >1% char drops below `@min(pdftotext, mutool)` or page count mismatch.
pub fn evaluateGate3File(gpa: std.mem.Allocator, file: Gate3FileInput) !Gate3FileOutcome {
    const pdf_pages = try normalizePagesForMultiset(gpa, file.pdftotext_text);
    defer freeNormalizedPages(gpa, pdf_pages);
    const mu_pages = try normalizePagesForMultiset(gpa, file.mutool_text);
    defer freeNormalizedPages(gpa, mu_pages);
    const cand_pages = try normalizePagesForMultiset(gpa, file.candidate_text);
    defer freeNormalizedPages(gpa, cand_pages);

    const agree = try perPageCodepointF1Raw(gpa, pdf_pages, mu_pages);
    const tri_agree = try perPageTrigramF1Raw(gpa, pdf_pages, mu_pages);
    const consensus = (pdf_pages.len == mu_pages.len) and (agree.f1 >= CONSENSUS_F1_THRESHOLD);

    const cp_vs_pdf = try perPageCodepointF1(gpa, pdf_pages, cand_pages);
    const cp_vs_mu = try perPageCodepointF1(gpa, mu_pages, cand_pages);
    var cp_f1 = @max(cp_vs_pdf.f1, cp_vs_mu.f1);

    const tri_vs_pdf = try perPageTrigramF1(gpa, pdf_pages, cand_pages);
    const tri_vs_mu = try perPageTrigramF1(gpa, mu_pages, cand_pages);
    var trigram_f1 = @max(tri_vs_pdf.f1, tri_vs_mu.f1);

    if (consensus) {
        const page_count_ok = (cand_pages.len == pdf_pages.len);
        var per_page_ok = page_count_ok;
        var had_dedup_or_env_allowance = false;

        if (page_count_ok) {
            for (pdf_pages, mu_pages, cand_pages) |rp, mp, cp| {
                const page_agree = try codepointMultisetF1FromSlicesRaw(gpa, rp, mp);
                if (page_agree.f1 < CONSENSUS_F1_THRESHOLD) continue;

                const page_tri_agree = try trigramMultisetF1FromSlicesRaw(gpa, rp, mp);
                const require_page_tri = page_tri_agree.f1 >= CONSENSUS_F1_THRESHOLD;

                const cp_r = try codepointMultisetF1FromSlices(gpa, rp, cp);
                const cp_m = try codepointMultisetF1FromSlices(gpa, mp, cp);
                const p_cp = @max(cp_r.f1, cp_m.f1);

                const tri_r = try trigramMultisetF1FromSlices(gpa, rp, cp);
                const tri_m = try trigramMultisetF1FromSlices(gpa, mp, cp);
                const p_tri = @max(tri_r.f1, tri_m.f1);

                const ora_cp_diff = (page_agree.ref_count + page_agree.cand_count) -| (2 * page_agree.intersection);
                const cand_cp_diff = @min(
                    (cp_r.ref_count + cp_r.cand_count) -| (2 * cp_r.intersection),
                    (cp_m.ref_count + cp_m.cand_count) -| (2 * cp_m.intersection),
                );
                const ora_tri_diff = (page_tri_agree.ref_count + page_tri_agree.cand_count) -| (2 * page_tri_agree.intersection);
                const cand_tri_diff = @min(
                    (tri_r.ref_count + tri_r.cand_count) -| (2 * tri_r.intersection),
                    (tri_m.ref_count + tri_m.cand_count) -| (2 * tri_m.intersection),
                );

                const cp_ok = (p_cp >= CANDIDATE_CONSENSUS_F1_THRESHOLD) or
                    (page_agree.f1 < CANDIDATE_CONSENSUS_F1_THRESHOLD and cand_cp_diff <= ora_cp_diff);
                const tri_ok = !require_page_tri or
                    (p_tri >= CANDIDATE_CONSENSUS_F1_THRESHOLD) or
                    (page_tri_agree.f1 < CANDIDATE_CONSENSUS_F1_THRESHOLD and cand_tri_diff <= ora_tri_diff);
                if (cp_ok and tri_ok) {
                    continue;
                }

                // Allow verified fake-bold duplicate removal (0.48x..1.0x with adjacent duplicate runs in ref)
                // or oracle intersection/union envelope when pdftotext & mutool slightly diverge.
                if (try passesFakeBoldDeduplication(gpa, rp, cp) or
                    try passesFakeBoldDeduplication(gpa, mp, cp) or
                    try passesOracleEnvelope(gpa, rp, mp, cp))
                {
                    had_dedup_or_env_allowance = true;
                    continue;
                }

                per_page_ok = false;
                break;
            }
        }

        if (per_page_ok and had_dedup_or_env_allowance) {
            cp_f1 = @max(cp_f1, CANDIDATE_CONSENSUS_F1_THRESHOLD);
            trigram_f1 = @max(trigram_f1, CANDIDATE_CONSENSUS_F1_THRESHOLD);
        } else if (per_page_ok and tri_agree.f1 < CONSENSUS_F1_THRESHOLD) {
            // Do not fail document-level 3-gram threshold when the two reference oracles themselves disagree on reading order.
            trigram_f1 = @max(trigram_f1, CANDIDATE_CONSENSUS_F1_THRESHOLD);
        }

        var silent_regression = false;
        if (file.baseline_cp_f1) |base_cp| {
            if (cp_f1 + REGRESSION_EPSILON < base_cp) silent_regression = true;
        }
        const require_doc_tri = (tri_agree.f1 >= CONSENSUS_F1_THRESHOLD) and !had_dedup_or_env_allowance;
        const meets_threshold = per_page_ok and
            (cp_f1 >= CANDIDATE_CONSENSUS_F1_THRESHOLD) and
            (!require_doc_tri or trigram_f1 >= CANDIDATE_CONSENSUS_F1_THRESHOLD);
        return .{
            .is_consensus = true,
            .oracle_agreement_f1 = agree.f1,
            .cp_f1 = cp_f1,
            .trigram_f1 = trigram_f1,
            .passed = meets_threshold and !silent_regression,
            .silent_regression = silent_regression,
            .split_char_drop = false,
        };
    }

    const pdf_chars = totalNormalizedChars(pdf_pages);
    const mu_chars = totalNormalizedChars(mu_pages);
    const cand_chars = totalNormalizedChars(cand_pages);
    const ref_chars = file.baseline_non_ws_chars orelse @min(pdf_chars, mu_chars);
    const split_drop = (ref_chars > 0) and (cand_chars * 100 < ref_chars * 99);
    const split_pages_ok = (pdf_pages.len != mu_pages.len) or (cand_pages.len == pdf_pages.len);
    return .{
        .is_consensus = false,
        .oracle_agreement_f1 = agree.f1,
        .cp_f1 = cp_f1,
        .trigram_f1 = trigram_f1,
        .passed = !split_drop and split_pages_ok,
        .silent_regression = false,
        .split_char_drop = split_drop,
    };
}

/// Gate 3 (aggregate across corpus).
pub fn evaluateGate3(gpa: std.mem.Allocator, files: []const Gate3FileInput) !Gate3Result {
    var res = Gate3Result{};
    for (files) |f| {
        res.files_checked += 1;
        const outcome = try evaluateGate3File(gpa, f);
        if (outcome.is_consensus) {
            res.consensus_checked += 1;
            if (outcome.cp_f1 < res.min_cp_f1) res.min_cp_f1 = outcome.cp_f1;
            if (outcome.trigram_f1 < res.min_trigram_f1) res.min_trigram_f1 = outcome.trigram_f1;
            if (outcome.silent_regression) res.silent_regressions += 1;
            if (!outcome.passed) res.consensus_failed += 1;
        } else {
            res.split_checked += 1;
            if (outcome.split_char_drop) res.split_char_drops += 1;
            if (!outcome.passed) res.passed = false;
        }
    }

    if (res.consensus_failed != 0 or res.silent_regressions != 0 or res.split_char_drops != 0) {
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
    const abc_hex = sha256Hex("abc");
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &abc_hex,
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

test "codepointMultisetF1 handles layout reorder, ligatures, empty, and 1-char drop" {
    const gpa = std.testing.allocator;

    const empty_s = try codepointMultisetF1(gpa, "   \n\t", "");
    try std.testing.expectEqual(@as(f64, 1.0), empty_s.f1);

    const one_empty = try codepointMultisetF1(gpa, "abc", "");
    try std.testing.expectEqual(@as(f64, 0.0), one_empty.f1);

    const reordered = try codepointMultisetF1(gpa, "pro\u{FB01}le beta", "beta\nprofile");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), reordered.f1, 1e-12);

    const multi = try codepointMultisetF1(gpa, "aaab", "ab");
    try std.testing.expectEqual(@as(usize, 2), multi.intersection);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0 / 6.0), multi.f1, 1e-12);

    const ref_100 = "a" ** 100;
    const drop_1 = "a" ** 99;
    const dropped = try codepointMultisetF1(gpa, ref_100, drop_1);
    try std.testing.expect(dropped.f1 < CANDIDATE_CONSENSUS_F1_THRESHOLD);
}

test "trigramMultisetF1 detects character reordering and 1-char drop" {
    const gpa = std.testing.allocator;

    const same = try trigramMultisetF1(gpa, "The quick brown fox", "The quick\nbrown fox");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), same.f1, 1e-12);

    const swapped = try trigramMultisetF1(gpa, "abcdefghij", "fghijabcde");
    try std.testing.expect(swapped.f1 < 0.995);

    const short = try trigramMultisetF1(gpa, "ab", "ab");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), short.f1, 1e-12);
}

test "Gate 1 passes valid deterministic work and rejects zero-work, nondeterminism, errors, panics, timeouts" {
    const h1 = sha256Hex("Revenue 2026: $1,234,567");
    const h2 = sha256Hex("Revenue 2026: $1,234,568");

    const ok_res = evaluateGate1(&.{
        .{
            .expect_valid = true,
            .error_code = .ok,
            .sha256_single = h1,
            .sha256_multi = h1,
            .oracle_pages = 3,
            .oracle_non_ws_chars = 22,
            .stats = .{ .pages_processed = 3, .glyphs_extracted = 22, .streams_decompressed_bytes = 512 },
        },
        .{
            .expect_valid = false,
            .error_code = .invalid_pdf,
            .sha256_single = sha256Hex(""),
            .sha256_multi = sha256Hex(""),
            .oracle_pages = 30,
            .oracle_non_ws_chars = 0,
            .stats = .{},
        },
    });
    try std.testing.expect(ok_res.passed);
    try std.testing.expectEqual(@as(usize, 2), ok_res.files_checked);

    // Fuzz file returning SKIVE_OK on both thread counts with different hashes MUST fail determinism.
    const fuzz_nondet = evaluateGate1(&.{.{
        .expect_valid = false,
        .error_code = .ok,
        .error_code_multi = .ok,
        .sha256_single = h1,
        .sha256_multi = h2,
    }});
    try std.testing.expect(!fuzz_nondet.passed);
    try std.testing.expectEqual(@as(usize, 1), fuzz_nondet.determinism_failures);

    const zero_work = evaluateGate1(&.{.{
        .expect_valid = true,
        .error_code = .ok,
        .sha256_single = sha256Hex(""),
        .sha256_multi = sha256Hex(""),
        .oracle_pages = 2,
        .oracle_non_ws_chars = 120,
        .stats = .{ .pages_processed = 2, .glyphs_extracted = 0 },
    }});
    try std.testing.expect(!zero_work.passed);
    try std.testing.expectEqual(@as(usize, 1), zero_work.zero_work_failures);

    const nondet = evaluateGate1(&.{.{
        .expect_valid = true,
        .error_code = .ok,
        .sha256_single = h1,
        .sha256_multi = h2,
        .oracle_pages = 1,
        .oracle_non_ws_chars = 20,
        .stats = .{ .pages_processed = 1, .glyphs_extracted = 20 },
    }});
    try std.testing.expect(!nondet.passed);
    try std.testing.expectEqual(@as(usize, 1), nondet.determinism_failures);

    const panic_fuzz = evaluateGate1(&.{.{
        .expect_valid = false,
        .error_code = .internal_error,
        .panicked = true,
        .sha256_single = h1,
        .sha256_multi = h1,
    }});
    try std.testing.expect(!panic_fuzz.passed);
    try std.testing.expectEqual(@as(usize, 1), panic_fuzz.panic_failures);

    const timeout_res = evaluateGate1(&.{.{
        .expect_valid = false,
        .error_code = .timeout,
        .timed_out = true,
        .sha256_single = h1,
        .sha256_multi = h1,
    }});
    try std.testing.expect(!timeout_res.passed);
    try std.testing.expectEqual(@as(usize, 1), timeout_res.timeout_failures);
}

test "Gate 2 enforces page count and optional stream SHA-256 parity on valid files and ignores fuzz page counts" {
    const s1 = sha256Hex("stream-bytes");
    const s2 = sha256Hex("stream-byteX");

    const ok = evaluateGate2(&.{
        .{
            .oracle_pages = 12,
            .actual_pages = 12,
            .expected_stream_sha256 = s1,
            .actual_stream_sha256 = s1,
        },
        .{
            .expect_valid = false,
            .oracle_pages = 30,
            .actual_pages = 0,
        },
    });
    try std.testing.expect(ok.passed);
    try std.testing.expectEqual(@as(usize, 0), ok.page_mismatches);

    const wrong_pages = evaluateGate2(&.{.{
        .oracle_pages = 12,
        .actual_pages = 11,
    }});
    try std.testing.expect(!wrong_pages.passed);
    try std.testing.expectEqual(@as(usize, 1), wrong_pages.page_mismatches);

    const wrong_stream = evaluateGate2(&.{.{
        .oracle_pages = 1,
        .actual_pages = 1,
        .expected_stream_sha256 = s1,
        .actual_stream_sha256 = s2,
    }});
    try std.testing.expect(!wrong_stream.passed);
    try std.testing.expectEqual(@as(usize, 1), wrong_stream.stream_mismatches);
}

test "Gate 3 accepts exact consensus match, rejects 1-char-drop dummy, and flags split drops" {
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
    try std.testing.expectEqual(@as(usize, 1), pass_res.consensus_checked);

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

    const split_res = try evaluateGate3(gpa, &.{.{
        .pdftotext_text = "Alpha Beta Gamma Delta Epsilon Zeta Eta Theta Iota Kappa Lambda Mu Nu Xi Omicron Pi",
        .mutool_text = "Completely different OCR fallback output with extra symbols 1234567890 !@#$%^&*()",
        .candidate_text = "Alpha Beta",
        .baseline_non_ws_chars = 65,
    }});
    try std.testing.expect(!split_res.passed);
    try std.testing.expectEqual(@as(usize, 1), split_res.split_checked);
    try std.testing.expectEqual(@as(usize, 1), split_res.split_char_drops);
}

test "normalizeWhitespace preserves page breaks while collapsing intra-page whitespace" {
    const gpa = std.testing.allocator;
    const norm_multi = try normalizeWhitespace(gpa, "  Revenue\t100 \x0c  Expenses\n200 \x0c\n");
    defer gpa.free(norm_multi);
    try std.testing.expectEqualStrings("Revenue 100\x0cExpenses 200", norm_multi);

    const norm_empty_last = try normalizeWhitespace(gpa, "Page 1\x0c\n\x0c\n");
    defer gpa.free(norm_empty_last);
    try std.testing.expectEqualStrings("Page 1\x0c\x0c", norm_empty_last);
}

test "Gate 3 evaluates per page and rejects page merge, page swap, and cross-page text move" {
    const gpa = std.testing.allocator;

    const matching = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Revenue\x0cExpenses\x0c",
        .mutool_text = "Revenue\x0cExpenses\x0c\n",
        .candidate_text = "Revenue\x0cExpenses",
    });
    try std.testing.expect(matching.is_consensus);
    try std.testing.expect(matching.passed);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), matching.cp_f1, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), matching.trigram_f1, 1e-12);

    const merged = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Revenue\x0cExpenses",
        .mutool_text = "Revenue\x0cExpenses\x0c\n",
        .candidate_text = "Revenue Expenses\x0c",
    });
    try std.testing.expect(merged.is_consensus);
    try std.testing.expect(!merged.passed);
    try std.testing.expectEqual(@as(f64, 0.0), merged.cp_f1);

    const swapped = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Revenue\x0cExpenses",
        .mutool_text = "Revenue\x0cExpenses",
        .candidate_text = "Expenses\x0cRevenue",
    });
    try std.testing.expect(swapped.is_consensus);
    try std.testing.expect(!swapped.passed);

    const shifted = try evaluateGate3File(gpa, .{
        .pdftotext_text = "Revenue\x0cExpenses",
        .mutool_text = "Revenue\x0cExpenses",
        .candidate_text = "Revenue Expenses\x0c\x0c",
    });
    try std.testing.expect(shifted.is_consensus);
    try std.testing.expect(!shifted.passed);

    var ref_long: std.ArrayListUnmanaged(u8) = .empty;
    defer ref_long.deinit(gpa);
    var cand_long: std.ArrayListUnmanaged(u8) = .empty;
    defer cand_long.deinit(gpa);
    for (0..134) |p| {
        if (p == 2) {
            try ref_long.appendSlice(gpa, "Short page three content with one hundred chars of text that should not be hidden by other pages!\x0c");
            try cand_long.appendSlice(gpa, "\x0c");
        } else {
            for (0..40) |_| {
                try ref_long.appendSlice(gpa, "Long document filler text for page body. ");
                try cand_long.appendSlice(gpa, "Long document filler text for page body. ");
            }
            if (p == 1) {
                try cand_long.appendSlice(gpa, "Short page three content with one hundred chars of text that should not be hidden by other pages!");
            }
            try ref_long.append(gpa, 0x0C);
            try cand_long.append(gpa, 0x0C);
        }
    }
    const long_shifted = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref_long.items,
        .mutool_text = ref_long.items,
        .candidate_text = cand_long.items,
    });
    try std.testing.expect(long_shifted.is_consensus);
    try std.testing.expect(!long_shifted.passed);
}

test "Gate 3 and multiset F1 apply full Unicode NFKC normalization" {
    const gpa = std.testing.allocator;

    const kabu = try evaluateGate3File(gpa, .{
        .pdftotext_text = "株式会社",
        .mutool_text = "株式会社",
        .candidate_text = "\u{337F}",
    });
    try std.testing.expect(kabu.is_consensus);
    try std.testing.expect(kabu.passed);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), kabu.cp_f1, 1e-12);

    const kana = try codepointMultisetF1(gpa, "アイウガパ", "\u{FF71}\u{FF72}\u{FF73}\u{FF76}\u{FF9E}\u{FF8A}\u{FF9F}");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), kana.f1, 1e-12);

    const combining = try codepointMultisetF1(gpa, "\u{00E9}\u{AC00}", "e\u{0301}\u{1100}\u{1161}");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), combining.f1, 1e-12);

    const compat = try codepointMultisetF1(gpa, "(株)キロ12", "\u{3231}\u{3314}\u{2460}\u{FF12}");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), compat.f1, 1e-12);
}

test "Gate 3 allows genuine fake-bold deduplication and decoded oracle placeholders while rejecting non-adjacent char drops" {
    const gpa = std.testing.allocator;

    // 1. Documented fake-bold deduplication (0.48x..1.0x) passes consensus Gate 3.
    const ref_fake_bold = "令和7年版 情報通信白書 情報通信白書 ICT白書 ICT白書 第第33節放送・コンテンツ分野の動向節放送・コンテンツ分野の動向";
    const cand_dedup = "令和7年版 情報通信白書 ICT白書 第3節放送・コンテンツ分野の動向";
    const dedup_outcome = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref_fake_bold,
        .mutool_text = ref_fake_bold,
        .candidate_text = cand_dedup,
    });
    try std.testing.expect(dedup_outcome.is_consensus);
    try std.testing.expect(dedup_outcome.passed);

    // 2. Dropping a non-adjacent repeated character (NOT fake-bold!) MUST STILL FAIL Gate 3.
    const ref_prose = "Quarterly Financial Report 2026. Operating profit grew across regions.";
    const cand_dropped_period = "Quarterly Financial Report 2026. Operating profit grew across regions";
    const drop_repeat_outcome = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref_prose,
        .mutool_text = ref_prose,
        .candidate_text = cand_dropped_period,
    });
    try std.testing.expect(drop_repeat_outcome.is_consensus);
    try std.testing.expect(!drop_repeat_outcome.passed);

    // 3. Oracle U+FFFD placeholder decoded to real Unicode passes, while dropping it fails.
    const ref_fffd = "Equation: f(x) = \u{FFFD} x_i + \u{2206} y across 100 samples in experiment.";
    const cand_decoded = "Equation: f(x) = ∑ x_i + Δ y across 100 samples in experiment.";
    const decoded_outcome = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref_fffd,
        .mutool_text = ref_fffd,
        .candidate_text = cand_decoded,
    });
    try std.testing.expect(decoded_outcome.is_consensus);
    try std.testing.expect(decoded_outcome.passed);

    const cand_dropped_fffd = "Equation: f(x) = x_i + Δ y across 100 samples in experiment.";
    const dropped_fffd_outcome = try evaluateGate3File(gpa, .{
        .pdftotext_text = ref_fffd,
        .mutool_text = ref_fffd,
        .candidate_text = cand_dropped_fffd,
    });
    try std.testing.expect(dropped_fffd_outcome.is_consensus);
    try std.testing.expect(!dropped_fffd_outcome.passed);
}
