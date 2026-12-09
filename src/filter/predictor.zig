const std = @import("std");
const filter = @import("filter.zig");

pub const Error = filter.Error;
pub const DecodeParms = filter.DecodeParms;

pub fn validateParms(parms: DecodeParms) Error!void {
    if (parms.predictor == 1) return;
    if (parms.predictor != 2 and (parms.predictor < 10 or parms.predictor > 15)) {
        return error.InvalidDecodeParms;
    }
    if (parms.columns == 0 or parms.colors == 0) {
        return error.InvalidDecodeParms;
    }
    switch (parms.bits_per_component) {
        1, 2, 4, 8, 16 => {},
        else => return error.InvalidDecodeParms,
    }
}

pub fn apply(
    gpa: std.mem.Allocator,
    input: []const u8,
    parms: DecodeParms,
    max_output_bytes: usize,
) Error![]u8 {
    try validateParms(parms);

    if (parms.predictor == 1) {
        if (input.len > max_output_bytes) return error.StreamTooLarge;
        return try gpa.dupe(u8, input);
    }

    if (input.len == 0) {
        return try gpa.alloc(u8, 0);
    }

    const bits_per_pixel: u64 = @as(u64, parms.colors) * @as(u64, parms.bits_per_component);
    const row_bits: u64 = @as(u64, parms.columns) * bits_per_pixel;
    const row_bytes_u64: u64 = (row_bits + 7) / 8;
    if (row_bytes_u64 == 0 or row_bytes_u64 > std.math.maxInt(usize)) {
        return error.InvalidDecodeParms;
    }
    const row_bytes: usize = @intCast(row_bytes_u64);

    if (parms.predictor == 2) {
        return applyTiff2(gpa, input, parms, row_bytes, max_output_bytes);
    }

    // PNG predictors 10..15 share identical per-row decoding driven by each row's filter byte.
    const bpp_u64: u64 = (bits_per_pixel + 7) / 8;
    const bpp: usize = @intCast(@max(bpp_u64, 1));
    return applyPng(gpa, input, row_bytes, bpp, max_output_bytes);
}

fn applyTiff2(
    gpa: std.mem.Allocator,
    input: []const u8,
    parms: DecodeParms,
    row_bytes: usize,
    max_output_bytes: usize,
) Error![]u8 {
    if (input.len > max_output_bytes) return error.StreamTooLarge;
    const out = try gpa.dupe(u8, input);
    errdefer gpa.free(out);

    const colors: usize = parms.colors;
    const bpc: u16 = parms.bits_per_component;
    const total_components_per_row: u64 = @as(u64, parms.columns) * @as(u64, colors);

    var offset: usize = 0;
    while (offset < out.len) {
        const len = @min(row_bytes, out.len - offset);
        const row = out[offset .. offset + len];
        offset += len;

        switch (bpc) {
            8 => {
                if (colors < row.len) {
                    for (colors..row.len) |i| {
                        row[i] +%= row[i - colors];
                    }
                }
            },
            16 => {
                const stride = colors * 2;
                var i: usize = stride;
                while (i + 1 < row.len) : (i += 2) {
                    const prev = std.mem.readInt(u16, row[i - stride ..][0..2], .big);
                    const cur = std.mem.readInt(u16, row[i..][0..2], .big);
                    std.mem.writeInt(u16, row[i..][0..2], prev +% cur, .big);
                }
            },
            1, 2, 4 => {
                const bpc_u4: u4 = @intCast(bpc);
                const mask: u8 = @intCast((@as(u16, 1) << bpc_u4) - 1);
                const max_avail: u64 = (@as(u64, row.len) * 8) / bpc;
                const avail: usize = @intCast(@min(total_components_per_row, max_avail));
                if (colors < avail) {
                    for (colors..avail) |idx| {
                        const prev_val = readSubByteSample(row, idx - colors, bpc_u4, mask);
                        const cur_val = readSubByteSample(row, idx, bpc_u4, mask);
                        writeSubByteSample(row, idx, bpc_u4, mask, (prev_val +% cur_val) & mask);
                    }
                }
            },
            else => return error.InvalidDecodeParms,
        }
    }

    return out;
}

inline fn readSubByteSample(row: []const u8, sample_idx: usize, bpc: u4, mask: u8) u8 {
    const bit_pos = sample_idx * @as(usize, bpc);
    const byte_idx = bit_pos >> 3;
    const shift: u3 = @intCast(8 - @as(usize, bpc) - (bit_pos & 7));
    return (row[byte_idx] >> shift) & mask;
}

inline fn writeSubByteSample(row: []u8, sample_idx: usize, bpc: u4, mask: u8, value: u8) void {
    const bit_pos = sample_idx * @as(usize, bpc);
    const byte_idx = bit_pos >> 3;
    const shift: u3 = @intCast(8 - @as(usize, bpc) - (bit_pos & 7));
    const cleared = row[byte_idx] & ~(@as(u8, mask) << shift);
    row[byte_idx] = cleared | ((value & mask) << shift);
}

fn applyPng(
    gpa: std.mem.Allocator,
    input: []const u8,
    row_bytes: usize,
    bpp: usize,
    max_output_bytes: usize,
) Error![]u8 {
    const encoded_row_bytes = std.math.add(usize, row_bytes, 1) catch return error.InvalidDecodeParms;
    const full_rows = input.len / encoded_row_bytes;
    const rem = input.len % encoded_row_bytes;
    const partial_payload: usize = if (rem > 1) rem - 1 else 0;
    const out_len = std.math.add(usize, full_rows * row_bytes, partial_payload) catch return error.StreamTooLarge;
    if (out_len > max_output_bytes) return error.StreamTooLarge;

    const out = try gpa.alloc(u8, out_len);
    errdefer gpa.free(out);

    var in_pos: usize = 0;
    var out_pos: usize = 0;
    var prev_row: ?[]const u8 = null;

    while (in_pos < input.len) {
        const remaining = input.len - in_pos;
        if (remaining <= 1) break; // Stray filter byte with no payload; tolerate safely.

        const filter_type = input[in_pos];
        const row_len = @min(row_bytes, remaining - 1);
        const raw = input[in_pos + 1 ..][0..row_len];
        const cur = out[out_pos..][0..row_len];

        switch (filter_type) {
            0 => @memcpy(cur, raw), // None
            1 => { // Sub
                const first = @min(bpp, row_len);
                @memcpy(cur[0..first], raw[0..first]);
                for (first..row_len) |i| {
                    cur[i] = raw[i] +% cur[i - bpp];
                }
            },
            2 => { // Up
                if (prev_row) |prev| {
                    for (0..row_len) |i| {
                        cur[i] = raw[i] +% prev[i];
                    }
                } else {
                    @memcpy(cur, raw);
                }
            },
            3 => { // Average
                if (prev_row) |prev| {
                    const first = @min(bpp, row_len);
                    for (0..first) |i| {
                        cur[i] = raw[i] +% (prev[i] >> 1);
                    }
                    for (first..row_len) |i| {
                        const avg: u8 = @intCast((@as(u16, cur[i - bpp]) + @as(u16, prev[i])) >> 1);
                        cur[i] = raw[i] +% avg;
                    }
                } else {
                    const first = @min(bpp, row_len);
                    @memcpy(cur[0..first], raw[0..first]);
                    for (first..row_len) |i| {
                        cur[i] = raw[i] +% (cur[i - bpp] >> 1);
                    }
                }
            },
            4 => { // Paeth
                if (prev_row) |prev| {
                    const first = @min(bpp, row_len);
                    for (0..first) |i| {
                        cur[i] = raw[i] +% paethPredictor(0, prev[i], 0);
                    }
                    for (first..row_len) |i| {
                        cur[i] = raw[i] +% paethPredictor(cur[i - bpp], prev[i], prev[i - bpp]);
                    }
                } else {
                    const first = @min(bpp, row_len);
                    @memcpy(cur[0..first], raw[0..first]);
                    for (first..row_len) |i| {
                        cur[i] = raw[i] +% paethPredictor(cur[i - bpp], 0, 0);
                    }
                }
            },
            else => return error.CorruptStream,
        }

        prev_row = cur;
        in_pos += 1 + row_len;
        out_pos += row_len;
    }

    return out;
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}
