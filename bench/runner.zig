const std = @import("std");
const Io = std.Io;
const skive = @import("skive");
const abi = @import("skive_abi");
const oracle = @import("oracle");
const c_api = @import("c_api");

pub const MIN_BENCH_RUNS: usize = 5;
pub const DEFAULT_RUNS: usize = 7;
pub const DEFAULT_THREADS: u32 = 4;
pub const DEFAULT_MEM_BUDGET: usize = 64 * 1024 * 1024;
pub const DEFAULT_TIMEOUT_MS: i64 = 10_000;

pub const ManifestEntry = struct {
    sha256: []const u8,
    rel_path: []const u8,
    bytes: u64,
    source: []const u8,
    category: []const u8,
    pages: i32,

    pub fn knownPages(self: ManifestEntry) u32 {
        return if (self.pages > 0) @intCast(self.pages) else 0;
    }
};

pub const OracleRecord = struct {
    sha256: []const u8,
    rel_path: []const u8,
    bytes: u64,
    source: []const u8,
    category: []const u8,
    pdfinfo_ok: bool,
    qpdf_ok: bool,
    oracle_pages: u32,
    pdftotext_ok: bool,
    pdftotext_ms: f64,
    pdftotext_non_ws_chars: usize,
    pdftotext_norm_sha256: []const u8,
    mutool_ok: bool,
    mutool_ms: f64,
    mutool_non_ws_chars: usize,
    mutool_norm_sha256: []const u8,
    oracle_agreement_f1: f64,
    is_consensus: bool,
    pdftotext_norm_text: []const u8 = "",
    mutool_norm_text: []const u8 = "",
};

pub fn isMalformedFuzzCategory(category: []const u8) bool {
    return std.mem.eql(u8, category, "malformed_fuzz") or std.mem.eql(u8, category, "fuzz");
}

pub fn computeExpectedValid(ora: OracleRecord) bool {
    if (isMalformedFuzzCategory(ora.category)) return false;
    return ora.pdfinfo_ok or ora.qpdf_ok;
}

pub fn computeOracleNonWsChars(ora: OracleRecord) usize {
    if (ora.pdftotext_ok and ora.mutool_ok) {
        return @min(ora.pdftotext_non_ws_chars, ora.mutool_non_ws_chars);
    }
    if (ora.pdftotext_ok) return ora.pdftotext_non_ws_chars;
    if (ora.mutool_ok) return ora.mutool_non_ws_chars;
    return 0;
}

pub const TimingSummary = struct {
    runs: usize,
    median_ms: f64,
    min_ms: f64,
    max_ms: f64,
    range_ms: f64,
    mb_per_s: f64,
    pages_per_s: f64,
};

pub const LoadedDoc = struct {
    rel_path: []const u8,
    category: []const u8,
    bytes: []const u8,
    expect_valid: bool,
    oracle_pages: u32,
    oracle_non_ws_chars: usize,
    pdftotext_text: []const u8,
    mutool_text: []const u8,
    has_oracle_text: bool,
    baseline_cp_f1: ?f64 = null,
};

pub const EngineEvalResult = struct {
    name: []const u8,
    timing: TimingSummary,
    error_count: usize,
    total_stats: abi.SkiveBenchStats,
    gate1: oracle.Gate1Result,
    gate2: oracle.Gate2Result,
    gate3: oracle.Gate3Result,
    gate3_evaluated: bool,

    pub fn passed(self: EngineEvalResult) bool {
        return self.gate1.passed and self.gate2.passed and self.gate3_evaluated and self.gate3.passed;
    }
};

pub fn parseManifest(gpa: std.mem.Allocator, content: []const u8) ![]ManifestEntry {
    var entries: std.ArrayListUnmanaged(ManifestEntry) = .empty;
    errdefer entries.deinit(gpa);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        var cols = std.mem.splitScalar(u8, line, '\t');
        const sha256 = cols.next() orelse return error.InvalidManifest;
        const rel_path = cols.next() orelse return error.InvalidManifest;
        const bytes_s = cols.next() orelse return error.InvalidManifest;
        const source = cols.next() orelse return error.InvalidManifest;
        const category = cols.next() orelse return error.InvalidManifest;
        const pages_s = cols.next() orelse "0";

        // Skip header row
        if (std.mem.eql(u8, sha256, "sha256") and std.mem.eql(u8, rel_path, "rel_path")) {
            continue;
        }

        const bytes = std.fmt.parseInt(u64, bytes_s, 10) catch return error.InvalidManifest;
        const pages: i32 = if (pages_s.len == 0 or std.mem.eql(u8, pages_s, "-"))
            -1
        else
            std.fmt.parseInt(i32, pages_s, 10) catch return error.InvalidManifest;

        try entries.append(gpa, .{
            .sha256 = sha256,
            .rel_path = rel_path,
            .bytes = bytes,
            .source = source,
            .category = category,
            .pages = pages,
        });
    }

    return entries.toOwnedSlice(gpa);
}

pub fn parsePdfInfoPages(output: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "Pages:")) {
            const val = std.mem.trim(u8, line["Pages:".len..], " \t");
            return std.fmt.parseInt(u32, val, 10) catch null;
        }
    }
    return null;
}

pub fn computeTimingSummary(
    gpa: std.mem.Allocator,
    samples_ns: []const u64,
    total_bytes: u64,
    total_pages: u64,
) !TimingSummary {
    if (samples_ns.len == 0) {
        return .{
            .runs = 0,
            .median_ms = 0,
            .min_ms = 0,
            .max_ms = 0,
            .range_ms = 0,
            .mb_per_s = 0,
            .pages_per_s = 0,
        };
    }

    const sorted = try gpa.dupe(u64, samples_ns);
    defer gpa.free(sorted);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));

    const min_ns = sorted[0];
    const max_ns = sorted[sorted.len - 1];
    const median_ns_f: f64 = if (sorted.len % 2 == 1)
        @floatFromInt(sorted[sorted.len / 2])
    else
        (@as(f64, @floatFromInt(sorted[sorted.len / 2 - 1])) + @as(f64, @floatFromInt(sorted[sorted.len / 2]))) / 2.0;

    const min_ms = @as(f64, @floatFromInt(min_ns)) / 1_000_000.0;
    const max_ms = @as(f64, @floatFromInt(max_ns)) / 1_000_000.0;
    const median_ms = median_ns_f / 1_000_000.0;
    const median_s = median_ns_f / 1_000_000_000.0;

    const mb = @as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0);
    const mb_per_s = if (median_s > 0.0) mb / median_s else 0.0;
    const pages_per_s = if (median_s > 0.0) @as(f64, @floatFromInt(total_pages)) / median_s else 0.0;

    return .{
        .runs = samples_ns.len,
        .median_ms = median_ms,
        .min_ms = min_ms,
        .max_ms = max_ms,
        .range_ms = max_ms - min_ms,
        .mb_per_s = mb_per_s,
        .pages_per_s = pages_per_s,
    };
}

const RunOnceSummary = struct {
    elapsed_ns: u64,
    error_count: usize,
    stats: abi.SkiveBenchStats,
};

fn runEngineOnce(
    io: Io,
    engine: *const abi.SkiveEngineVTable,
    docs: []const LoadedDoc,
    threads: u32,
    mem_budget_bytes: usize,
    sink: *abi.ArrayListSink,
) RunOnceSummary {
    var total_stats: abi.SkiveBenchStats = .{};
    var error_count: usize = 0;

    const t0 = Io.Clock.awake.now(io);
    for (docs) |doc| {
        sink.reset();
        var out_buf = sink.outBuf();
        var file_stats: abi.SkiveBenchStats = .{};
        const rc = engine.extract_utf8(
            doc.bytes.ptr,
            doc.bytes.len,
            threads,
            mem_budget_bytes,
            &out_buf,
            &file_stats,
        );
        const code = abi.SkiveErrorCode.fromCode(rc);
        if (doc.expect_valid and code != .ok) {
            error_count += 1;
        }
        total_stats.pages_processed += file_stats.pages_processed;
        total_stats.glyphs_extracted += file_stats.glyphs_extracted;
        total_stats.streams_decompressed_bytes += file_stats.streams_decompressed_bytes;
        total_stats.needs_ocr_pages += file_stats.needs_ocr_pages;
        if (file_stats.peak_arena_bytes > total_stats.peak_arena_bytes) {
            total_stats.peak_arena_bytes = file_stats.peak_arena_bytes;
        }
    }
    const t1 = Io.Clock.awake.now(io);
    const dur_ns = t0.durationTo(t1).toNanoseconds();

    return .{
        .elapsed_ns = if (dur_ns > 0) @intCast(dur_ns) else 1,
        .error_count = error_count,
        .stats = total_stats,
    };
}

fn verifyEngineGates(
    gpa: std.mem.Allocator,
    engine: *const abi.SkiveEngineVTable,
    docs: []const LoadedDoc,
    threads: u32,
    mem_budget_bytes: usize,
) !struct {
    gate1: oracle.Gate1Result,
    gate2: oracle.Gate2Result,
    gate3: oracle.Gate3Result,
    gate3_evaluated: bool,
    error_count: usize,
    total_stats: abi.SkiveBenchStats,
} {
    var g1_inputs = try gpa.alloc(oracle.Gate1FileInput, docs.len);
    defer gpa.free(g1_inputs);

    var g2_inputs = try gpa.alloc(oracle.Gate2FileInput, docs.len);
    defer gpa.free(g2_inputs);

    var g3_inputs: std.ArrayListUnmanaged(oracle.Gate3FileInput) = .empty;
    defer g3_inputs.deinit(gpa);

    var cand_texts: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (cand_texts.items) |buf| gpa.free(buf);
        cand_texts.deinit(gpa);
    }

    var sink_single = abi.ArrayListSink.init(gpa);
    defer sink_single.deinit();
    var sink_multi = abi.ArrayListSink.init(gpa);
    defer sink_multi.deinit();

    var total_stats: abi.SkiveBenchStats = .{};
    var error_count: usize = 0;

    for (docs, 0..) |doc, i| {
        sink_single.reset();
        var buf1 = sink_single.outBuf();
        var stats1: abi.SkiveBenchStats = .{};
        const rc1 = engine.extract_utf8(doc.bytes.ptr, doc.bytes.len, 1, mem_budget_bytes, &buf1, &stats1);
        const code1 = abi.SkiveErrorCode.fromCode(rc1);
        const hash1 = oracle.sha256Hex(sink_single.items());

        sink_multi.reset();
        var buf_n = sink_multi.outBuf();
        var stats_n: abi.SkiveBenchStats = .{};
        const rc_n = engine.extract_utf8(doc.bytes.ptr, doc.bytes.len, threads, mem_budget_bytes, &buf_n, &stats_n);
        const code_n = abi.SkiveErrorCode.fromCode(rc_n);
        const hash_n = oracle.sha256Hex(sink_multi.items());

        const effective_code: abi.SkiveErrorCode = if (code1 != .ok) code1 else code_n;
        if (doc.expect_valid and effective_code != .ok) {
            error_count += 1;
        }

        total_stats.pages_processed += stats1.pages_processed;
        total_stats.glyphs_extracted += stats1.glyphs_extracted;
        total_stats.streams_decompressed_bytes += stats1.streams_decompressed_bytes;
        total_stats.needs_ocr_pages += stats1.needs_ocr_pages;
        if (stats1.peak_arena_bytes > total_stats.peak_arena_bytes) {
            total_stats.peak_arena_bytes = stats1.peak_arena_bytes;
        }

        g1_inputs[i] = .{
            .expect_valid = doc.expect_valid,
            .error_code = code1,
            .error_code_multi = code_n,
            .panicked = false,
            .timed_out = effective_code == .timeout,
            .sha256_single = hash1,
            .sha256_multi = hash_n,
            .oracle_pages = doc.oracle_pages,
            .oracle_non_ws_chars = doc.oracle_non_ws_chars,
            .stats = stats1,
        };

        g2_inputs[i] = .{
            .expect_valid = doc.expect_valid,
            .oracle_pages = doc.oracle_pages,
            .actual_pages = stats1.pages_processed,
        };

        if (doc.has_oracle_text and doc.expect_valid) {
            const owned = try gpa.dupe(u8, sink_single.items());
            try cand_texts.append(gpa, owned);
            try g3_inputs.append(gpa, .{
                .pdftotext_text = doc.pdftotext_text,
                .mutool_text = doc.mutool_text,
                .candidate_text = owned,
                .baseline_cp_f1 = doc.baseline_cp_f1,
                .baseline_non_ws_chars = if (doc.oracle_non_ws_chars > 0) doc.oracle_non_ws_chars else null,
            });
        }
    }

    const g1 = oracle.evaluateGate1(g1_inputs);
    const g2 = oracle.evaluateGate2(g2_inputs);
    const g3_evaluated = g3_inputs.items.len > 0;
    const g3 = if (g3_evaluated) try oracle.evaluateGate3(gpa, g3_inputs.items) else oracle.Gate3Result{};

    return .{
        .gate1 = g1,
        .gate2 = g2,
        .gate3 = g3,
        .gate3_evaluated = g3_evaluated,
        .error_count = error_count,
        .total_stats = total_stats,
    };
}

/// Runs alternating (`A, B, A, B...`) in-process benchmark iterations across loaded docs
/// plus Gate 1 / Gate 2 / Gate 3 verification for each engine.
pub fn runAlternatingBench(
    gpa: std.mem.Allocator,
    io: Io,
    engines: []const *const abi.SkiveEngineVTable,
    docs: []const LoadedDoc,
    runs: usize,
    threads: u32,
    mem_budget_bytes: usize,
) ![]EngineEvalResult {
    const num_runs = @max(runs, 1);
    var results = try gpa.alloc(EngineEvalResult, engines.len);
    errdefer gpa.free(results);

    var samples = try gpa.alloc([]u64, engines.len);
    defer {
        for (samples) |row| gpa.free(row);
        gpa.free(samples);
    }
    for (0..engines.len) |e_idx| {
        samples[e_idx] = try gpa.alloc(u64, num_runs);
    }

    var total_bytes: u64 = 0;
    for (docs) |d| total_bytes += d.bytes.len;

    var sink = abi.ArrayListSink.init(gpa);
    defer sink.deinit();

    // Alternating schedule: for r in 0..runs: for each engine A, B, ...
    for (0..num_runs) |r| {
        for (engines, 0..) |eng, e_idx| {
            const one = runEngineOnce(io, eng, docs, threads, mem_budget_bytes, &sink);
            samples[e_idx][r] = one.elapsed_ns;
        }
    }

    for (engines, 0..) |eng, e_idx| {
        const gates = try verifyEngineGates(gpa, eng, docs, threads, mem_budget_bytes);
        const timing = try computeTimingSummary(
            gpa,
            samples[e_idx],
            total_bytes,
            gates.total_stats.pages_processed,
        );
        results[e_idx] = .{
            .name = std.mem.span(eng.name),
            .timing = timing,
            .error_count = gates.error_count,
            .total_stats = gates.total_stats,
            .gate1 = gates.gate1,
            .gate2 = gates.gate2,
            .gate3 = gates.gate3,
            .gate3_evaluated = gates.gate3_evaluated,
        };
    }

    return results;
}

// ------------------------- External Oracle Baseline -------------------------

const ToolOutput = struct {
    ok: bool,
    timed_out: bool,
    elapsed_ms: f64,
    stdout: []u8,
};

fn runExternalTool(
    gpa: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    timeout_ms: i64,
) ToolOutput {
    const t0 = Io.Clock.awake.now(io);
    const timeout: Io.Timeout = if (timeout_ms > 0)
        .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } }
    else
        .none;

    const run_res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
        .timeout = timeout,
    }) catch |err| {
        const t1 = Io.Clock.awake.now(io);
        const ms = @as(f64, @floatFromInt(@max(t0.durationTo(t1).toNanoseconds(), 0))) / 1_000_000.0;
        return .{
            .ok = false,
            .timed_out = (err == error.Timeout),
            .elapsed_ms = ms,
            .stdout = &.{},
        };
    };
    defer gpa.free(run_res.stderr);

    const t1 = Io.Clock.awake.now(io);
    const ms = @as(f64, @floatFromInt(@max(t0.durationTo(t1).toNanoseconds(), 0))) / 1_000_000.0;
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };

    return .{
        .ok = ok,
        .timed_out = false,
        .elapsed_ms = ms,
        .stdout = run_res.stdout,
    };
}

fn freeToolStdout(gpa: std.mem.Allocator, out: ToolOutput) void {
    if (out.stdout.len > 0) gpa.free(out.stdout);
}

fn runOracleBaselineCmd(
    gpa: std.mem.Allocator,
    io: Io,
    stdout: *Io.Writer,
    args: []const [:0]const u8,
) !u8 {
    var manifest_path: ?[]const u8 = null;
    var corpus_dir: ?[]const u8 = null;
    var out_path: []const u8 = "bench/results/oracle-baseline.jsonl";
    var timeout_ms: i64 = DEFAULT_TIMEOUT_MS;
    var limit: ?usize = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--manifest") and i + 1 < args.len) {
            i += 1;
            manifest_path = args[i];
        } else if (std.mem.eql(u8, arg, "--corpus-dir") and i + 1 < args.len) {
            i += 1;
            corpus_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, arg, "--timeout-ms") and i + 1 < args.len) {
            i += 1;
            timeout_ms = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--limit") and i + 1 < args.len) {
            i += 1;
            limit = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    const mpath = manifest_path orelse {
        try stdout.print("error: --manifest <path> is required\n", .{});
        return 2;
    };
    const cdir = corpus_dir orelse {
        try stdout.print("error: --corpus-dir <dir> is required\n", .{});
        return 2;
    };

    const cwd = Io.Dir.cwd();
    const manifest_bytes = try cwd.readFileAlloc(io, mpath, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(manifest_bytes);

    const entries = try parseManifest(gpa, manifest_bytes);
    defer gpa.free(entries);

    if (std.fs.path.dirname(out_path)) |parent| {
        if (parent.len > 0) {
            try cwd.createDirPath(io, parent);
        }
    }

    var out_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer out_buf.deinit(gpa);

    const max_count = if (limit) |lim| @min(lim, entries.len) else entries.len;
    var consensus_count: usize = 0;
    var split_count: usize = 0;
    var valid_count: usize = 0;
    var total_pdftotext_ms: f64 = 0;
    var total_mutool_ms: f64 = 0;

    for (entries[0..max_count]) |entry| {
        const full_path = try std.fs.path.join(gpa, &.{ cdir, entry.rel_path });
        defer gpa.free(full_path);

        const pdfinfo_out = runExternalTool(gpa, io, &.{ "pdfinfo", full_path }, timeout_ms);
        defer freeToolStdout(gpa, pdfinfo_out);

        const qpdf_out = runExternalTool(gpa, io, &.{ "qpdf", "--check", full_path }, timeout_ms);
        defer freeToolStdout(gpa, qpdf_out);

        const pdftotext_out = runExternalTool(gpa, io, &.{ "pdftotext", "-raw", full_path, "-" }, timeout_ms);
        defer freeToolStdout(gpa, pdftotext_out);

        const mutool_out = runExternalTool(gpa, io, &.{ "mutool", "draw", "-F", "txt", full_path }, timeout_ms);
        defer freeToolStdout(gpa, mutool_out);

        const oracle_pages = parsePdfInfoPages(pdfinfo_out.stdout) orelse entry.knownPages();
        const pdf_norm = try oracle.normalizeWhitespace(gpa, pdftotext_out.stdout);
        defer gpa.free(pdf_norm);
        const mu_norm = try oracle.normalizeWhitespace(gpa, mutool_out.stdout);
        defer gpa.free(mu_norm);

        const pdf_chars = try oracle.countNormalizedChars(gpa, pdftotext_out.stdout);
        const mu_chars = try oracle.countNormalizedChars(gpa, mutool_out.stdout);
        const pdf_hash = oracle.sha256Hex(pdf_norm);
        const mu_hash = oracle.sha256Hex(mu_norm);

        const cons: oracle.ConsensusResult = if (pdftotext_out.ok and mutool_out.ok)
            try oracle.isConsensus(gpa, pdftotext_out.stdout, mutool_out.stdout)
        else
            .{ .consensus = false, .agreement_f1 = 0.0 };

        if (!isMalformedFuzzCategory(entry.category) and (pdfinfo_out.ok or qpdf_out.ok)) valid_count += 1;
        if (cons.consensus) {
            consensus_count += 1;
        } else if (pdftotext_out.ok or mutool_out.ok) {
            split_count += 1;
        }
        total_pdftotext_ms += pdftotext_out.elapsed_ms;
        total_mutool_ms += mutool_out.elapsed_ms;

        const rec = OracleRecord{
            .sha256 = entry.sha256,
            .rel_path = entry.rel_path,
            .bytes = entry.bytes,
            .source = entry.source,
            .category = entry.category,
            .pdfinfo_ok = pdfinfo_out.ok,
            .qpdf_ok = qpdf_out.ok,
            .oracle_pages = oracle_pages,
            .pdftotext_ok = pdftotext_out.ok,
            .pdftotext_ms = pdftotext_out.elapsed_ms,
            .pdftotext_non_ws_chars = pdf_chars,
            .pdftotext_norm_sha256 = &pdf_hash,
            .mutool_ok = mutool_out.ok,
            .mutool_ms = mutool_out.elapsed_ms,
            .mutool_non_ws_chars = mu_chars,
            .mutool_norm_sha256 = &mu_hash,
            .oracle_agreement_f1 = cons.agreement_f1,
            .is_consensus = cons.consensus,
            .pdftotext_norm_text = pdf_norm,
            .mutool_norm_text = mu_norm,
        };
        const json_line = try std.json.Stringify.valueAlloc(gpa, rec, .{});
        defer gpa.free(json_line);
        try out_buf.appendSlice(gpa, json_line);
        try out_buf.append(gpa, '\n');
    }

    try cwd.writeFile(io, .{ .sub_path = out_path, .data = out_buf.items });

    try stdout.print(
        "oracle-baseline complete: files={d} valid={d} consensus={d} split={d} pdftotext_total_ms={d:.2} mutool_total_ms={d:.2} out={s}\n",
        .{ max_count, valid_count, consensus_count, split_count, total_pdftotext_ms, total_mutool_ms, out_path },
    );
    return 0;
}

// ------------------------- Built-in Self-Check Fixtures & Engines -------------------------

const SyntheticDoc = struct {
    rel_path: []const u8,
    category: []const u8,
    pdf_bytes: []const u8,
    expect_valid: bool,
    pages: u32,
    pdftotext_text: []const u8,
    mutool_text: []const u8,
};

// Self-contained synthetic corpus exercising ASCII, ligatures, fullwidth ASCII, Japanese CJK, and fuzz rejection.
const synthetic_docs = [_]SyntheticDoc{
    .{
        .rel_path = "synthetic/report-en.pdf",
        .category = "financial-table",
        .pdf_bytes = "%PDF-1.7\n%SKIVE_DOC:0\n",
        .expect_valid = true,
        .pages = 4,
        .pdftotext_text = "Quarterly Financial Report FY2026: Revenue reached $42,500,000 across global markets with operating pro\u{FB01}t up 18%.",
        .mutool_text = "Quarterly Financial Report FY2026: Revenue reached $42,500,000 across global markets with operating profit up 18%.",
    },
    .{
        .rel_path = "synthetic/whitepaper-ja.pdf",
        .category = "japanese-cid",
        .pdf_bytes = "%PDF-2.0\n%SKIVE_DOC:1\n",
        .expect_valid = true,
        .pages = 12,
        .pdftotext_text = "総務省 情報通信白書 Ｒ０７ 全体版：デジタル基盤の整備とＡＩ活用の進展について検証する。",
        .mutool_text = "総務省\n情報通信白書 R07 全体版：デジタル基盤の整備とAI活用の進展について検証する。",
    },
    .{
        .rel_path = "synthetic/corrupt-fuzz.pdf",
        .category = "fuzz",
        .pdf_bytes = "NOT_A_VALID_PDF_HEADER_CORRUPT_PAYLOAD",
        .expect_valid = false,
        .pages = 0,
        .pdftotext_text = "",
        .mutool_text = "",
    },
};

fn matchSyntheticDoc(pdf_bytes: []const u8) ?*const SyntheticDoc {
    for (&synthetic_docs) |*doc| {
        if (std.mem.eql(u8, pdf_bytes, doc.pdf_bytes)) return doc;
    }
    return null;
}

fn syntheticGoodExtract(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    _ = threads;
    _ = mem_budget_bytes;
    const stats = out_stats orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    stats.* = .{};
    const ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const bytes = ptr[0..pdf_len];
    _ = skive.parseHeader(bytes) catch return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const doc = matchSyntheticDoc(bytes) orelse return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);
    if (out_buf) |buf| {
        const w = buf.writeSlice(doc.mutool_text);
        if (w != .ok) return @intFromEnum(w);
    }
    stats.pages_processed = doc.pages;
    stats.glyphs_extracted = doc.mutool_text.len;
    stats.streams_decompressed_bytes = doc.mutool_text.len * 2;
    stats.peak_arena_bytes = 64 * 1024;
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

fn syntheticDropOneCharExtract(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    _ = threads;
    _ = mem_budget_bytes;
    const stats = out_stats orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    stats.* = .{};
    const ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const bytes = ptr[0..pdf_len];
    _ = skive.parseHeader(bytes) catch return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);

    const doc = matchSyntheticDoc(bytes) orelse return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);
    // Drop the last ASCII character on doc 0 to prove Gate 3 rejects a 1-char drop.
    const text = if (std.mem.eql(u8, doc.rel_path, "synthetic/report-en.pdf") and doc.mutool_text.len > 1)
        doc.mutool_text[0 .. doc.mutool_text.len - 1]
    else
        doc.mutool_text;

    if (out_buf) |buf| {
        const w = buf.writeSlice(text);
        if (w != .ok) return @intFromEnum(w);
    }
    stats.pages_processed = doc.pages;
    stats.glyphs_extracted = text.len;
    stats.streams_decompressed_bytes = text.len * 2;
    stats.peak_arena_bytes = 64 * 1024;
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

fn syntheticSkipWorkExtract(
    pdf_ptr: ?[*]const u8,
    pdf_len: usize,
    threads: u32,
    mem_budget_bytes: usize,
    out_buf: ?*abi.SkiveOutBuf,
    out_stats: ?*abi.SkiveBenchStats,
) callconv(.c) i32 {
    _ = threads;
    _ = mem_budget_bytes;
    _ = out_buf;
    const stats = out_stats orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    stats.* = .{};
    const ptr = pdf_ptr orelse return @intFromEnum(abi.SkiveErrorCode.invalid_arg);
    const bytes = ptr[0..pdf_len];
    _ = skive.parseHeader(bytes) catch return @intFromEnum(abi.SkiveErrorCode.invalid_pdf);
    // Pretends to succeed (`ok`) while doing zero work (`glyphs_extracted == 0`).
    stats.pages_processed = 4;
    stats.glyphs_extracted = 0;
    return @intFromEnum(abi.SkiveErrorCode.ok);
}

pub const good_control_vtable = abi.SkiveEngineVTable{
    .name = "good-control",
    .extract_utf8 = syntheticGoodExtract,
};

pub const drop_one_char_vtable = abi.SkiveEngineVTable{
    .name = "drop-1-char-dummy",
    .extract_utf8 = syntheticDropOneCharExtract,
};

pub const skip_work_vtable = abi.SkiveEngineVTable{
    .name = "skip-work-dummy",
    .extract_utf8 = syntheticSkipWorkExtract,
};

fn resolveEngine(name: []const u8) ?*const abi.SkiveEngineVTable {
    if (std.mem.eql(u8, name, "skive") or std.mem.eql(u8, name, "skive-slice0-placeholder")) {
        return c_api.skive_bench_vtable();
    }
    return null;
}

fn printEngineReport(stdout: *Io.Writer, res: EngineEvalResult) !void {
    const g1_str = if (res.gate1.passed) "PASS" else "FAIL";
    const g2_str = if (res.gate2.passed) "PASS" else "FAIL";
    const g3_str = if (!res.gate3_evaluated) "SKIP" else if (res.gate3.passed) "PASS" else "FAIL";
    const verdict = if (res.passed()) "PASS" else "FAIL";

    try stdout.print(
        "engine={s} runs={d} median_ms={d:.4} range_ms=[{d:.4}..{d:.4}] spread_ms={d:.4} mb_s={d:.2} pages_s={d:.1} errors={d} pages={d} glyphs={d} decomp_bytes={d} needs_ocr={d} peak_arena={d} gate1={s}(err={d},det={d},zero_work={d}) gate2={s}(page_mis={d}) gate3={s}(cons_fail={d},split_drops={d},reg={d},min_cp_f1={d:.6},min_tri_f1={d:.6}) verdict={s}\n",
        .{
            res.name,
            res.timing.runs,
            res.timing.median_ms,
            res.timing.min_ms,
            res.timing.max_ms,
            res.timing.range_ms,
            res.timing.mb_per_s,
            res.timing.pages_per_s,
            res.error_count,
            res.total_stats.pages_processed,
            res.total_stats.glyphs_extracted,
            res.total_stats.streams_decompressed_bytes,
            res.total_stats.needs_ocr_pages,
            res.total_stats.peak_arena_bytes,
            g1_str,
            res.gate1.error_failures,
            res.gate1.determinism_failures,
            res.gate1.zero_work_failures,
            g2_str,
            res.gate2.page_mismatches,
            g3_str,
            res.gate3.consensus_failed,
            res.gate3.split_char_drops,
            res.gate3.silent_regressions,
            res.gate3.min_cp_f1,
            res.gate3.min_trigram_f1,
            verdict,
        },
    );
}

fn buildSyntheticLoadedDocs(gpa: std.mem.Allocator) ![]LoadedDoc {
    var docs = try gpa.alloc(LoadedDoc, synthetic_docs.len);
    errdefer gpa.free(docs);
    for (synthetic_docs, 0..) |sd, i| {
        const non_ws = if (sd.expect_valid) try oracle.countNormalizedChars(gpa, sd.mutool_text) else 0;
        docs[i] = .{
            .rel_path = sd.rel_path,
            .category = sd.category,
            .bytes = sd.pdf_bytes,
            .expect_valid = sd.expect_valid,
            .oracle_pages = sd.pages,
            .oracle_non_ws_chars = non_ws,
            .pdftotext_text = sd.pdftotext_text,
            .mutool_text = sd.mutool_text,
            .has_oracle_text = sd.expect_valid,
            .baseline_cp_f1 = if (sd.expect_valid) 1.0 else null,
        };
    }
    return docs;
}

pub const SelfCheckReport = struct {
    all_ok: bool,
    good_passed: bool,
    drop1_rejected_by_gate3: bool,
    skip_rejected_by_stats: bool,
};

pub fn runSelfCheckCore(gpa: std.mem.Allocator, io: Io, runs: usize, stdout: ?*Io.Writer) !SelfCheckReport {
    const docs = try buildSyntheticLoadedDocs(gpa);
    defer gpa.free(docs);

    const engines = [_]*const abi.SkiveEngineVTable{
        &good_control_vtable,
        &drop_one_char_vtable,
        &skip_work_vtable,
    };

    const evals = try runAlternatingBench(gpa, io, &engines, docs, runs, DEFAULT_THREADS, DEFAULT_MEM_BUDGET);
    defer gpa.free(evals);

    if (stdout) |w| {
        try w.print("=== skive-bench self-check (alternating runs={d}) ===\n", .{runs});
        for (evals) |ev| {
            try printEngineReport(w, ev);
        }
    }

    const good = evals[0];
    const drop1 = evals[1];
    const skip = evals[2];

    const good_passed = good.passed();
    const drop1_rejected_by_gate3 = (drop1.gate1.passed and drop1.gate2.passed and !drop1.gate3.passed and drop1.gate3.consensus_failed > 0);
    const skip_rejected_by_stats = (!skip.gate1.passed and skip.gate1.zero_work_failures > 0);

    const all_ok = good_passed and drop1_rejected_by_gate3 and skip_rejected_by_stats;

    if (stdout) |w| {
        try w.print(
            "self-check assertions: good_passed={} drop1_rejected_by_gate3={} skip_rejected_by_stats={} overall={s}\n",
            .{
                good_passed,
                drop1_rejected_by_gate3,
                skip_rejected_by_stats,
                if (all_ok) "PASS" else "FAIL",
            },
        );
    }

    return .{
        .all_ok = all_ok,
        .good_passed = good_passed,
        .drop1_rejected_by_gate3 = drop1_rejected_by_gate3,
        .skip_rejected_by_stats = skip_rejected_by_stats,
    };
}

fn loadOracleMap(
    gpa: std.mem.Allocator,
    io: Io,
    oracle_path: []const u8,
    arena: std.mem.Allocator,
) !std.StringHashMapUnmanaged(OracleRecord) {
    var map: std.StringHashMapUnmanaged(OracleRecord) = .empty;
    errdefer map.deinit(gpa);

    const content = try Io.Dir.cwd().readFileAlloc(io, oracle_path, arena, .limited(256 * 1024 * 1024));
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSliceLeaky(OracleRecord, arena, line, .{
            .ignore_unknown_fields = true,
        });
        try map.put(gpa, parsed.rel_path, parsed);
    }

    return map;
}

pub fn writeComparison(writer: *Io.Writer, base: EngineEvalResult, cand: EngineEvalResult) !void {
    if (!base.passed() or !cand.passed()) {
        try writer.print(
            "comparison=INVALID(gate_failed) baseline={s}({s}) candidate={s}({s})\n",
            .{
                base.name,
                if (base.passed()) "PASS" else "FAIL",
                cand.name,
                if (cand.passed()) "PASS" else "FAIL",
            },
        );
        return;
    }

    const delta_ms = cand.timing.median_ms - base.timing.median_ms;
    const delta_pct = if (base.timing.median_ms > 0.0) (delta_ms / base.timing.median_ms) * 100.0 else 0.0;
    const noise_floor = @max(base.timing.range_ms, cand.timing.range_ms);
    const above_noise = @abs(delta_ms) > noise_floor;
    try writer.print(
        "comparison: baseline={s} candidate={s} delta_ms={d:.4} delta_pct={d:.2}% noise_floor_ms={d:.4} above_noise={}\n",
        .{ base.name, cand.name, delta_ms, delta_pct, noise_floor, above_noise },
    );
}

fn runBenchCmd(
    gpa: std.mem.Allocator,
    io: Io,
    stdout: *Io.Writer,
    args: []const [:0]const u8,
) !u8 {
    var manifest_path: ?[]const u8 = null;
    var corpus_dir: ?[]const u8 = null;
    var oracle_path: ?[]const u8 = null;
    var runs: usize = DEFAULT_RUNS;
    var threads: u32 = DEFAULT_THREADS;
    var mem_budget: usize = DEFAULT_MEM_BUDGET;
    var engine_name: []const u8 = "skive";
    var baseline_name: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--manifest") and i + 1 < args.len) {
            i += 1;
            manifest_path = args[i];
        } else if (std.mem.eql(u8, arg, "--corpus-dir") and i + 1 < args.len) {
            i += 1;
            corpus_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--oracle") and i + 1 < args.len) {
            i += 1;
            oracle_path = args[i];
        } else if (std.mem.eql(u8, arg, "--runs") and i + 1 < args.len) {
            i += 1;
            runs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--threads") and i + 1 < args.len) {
            i += 1;
            threads = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--mem-budget") and i + 1 < args.len) {
            i += 1;
            mem_budget = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--engine") and i + 1 < args.len) {
            i += 1;
            engine_name = args[i];
        } else if (std.mem.eql(u8, arg, "--baseline") and i + 1 < args.len) {
            i += 1;
            baseline_name = args[i];
        }
    }

    const mpath = manifest_path orelse {
        try stdout.print("error: --manifest <path> is required\n", .{});
        return 2;
    };
    const cdir = corpus_dir orelse {
        try stdout.print("error: --corpus-dir <dir> is required\n", .{});
        return 2;
    };
    const opath = oracle_path orelse {
        try stdout.print("error: --oracle <jsonl> is required\n", .{});
        return 2;
    };
    if (runs < MIN_BENCH_RUNS) {
        try stdout.print("error: --runs must be >= {d} (got {d})\n", .{ MIN_BENCH_RUNS, runs });
        return 2;
    }

    const primary_engine = resolveEngine(engine_name) orelse {
        try stdout.print("error: unknown engine '{s}'\n", .{engine_name});
        return 2;
    };

    var engine_list: [2]*const abi.SkiveEngineVTable = undefined;
    var engine_count: usize = 0;
    if (baseline_name) |bname| {
        const base_engine = resolveEngine(bname) orelse {
            try stdout.print("error: unknown baseline engine '{s}'\n", .{bname});
            return 2;
        };
        engine_list[0] = base_engine;
        engine_list[1] = primary_engine;
        engine_count = 2;
    } else {
        engine_list[0] = primary_engine;
        engine_count = 1;
    }

    var doc_arena = std.heap.ArenaAllocator.init(gpa);
    defer doc_arena.deinit();
    const a_alloc = doc_arena.allocator();

    const cwd = Io.Dir.cwd();
    const manifest_bytes = try cwd.readFileAlloc(io, mpath, a_alloc, .limited(64 * 1024 * 1024));
    const entries = try parseManifest(a_alloc, manifest_bytes);

    var oracle_map = try loadOracleMap(gpa, io, opath, a_alloc);
    defer oracle_map.deinit(gpa);

    var docs = try a_alloc.alloc(LoadedDoc, entries.len);
    for (entries, 0..) |entry, idx| {
        const ora = oracle_map.get(entry.rel_path) orelse {
            try stdout.print("error: oracle '{s}' missing record for '{s}'\n", .{ opath, entry.rel_path });
            return 2;
        };
        const full_path = try std.fs.path.join(a_alloc, &.{ cdir, entry.rel_path });
        const pdf_bytes = try cwd.readFileAlloc(io, full_path, a_alloc, .limited(256 * 1024 * 1024));

        const expect_valid = computeExpectedValid(ora);
        const oracle_pages = if (expect_valid) ora.oracle_pages else 0;
        const oracle_non_ws = if (expect_valid) computeOracleNonWsChars(ora) else 0;
        const has_oracle_text = ora.pdftotext_ok and ora.mutool_ok;

        docs[idx] = .{
            .rel_path = entry.rel_path,
            .category = entry.category,
            .bytes = pdf_bytes,
            .expect_valid = expect_valid,
            .oracle_pages = oracle_pages,
            .oracle_non_ws_chars = oracle_non_ws,
            .pdftotext_text = ora.pdftotext_norm_text,
            .mutool_text = ora.mutool_norm_text,
            .has_oracle_text = has_oracle_text,
        };
    }

    const evals = try runAlternatingBench(gpa, io, engine_list[0..engine_count], docs, runs, threads, mem_budget);
    defer gpa.free(evals);

    for (evals) |ev| {
        try printEngineReport(stdout, ev);
    }

    if (evals.len == 2) {
        try writeComparison(stdout, evals[0], evals[1]);
    }

    const target_eval = evals[evals.len - 1];
    return if (target_eval.passed()) 0 else 1;
}

fn printUsage(stdout: *Io.Writer) !void {
    try stdout.print(
        \\skive-bench — frozen deterministic PDF benchmark & oracle harness
        \\
        \\Usage:
        \\  skive-bench self-check [--runs <N>]
        \\  skive-bench oracle-baseline --manifest <tsv> --corpus-dir <dir> [--out <jsonl>] [--timeout-ms <ms>] [--limit <N>]
        \\  skive-bench run --manifest <tsv> --corpus-dir <dir> --oracle <jsonl> [--runs <N>=5] [--threads <T>] [--mem-budget <bytes>] [--engine <name>] [--baseline <name>]
        \\
    , .{});
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        try printUsage(stdout);
        return 0;
    }

    const sub = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, sub, "self-check")) {
        var runs: usize = DEFAULT_RUNS;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--runs") and i + 1 < rest.len) {
                i += 1;
                runs = try std.fmt.parseInt(usize, rest[i], 10);
            }
        }
        const report = try runSelfCheckCore(gpa, io, runs, stdout);
        return if (report.all_ok) 0 else 1;
    } else if (std.mem.eql(u8, sub, "oracle-baseline")) {
        return try runOracleBaselineCmd(gpa, io, stdout, rest);
    } else if (std.mem.eql(u8, sub, "run")) {
        return try runBenchCmd(gpa, io, stdout, rest);
    } else {
        try stdout.print("error: unknown subcommand '{s}'\n", .{sub});
        try printUsage(stdout);
        return 2;
    }
}

// ------------------------- Unit Tests -------------------------

test "parseManifest parses TSV with header, comments, and dash pages" {
    const tsv =
        "# corpus manifest\n" ++
        "sha256\trel_path\tbytes\tsource\tcategory\tpages\n" ++
        "abc123\tfast/invoice.pdf\t10240\tpy-pdf\tinvoice\t3\n" ++
        "def456\tfuzz/broken.pdf\t512\tkillerpdf\tfuzz\t-\n";
    const entries = try parseManifest(std.testing.allocator, tsv);
    defer std.testing.allocator.free(entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("abc123", entries[0].sha256);
    try std.testing.expectEqualStrings("fast/invoice.pdf", entries[0].rel_path);
    try std.testing.expectEqual(@as(u64, 10240), entries[0].bytes);
    try std.testing.expectEqual(@as(i32, 3), entries[0].pages);
    try std.testing.expectEqual(@as(u32, 3), entries[0].knownPages());

    try std.testing.expectEqualStrings("fuzz", entries[1].category);
    try std.testing.expectEqual(@as(i32, -1), entries[1].pages);
    try std.testing.expectEqual(@as(u32, 0), entries[1].knownPages());
}

test "parsePdfInfoPages extracts page count from pdfinfo stdout" {
    const sample =
        \\Title:          White Paper
        \\Pages:          412
        \\Encrypted:      no
        \\
    ;
    try std.testing.expectEqual(@as(?u32, 412), parsePdfInfoPages(sample));
    try std.testing.expectEqual(@as(?u32, null), parsePdfInfoPages("No pages field here\n"));
}

test "computeTimingSummary computes median, min, max, range, MB/s, and pages/s" {
    const samples = [_]u64{ 30_000_000, 10_000_000, 20_000_000, 40_000_000, 25_000_000 };
    const summary = try computeTimingSummary(std.testing.allocator, &samples, 2 * 1024 * 1024, 100);
    try std.testing.expectEqual(@as(usize, 5), summary.runs);
    try std.testing.expectApproxEqAbs(@as(f64, 25.0), summary.median_ms, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0), summary.min_ms, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), summary.max_ms, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), summary.range_ms, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 80.0), summary.mb_per_s, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4000.0), summary.pages_per_s, 1e-9);
}

test "OracleRecord JSONL round-trips cleanly" {
    const gpa = std.testing.allocator;
    const orig = OracleRecord{
        .sha256 = "0123456789abcdef",
        .rel_path = "ja/whitepaper.pdf",
        .bytes = 41_100_000,
        .source = "soumu",
        .category = "japanese-cid",
        .pdfinfo_ok = true,
        .qpdf_ok = true,
        .oracle_pages = 310,
        .pdftotext_ok = true,
        .pdftotext_ms = 123.45,
        .pdftotext_non_ws_chars = 90000,
        .pdftotext_norm_sha256 = "aaaa",
        .mutool_ok = true,
        .mutool_ms = 89.12,
        .mutool_non_ws_chars = 90000,
        .mutool_norm_sha256 = "aaaa",
        .oracle_agreement_f1 = 0.998,
        .is_consensus = true,
        .pdftotext_norm_text = "情報通信白書",
        .mutool_norm_text = "情報通信白書",
    };

    const json = try std.json.Stringify.valueAlloc(gpa, orig, .{});
    defer gpa.free(json);

    const parsed = try std.json.parseFromSlice(OracleRecord, gpa, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqualStrings(orig.rel_path, parsed.value.rel_path);
    try std.testing.expectEqual(orig.oracle_pages, parsed.value.oracle_pages);
    try std.testing.expectEqual(orig.is_consensus, parsed.value.is_consensus);
    try std.testing.expectEqualStrings(orig.pdftotext_norm_text, parsed.value.pdftotext_norm_text);
}

test "self-check proves 1-char drop fails Gate 3 and skip dummy fails SkiveBenchStats" {
    const report = try runSelfCheckCore(std.testing.allocator, std.testing.io, 3, null);
    try std.testing.expect(report.good_passed);
    try std.testing.expect(report.drop1_rejected_by_gate3);
    try std.testing.expect(report.skip_rejected_by_stats);
    try std.testing.expect(report.all_ok);
}

test "writeComparison emits INVALID(gate_failed) when either engine fails gates" {
    const gpa = std.testing.allocator;
    const pass_eval = EngineEvalResult{
        .name = "base",
        .timing = .{
            .runs = 5,
            .median_ms = 10.0,
            .min_ms = 9.5,
            .max_ms = 10.5,
            .range_ms = 1.0,
            .mb_per_s = 100.0,
            .pages_per_s = 1000.0,
        },
        .error_count = 0,
        .total_stats = .{},
        .gate1 = .{ .passed = true },
        .gate2 = .{ .passed = true },
        .gate3 = .{ .passed = true },
        .gate3_evaluated = true,
    };
    const fail_eval = EngineEvalResult{
        .name = "cand",
        .timing = .{
            .runs = 5,
            .median_ms = 2.0,
            .min_ms = 2.0,
            .max_ms = 2.0,
            .range_ms = 0.0,
            .mb_per_s = 500.0,
            .pages_per_s = 5000.0,
        },
        .error_count = 1,
        .total_stats = .{},
        .gate1 = .{ .passed = false, .error_failures = 1 },
        .gate2 = .{ .passed = false },
        .gate3 = .{ .passed = false },
        .gate3_evaluated = true,
    };

    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try writeComparison(&out.writer, pass_eval, fail_eval);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "comparison=INVALID(gate_failed)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "above_noise") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "delta_pct") == null);

    out.clearRetainingCapacity();
    var pass_cand = pass_eval;
    pass_cand.name = "cand-ok";
    pass_cand.timing.median_ms = 5.0;
    try writeComparison(&out.writer, pass_eval, pass_cand);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "above_noise=true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "delta_pct=-50.00%") != null);
}

test "parseManifest accepts negative page counts as unknown" {
    const tsv =
        "sha256\trel_path\tbytes\tsource\tcategory\tpages\n" ++
        "abc123\tsources/killerpdf-fuzz/corrupt.pdf\t7062\tkillerpdf-fuzz\tmalformed_fuzz\t-1\n" ++
        "def456\tsources/paper.pdf\t10240\tpy-pdf\ttwo_column\t12\n";
    const entries = try parseManifest(std.testing.allocator, tsv);
    defer std.testing.allocator.free(entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(entries[0].pages < 0);
    try std.testing.expectEqual(@as(i32, 12), entries[1].pages);
}

test "EngineEvalResult fails when Gate 3 was not evaluated" {
    const res = EngineEvalResult{
        .name = "unverified",
        .timing = .{
            .runs = 5,
            .median_ms = 1.0,
            .min_ms = 0.9,
            .max_ms = 1.1,
            .range_ms = 0.2,
            .mb_per_s = 100.0,
            .pages_per_s = 1000.0,
        },
        .error_count = 0,
        .total_stats = .{},
        .gate1 = .{ .passed = true },
        .gate2 = .{ .passed = true },
        .gate3 = .{ .passed = true },
        .gate3_evaluated = false,
    };
    try std.testing.expect(!res.passed());
}

test "resolveEngine rejects synthetic dummies from CLI selection" {
    try std.testing.expect(resolveEngine("skive") != null);
    try std.testing.expect(resolveEngine("good-control") == null);
    try std.testing.expect(resolveEngine("drop-1-char-dummy") == null);
    try std.testing.expect(resolveEngine("skip-work-dummy") == null);
}

test "runBenchCmd requires --oracle and --runs >= 5" {
    const gpa = std.testing.allocator;
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();

    const rc_no_oracle = try runBenchCmd(gpa, std.testing.io, &out.writer, &.{
        "--manifest",   "bench/corpus/manifest-fast.tsv",
        "--corpus-dir", "bench/corpus",
    });
    try std.testing.expectEqual(@as(u8, 2), rc_no_oracle);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "--oracle") != null);

    out.clearRetainingCapacity();
    const rc_low_runs = try runBenchCmd(gpa, std.testing.io, &out.writer, &.{
        "--manifest",   "bench/corpus/manifest-fast.tsv",
        "--corpus-dir", "bench/corpus",
        "--oracle",     "nonexistent-oracle.jsonl",
        "--runs",       "4",
    });
    try std.testing.expectEqual(@as(u8, 2), rc_low_runs);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "--runs") != null);
}

test "printEngineReport includes split_drops in gate3 summary" {
    const gpa = std.testing.allocator;
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try printEngineReport(&out.writer, .{
        .name = "test-eng",
        .timing = .{ .runs = 5, .median_ms = 1.0, .min_ms = 1.0, .max_ms = 1.0, .range_ms = 0.0, .mb_per_s = 10.0, .pages_per_s = 100.0 },
        .error_count = 0,
        .total_stats = .{},
        .gate1 = .{ .passed = true },
        .gate2 = .{ .passed = true },
        .gate3 = .{ .passed = false, .split_char_drops = 2 },
        .gate3_evaluated = true,
    });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "split_drops=2") != null);
}

test "computeExpectedValid excludes malformed_fuzz and computeOracleNonWsChars uses min across clean oracles" {
    const fuzz_rec = OracleRecord{
        .sha256 = "00",
        .rel_path = "sources/killerpdf-fuzz/15390.fuzz",
        .bytes = 100,
        .source = "killerpdf-fuzz",
        .category = "malformed_fuzz",
        .pdfinfo_ok = true,
        .qpdf_ok = false,
        .oracle_pages = 30,
        .pdftotext_ok = true,
        .pdftotext_ms = 1.0,
        .pdftotext_non_ws_chars = 0,
        .pdftotext_norm_sha256 = "aa",
        .mutool_ok = true,
        .mutool_ms = 1.0,
        .mutool_non_ws_chars = 0,
        .mutool_norm_sha256 = "aa",
        .oracle_agreement_f1 = 1.0,
        .is_consensus = true,
    };
    try std.testing.expect(!computeExpectedValid(fuzz_rec));

    const inc3_rec = OracleRecord{
        .sha256 = "11",
        .rel_path = "sources/qpdf/qpdf/qtest/qpdf/incremental-3.pdf",
        .bytes = 500,
        .source = "qpdf",
        .category = "objstm_hybrid_xref",
        .pdfinfo_ok = true,
        .qpdf_ok = true,
        .oracle_pages = 1,
        .pdftotext_ok = true,
        .pdftotext_ms = 1.0,
        .pdftotext_non_ws_chars = 6,
        .pdftotext_norm_sha256 = "bb",
        .mutool_ok = true,
        .mutool_ms = 1.0,
        .mutool_non_ws_chars = 0,
        .mutool_norm_sha256 = "cc",
        .oracle_agreement_f1 = 0.0,
        .is_consensus = false,
    };
    try std.testing.expect(computeExpectedValid(inc3_rec));
    try std.testing.expectEqual(@as(usize, 0), computeOracleNonWsChars(inc3_rec));

    var one_failed = inc3_rec;
    one_failed.pdftotext_ok = false;
    one_failed.mutool_non_ws_chars = 42;
    try std.testing.expectEqual(@as(usize, 42), computeOracleNonWsChars(one_failed));
}
