const std = @import("std");
const filter = @import("filter.zig");

pub const Error = filter.Error;
pub const DecodeParms = filter.DecodeParms;

const Vec16 = @Vector(16, u8);
const Vec8 = @Vector(8, u8);
const Vec4 = @Vector(4, u8);

fn makeRightShiftMask(comptime shift: usize) [16]i32 {
    var mask: [16]i32 = undefined;
    for (0..16) |i| {
        mask[i] = if (i < shift) -1 else @intCast(i - shift);
    }
    return mask;
}

const shift_mask_1 = makeRightShiftMask(1);
const shift_mask_2 = makeRightShiftMask(2);
const shift_mask_3 = makeRightShiftMask(3);
const shift_mask_4 = makeRightShiftMask(4);
const shift_mask_6 = makeRightShiftMask(6);
const shift_mask_8 = makeRightShiftMask(8);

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

/// `@Vector(16, u8)` SIMD PNG and TIFF Predictor unfiltering matching `predictor.apply`
/// byte-for-byte. Pure Zig, zero C dependencies, `wasm32-freestanding` safe.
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
    const out = try gpa.alloc(u8, input.len);
    errdefer gpa.free(out);

    const colors: usize = parms.colors;
    const bpc: u16 = parms.bits_per_component;
    const total_components_per_row: u64 = @as(u64, parms.columns) * @as(u64, colors);

    var offset: usize = 0;
    while (offset < input.len) {
        const len = @min(row_bytes, input.len - offset);
        const raw = input[offset..][0..len];
        const row = out[offset..][0..len];
        offset += len;

        switch (bpc) {
            8 => unfilterSub(row, raw, colors),
            16 => {
                @memcpy(row, raw);
                const stride = colors * 2;
                var i: usize = stride;
                while (i + 1 < row.len) : (i += 2) {
                    const prev = std.mem.readInt(u16, row[i - stride ..][0..2], .big);
                    const cur = std.mem.readInt(u16, row[i..][0..2], .big);
                    std.mem.writeInt(u16, row[i..][0..2], prev +% cur, .big);
                }
            },
            1, 2, 4 => {
                @memcpy(row, raw);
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
        if (remaining <= 1) break;

        const filter_type = input[in_pos];
        const row_len = @min(row_bytes, remaining - 1);
        const raw = input[in_pos + 1 ..][0..row_len];
        const cur = out[out_pos..][0..row_len];

        switch (filter_type) {
            0 => @memcpy(cur, raw),
            1 => unfilterSub(cur, raw, bpp),
            2 => {
                if (prev_row) |prev| {
                    unfilterUp(cur, raw, prev);
                } else {
                    @memcpy(cur, raw);
                }
            },
            3 => unfilterAverage(cur, raw, prev_row, bpp),
            4 => unfilterPaeth(cur, raw, prev_row, bpp),
            else => return error.CorruptStream,
        }

        prev_row = cur;
        in_pos += 1 + row_len;
        out_pos += row_len;
    }

    return out;
}

/// Filter 2 (Up): `cur[i] = raw[i] +% prev[i]`.
/// Dominant PDF predictor (`/Type /XRef`, `/ObjStm`, tabular streams).
pub inline fn unfilterUp(cur: []u8, raw: []const u8, prev: []const u8) void {
    const row_len = cur.len;
    var i: usize = 0;
    while (i + 32 <= row_len) : (i += 32) {
        const r0: Vec16 = raw[i..][0..16].*;
        const p0: Vec16 = prev[i..][0..16].*;
        const r1: Vec16 = raw[i + 16 ..][0..16].*;
        const p1: Vec16 = prev[i + 16 ..][0..16].*;
        cur[i..][0..16].* = r0 +% p0;
        cur[i + 16 ..][0..16].* = r1 +% p1;
    }
    if (i + 16 <= row_len) {
        const r: Vec16 = raw[i..][0..16].*;
        const p: Vec16 = prev[i..][0..16].*;
        cur[i..][0..16].* = r +% p;
        i += 16;
    }
    if (i + 8 <= row_len) {
        const r: Vec8 = raw[i..][0..8].*;
        const p: Vec8 = prev[i..][0..8].*;
        cur[i..][0..8].* = r +% p;
        i += 8;
    }
    if (i + 4 <= row_len) {
        const r: Vec4 = raw[i..][0..4].*;
        const p: Vec4 = prev[i..][0..4].*;
        cur[i..][0..4].* = r +% p;
        i += 4;
    }
    while (i < row_len) : (i += 1) {
        cur[i] = raw[i] +% prev[i];
    }
}

/// Filter 1 (Sub): `cur[i] = raw[i] +% cur[i - bpp]`.
/// Uses Hillis-Steele `@Vector(16, u8)` SIMD prefix-sums for `bpp = 1, 2, 3, 4`
/// and direct 16-byte SIMD vector adds for `bpp >= 16`.
pub fn unfilterSub(cur: []u8, raw: []const u8, bpp: usize) void {
    const row_len = cur.len;
    const zero: Vec16 = @splat(0);

    switch (bpp) {
        1 => {
            var carry: u8 = 0;
            var i: usize = 0;
            while (i + 16 <= row_len) : (i += 16) {
                var x: Vec16 = raw[i..][0..16].*;
                x[0] +%= carry;
                x +%= @shuffle(u8, x, zero, shift_mask_1);
                x +%= @shuffle(u8, x, zero, shift_mask_2);
                x +%= @shuffle(u8, x, zero, shift_mask_4);
                x +%= @shuffle(u8, x, zero, shift_mask_8);
                cur[i..][0..16].* = x;
                carry = x[15];
            }
            while (i < row_len) : (i += 1) {
                carry +%= raw[i];
                cur[i] = carry;
            }
        },
        2 => {
            var c0: u8 = 0;
            var c1: u8 = 0;
            var i: usize = 0;
            while (i + 16 <= row_len) : (i += 16) {
                var x: Vec16 = raw[i..][0..16].*;
                x[0] +%= c0;
                x[1] +%= c1;
                x +%= @shuffle(u8, x, zero, shift_mask_2);
                x +%= @shuffle(u8, x, zero, shift_mask_4);
                x +%= @shuffle(u8, x, zero, shift_mask_8);
                cur[i..][0..16].* = x;
                c0 = x[14];
                c1 = x[15];
            }
            if (i == 0) {
                const first = @min(@as(usize, 2), row_len);
                @memcpy(cur[0..first], raw[0..first]);
                i = first;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% cur[i - 2];
            }
        },
        3 => {
            var c0: u8 = 0;
            var c1: u8 = 0;
            var c2: u8 = 0;
            var i: usize = 0;
            while (i + 16 <= row_len) : (i += 12) {
                var x: Vec16 = raw[i..][0..16].*;
                x[0] +%= c0;
                x[1] +%= c1;
                x[2] +%= c2;
                x +%= @shuffle(u8, x, zero, shift_mask_3);
                x +%= @shuffle(u8, x, zero, shift_mask_6);
                const arr: [16]u8 = x;
                @memcpy(cur[i..][0..12], arr[0..12]);
                c0 = arr[9];
                c1 = arr[10];
                c2 = arr[11];
            }
            if (i == 0) {
                const first = @min(@as(usize, 3), row_len);
                @memcpy(cur[0..first], raw[0..first]);
                i = first;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% cur[i - 3];
            }
        },
        4 => {
            var carry: Vec4 = @splat(0);
            var i: usize = 0;
            while (i + 16 <= row_len) : (i += 16) {
                var x: Vec16 = raw[i..][0..16].*;
                x[0] +%= carry[0];
                x[1] +%= carry[1];
                x[2] +%= carry[2];
                x[3] +%= carry[3];
                x +%= @shuffle(u8, x, zero, shift_mask_4);
                x +%= @shuffle(u8, x, zero, shift_mask_8);
                cur[i..][0..16].* = x;
                carry = cur[i + 12 ..][0..4].*;
            }
            if (i == 0) {
                const first = @min(@as(usize, 4), row_len);
                @memcpy(cur[0..first], raw[0..first]);
                i = first;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% cur[i - 4];
            }
        },
        else => {
            const first = @min(bpp, row_len);
            @memcpy(cur[0..first], raw[0..first]);
            if (bpp >= 16) {
                var i: usize = first;
                while (i + 16 <= row_len) : (i += 16) {
                    const r: Vec16 = raw[i..][0..16].*;
                    const p: Vec16 = cur[i - bpp ..][0..16].*;
                    cur[i..][0..16].* = r +% p;
                }
                while (i < row_len) : (i += 1) {
                    cur[i] = raw[i] +% cur[i - bpp];
                }
            } else {
                for (first..row_len) |i| {
                    cur[i] = raw[i] +% cur[i - bpp];
                }
            }
        },
    }
}

/// Exact floor-average `(a + b) >> 1` without overflow using pure byte SIMD:
/// `floor((a + b) / 2) = (a & b) + ((a ^ b) >> 1)`.
inline fn vecFloorAvg(comptime N: comptime_int, a: @Vector(N, u8), b: @Vector(N, u8)) @Vector(N, u8) {
    const ones: @Vector(N, u3) = @splat(1);
    return (a & b) +% ((a ^ b) >> ones);
}

/// Filter 3 (Average): `cur[i] = raw[i] +% ((cur[i - bpp] + prev[i]) >> 1)`.
pub fn unfilterAverage(cur: []u8, raw: []const u8, prev_row: ?[]const u8, bpp: usize) void {
    const row_len = cur.len;
    const first = @min(bpp, row_len);

    if (prev_row) |prev| {
        // First `bpp` bytes: a = 0 -> avg = prev[i] >> 1.
        var k: usize = 0;
        while (k + 16 <= first) : (k += 16) {
            const r: Vec16 = raw[k..][0..16].*;
            const p: Vec16 = prev[k..][0..16].*;
            cur[k..][0..16].* = r +% (p >> @as(@Vector(16, u3), @splat(1)));
        }
        while (k < first) : (k += 1) {
            cur[k] = raw[k] +% (prev[k] >> 1);
        }
        if (first >= row_len) return;

        if (bpp >= 16) {
            var i: usize = first;
            while (i + 16 <= row_len) : (i += 16) {
                const a: Vec16 = cur[i - bpp ..][0..16].*;
                const b: Vec16 = prev[i..][0..16].*;
                const r: Vec16 = raw[i..][0..16].*;
                cur[i..][0..16].* = r +% vecFloorAvg(16, a, b);
            }
            while (i < row_len) : (i += 1) {
                const a = cur[i - bpp];
                const b = prev[i];
                cur[i] = raw[i] +% ((a & b) +% ((a ^ b) >> 1));
            }
        } else if (bpp == 4) {
            var a: Vec4 = cur[0..4].*;
            var i: usize = 4;
            while (i + 4 <= row_len) : (i += 4) {
                const b: Vec4 = prev[i..][0..4].*;
                const r: Vec4 = raw[i..][0..4].*;
                a = r +% vecFloorAvg(4, a, b);
                cur[i..][0..4].* = a;
            }
            while (i < row_len) : (i += 1) {
                const av = cur[i - 4];
                const bv = prev[i];
                cur[i] = raw[i] +% ((av & bv) +% ((av ^ bv) >> 1));
            }
        } else if (bpp == 3) {
            var i: usize = 3;
            while (i + 4 <= row_len) : (i += 3) {
                const a: Vec4 = .{ cur[i - 3], cur[i - 2], cur[i - 1], 0 };
                const b: Vec4 = prev[i..][0..4].*;
                const r: Vec4 = raw[i..][0..4].*;
                const out4: [4]u8 = r +% vecFloorAvg(4, a, b);
                cur[i] = out4[0];
                cur[i + 1] = out4[1];
                cur[i + 2] = out4[2];
            }
            while (i < row_len) : (i += 1) {
                const av = cur[i - 3];
                const bv = prev[i];
                cur[i] = raw[i] +% ((av & bv) +% ((av ^ bv) >> 1));
            }
        } else if (bpp == 8) {
            var a: Vec8 = cur[0..8].*;
            var i: usize = 8;
            while (i + 8 <= row_len) : (i += 8) {
                const b: Vec8 = prev[i..][0..8].*;
                const r: Vec8 = raw[i..][0..8].*;
                a = r +% vecFloorAvg(8, a, b);
                cur[i..][0..8].* = a;
            }
            while (i < row_len) : (i += 1) {
                const av = cur[i - 8];
                const bv = prev[i];
                cur[i] = raw[i] +% ((av & bv) +% ((av ^ bv) >> 1));
            }
        } else {
            for (first..row_len) |i| {
                const av = cur[i - bpp];
                const bv = prev[i];
                cur[i] = raw[i] +% ((av & bv) +% ((av ^ bv) >> 1));
            }
        }
    } else {
        @memcpy(cur[0..first], raw[0..first]);
        if (first >= row_len) return;

        if (bpp >= 16) {
            var i: usize = first;
            while (i + 16 <= row_len) : (i += 16) {
                const a: Vec16 = cur[i - bpp ..][0..16].*;
                const r: Vec16 = raw[i..][0..16].*;
                cur[i..][0..16].* = r +% (a >> @as(@Vector(16, u3), @splat(1)));
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% (cur[i - bpp] >> 1);
            }
        } else if (bpp == 4) {
            var a: Vec4 = cur[0..4].*;
            var i: usize = 4;
            while (i + 4 <= row_len) : (i += 4) {
                const r: Vec4 = raw[i..][0..4].*;
                a = r +% (a >> @as(@Vector(4, u3), @splat(1)));
                cur[i..][0..4].* = a;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% (cur[i - 4] >> 1);
            }
        } else {
            for (first..row_len) |i| {
                cur[i] = raw[i] +% (cur[i - bpp] >> 1);
            }
        }
    }
}

inline fn paethVec(comptime N: comptime_int, a: @Vector(N, u8), b: @Vector(N, u8), c: @Vector(N, u8)) @Vector(N, u8) {
    const ai: @Vector(N, i16) = a;
    const bi: @Vector(N, i16) = b;
    const ci: @Vector(N, i16) = c;
    const da = bi - ci;
    const db = ai - ci;
    const pa = @abs(da);
    const pb = @abs(db);
    const pc = @abs(da + db);
    const use_b = pb <= pc;
    const bc = @select(u8, use_b, b, c);
    const use_a = @select(bool, pa <= pb, pa <= pc, @as(@Vector(N, bool), @splat(false)));
    return @select(u8, use_a, a, bc);
}

inline fn paethScalar(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const da = bi - ci;
    const db = ai - ci;
    const pa = @abs(da);
    const pb = @abs(db);
    const pc = @abs(da + db);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Filter 4 (Paeth): `cur[i] = raw[i] +% paeth(cur[i - bpp], prev[i], prev[i - bpp])`.
pub fn unfilterPaeth(cur: []u8, raw: []const u8, prev_row: ?[]const u8, bpp: usize) void {
    const row_len = cur.len;

    if (prev_row) |prev| {
        const first = @min(bpp, row_len);
        // For i < bpp: a = 0, c = 0 => paeth(0, b, 0) == b always!
        unfilterUp(cur[0..first], raw[0..first], prev[0..first]);
        if (first >= row_len) return;

        if (bpp >= 16) {
            var i: usize = first;
            while (i + 16 <= row_len) : (i += 16) {
                const a: Vec16 = cur[i - bpp ..][0..16].*;
                const b: Vec16 = prev[i..][0..16].*;
                const c: Vec16 = prev[i - bpp ..][0..16].*;
                const r: Vec16 = raw[i..][0..16].*;
                cur[i..][0..16].* = r +% paethVec(16, a, b, c);
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% paethScalar(cur[i - bpp], prev[i], prev[i - bpp]);
            }
        } else if (bpp == 4) {
            var a: Vec4 = cur[0..4].*;
            var c: Vec4 = prev[0..4].*;
            var i: usize = 4;
            while (i + 4 <= row_len) : (i += 4) {
                const b: Vec4 = prev[i..][0..4].*;
                const r: Vec4 = raw[i..][0..4].*;
                a = r +% paethVec(4, a, b, c);
                cur[i..][0..4].* = a;
                c = b;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% paethScalar(cur[i - 4], prev[i], prev[i - 4]);
            }
        } else if (bpp == 3) {
            var a: Vec4 = .{ cur[0], cur[1], cur[2], 0 };
            var c: Vec4 = .{ prev[0], prev[1], prev[2], 0 };
            var i: usize = 3;
            while (i + 4 <= row_len) : (i += 3) {
                const b: Vec4 = prev[i..][0..4].*;
                const r: Vec4 = raw[i..][0..4].*;
                a = r +% paethVec(4, a, b, c);
                const out4: [4]u8 = a;
                cur[i] = out4[0];
                cur[i + 1] = out4[1];
                cur[i + 2] = out4[2];
                c = b;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% paethScalar(cur[i - 3], prev[i], prev[i - 3]);
            }
        } else if (bpp == 8) {
            var a: Vec8 = cur[0..8].*;
            var c: Vec8 = prev[0..8].*;
            var i: usize = 8;
            while (i + 8 <= row_len) : (i += 8) {
                const b: Vec8 = prev[i..][0..8].*;
                const r: Vec8 = raw[i..][0..8].*;
                a = r +% paethVec(8, a, b, c);
                cur[i..][0..8].* = a;
                c = b;
            }
            while (i < row_len) : (i += 1) {
                cur[i] = raw[i] +% paethScalar(cur[i - 8], prev[i], prev[i - 8]);
            }
        } else {
            for (first..row_len) |i| {
                cur[i] = raw[i] +% paethScalar(cur[i - bpp], prev[i], prev[i - bpp]);
            }
        }
    } else {
        // Row 0: b = 0, c = 0 => paeth(a, 0, 0) == a always (identical to Sub!).
        unfilterSub(cur, raw, bpp);
    }
}

// ============================================================================
// Unit & Round-Trip Tests
// ============================================================================

fn testEncodePngRow(dst: []u8, tag: u8, cur: []const u8, prev_row: ?[]const u8, bpp: usize) void {
    dst[0] = tag;
    const out = dst[1..][0..cur.len];
    switch (tag) {
        0 => @memcpy(out, cur),
        1 => {
            const first = @min(bpp, cur.len);
            @memcpy(out[0..first], cur[0..first]);
            for (first..cur.len) |i| out[i] = cur[i] -% cur[i - bpp];
        },
        2 => {
            if (prev_row) |prev| {
                for (0..cur.len) |i| out[i] = cur[i] -% prev[i];
            } else {
                @memcpy(out, cur);
            }
        },
        3 => {
            if (prev_row) |prev| {
                const first = @min(bpp, cur.len);
                for (0..first) |i| out[i] = cur[i] -% (prev[i] >> 1);
                for (first..cur.len) |i| {
                    const avg: u8 = @intCast((@as(u16, cur[i - bpp]) + @as(u16, prev[i])) >> 1);
                    out[i] = cur[i] -% avg;
                }
            } else {
                const first = @min(bpp, cur.len);
                @memcpy(out[0..first], cur[0..first]);
                for (first..cur.len) |i| out[i] = cur[i] -% (cur[i - bpp] >> 1);
            }
        },
        4 => {
            if (prev_row) |prev| {
                const first = @min(bpp, cur.len);
                for (0..first) |i| out[i] = cur[i] -% paethScalar(0, prev[i], 0);
                for (first..cur.len) |i| out[i] = cur[i] -% paethScalar(cur[i - bpp], prev[i], prev[i - bpp]);
            } else {
                const first = @min(bpp, cur.len);
                @memcpy(out[0..first], cur[0..first]);
                for (first..cur.len) |i| out[i] = cur[i] -% paethScalar(cur[i - bpp], 0, 0);
            }
        },
        else => unreachable,
    }
}

fn testEncodeTiff2(gpa: std.mem.Allocator, plain: []const u8, parms: DecodeParms) ![]u8 {
    const out = try gpa.dupe(u8, plain);
    errdefer gpa.free(out);
    const bits_per_pixel: u64 = @as(u64, parms.colors) * @as(u64, parms.bits_per_component);
    const row_bytes: usize = @intCast((@as(u64, parms.columns) * bits_per_pixel + 7) / 8);
    const colors: usize = parms.colors;
    const bpc: u16 = parms.bits_per_component;
    const total_components_per_row: u64 = @as(u64, parms.columns) * @as(u64, colors);

    var offset: usize = 0;
    while (offset < out.len) {
        const len = @min(row_bytes, out.len - offset);
        const src = plain[offset..][0..len];
        const row = out[offset..][0..len];
        offset += len;

        switch (bpc) {
            8 => {
                if (colors < row.len) {
                    for (colors..row.len) |i| row[i] = src[i] -% src[i - colors];
                }
            },
            16 => {
                const stride = colors * 2;
                var i: usize = stride;
                while (i + 1 < row.len) : (i += 2) {
                    const prev = std.mem.readInt(u16, src[i - stride ..][0..2], .big);
                    const cur = std.mem.readInt(u16, src[i..][0..2], .big);
                    std.mem.writeInt(u16, row[i..][0..2], cur -% prev, .big);
                }
            },
            1, 2, 4 => {
                const bpc_u4: u4 = @intCast(bpc);
                const mask: u8 = @intCast((@as(u16, 1) << bpc_u4) - 1);
                const max_avail: u64 = (@as(u64, row.len) * 8) / bpc;
                const avail: usize = @intCast(@min(total_components_per_row, max_avail));
                if (colors < avail) {
                    for (colors..avail) |idx| {
                        const prev_val = readSubByteSample(src, idx - colors, bpc_u4, mask);
                        const cur_val = readSubByteSample(src, idx, bpc_u4, mask);
                        writeSubByteSample(row, idx, bpc_u4, mask, (cur_val -% prev_val) & mask);
                    }
                }
            },
            else => unreachable,
        }
    }
    return out;
}

test "predictor_simd: exhaustive Paeth SIMD vs scalar parity on sample grid" {
    // Check all (a, b, c) with step 17 (16^3 = 4096) plus boundary values 0,1,127,128,254,255.
    const vals = [_]u8{ 0, 1, 2, 17, 63, 64, 127, 128, 129, 191, 200, 253, 254, 255 };
    var idx: usize = 0;
    var a_arr: [16]u8 = undefined;
    var b_arr: [16]u8 = undefined;
    var c_arr: [16]u8 = undefined;
    for (vals) |a| {
        for (vals) |b| {
            for (vals) |c| {
                a_arr[idx] = a;
                b_arr[idx] = b;
                c_arr[idx] = c;
                idx += 1;
                if (idx == 16) {
                    const out: [16]u8 = paethVec(16, a_arr, b_arr, c_arr);
                    for (0..16) |k| {
                        try std.testing.expectEqual(paethScalar(a_arr[k], b_arr[k], c_arr[k]), out[k]);
                    }
                    idx = 0;
                }
            }
        }
    }
}

test "predictor_simd: round-trip accuracy across all PNG filters, bpp, widths, and partial rows" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xA11_51AD_F001);
    const rand = prng.random();

    const configs = [_]struct { colors: u16, bpc: u16, columns: u32, rows: usize, partial: usize }{
        // Dominant PDF XRef Up widths (bpp=1, row_bytes=4..6)
        .{ .colors = 1, .bpc = 8, .columns = 4, .rows = 12, .partial = 0 },
        .{ .colors = 1, .bpc = 8, .columns = 5, .rows = 20, .partial = 3 },
        .{ .colors = 1, .bpc = 8, .columns = 6, .rows = 15, .partial = 1 },
        // bpp=1 across short, exact-16, 17, 31, 32, 33, 127 bytes
        .{ .colors = 1, .bpc = 8, .columns = 1, .rows = 6, .partial = 0 },
        .{ .colors = 1, .bpc = 8, .columns = 15, .rows = 8, .partial = 7 },
        .{ .colors = 1, .bpc = 8, .columns = 16, .rows = 8, .partial = 0 },
        .{ .colors = 1, .bpc = 8, .columns = 33, .rows = 10, .partial = 19 },
        .{ .colors = 1, .bpc = 8, .columns = 127, .rows = 10, .partial = 5 },
        // bpp=2 (16-bit grayscale or 2-channel 8-bit)
        .{ .colors = 1, .bpc = 16, .columns = 1, .rows = 6, .partial = 1 },
        .{ .colors = 1, .bpc = 16, .columns = 25, .rows = 10, .partial = 11 },
        // bpp=3 (RGB 8-bit)
        .{ .colors = 3, .bpc = 8, .columns = 1, .rows = 6, .partial = 2 },
        .{ .colors = 3, .bpc = 8, .columns = 5, .rows = 8, .partial = 4 },
        .{ .colors = 3, .bpc = 8, .columns = 23, .rows = 10, .partial = 10 },
        // bpp=4 (CMYK / RGBA 8-bit)
        .{ .colors = 4, .bpc = 8, .columns = 1, .rows = 6, .partial = 2 },
        .{ .colors = 4, .bpc = 8, .columns = 17, .rows = 10, .partial = 13 },
        // bpp=6 (RGB 16-bit) & bpp=8 (CMYK 16-bit)
        .{ .colors = 3, .bpc = 16, .columns = 11, .rows = 8, .partial = 5 },
        .{ .colors = 4, .bpc = 16, .columns = 11, .rows = 8, .partial = 7 },
        // bpp=16 and bpp=20 (wide multi-channel >= 16 bytes)
        .{ .colors = 16, .bpc = 8, .columns = 5, .rows = 8, .partial = 21 },
        .{ .colors = 20, .bpc = 8, .columns = 4, .rows = 8, .partial = 19 },
        // Sub-byte PNG (1-bit, 2-bit, 4-bit)
        .{ .colors = 1, .bpc = 1, .columns = 130, .rows = 8, .partial = 4 },
        .{ .colors = 1, .bpc = 4, .columns = 45, .rows = 8, .partial = 3 },
    };

    for (configs) |cfg| {
        const bpp_bits: u64 = @as(u64, cfg.colors) * @as(u64, cfg.bpc);
        const row_bytes: usize = @intCast((@as(u64, cfg.columns) * bpp_bits + 7) / 8);
        const bpp: usize = @intCast(@max((bpp_bits + 7) / 8, 1));
        const p_len = @min(cfg.partial, row_bytes);

        // Test both mixed filter tags (0..4) AND pure-each-filter (0, 1, 2, 3, 4).
        for (0..6) |mode| {
            const plain_len = cfg.rows * row_bytes + p_len;
            const plain = try gpa.alloc(u8, plain_len);
            defer gpa.free(plain);
            rand.bytes(plain);

            const enc_len = cfg.rows * (row_bytes + 1) + (if (p_len > 0) p_len + 1 else 0);
            const encoded = try gpa.alloc(u8, enc_len);
            defer gpa.free(encoded);

            var prev_row: ?[]const u8 = null;
            var enc_pos: usize = 0;
            for (0..cfg.rows) |r| {
                const tag: u8 = if (mode < 5) @intCast(mode) else @intCast(r % 5);
                const cur = plain[r * row_bytes ..][0..row_bytes];
                testEncodePngRow(encoded[enc_pos .. enc_pos + 1 + row_bytes], tag, cur, prev_row, bpp);
                prev_row = cur;
                enc_pos += 1 + row_bytes;
            }
            if (p_len > 0) {
                const tag: u8 = if (mode < 5) @intCast(mode) else 4;
                const cur = plain[cfg.rows * row_bytes ..][0..p_len];
                testEncodePngRow(encoded[enc_pos .. enc_pos + 1 + p_len], tag, cur, prev_row, bpp);
            }

            const parms = DecodeParms{
                .predictor = 15,
                .columns = cfg.columns,
                .colors = cfg.colors,
                .bits_per_component = cfg.bpc,
            };

            const simd_out = try apply(gpa, encoded, parms, 1024 * 1024);
            defer gpa.free(simd_out);

            try std.testing.expectEqualSlices(u8, plain, simd_out);
        }
    }
}

test "predictor_simd: TIFF Predictor 2 round-trip across 1/2/4/8/16-bit and error cases" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x71FF_0002);
    const rand = prng.random();

    const tiff_cases = [_]struct { colors: u16, bpc: u16, columns: u32, len: usize }{
        .{ .colors = 1, .bpc = 8, .columns = 65, .len = 65 * 5 + 17 },
        .{ .colors = 2, .bpc = 8, .columns = 33, .len = 66 * 4 + 9 },
        .{ .colors = 3, .bpc = 8, .columns = 27, .len = 81 * 4 + 13 },
        .{ .colors = 4, .bpc = 8, .columns = 19, .len = 76 * 4 + 11 },
        .{ .colors = 16, .bpc = 8, .columns = 5, .len = 80 * 3 + 21 },
        .{ .colors = 1, .bpc = 16, .columns = 17, .len = 34 * 4 + 5 },
        .{ .colors = 3, .bpc = 16, .columns = 11, .len = 66 * 3 + 7 },
        .{ .colors = 1, .bpc = 4, .columns = 31, .len = 16 * 4 + 3 },
        .{ .colors = 1, .bpc = 2, .columns = 31, .len = 8 * 4 + 3 },
        .{ .colors = 1, .bpc = 1, .columns = 65, .len = 9 * 4 + 2 },
    };

    for (tiff_cases) |tc| {
        const plain = try gpa.alloc(u8, tc.len);
        defer gpa.free(plain);
        rand.bytes(plain);

        const parms = DecodeParms{
            .predictor = 2,
            .columns = tc.columns,
            .colors = tc.colors,
            .bits_per_component = tc.bpc,
        };

        const encoded = try testEncodeTiff2(gpa, plain, parms);
        defer gpa.free(encoded);
        const simd_out = try apply(gpa, encoded, parms, 1024 * 1024);
        defer gpa.free(simd_out);

        try std.testing.expectEqualSlices(u8, plain, simd_out);
    }

    // Predictor 1 no-op, empty input, invalid parms, unknown PNG tag, bomb cap.
    const p1 = try apply(gpa, "hello", .{ .predictor = 1 }, 10);
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("hello", p1);

    const empty = try apply(gpa, "", .{ .predictor = 12, .columns = 5 }, 10);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    try std.testing.expectError(error.InvalidDecodeParms, apply(gpa, "abc", .{ .predictor = 7, .columns = 3 }, 100));
    try std.testing.expectError(error.CorruptStream, apply(gpa, &[_]u8{ 5, 1, 2, 3 }, .{ .predictor = 12, .columns = 3 }, 100));
    try std.testing.expectError(error.StreamTooLarge, apply(gpa, &[_]u8{ 2, 1, 2, 3, 4 }, .{ .predictor = 12, .columns = 4 }, 3));
}
