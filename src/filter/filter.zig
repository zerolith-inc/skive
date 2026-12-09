const std = @import("std");

pub const flate_fast = @import("flate_fast.zig");
pub const predictor_simd = @import("predictor_simd.zig");
pub const ascii = @import("ascii.zig");
pub const rle = @import("rle.zig");
pub const lzw = @import("lzw.zig");

pub const Error = error{
    OutOfMemory,
    StreamTooLarge,
    CorruptStream,
    UnsupportedFilter,
    InvalidDecodeParms,
};

pub const FilterKind = enum {
    flate,
    ascii_hex,
    ascii85,
    run_length,
    lzw,
    passthrough,
    unsupported,
};

pub const DecodeParms = struct {
    predictor: u16 = 1,
    columns: u32 = 1,
    colors: u16 = 1,
    bits_per_component: u16 = 8,
    early_change: u8 = 1,
};

pub const FilterStep = struct {
    kind: FilterKind,
    parms: DecodeParms = .{},
};

pub const DecodeOptions = struct {
    max_output_bytes: usize = 64 * 1024 * 1024,
};

pub const FlateDecodeFn = *const fn (
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8;

pub fn decodePipeline(
    gpa: std.mem.Allocator,
    input: []const u8,
    steps: []const FilterStep,
    opts: DecodeOptions,
) Error![]u8 {
    return decodePipelineWithFlate(gpa, input, steps, opts, flate_fast.flateDecodeFast);
}

/// Decodes `steps` using `scratch_alloc` for all intermediate filter buffers and Flate
/// decompression state, returning only the exact final decoded bytes in `out_alloc`.
/// When `out_alloc` and `scratch_alloc` are the same allocator, zero extra copy occurs.
pub fn decodePipelineWithScratch(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    input: []const u8,
    steps: []const FilterStep,
    opts: DecodeOptions,
) Error![]u8 {
    return decodePipelineInternal(out_alloc, scratch_alloc, &.{}, input, steps, opts);
}

/// Decodes `steps` using `scratch_alloc` for transient buffers and reusing a caller-owned
/// `flate_slab` (e.g. 256 KiB `flate_fast.default_slab_len`) across calls with zero growth mallocs.
pub fn decodePipelineWithSlab(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    flate_slab: []u8,
    input: []const u8,
    steps: []const FilterStep,
    opts: DecodeOptions,
) Error![]u8 {
    return decodePipelineInternal(out_alloc, scratch_alloc, flate_slab, input, steps, opts);
}

fn decodePipelineInternal(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    flate_slab: []u8,
    input: []const u8,
    steps: []const FilterStep,
    opts: DecodeOptions,
) Error![]u8 {
    var current: []const u8 = input;
    var owned: ?[]u8 = null;
    errdefer if (owned) |buf| scratch_alloc.free(buf);

    for (steps) |step| {
        const next: []u8 = switch (step.kind) {
            .passthrough => {
                if (current.len > opts.max_output_bytes) return error.StreamTooLarge;
                continue;
            },
            .unsupported => return error.UnsupportedFilter,
            .ascii_hex => try ascii.decodeHex(scratch_alloc, current, opts.max_output_bytes),
            .ascii85 => try ascii.decode85(scratch_alloc, current, opts.max_output_bytes),
            .run_length => try rle.decode(scratch_alloc, current, opts.max_output_bytes),
            .flate => blk: {
                try predictor_simd.validateParms(step.parms);
                const decoded = if (flate_slab.len > 0)
                    try flate_fast.flateDecodeFastWithSlab(scratch_alloc, scratch_alloc, flate_slab, current, opts.max_output_bytes)
                else
                    try flate_fast.flateDecodeFastWithScratch(scratch_alloc, scratch_alloc, current, opts.max_output_bytes);
                if (step.parms.predictor == 1) break :blk decoded;
                defer scratch_alloc.free(decoded);
                break :blk try predictor_simd.apply(scratch_alloc, decoded, step.parms, opts.max_output_bytes);
            },
            .lzw => blk: {
                try predictor_simd.validateParms(step.parms);
                const decoded = try lzw.decode(scratch_alloc, current, step.parms.early_change, opts.max_output_bytes);
                if (step.parms.predictor == 1) break :blk decoded;
                defer scratch_alloc.free(decoded);
                break :blk try predictor_simd.apply(scratch_alloc, decoded, step.parms, opts.max_output_bytes);
            },
        };

        if (owned) |prev| scratch_alloc.free(prev);
        owned = next;
        current = next;
    }

    if (owned) |buf| {
        if (out_alloc.ptr == scratch_alloc.ptr and out_alloc.vtable == scratch_alloc.vtable) {
            return buf;
        }
        defer scratch_alloc.free(buf);
        return try out_alloc.dupe(u8, buf);
    }
    if (current.len > opts.max_output_bytes) return error.StreamTooLarge;
    return try out_alloc.dupe(u8, current);
}

pub fn decodePipelineWithFlate(
    gpa: std.mem.Allocator,
    input: []const u8,
    steps: []const FilterStep,
    opts: DecodeOptions,
    flate_fn: FlateDecodeFn,
) Error![]u8 {
    var current: []const u8 = input;
    var owned: ?[]u8 = null;
    errdefer if (owned) |buf| gpa.free(buf);

    for (steps) |step| {
        const next: []u8 = switch (step.kind) {
            .passthrough => {
                if (current.len > opts.max_output_bytes) return error.StreamTooLarge;
                continue;
            },
            .unsupported => return error.UnsupportedFilter,
            .ascii_hex => try ascii.decodeHex(gpa, current, opts.max_output_bytes),
            .ascii85 => try ascii.decode85(gpa, current, opts.max_output_bytes),
            .run_length => try rle.decode(gpa, current, opts.max_output_bytes),
            .flate => blk: {
                try predictor_simd.validateParms(step.parms);
                const decoded = try flate_fn(gpa, current, opts.max_output_bytes);
                if (step.parms.predictor == 1) break :blk decoded;
                defer gpa.free(decoded);
                break :blk try predictor_simd.apply(gpa, decoded, step.parms, opts.max_output_bytes);
            },
            .lzw => blk: {
                try predictor_simd.validateParms(step.parms);
                const decoded = try lzw.decode(gpa, current, step.parms.early_change, opts.max_output_bytes);
                if (step.parms.predictor == 1) break :blk decoded;
                defer gpa.free(decoded);
                break :blk try predictor_simd.apply(gpa, decoded, step.parms, opts.max_output_bytes);
            },
        };

        if (owned) |prev| gpa.free(prev);
        owned = next;
        current = next;
    }

    if (owned) |buf| return buf;
    if (current.len > opts.max_output_bytes) return error.StreamTooLarge;
    return try gpa.dupe(u8, current);
}

comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(flate_fast);
    std.testing.refAllDecls(predictor_simd);
    std.testing.refAllDecls(ascii);
    std.testing.refAllDecls(rle);
    std.testing.refAllDecls(lzw);
}

// ============================================================================
// Test helpers & comprehensive unit tests (TDD)
// ============================================================================

fn testCompressFlate(
    gpa: std.mem.Allocator,
    plain: []const u8,
    container: std.compress.flate.Container,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 1024);
    errdefer aw.deinit();
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const comp = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try std.compress.flate.Compress.init(&aw.writer, window, container, .default);
    try comp.writer.writeAll(plain);
    try comp.finish();
    var list = aw.toArrayList();
    return list.toOwnedSlice(gpa);
}

fn testEncodeAscii85(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const val = std.mem.readInt(u32, data[i..][0..4], .big);
        if (val == 0) {
            try out.append(gpa, 'z');
            continue;
        }
        var v = val;
        var digits: [5]u8 = undefined;
        var d: usize = 5;
        while (d > 0) {
            d -= 1;
            digits[d] = @intCast((v % 85) + '!');
            v /= 85;
        }
        try out.appendSlice(gpa, &digits);
    }
    const rem = data.len - i;
    if (rem > 0) {
        var padded = [_]u8{ 0, 0, 0, 0 };
        @memcpy(padded[0..rem], data[i..]);
        var v = std.mem.readInt(u32, &padded, .big);
        var digits: [5]u8 = undefined;
        var d: usize = 5;
        while (d > 0) {
            d -= 1;
            digits[d] = @intCast((v % 85) + '!');
            v /= 85;
        }
        try out.appendSlice(gpa, digits[0 .. rem + 1]);
    }
    try out.appendSlice(gpa, "~>");
    return out.toOwnedSlice(gpa);
}

const BitWriterMsb = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    acc: u32 = 0,
    bits: u5 = 0,

    fn write(self: *BitWriterMsb, code: u16, width: u4) !void {
        self.acc = (self.acc << width) | @as(u32, code);
        self.bits += width;
        while (self.bits >= 8) {
            self.bits -= 8;
            const byte: u8 = @intCast((self.acc >> self.bits) & 0xFF);
            try self.out.append(self.gpa, byte);
        }
    }

    fn finish(self: *BitWriterMsb) !void {
        if (self.bits > 0) {
            const byte: u8 = @intCast((self.acc << @intCast(8 - self.bits)) & 0xFF);
            try self.out.append(self.gpa, byte);
            self.bits = 0;
        }
    }
};

fn testEncodeLzw(gpa: std.mem.Allocator, input: []const u8, early_change: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var bw: BitWriterMsb = .{ .out = &out, .gpa = gpa };

    var table = std.StringHashMap(u16).init(gpa);
    defer {
        var it = table.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        table.deinit();
    }

    var code_bits: u4 = 9;
    var next_code: u16 = 258;
    try bw.write(256, code_bits); // Clear

    if (input.len > 0) {
        var cur: std.ArrayList(u8) = .empty;
        defer cur.deinit(gpa);
        try cur.append(gpa, input[0]);
        var cur_code: u16 = input[0];

        for (input[1..]) |b| {
            try cur.append(gpa, b);
            if (table.get(cur.items)) |existing| {
                cur_code = existing;
            } else {
                try bw.write(cur_code, code_bits);
                if (next_code < 4096) {
                    const key = try gpa.dupe(u8, cur.items);
                    try table.put(key, next_code);
                    next_code += 1;
                    if (code_bits < 12 and next_code == (@as(u16, 1) << code_bits) + @as(u16, 1 - early_change)) {
                        code_bits += 1;
                    }
                }
                if (next_code == 4095 and early_change == 1) {
                    try bw.write(256, code_bits);
                    var it = table.keyIterator();
                    while (it.next()) |k| gpa.free(k.*);
                    table.clearRetainingCapacity();
                    code_bits = 9;
                    next_code = 258;
                }
                cur.clearRetainingCapacity();
                try cur.append(gpa, b);
                cur_code = b;
            }
        }
        try bw.write(cur_code, code_bits);
    }

    try bw.write(257, code_bits); // EOD
    try bw.finish();
    return out.toOwnedSlice(gpa);
}

test "FlateDecode: valid zlib stream" {
    const gpa = std.testing.allocator;
    const plain = "Hello, skive PDF engine! Repeating text repeating text repeating text 1234567890.";
    const compressed = try testCompressFlate(gpa, plain, .zlib);
    defer gpa.free(compressed);

    const out = try decodePipeline(gpa, compressed, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "FlateDecode: zlib with corrupted Adler-32 checksum succeeds" {
    const gpa = std.testing.allocator;
    const plain = "Wild PDF stream with broken Adler-32 footer!";
    const compressed = try testCompressFlate(gpa, plain, .zlib);
    defer gpa.free(compressed);

    // Corrupt last 4 bytes (Adler-32 footer).
    compressed[compressed.len - 1] ^= 0xFF;
    compressed[compressed.len - 2] ^= 0x55;

    const out = try decodePipeline(gpa, compressed, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "FlateDecode: zlib with missing Adler-32 footer and trailing garbage succeeds" {
    const gpa = std.testing.allocator;
    const plain = "PDF stream missing Adler-32 or having trailing junk bytes.";
    const compressed = try testCompressFlate(gpa, plain, .zlib);
    defer gpa.free(compressed);

    // Case 1: missing 4-byte Adler-32 footer completely.
    const no_footer = compressed[0 .. compressed.len - 4];
    const out1 = try decodePipeline(gpa, no_footer, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out1);
    try std.testing.expectEqualStrings(plain, out1);

    // Case 2: trailing garbage after valid zlib stream.
    var with_garbage = try gpa.alloc(u8, compressed.len + 7);
    defer gpa.free(with_garbage);
    @memcpy(with_garbage[0..compressed.len], compressed);
    @memcpy(with_garbage[compressed.len..], "JUNK!\r\n");
    const out2 = try decodePipeline(gpa, with_garbage, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out2);
    try std.testing.expectEqualStrings(plain, out2);
}

test "FlateDecode: raw deflate fallback without zlib header" {
    const gpa = std.testing.allocator;
    const plain = "Raw deflate stream emitted by broken PDF producer without CMF/FLG.";
    const raw = try testCompressFlate(gpa, plain, .raw);
    defer gpa.free(raw);

    const out = try decodePipeline(gpa, raw, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "FlateDecode: zlib FDICT flag skips 4-byte DICTID" {
    const gpa = std.testing.allocator;
    const plain = "Stream after zlib header with FDICT bit set.";
    const raw = try testCompressFlate(gpa, plain, .raw);
    defer gpa.free(raw);

    // CMF=0x78 (cm=8, cinfo=7), FLG with FDICT=1 (bit 5 = 0x20):
    // 0x78 * 256 = 30720. Find flg with (flg & 0x20) != 0 and (30720 + flg) % 31 == 0.
    // 30720 % 31 = 30, so flg % 31 == 1 -> flg = 0x20 (32) has 32 % 31 == 1 -> wait: 30720 + 32 = 30752 = 992 * 31!
    // Wait: 0x78 = 120, 120 * 256 = 30720, 30720 / 31 = 990 rem 30. 30 + 32 = 62 = 2 * 31. So flg = 0x20 (FDICT=1)!
    var with_fdict = try gpa.alloc(u8, 6 + raw.len);
    defer gpa.free(with_fdict);
    with_fdict[0] = 0x78;
    with_fdict[1] = 0x20;
    @memcpy(with_fdict[2..6], &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF });
    @memcpy(with_fdict[6..], raw);

    const out = try decodePipeline(gpa, with_fdict, &.{.{ .kind = .flate }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "FlateDecode: decompression bomb hits max_output_bytes cleanly" {
    const gpa = std.testing.allocator;
    // Compress 256 KiB of zeros -> compresses to a few hundred bytes!
    const bomb_plain = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(bomb_plain);
    @memset(bomb_plain, 0);

    const compressed = try testCompressFlate(gpa, bomb_plain, .zlib);
    defer gpa.free(compressed);
    try std.testing.expect(compressed.len < 2048);

    try std.testing.expectError(
        error.StreamTooLarge,
        decodePipeline(gpa, compressed, &.{.{ .kind = .flate }}, .{ .max_output_bytes = 4096 }),
    );
}

test "FlateDecode: corrupt non-deflate garbage returns CorruptStream without panic" {
    const gpa = std.testing.allocator;
    const junk = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x06, 0x07 };
    try std.testing.expectError(
        error.CorruptStream,
        decodePipeline(gpa, &junk, &.{.{ .kind = .flate }}, .{}),
    );
}

test "Predictor 1 is no-op" {
    const gpa = std.testing.allocator;
    const raw = "unchanged bytes 0123456789";
    const compressed = try testCompressFlate(gpa, raw, .zlib);
    defer gpa.free(compressed);

    const out = try decodePipeline(gpa, compressed, &.{.{
        .kind = .flate,
        .parms = .{ .predictor = 1, .columns = 4 },
    }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings(raw, out);
}

test "TIFF Predictor 2: 8-bit multi-color, 16-bit, and sub-byte 1/2/4-bit" {
    const gpa = std.testing.allocator;

    // 8-bit, 3 colors (RGB), 3 columns, 2 rows.
    // Row 0 original: (10,20,30), (15,18,35), (25,18,40)
    // Row 0 diffs:    (10,20,30), (5,254,5),  (10,0,5)
    // Row 1 original: (100,200,50), (90,210,55), (90,205,60)
    // Row 1 diffs:    (100,200,50), (246,10,5),  (0,251,5)
    const tiff8_in = [_]u8{
        10,  20,  30, 5,   254, 5, 10, 0,   5,
        100, 200, 50, 246, 10,  5, 0,  251, 5,
    };
    const tiff8_expected = [_]u8{
        10,  20,  30, 15, 18,  35, 25, 18,  40,
        100, 200, 50, 90, 210, 55, 90, 205, 60,
    };
    const out8 = try predictor_simd.apply(gpa, &tiff8_in, .{
        .predictor = 2,
        .columns = 3,
        .colors = 3,
        .bits_per_component = 8,
    }, 1024);
    defer gpa.free(out8);
    try std.testing.expectEqualSlices(u8, &tiff8_expected, out8);

    // 16-bit, 1 color, 3 columns, 1 row (big-endian).
    // Original: 0x0100 (256), 0x0120 (288), 0x00FF (255)
    // Diffs:    0x0100,       0x0020,       0xFFDF (255 - 288 mod 65536 = 65503 = 0xFFDF)
    const tiff16_in = [_]u8{ 0x01, 0x00, 0x00, 0x20, 0xFF, 0xDF };
    const tiff16_expected = [_]u8{ 0x01, 0x00, 0x01, 0x20, 0x00, 0xFF };
    const out16 = try predictor_simd.apply(gpa, &tiff16_in, .{
        .predictor = 2,
        .columns = 3,
        .colors = 1,
        .bits_per_component = 16,
    }, 1024);
    defer gpa.free(out16);
    try std.testing.expectEqualSlices(u8, &tiff16_expected, out16);

    // 4-bit, 1 color, 4 columns: original [3, 5, 2, 15] -> diffs [3, 2, 13, 13] -> [0x32, 0xDD]
    const tiff4_in = [_]u8{ 0x32, 0xDD };
    const tiff4_expected = [_]u8{ 0x35, 0x2F };
    const out4 = try predictor_simd.apply(gpa, &tiff4_in, .{
        .predictor = 2,
        .columns = 4,
        .colors = 1,
        .bits_per_component = 4,
    }, 1024);
    defer gpa.free(out4);
    try std.testing.expectEqualSlices(u8, &tiff4_expected, out4);

    // 2-bit, 1 color, 4 columns: original [1, 3, 2, 0] -> diffs [1, 2, 3, 2] -> 0b01_10_11_10 = 0x6E
    const tiff2_in = [_]u8{0x6E};
    const tiff2_expected = [_]u8{0b01_11_10_00}; // 0x78
    const out2 = try predictor_simd.apply(gpa, &tiff2_in, .{
        .predictor = 2,
        .columns = 4,
        .colors = 1,
        .bits_per_component = 2,
    }, 1024);
    defer gpa.free(out2);
    try std.testing.expectEqualSlices(u8, &tiff2_expected, out2);

    // 1-bit, 1 color, 8 columns: original 0xB2 (10110010) -> diffs 0xEB (11101011)
    const tiff1_in = [_]u8{0xEB};
    const tiff1_expected = [_]u8{0xB2};
    const out1 = try predictor_simd.apply(gpa, &tiff1_in, .{
        .predictor = 2,
        .columns = 8,
        .colors = 1,
        .bits_per_component = 1,
    }, 1024);
    defer gpa.free(out1);
    try std.testing.expectEqualSlices(u8, &tiff1_expected, out1);
}

test "PNG Predictors 10-15: all 5 row filter types (None, Sub, Up, Average, Paeth) + trailing partial row" {
    const gpa = std.testing.allocator;
    // 4 columns, 1 color, 8 bpc -> bpp = 1, row_bytes = 4.
    // Row 0 (None = 0):    [10, 20, 30, 40] -> raw [10, 20, 30, 40]
    // Row 1 (Sub = 1):     orig [12, 22, 35, 50] -> raw [12, 10, 13, 15]
    // Row 2 (Up = 2):      orig [15, 30, 40, 60] -> raw [3, 8, 5, 10]
    // Row 3 (Average = 3): orig [20, 40, 50, 70]
    //   i=0: a=0,  b=15 -> avg=7  -> raw = 20 - 7 = 13
    //   i=1: a=20, b=30 -> avg=25 -> raw = 40 - 25 = 15
    //   i=2: a=40, b=40 -> avg=40 -> raw = 50 - 40 = 10
    //   i=3: a=50, b=60 -> avg=55 -> raw = 70 - 55 = 15
    // Row 4 (Paeth = 4):   orig [25, 45, 55, 80]
    //   i=0: a=0,  b=20, c=0  -> p=20, pa=20, pb=0,  pc=20 -> pr=20 -> raw = 5
    //   i=1: a=25, b=40, c=20 -> p=45, pa=20, pb=5,  pc=25 -> pr=40 -> raw = 5
    //   i=2: a=45, b=50, c=40 -> p=55, pa=10, pb=5,  pc=15 -> pr=50 -> raw = 5
    //   i=3: a=55, b=70, c=50 -> p=75, pa=20, pb=5,  pc=25 -> pr=70 -> raw = 10
    const encoded = [_]u8{
        0, 10, 20, 30, 40,
        1, 12, 10, 13, 15,
        2, 3,  8,  5,  10,
        3, 13, 15, 10, 15,
        4, 5,  5,  5,  10,
    };
    const expected = [_]u8{
        10, 20, 30, 40,
        12, 22, 35, 50,
        15, 30, 40, 60,
        20, 40, 50, 70,
        25, 45, 55, 80,
    };

    for ([_]u16{ 10, 11, 12, 13, 14, 15 }) |pred| {
        const out = try predictor_simd.apply(gpa, &encoded, .{
            .predictor = pred,
            .columns = 4,
            .colors = 1,
            .bits_per_component = 8,
        }, 1024);
        defer gpa.free(out);
        try std.testing.expectEqualSlices(u8, &expected, out);
    }

    // Trailing partial row (Up filter with 2 payload bytes instead of 4):
    const partial_in = encoded ++ [_]u8{ 2, 1, 2 };
    const partial_expected = expected ++ [_]u8{ 26, 47 };
    const out_partial = try predictor_simd.apply(gpa, &partial_in, .{
        .predictor = 12,
        .columns = 4,
        .colors = 1,
        .bits_per_component = 8,
    }, 1024);
    defer gpa.free(out_partial);
    try std.testing.expectEqualSlices(u8, &partial_expected, out_partial);
}

test "PNG Predictor with bpp > 1 (RGB 8-bit) and XRef Up rows" {
    const gpa = std.testing.allocator;
    // 2 columns, 3 colors, 8 bpc -> bpp = 3, row_bytes = 6.
    // Row 0 (Sub): orig [1,2,3, 11,22,33] -> raw [1,2,3, 10,20,30]
    const encoded = [_]u8{
        1, 1, 2, 3, 10, 20, 30,
    };
    const expected = [_]u8{ 1, 2, 3, 11, 22, 33 };
    const out = try predictor_simd.apply(gpa, &encoded, .{
        .predictor = 11,
        .columns = 2,
        .colors = 3,
        .bits_per_component = 8,
    }, 1024);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, &expected, out);
}

test "ASCIIHexDecode: whitespace, EOD marker, odd final nibble" {
    const gpa = std.testing.allocator;

    const out1 = try decodePipeline(gpa, "48 65\r\n6c\t6C 6f>ignored garbage", &.{.{ .kind = .ascii_hex }}, .{});
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("Hello", out1);

    // Odd final nibble padded with 0: 'A' -> 0xA0.
    const out2 = try decodePipeline(gpa, "41 42 A>", &.{.{ .kind = .ascii_hex }}, .{});
    defer gpa.free(out2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x41, 0x42, 0xA0 }, out2);

    // Invalid hex character fails cleanly.
    try std.testing.expectError(
        error.CorruptStream,
        decodePipeline(gpa, "48 6Z>", &.{.{ .kind = .ascii_hex }}, .{}),
    );
}

test "ASCII85Decode: standard groups, z shorthand, whitespace, partial 2/3/4 groups" {
    const gpa = std.testing.allocator;

    // Classic RFC/PostScript Leviathan quote vector + 'z' + whitespace.
    const encoded = "9jqo^BlbD-BleB1DJ+*+F(f,q/0JhKF<GL>Cj@.4Gp$d7F!,L7@<6@)/0JDEF<G%<+EV:2F!,O<DJ+*.@<*K0@<6L(Df-\\0Ec5e;DffZ(EZee.Bl.9pF\"AGXBPCsi+DGm>@3BB/F*&OCAfu2/AKYi(DIb:@FD,*)+C]U=@3BN#EcYf8ATD3s@q?d$AftVqCh[NqF<G:8+EV:.+Cf>-FD5W8ARlolDIal(DId<j@<?3r@:F%a+D58'ATD4$Bl@l3De:,-DJs`8ARoFb/0JMK@qB4^F!,R<AKZ&-DfTqBG%G>uD.RTpAKYo'+CT/5+Cei#DII?(E,9)oF*2M7/c~>";
    const expected = "Man is distinguished, not only by his reason, but by this singular passion from other animals, which is a lust of the mind, that by a perseverance of delight in the continued and indefatigable generation of knowledge, exceeds the short vehemence of any carnal pleasure.";
    const out1 = try decodePipeline(gpa, encoded, &.{.{ .kind = .ascii85 }}, .{});
    defer gpa.free(out1);
    try std.testing.expectEqualStrings(expected, out1);

    // 'z' shorthand + whitespace + partial 2, 3, 4 char groups.
    const samples = [_][]const u8{
        &[_]u8{ 0, 0, 0, 0, 'A' }, // z + 2-char partial
        &[_]u8{ 0, 0, 0, 0, 0xFF, 0x00 }, // z + 3-char partial
        &[_]u8{ 0xDE, 0xAD, 0xBE }, // 4-char partial
        &[_]u8{0xFF}, // 2-char partial max byte
        &[_]u8{0x00}, // 2-char partial zero byte
    };
    for (samples) |sample| {
        const enc = try testEncodeAscii85(gpa, sample);
        defer gpa.free(enc);
        const dec = try decodePipeline(gpa, enc, &.{.{ .kind = .ascii85 }}, .{});
        defer gpa.free(dec);
        try std.testing.expectEqualSlices(u8, sample, dec);
    }

    // 'z' inside partial group is corrupt.
    try std.testing.expectError(
        error.CorruptStream,
        decodePipeline(gpa, "9jz~>", &.{.{ .kind = .ascii85 }}, .{}),
    );
    // Overflow group "uuuuu" (> 0xFFFFFFFF) is corrupt.
    try std.testing.expectError(
        error.CorruptStream,
        decodePipeline(gpa, "uuuuu~>", &.{.{ .kind = .ascii85 }}, .{}),
    );
}

test "RunLengthDecode: literal, repeat, EOD, bomb cap" {
    const gpa = std.testing.allocator;
    // [2, 'a', 'b', 'c'] -> "abc"
    // [253, 'X'] -> 257 - 253 = 4 'X's ("XXXX")
    // [128] -> EOD, ignore trailing bytes
    const input = [_]u8{ 2, 'a', 'b', 'c', 253, 'X', 128, 0, 'Z' };
    const out = try decodePipeline(gpa, &input, &.{.{ .kind = .run_length }}, .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings("abcXXXX", out);

    // Bomb cap check (129 -> repeat 128 times).
    const bomb = [_]u8{ 129, 'A', 129, 'A', 128 };
    try std.testing.expectError(
        error.StreamTooLarge,
        decodePipeline(gpa, &bomb, &.{.{ .kind = .run_length }}, .{ .max_output_bytes = 200 }),
    );
}

test "LZWDecode: early_change=1 and early_change=0 across 9->10->11 bit transitions + Predictor" {
    const gpa = std.testing.allocator;
    // Generate enough diverse bytes (> 1500) to force 9->10 and 10->11 bit code width changes!
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    var seed: u32 = 0x12345678;
    for (0..3000) |i| {
        if (i % 7 < 3) {
            try payload.append(gpa, @intCast(i % 26 + 'A'));
        } else {
            seed = seed *% 1664525 +% 1013904223;
            try payload.append(gpa, @intCast((seed >> 16) & 0xFF));
        }
    }

    for ([_]u8{ 1, 0 }) |ec| {
        const encoded = try testEncodeLzw(gpa, payload.items, ec);
        defer gpa.free(encoded);
        const decoded = try decodePipeline(gpa, encoded, &.{.{
            .kind = .lzw,
            .parms = .{ .early_change = ec },
        }}, .{});
        defer gpa.free(decoded);
        try std.testing.expectEqualSlices(u8, payload.items, decoded);
    }

    // LZW + PNG Up Predictor combined.
    const png_rows = [_]u8{
        2, 10, 20, 30,
        2, 5,  5,  5,
        2, 1,  2,  3,
    };
    const expected_rows = [_]u8{
        10, 20, 30,
        15, 25, 35,
        16, 27, 38,
    };
    const lzw_pred = try testEncodeLzw(gpa, &png_rows, 1);
    defer gpa.free(lzw_pred);
    const decoded_pred = try decodePipeline(gpa, lzw_pred, &.{.{
        .kind = .lzw,
        .parms = .{ .predictor = 12, .columns = 3, .colors = 1, .bits_per_component = 8, .early_change = 1 },
    }}, .{});
    defer gpa.free(decoded_pred);
    try std.testing.expectEqualSlices(u8, &expected_rows, decoded_pred);
}

test "Multi-filter pipeline: ASCII85 -> Flate + PNG Up Predictor" {
    const gpa = std.testing.allocator;
    // Simulate a /Type /XRef stream: columns=5 (e.g. W [1 3 1]), predictor=12 (PNG Up).
    const xref_raw_rows = [_]u8{
        2, 0x01, 0x00, 0x00, 0x10, 0x00, // row 0: [1, 0, 0, 16, 0]
        2, 0x00, 0x00, 0x00, 0x20, 0x00, // row 1: [1, 0, 0, 48, 0]
        2, 0x01, 0x00, 0x00, 0x05, 0x01, // row 2: [2, 0, 0, 53, 1]
    };
    const expected = [_]u8{
        0x01, 0x00, 0x00, 0x10, 0x00,
        0x01, 0x00, 0x00, 0x30, 0x00,
        0x02, 0x00, 0x00, 0x35, 0x01,
    };

    const flated = try testCompressFlate(gpa, &xref_raw_rows, .zlib);
    defer gpa.free(flated);
    const a85 = try testEncodeAscii85(gpa, flated);
    defer gpa.free(a85);

    const out = try decodePipeline(gpa, a85, &.{
        .{ .kind = .ascii85 },
        .{
            .kind = .flate,
            .parms = .{
                .predictor = 12,
                .columns = 5,
                .colors = 1,
                .bits_per_component = 8,
            },
        },
    }, .{});
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, &expected, out);
}

test "Pipeline: passthrough, empty steps, unsupported filter" {
    const gpa = std.testing.allocator;
    const data = "plain pdf stream";

    const out0 = try decodePipeline(gpa, data, &.{}, .{});
    defer gpa.free(out0);
    try std.testing.expectEqualStrings(data, out0);

    const out1 = try decodePipeline(gpa, data, &.{.{ .kind = .passthrough }}, .{});
    defer gpa.free(out1);
    try std.testing.expectEqualStrings(data, out1);

    try std.testing.expectError(
        error.UnsupportedFilter,
        decodePipeline(gpa, data, &.{.{ .kind = .unsupported }}, .{}),
    );
}

test "FlateDecode: truncated streams at every byte offset never panic and return exact prefix or CorruptStream" {
    const gpa = std.testing.allocator;

    // 1. Dynamic Huffman compressed stream (large enough to trigger dynamic blocks & LZ77 matches).
    var dynamic_plain: std.ArrayList(u8) = .empty;
    defer dynamic_plain.deinit(gpa);
    for (0..64) |i| {
        try dynamic_plain.appendSlice(gpa, "The quick brown fox jumps over the lazy dog! ");
        try dynamic_plain.append(gpa, @intCast('0' + (i % 10)));
        try dynamic_plain.append(gpa, '\n');
    }

    const zlib_dyn = try testCompressFlate(gpa, dynamic_plain.items, .zlib);
    defer gpa.free(zlib_dyn);

    // Every truncation prefix must either cleanly return an exact prefix of dynamic_plain or CorruptStream.
    var recovered_partial = false;
    for (1..zlib_dyn.len) |cut| {
        const res = decodePipeline(gpa, zlib_dyn[0..cut], &.{.{ .kind = .flate }}, .{});
        if (res) |out| {
            defer gpa.free(out);
            try std.testing.expect(out.len <= dynamic_plain.items.len);
            try std.testing.expectEqualSlices(u8, dynamic_plain.items[0..out.len], out);
            if (out.len > 0 and out.len < dynamic_plain.items.len) {
                recovered_partial = true;
            }
        } else |err| {
            try std.testing.expectEqual(error.CorruptStream, err);
        }
    }
    try std.testing.expect(recovered_partial);

    // 2. Stored (uncompressed) deflate block truncated at every byte offset.
    const stored_payload = "Stored block payload 0123456789abcdef!";
    var stored_stream = [_]u8{
        0x01, // final=1, type=0 (stored)
        @intCast(stored_payload.len),
        0x00,
        @intCast(~@as(u8, @intCast(stored_payload.len))),
        0xFF,
    } ++ stored_payload.*;
    for (1..stored_stream.len) |cut| {
        const res = decodePipeline(gpa, stored_stream[0..cut], &.{.{ .kind = .flate }}, .{});
        if (res) |out| {
            defer gpa.free(out);
            try std.testing.expect(out.len <= stored_payload.len);
            try std.testing.expectEqualSlices(u8, stored_payload[0..out.len], out);
        } else |err| {
            try std.testing.expectEqual(error.CorruptStream, err);
        }
    }
}

test "Bomb caps and invalid parameters across all filters" {
    const gpa = std.testing.allocator;

    // ASCII85 'z' bomb cap.
    try std.testing.expectError(
        error.StreamTooLarge,
        decodePipeline(gpa, "zzzz~>", &.{.{ .kind = .ascii85 }}, .{ .max_output_bytes = 12 }),
    );

    // LZW bomb cap (highly repetitive input).
    const rep = try gpa.alloc(u8, 4096);
    defer gpa.free(rep);
    @memset(rep, 'A');
    const lzw_bomb = try testEncodeLzw(gpa, rep, 1);
    defer gpa.free(lzw_bomb);
    try std.testing.expectError(
        error.StreamTooLarge,
        decodePipeline(gpa, lzw_bomb, &.{.{ .kind = .lzw }}, .{ .max_output_bytes = 512 }),
    );

    // Invalid predictor and decode parms.
    try std.testing.expectError(
        error.InvalidDecodeParms,
        predictor_simd.apply(gpa, "abcd", .{ .predictor = 7, .columns = 4 }, 1024),
    );
    try std.testing.expectError(
        error.InvalidDecodeParms,
        predictor_simd.apply(gpa, "abcd", .{ .predictor = 12, .columns = 0 }, 1024),
    );
    try std.testing.expectError(
        error.InvalidDecodeParms,
        predictor_simd.apply(gpa, "abcd", .{ .predictor = 2, .columns = 4, .bits_per_component = 3 }, 1024),
    );
    try std.testing.expectError(
        error.InvalidDecodeParms,
        decodePipeline(gpa, lzw_bomb, &.{.{ .kind = .lzw, .parms = .{ .early_change = 2 } }}, .{}),
    );

    // Unknown PNG filter tag (>= 5).
    try std.testing.expectError(
        error.CorruptStream,
        predictor_simd.apply(gpa, &[_]u8{ 5, 1, 2, 3 }, .{ .predictor = 12, .columns = 3 }, 1024),
    );

    // Empty inputs across all filters return empty slice with zero leaks.
    for ([_]FilterKind{ .flate, .ascii_hex, .ascii85, .run_length, .lzw, .passthrough }) |kind| {
        const out = try decodePipeline(gpa, "", &.{.{ .kind = kind }}, .{});
        defer gpa.free(out);
        try std.testing.expectEqual(@as(usize, 0), out.len);
    }
}

test "Pluggable FlateDecodeFn interface for Arena Fork 1" {
    const gpa = std.testing.allocator;
    const CustomFlate = struct {
        fn decode(alloc: std.mem.Allocator, in: []const u8, max_out: usize) Error![]u8 {
            _ = max_out;
            return try alloc.dupe(u8, in);
        }
    };
    const out = try decodePipelineWithFlate(
        gpa,
        "custom-flate-passthrough",
        &.{.{ .kind = .flate }},
        .{},
        CustomFlate.decode,
    );
    defer gpa.free(out);
    try std.testing.expectEqualStrings("custom-flate-passthrough", out);
}

test "FlateDecode: repeated calls with ArenaAllocator do not leak 64 KiB window per call" {
    const gpa = std.testing.allocator;
    const plain = "BT /F1 12 Tf (Hello Form XObject) Tj ET";
    const compressed = try testCompressFlate(gpa, plain, .zlib);
    defer gpa.free(compressed);

    // Track total bytes ever allocated by the Arena from its backing allocator.
    const CountingAlloc = struct {
        backing: std.mem.Allocator,
        total_requested: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            } };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.total_requested += len;
            return ptr;
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var counter = CountingAlloc{ .backing = gpa };
    var arena = std.heap.ArenaAllocator.init(counter.allocator());
    defer arena.deinit();

    // 100 calls on a 39-byte output: if a 64 KiB window leaks per call, this allocates > 6.4 MiB!
    for (0..100) |_| {
        const out = try flate_fast.flateDecodeFast(arena.allocator(), compressed, 64 * 1024);
        try std.testing.expectEqualStrings(plain, out);
    }

    try std.testing.expect(counter.total_requested < 256 * 1024);

    // Also verify flateDecodeFastWithScratch, flateDecodeFastWithSlab, and decodePipelineWithScratch/Slab.
    var arena2 = std.heap.ArenaAllocator.init(gpa);
    defer arena2.deinit();
    const out_scratch = try flate_fast.flateDecodeFastWithScratch(arena2.allocator(), gpa, compressed, 64 * 1024);
    try std.testing.expectEqualStrings(plain, out_scratch);

    const reusable_slab = try gpa.alloc(u8, flate_fast.default_slab_len);
    defer gpa.free(reusable_slab);
    const out_slab = try flate_fast.flateDecodeFastWithSlab(arena2.allocator(), gpa, reusable_slab, compressed, 64 * 1024);
    try std.testing.expectEqualStrings(plain, out_slab);

    const out_pipe_s = try decodePipelineWithScratch(arena2.allocator(), gpa, compressed, &.{.{ .kind = .flate }}, .{});
    try std.testing.expectEqualStrings(plain, out_pipe_s);

    const out_pipe_slab = try decodePipelineWithSlab(arena2.allocator(), gpa, reusable_slab, compressed, &.{.{ .kind = .flate }}, .{});
    try std.testing.expectEqualStrings(plain, out_pipe_slab);
}
