const std = @import("std");
const builtin = @import("builtin");
const filter = @import("filter.zig");

pub const Error = filter.Error;
pub const window_len: usize = 64 * 1024;
pub const default_slab_len: usize = 256 * 1024;

const UsizeShift = std.math.Log2Int(usize);

// Table geometry: 9-bit litlen primary + 8-bit dist primary + 7-bit precode.
// Fits comfortably inside L1d cache (~6 KiB total), builds 2x faster on small PDF streams
// (< 8 KiB), and guarantees >= 48 bits remain after 1 primary literal (57 - 9 = 48 >= max
// match 15+5+15+13) so literal-then-match needs zero second refill.
const litlen_tablebits: u6 = 9;
const litlen_mask: usize = (@as(usize, 1) << @as(UsizeShift, litlen_tablebits)) - 1;
// Proven RFC 1951 max for 288 symbols, max bitlen 15, 9-bit primary is 852 (zlib ENOUGH_LENS).
const litlen_table_size: usize = 1024;

const dist_tablebits: u6 = 8;
const dist_mask: usize = (@as(usize, 1) << @as(UsizeShift, dist_tablebits)) - 1;
// Proven RFC 1951 max for 32 symbols, max bitlen 15, 8-bit primary is 402.
const dist_table_size: usize = 512;

const precode_tablebits: u6 = 7;
const precode_mask: usize = (@as(usize, 1) << @as(UsizeShift, precode_tablebits)) - 1;
const precode_table_size: usize = @as(usize, 1) << @as(UsizeShift, precode_tablebits);

// Fast-loop safety margins:
// - Up to 4 literals (<= 36 bits = 5 bytes) + 8-byte refill load = <= 13 bytes.
// - Up to 4 literals + 258-byte match + 16-byte wide copy overshoot = <= 278 bytes.
const fastloop_in_slack: usize = 16;
const fastloop_out_slack: usize = 288;

// Packed 32-bit Huffman entry flags:
// - bits 5..0:   code_bits (1..tablebits in primary, 1..7 in subtable; tablebits for subtable ptr)
// - bits 11..6:  extra_bits (0..13) or subtable_bits (1..7)
// - bits 27..12: payload (literal byte, base_len, base_dist, or subtable_offset)
// - bit 28:      flag_eob
// - bit 29:      flag_subtable
// - bit 30:      flag_exceptional (EOB, subtable pointer, or invalid symbol)
// - bit 31:      flag_literal
const flag_eob: u32 = 1 << 28;
const flag_subtable: u32 = 1 << 29;
const flag_exceptional: u32 = 1 << 30;
const flag_literal: u32 = 1 << 31;

const entry_invalid: u32 = flag_exceptional;

const precode_order = [19]u8{
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
};

const length_base = [29]u16{
    3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
    31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};

const length_extra = [29]u8{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
    2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};

const dist_base = [30]u16{
    1,    2,    3,    4,    5,    7,    9,    13,    17,    25,
    33,   49,   65,   97,   129,  193,  257,  385,   513,   769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};

const dist_extra = [30]u8{
    0, 0, 0,  0,  1,  1,  2,  2,  3,  3,
    4, 4, 5,  5,  6,  6,  7,  7,  8,  8,
    9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};

const extra_mask = [16]u16{
    0x0000, 0x0001, 0x0003, 0x0007, 0x000F, 0x001F, 0x003F, 0x007F,
    0x00FF, 0x01FF, 0x03FF, 0x07FF, 0x0FFF, 0x1FFF, 0x3FFF, 0x7FFF,
};

/// Returns the zlib header byte length (2, or 6 if FDICT is set) when `input`
/// starts with a valid RFC 1950 header, or `null` otherwise.
pub fn parseZlibHeader(input: []const u8) ?usize {
    if (input.len < 2) return null;
    const cmf = input[0];
    const flg = input[1];
    const cm = cmf & 0x0f;
    const cinfo = cmf >> 4;
    if (cm != 8 or cinfo > 7) return null;
    const header_word: u16 = (@as(u16, cmf) << 8) | @as(u16, flg);
    if (header_word % 31 != 0) return null;
    const has_fdict = (flg & 0x20) != 0;
    const header_len: usize = if (has_fdict) 6 else 2;
    if (input.len < header_len) return null;
    return header_len;
}

/// Pure-Zig 64-bit `libdeflate`-style tolerant FlateDecode matching `filter.FlateDecodeFn`.
///
/// Strips valid zlib headers (including optional 4-byte FDICT), ignores missing/corrupt
/// Adler-32 footers and trailing garbage, falls back to raw deflate, recovers cleanly
/// decoded prefixes on truncated streams without panicking, and enforces `max_output_bytes`.
pub fn flateDecodeFast(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    return flateDecodeFastWithScratch(gpa, gpa, input, max_output_bytes);
}

/// Stack-safe fast FlateDecode using `scratch_alloc` for growth buffers and returning
/// only the exact final decoded slice in `out_alloc` (zero arena waste).
pub fn flateDecodeFastWithScratch(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    return flateDecodeFastWithSlab(out_alloc, scratch_alloc, &.{}, input, max_output_bytes);
}

/// Fast FlateDecode that decodes directly into a caller-owned `slab` (e.g. 256 KiB
/// `PageScratch` buffer) with zero heap allocations when the output fits, spilling
/// seamlessly to `scratch_alloc` for larger streams.
pub fn flateDecodeFastWithSlab(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    slab: []u8,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    if (input.len == 0) {
        return try out_alloc.alloc(u8, 0);
    }

    // Guard bit_pos = input.len * 8 against overflow on 32-bit targets (wasm32).
    if (input.len > (std.math.maxInt(usize) >> 3)) {
        return error.StreamTooLarge;
    }

    if (parseZlibHeader(input)) |header_len| {
        const payload = input[header_len..];
        if (payload.len > 0) {
            if (decodeRawDeflate(out_alloc, scratch_alloc, slab, payload, max_output_bytes)) |decoded| {
                return decoded;
            } else |err| switch (err) {
                error.StreamTooLarge => return error.StreamTooLarge,
                error.OutOfMemory => return error.OutOfMemory,
                error.CorruptStream => {},
                else => return err,
            }
        }
    }

    return decodeRawDeflate(out_alloc, scratch_alloc, slab, input, max_output_bytes);
}

inline fn sameAllocator(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    return a.ptr == b.ptr and a.vtable == b.vtable;
}

const OutBuf = struct {
    slab: []u8,
    heap: std.ArrayList(u8) = .empty,
    using_slab: bool,
    buf: []u8,
    pos: usize = 0,
    max_output_bytes: usize,
    scratch_alloc: std.mem.Allocator,

    fn init(
        scratch_alloc: std.mem.Allocator,
        slab: []u8,
        payload_len: usize,
        max_output_bytes: usize,
    ) Error!OutBuf {
        // Use caller slab when available and large enough for at least small outputs.
        if (slab.len >= 512 and max_output_bytes > 0) {
            const usable_len = @min(slab.len, max_output_bytes);
            return .{
                .slab = slab,
                .using_slab = true,
                .buf = slab[0..usable_len],
                .max_output_bytes = max_output_bytes,
                .scratch_alloc = scratch_alloc,
            };
        }

        const initial_cap = computeInitialCap(payload_len, max_output_bytes);
        var heap: std.ArrayList(u8) = .empty;
        errdefer heap.deinit(scratch_alloc);
        if (initial_cap > 0) {
            try heap.ensureTotalCapacityPrecise(scratch_alloc, initial_cap);
        }
        return .{
            .slab = slab,
            .heap = heap,
            .using_slab = false,
            .buf = heap.allocatedSlice(),
            .max_output_bytes = max_output_bytes,
            .scratch_alloc = scratch_alloc,
        };
    }

    fn deinit(self: *OutBuf) void {
        self.heap.deinit(self.scratch_alloc);
    }

    fn computeInitialCap(payload_len: usize, max_output_bytes: usize) usize {
        if (max_output_bytes == 0) return 0;
        const guess: usize = if (payload_len <= 64 * 1024)
            @max(payload_len * 4, 256)
        else
            @min(std.math.mul(usize, payload_len, 2) catch (1024 * 1024), 1024 * 1024);
        return @min(max_output_bytes, guess);
    }

    fn ensureAdditional(self: *OutBuf, needed: usize) Error!void {
        if (needed > self.max_output_bytes - self.pos) {
            return error.StreamTooLarge;
        }
        const required = self.pos + needed;
        if (required <= self.buf.len) return;

        var new_cap = if (self.buf.len == 0) @as(usize, 256) else (std.math.mul(usize, self.buf.len, 2) catch self.max_output_bytes);
        if (new_cap < required) new_cap = required;
        if (new_cap > self.max_output_bytes) new_cap = self.max_output_bytes;

        if (self.using_slab) {
            try self.heap.ensureTotalCapacityPrecise(self.scratch_alloc, new_cap);
            if (self.pos > 0) {
                @memcpy(self.heap.allocatedSlice()[0..self.pos], self.buf[0..self.pos]);
            }
            self.heap.items.len = self.pos;
            self.using_slab = false;
            self.buf = self.heap.allocatedSlice();
        } else {
            self.heap.items.len = self.pos;
            try self.heap.ensureTotalCapacityPrecise(self.scratch_alloc, new_cap);
            self.buf = self.heap.allocatedSlice();
        }
    }

    /// Grows capacity so the fast loop can continue whenever `max_output_bytes` allows.
    fn ensureFastSlack(self: *OutBuf) Error!void {
        const fast_limit = self.max_output_bytes -| fastloop_out_slack;
        if (self.pos >= fast_limit) return;
        if (self.pos < (self.buf.len -| fastloop_out_slack)) return;

        const target_min = self.pos + fastloop_out_slack + 1;
        var new_cap = if (self.buf.len == 0) @as(usize, 1024) else (std.math.mul(usize, self.buf.len, 2) catch self.max_output_bytes);
        if (new_cap < target_min) new_cap = target_min;
        if (new_cap > self.max_output_bytes) new_cap = self.max_output_bytes;

        if (self.using_slab) {
            try self.heap.ensureTotalCapacityPrecise(self.scratch_alloc, new_cap);
            if (self.pos > 0) {
                @memcpy(self.heap.allocatedSlice()[0..self.pos], self.buf[0..self.pos]);
            }
            self.heap.items.len = self.pos;
            self.using_slab = false;
            self.buf = self.heap.allocatedSlice();
        } else {
            self.heap.items.len = self.pos;
            try self.heap.ensureTotalCapacityPrecise(self.scratch_alloc, new_cap);
            self.buf = self.heap.allocatedSlice();
        }
    }

    fn finish(self: *OutBuf, out_alloc: std.mem.Allocator) Error![]u8 {
        if (self.using_slab) {
            return try out_alloc.dupe(u8, self.buf[0..self.pos]);
        }
        self.heap.items.len = self.pos;
        if (sameAllocator(out_alloc, self.scratch_alloc)) {
            return try self.heap.toOwnedSlice(self.scratch_alloc);
        }
        defer self.heap.deinit(self.scratch_alloc);
        return try out_alloc.dupe(u8, self.heap.items);
    }
};

const DecodeTables = struct {
    litlen: [litlen_table_size]u32,
    dist: [dist_table_size]u32,
};

inline fn refillFast(in: []const u8, bit_pos: usize) u64 {
    const byte_pos = bit_pos >> 3;
    const word = std.mem.readInt(u64, in[byte_pos..][0..8], .little);
    return word >> @as(u6, @truncate(bit_pos & 7));
}

const SafeBits = struct {
    bits: u64,
    avail: u32,
};

inline fn peekSafe(in: []const u8, bit_pos: usize) SafeBits {
    const byte_pos = bit_pos >> 3;
    if (byte_pos >= in.len) return .{ .bits = 0, .avail = 0 };
    const bit_off: u6 = @truncate(bit_pos & 7);
    if (byte_pos + 8 <= in.len) {
        const word = std.mem.readInt(u64, in[byte_pos..][0..8], .little);
        return .{ .bits = word >> bit_off, .avail = 64 - @as(u32, bit_off) };
    }
    var word: u64 = 0;
    const rem = in.len - byte_pos;
    for (0..rem) |i| {
        word |= @as(u64, in[byte_pos + i]) << @as(u6, @intCast(i * 8));
    }
    const total_bits: u32 = @intCast(rem * 8);
    if (bit_off >= total_bits) return .{ .bits = 0, .avail = 0 };
    return .{ .bits = word >> bit_off, .avail = total_bits - @as(u32, bit_off) };
}

inline fn readBitsSafe(in: []const u8, bit_pos: *usize, n: u6) ?u32 {
    const sb = peekSafe(in, bit_pos.*);
    if (sb.avail < n) return null;
    const mask: u64 = (@as(u64, 1) << n) - 1;
    bit_pos.* += n;
    return @intCast(sb.bits & mask);
}

inline fn bitReverseN(code: u16, len: u5) usize {
    return @as(usize, @bitReverse(code) >> @as(u4, @intCast(16 - @as(u5, len))));
}

fn makeLitlenEntry(sym: u16, code_bits: u8) u32 {
    if (sym < 256) {
        return flag_literal | (@as(u32, sym) << 12) | @as(u32, code_bits);
    }
    if (sym == 256) {
        return flag_exceptional | flag_eob | @as(u32, code_bits);
    }
    if (sym <= 285) {
        const idx = sym - 257;
        const eb = length_extra[idx];
        return (@as(u32, length_base[idx]) << 12) |
            (@as(u32, eb) << 6) |
            @as(u32, code_bits + eb);
    }
    return entry_invalid | @as(u32, code_bits);
}

fn makeDistEntry(sym: u16, code_bits: u8) u32 {
    if (sym < 30) {
        const eb = dist_extra[sym];
        return (@as(u32, dist_base[sym]) << 12) |
            (@as(u32, eb) << 6) |
            @as(u32, code_bits + eb);
    }
    return entry_invalid | @as(u32, code_bits);
}

const TableKind = enum { litlen, dist };

fn buildHuffmanTable(
    comptime kind: TableKind,
    comptime tablebits: u6,
    table: []u32,
    lens: []const u8,
) bool {
    const max_bits = 15;
    const primary_size: usize = @as(usize, 1) << @as(UsizeShift, @intCast(tablebits));

    var count = [_]u16{0} ** (max_bits + 1);
    for (lens) |l| {
        if (l > max_bits) return false;
        count[l] += 1;
    }

    var max_len: usize = max_bits;
    while (max_len > 0 and count[max_len] == 0) : (max_len -= 1) {}

    // Empty distance tree is valid in RFC 1951 (block has no back-references).
    if (max_len == 0) {
        if (kind == .litlen) return false;
        @memset(table[0..primary_size], entry_invalid);
        return true;
    }

    // Check Kraft inequality (over-subscribed / under-subscribed).
    var left: i32 = 1;
    for (1..max_bits + 1) |len| {
        left <<= 1;
        left -= @as(i32, count[len]);
        if (left < 0) return false;
    }
    if (left > 0) {
        // Under-subscribed tree is valid only for single-symbol len-1 edge case.
        if (!(max_len == 1 and count[1] == 1)) return false;
        var single_sym: u16 = 0;
        for (lens, 0..) |l, sym| {
            if (l != 0) {
                single_sym = @intCast(sym);
                break;
            }
        }
        table[0] = switch (kind) {
            .litlen => makeLitlenEntry(single_sym, 1),
            .dist => makeDistEntry(single_sym, 1),
        };
        table[1] = entry_invalid;
        var filled: usize = 2;
        while (filled < primary_size) : (filled *= 2) {
            @memcpy(table[filled .. filled * 2], table[0..filled]);
        }
        return true;
    }

    // Counting sort active symbols by (len, sym).
    var offsets = [_]u16{0} ** (max_bits + 1);
    var total_syms: u16 = 0;
    for (1..max_len + 1) |len| {
        offsets[len] = total_syms;
        total_syms += count[len];
    }

    var sorted_syms: [288]u16 = undefined;
    for (lens, 0..) |l, sym| {
        if (l != 0) {
            sorted_syms[offsets[l]] = @intCast(sym);
            offsets[l] += 1;
        }
    }

    // Assign canonical codes and fill primary table up to `fill_size = 1 << min(max_len, tablebits)`.
    // When `max_len < tablebits`, replicate via power-of-2 memcpy doubling.
    var code: u16 = 0;
    var sym_idx: usize = 0;
    const primary_max_len = @min(max_len, @as(usize, tablebits));
    const fill_size: usize = @as(usize, 1) << @as(UsizeShift, @intCast(primary_max_len));

    for (1..primary_max_len + 1) |len| {
        const len_u5: u5 = @intCast(len);
        const len_u8: u8 = @intCast(len);
        const step: usize = @as(usize, 1) << @as(UsizeShift, @intCast(len));
        const n = count[len];
        for (0..n) |_| {
            const sym = sorted_syms[sym_idx];
            sym_idx += 1;
            const entry = switch (kind) {
                .litlen => makeLitlenEntry(sym, len_u8),
                .dist => makeDistEntry(sym, len_u8),
            };
            var idx = bitReverseN(code, len_u5);
            while (idx < fill_size) : (idx += step) {
                table[idx] = entry;
            }
            code += 1;
        }
        code <<= 1;
    }

    if (max_len <= tablebits) {
        var filled = fill_size;
        while (filled < primary_size) : (filled *= 2) {
            @memcpy(table[filled .. filled * 2], table[0..filled]);
        }
        return true;
    }

    // Build subtables for len > tablebits.
    // Because canonical codes are monotonic, symbols sharing the same `tablebits` MSB
    // prefix form a contiguous range in sorted order. Wait: codes at length L+1 have
    // prefix = code >> (L + 1 - tablebits), which is monotonically non-decreasing!
    // We first record (code, len, sym) for all long symbols (max <= 288).
    const LongSym = struct {
        code: u16,
        prefix: u16,
        sym: u16,
        len: u8,
    };
    var long_syms: [288]LongSym = undefined;
    var num_long: usize = 0;

    for (@as(usize, tablebits) + 1..max_len + 1) |len| {
        const shift: u4 = @intCast(len - @as(usize, tablebits));
        const n = count[len];
        for (0..n) |_| {
            const sym = sorted_syms[sym_idx];
            sym_idx += 1;
            long_syms[num_long] = .{
                .code = code,
                .prefix = code >> shift,
                .sym = sym,
                .len = @intCast(len),
            };
            num_long += 1;
            code += 1;
        }
        code <<= 1;
    }

    var next_free: usize = primary_size;
    var g_start: usize = 0;
    while (g_start < num_long) {
        const cur_prefix = long_syms[g_start].prefix;
        var g_end = g_start + 1;
        var group_max_len = long_syms[g_start].len;
        while (g_end < num_long and long_syms[g_end].prefix == cur_prefix) : (g_end += 1) {
            if (long_syms[g_end].len > group_max_len) {
                group_max_len = long_syms[g_end].len;
            }
        }

        const sub_bits: u6 = @intCast(group_max_len - @as(u8, tablebits));
        const sub_size: usize = @as(usize, 1) << @as(UsizeShift, @intCast(sub_bits));
        if (next_free + sub_size > table.len) return false;

        const sub_start = next_free;
        next_free += sub_size;

        // Point primary slot to this subtable.
        const rev_prefix = bitReverseN(cur_prefix, @as(u5, tablebits));
        table[rev_prefix] = flag_exceptional | flag_subtable |
            (@as(u32, @intCast(sub_start)) << 12) |
            (@as(u32, sub_bits) << 6) |
            @as(u32, tablebits);

        // Fill subtable entries.
        for (long_syms[g_start..g_end]) |ls| {
            const sub_len: u8 = ls.len - @as(u8, tablebits);
            const sub_len_u5: u5 = @intCast(sub_len);
            const sub_code: u16 = ls.code & ((@as(u16, 1) << @as(u4, @intCast(sub_len))) - 1);
            const entry = switch (kind) {
                .litlen => makeLitlenEntry(ls.sym, sub_len),
                .dist => makeDistEntry(ls.sym, sub_len),
            };
            const step: usize = @as(usize, 1) << @as(UsizeShift, @intCast(sub_len));
            var idx = bitReverseN(sub_code, sub_len_u5);
            while (idx < sub_size) : (idx += step) {
                table[sub_start + idx] = entry;
            }
        }

        g_start = g_end;
    }

    return true;
}

fn buildPrecodeTable(table: *[precode_table_size]u16, lens: *const [19]u8) bool {
    var count = [_]u16{0} ** 8;
    for (lens) |l| {
        if (l > 7) return false;
        count[l] += 1;
    }

    var max_len: usize = 7;
    while (max_len > 0 and count[max_len] == 0) : (max_len -= 1) {}
    if (max_len == 0) return false;

    var left: i32 = 1;
    for (1..8) |len| {
        left <<= 1;
        left -= @as(i32, count[len]);
        if (left < 0) return false;
    }
    if (left > 0) {
        if (!(max_len == 1 and count[1] == 1)) return false;
        @memset(table, 0);
    }

    var next_code = [_]u16{0} ** 8;
    var code: u16 = 0;
    for (1..8) |len| {
        code = (code + count[len - 1]) << 1;
        next_code[len] = code;
    }

    for (lens, 0..) |l, sym| {
        if (l == 0) continue;
        const c = next_code[l];
        next_code[l] += 1;
        const entry: u16 = (@as(u16, @intCast(sym)) << 8) | @as(u16, l);
        const step: usize = @as(usize, 1) << @as(UsizeShift, @intCast(l));
        var idx = bitReverseN(c, @intCast(l));
        while (idx < precode_table_size) : (idx += step) {
            table[idx] = entry;
        }
    }
    return true;
}

fn buildFixedTables(tables: *DecodeTables) void {
    var litlen_lens: [288]u8 = undefined;
    @memset(litlen_lens[0..144], 8);
    @memset(litlen_lens[144..256], 9);
    @memset(litlen_lens[256..280], 7);
    @memset(litlen_lens[280..288], 8);

    var dist_lens: [32]u8 = undefined;
    @memset(&dist_lens, 5);

    _ = buildHuffmanTable(.litlen, litlen_tablebits, &tables.litlen, &litlen_lens);
    _ = buildHuffmanTable(.dist, dist_tablebits, &tables.dist, &dist_lens);
}

const comptime_fixed_tables: DecodeTables = blk: {
    @setEvalBranchQuota(200_000);
    var t: DecodeTables = undefined;
    t.litlen = [_]u32{entry_invalid} ** litlen_table_size;
    t.dist = [_]u32{entry_invalid} ** dist_table_size;
    buildFixedTables(&t);
    break :blk t;
};

fn buildDynamicTables(
    in: []const u8,
    bit_pos: *usize,
    tables: *DecodeTables,
) enum { ok, truncated, corrupt } {
    const header = readBitsSafe(in, bit_pos, 14) orelse return .truncated;
    const hlit: usize = (header & 0x1F) + 257;
    const hdist: usize = ((header >> 5) & 0x1F) + 1;
    const hclen: usize = ((header >> 10) & 0x0F) + 4;
    if (hlit > 286 or hdist > 32) return .corrupt;

    var precode_lens = [_]u8{0} ** 19;
    var bp = bit_pos.*;
    if ((bp >> 3) + 8 <= in.len and hclen * 3 <= 57) {
        var bits = refillFast(in, bp);
        for (0..hclen) |idx| {
            precode_lens[precode_order[idx]] = @intCast(bits & 7);
            bits >>= 3;
        }
        bp += hclen * 3;
    } else {
        for (0..hclen) |idx| {
            const v = readBitsSafe(in, &bp, 3) orelse {
                bit_pos.* = bp;
                return .truncated;
            };
            precode_lens[precode_order[idx]] = @intCast(v);
        }
    }

    var precode_table: [precode_table_size]u16 = undefined;
    if (!buildPrecodeTable(&precode_table, &precode_lens)) {
        bit_pos.* = bp;
        return .corrupt;
    }

    var lens: [286 + 32]u8 = undefined;
    const total = hlit + hdist;
    var i: usize = 0;
    const fast_hdr_end: usize = (in.len -| 8) * 8;

    // Fast path for dynamic header length decoding using branchless 64-bit loads.
    while (i < total and bp < fast_hdr_end) {
        const bits = refillFast(in, bp);
        const entry = precode_table[@as(usize, @truncate(bits)) & precode_mask];
        const code_bits: u6 = @truncate(entry & 0x0F);
        if (code_bits == 0) {
            bit_pos.* = bp;
            return .corrupt;
        }
        bp += code_bits;
        const sym: u8 = @intCast(entry >> 8);
        if (sym < 16) {
            lens[i] = sym;
            i += 1;
        } else if (sym == 16) {
            if (i == 0) {
                bit_pos.* = bp;
                return .corrupt;
            }
            const rep: usize = @intCast(((bits >> code_bits) & 3) + 3);
            bp += 2;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], lens[i - 1]);
            i += rep;
        } else if (sym == 17) {
            const rep: usize = @intCast(((bits >> code_bits) & 7) + 3);
            bp += 3;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], 0);
            i += rep;
        } else {
            const rep: usize = @intCast(((bits >> code_bits) & 127) + 11);
            bp += 7;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], 0);
            i += rep;
        }
    }

    // Safe tail path for last 8 bytes.
    while (i < total) {
        const sb = peekSafe(in, bp);
        if (sb.avail == 0) {
            bit_pos.* = bp;
            return .truncated;
        }
        const entry = precode_table[@as(usize, @truncate(sb.bits)) & precode_mask];
        const code_bits: u6 = @truncate(entry & 0x0F);
        if (code_bits == 0) {
            bit_pos.* = bp;
            return .corrupt;
        }
        if (code_bits > sb.avail) {
            bit_pos.* = bp;
            return .truncated;
        }
        bp += code_bits;

        const sym: u8 = @intCast(entry >> 8);
        if (sym < 16) {
            lens[i] = sym;
            i += 1;
        } else if (sym == 16) {
            if (i == 0) {
                bit_pos.* = bp;
                return .corrupt;
            }
            const extra = readBitsSafe(in, &bp, 2) orelse {
                bit_pos.* = bp;
                return .truncated;
            };
            const rep: usize = extra + 3;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], lens[i - 1]);
            i += rep;
        } else if (sym == 17) {
            const extra = readBitsSafe(in, &bp, 3) orelse {
                bit_pos.* = bp;
                return .truncated;
            };
            const rep: usize = extra + 3;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], 0);
            i += rep;
        } else {
            const extra = readBitsSafe(in, &bp, 7) orelse {
                bit_pos.* = bp;
                return .truncated;
            };
            const rep: usize = extra + 11;
            if (i + rep > total) {
                bit_pos.* = bp;
                return .corrupt;
            }
            @memset(lens[i .. i + rep], 0);
            i += rep;
        }
    }

    bit_pos.* = bp;

    // EOB (symbol 256) must be present in every valid dynamic block.
    if (lens[256] == 0) return .corrupt;

    if (!buildHuffmanTable(.litlen, litlen_tablebits, &tables.litlen, lens[0..hlit])) {
        return .corrupt;
    }
    if (!buildHuffmanTable(.dist, dist_tablebits, &tables.dist, lens[hlit..total])) {
        return .corrupt;
    }
    return .ok;
}

inline fn copyMatchFast(buf: []u8, out_pos: usize, dist: usize, length: usize) void {
    // Caller guarantees: dist >= 1, dist <= out_pos, out_pos + length + 16 <= buf.len.
    if (dist >= 16) {
        @memcpy(buf[out_pos..][0..16], buf[out_pos - dist ..][0..16]);
        if (length > 16) {
            var d = out_pos + 16;
            var s = out_pos - dist + 16;
            const end = out_pos + length;
            while (d < end) : ({
                d += 16;
                s += 16;
            }) {
                @memcpy(buf[d..][0..16], buf[s..][0..16]);
            }
        }
        return;
    }
    if (dist >= 8) {
        @memcpy(buf[out_pos..][0..8], buf[out_pos - dist ..][0..8]);
        if (length > 8) {
            var d = out_pos + 8;
            var s = out_pos - dist + 8;
            const end = out_pos + length;
            while (d < end) : ({
                d += 8;
                s += 8;
            }) {
                @memcpy(buf[d..][0..8], buf[s..][0..8]);
            }
        }
        return;
    }
    if (dist == 1) {
        @memset(buf[out_pos..][0..length], buf[out_pos - 1]);
        return;
    }
    if (dist == 2) {
        const p0 = buf[out_pos - 2];
        const p1 = buf[out_pos - 1];
        const pat = [8]u8{ p0, p1, p0, p1, p0, p1, p0, p1 };
        var d = out_pos;
        const end = out_pos + length;
        while (d < end) : (d += 8) {
            @memcpy(buf[d..][0..8], &pat);
        }
        return;
    }
    if (dist == 4) {
        var pat: [8]u8 = undefined;
        @memcpy(pat[0..4], buf[out_pos - 4 ..][0..4]);
        @memcpy(pat[4..8], pat[0..4]);
        var d = out_pos;
        const end = out_pos + length;
        while (d < end) : (d += 8) {
            @memcpy(buf[d..][0..8], &pat);
        }
        return;
    }
    // dist == 3, 5, 6, 7: exact overlap copy.
    var d = out_pos;
    var s = out_pos - dist;
    const end = out_pos + length;
    while (d < end) : ({
        d += 1;
        s += 1;
    }) {
        buf[d] = buf[s];
    }
}

inline fn copyMatchSafe(buf: []u8, out_pos: usize, dist: usize, length: usize) void {
    // Exact bounds: out_pos + length <= buf.len.
    if (dist >= length) {
        @memcpy(buf[out_pos..][0..length], buf[out_pos - dist ..][0..length]);
        return;
    }
    if (dist == 1) {
        @memset(buf[out_pos..][0..length], buf[out_pos - 1]);
        return;
    }
    var d = out_pos;
    var s = out_pos - dist;
    const end = out_pos + length;
    while (d < end) : ({
        d += 1;
        s += 1;
    }) {
        buf[d] = buf[s];
    }
}

const BlockStatus = enum { eob, stop_partial };

fn decodeHuffmanBlock(
    in: []const u8,
    bit_pos_ptr: *usize,
    out_buf: *OutBuf,
    tables: *const DecodeTables,
) Error!BlockStatus {
    var bit_pos = bit_pos_ptr.*;
    const fast_bit_end: usize = (in.len -| fastloop_in_slack) * 8;
    const litlen_table = &tables.litlen;
    const dist_table = &tables.dist;

    // Outer loop alternates between high-speed unchecked-inner fastloop and growth/tail.
    while (true) {
        // Grow output buffer if we still have room under max_output_bytes for fastloop.
        if (bit_pos < fast_bit_end and out_buf.pos >= (out_buf.buf.len -| fastloop_out_slack)) {
            try out_buf.ensureFastSlack();
        }

        // === FAST LOOP ===
        // Guaranteed: >= 16 input bytes ahead AND >= 280 output bytes available (and <= max_output_bytes).
        const fast_out_end: usize = @min(out_buf.buf.len, out_buf.max_output_bytes) -| fastloop_out_slack;
        var out_pos = out_buf.pos;
        const buf = out_buf.buf;

        while (bit_pos < fast_bit_end and out_pos < fast_out_end) {
            var bitbuf = refillFast(in, bit_pos);
            var entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];

            // Unrolled 5-literal fast path (5 * 9 = 45 <= 57 valid bits).
            // After 1 primary literal (<= 9 bits), >= 48 bits remain — enough for any full
            // match (15+5+15+13 = 48 bits) without a second refill!
            if ((entry & flag_literal) != 0) {
                const cb1: u6 = @truncate(entry);
                buf[out_pos] = @truncate(entry >> 12);
                out_pos += 1;
                bitbuf >>= cb1;
                bit_pos += cb1;

                entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];
                if ((entry & flag_literal) != 0) {
                    const cb2: u6 = @truncate(entry);
                    buf[out_pos] = @truncate(entry >> 12);
                    out_pos += 1;
                    bitbuf >>= cb2;
                    bit_pos += cb2;

                    entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];
                    if ((entry & flag_literal) != 0) {
                        const cb3: u6 = @truncate(entry);
                        buf[out_pos] = @truncate(entry >> 12);
                        out_pos += 1;
                        bitbuf >>= cb3;
                        bit_pos += cb3;

                        entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];
                        if ((entry & flag_literal) != 0) {
                            const cb4: u6 = @truncate(entry);
                            buf[out_pos] = @truncate(entry >> 12);
                            out_pos += 1;
                            bitbuf >>= cb4;
                            bit_pos += cb4;

                            entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];
                            if ((entry & flag_literal) != 0) {
                                const cb5: u6 = @truncate(entry);
                                buf[out_pos] = @truncate(entry >> 12);
                                out_pos += 1;
                                bit_pos += cb5;
                                continue;
                            }
                            bitbuf = refillFast(in, bit_pos);
                        } else {
                            bitbuf = refillFast(in, bit_pos);
                        }
                    } else {
                        bitbuf = refillFast(in, bit_pos);
                    }
                }
            }

            // Handle subtable pointer / EOB / invalid symbol.
            if ((entry & flag_exceptional) != 0) {
                if ((entry & flag_subtable) != 0) {
                    bitbuf >>= litlen_tablebits;
                    bit_pos += litlen_tablebits;
                    const sub_off: usize = (entry >> 12) & 0xFFFF;
                    const sub_bits: u6 = @truncate(entry >> 6);
                    const sub_mask: u64 = (@as(u64, 1) << sub_bits) - 1;
                    entry = litlen_table[sub_off + @as(usize, @intCast(bitbuf & sub_mask))];

                    if ((entry & flag_literal) != 0) {
                        const cb: u6 = @truncate(entry);
                        buf[out_pos] = @truncate(entry >> 12);
                        out_pos += 1;
                        bit_pos += cb;
                        continue;
                    }
                    if ((entry & flag_exceptional) != 0) {
                        if ((entry & flag_eob) != 0) {
                            bit_pos += @as(u6, @truncate(entry));
                            out_buf.pos = out_pos;
                            bit_pos_ptr.* = bit_pos;
                            return .eob;
                        }
                        out_buf.pos = out_pos;
                        bit_pos_ptr.* = bit_pos;
                        return .stop_partial;
                    }
                } else if ((entry & flag_eob) != 0) {
                    bit_pos += @as(u6, @truncate(entry));
                    out_buf.pos = out_pos;
                    bit_pos_ptr.* = bit_pos;
                    return .eob;
                } else {
                    out_buf.pos = out_pos;
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
            }

            // Decode match length: bits 5..0 hold total_bits = code_bits + extra_bits.
            // Shifting bitbuf by total_bits immediately lets dist_table load in parallel with length calc.
            const saved_len = bitbuf;
            const len_total: u6 = @truncate(entry);
            bitbuf >>= len_total;
            bit_pos += len_total;

            const len_eb: u6 = @truncate(entry >> 6);
            const len_cb: u6 = len_total - len_eb;
            const len_extra: usize = @intCast((saved_len >> len_cb) & extra_mask[len_eb]);
            const length: usize = ((entry >> 12) & 0xFFFF) + len_extra;

            // Decode match distance from same bitbuf (>= 37 bits still valid, need <= 28).
            var dist_entry = dist_table[@as(usize, @truncate(bitbuf)) & dist_mask];
            if ((dist_entry & flag_exceptional) != 0) {
                if ((dist_entry & flag_subtable) == 0) {
                    out_buf.pos = out_pos;
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
                bitbuf >>= dist_tablebits;
                bit_pos += dist_tablebits;
                const dsub_off: usize = (dist_entry >> 12) & 0xFFFF;
                const dsub_bits: u6 = @truncate(dist_entry >> 6);
                const dsub_mask: u64 = extra_mask[dsub_bits];
                dist_entry = dist_table[dsub_off + @as(usize, @intCast(bitbuf & dsub_mask))];
                if ((dist_entry & flag_exceptional) != 0) {
                    out_buf.pos = out_pos;
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
            }

            const saved_dist = bitbuf;
            const dist_total: u6 = @truncate(dist_entry);
            bit_pos += dist_total;

            const dist_eb: u6 = @truncate(dist_entry >> 6);
            const dist_cb: u6 = dist_total - dist_eb;
            const dist_extra_val: usize = @intCast((saved_dist >> dist_cb) & extra_mask[dist_eb]);
            const dist: usize = ((dist_entry >> 12) & 0xFFFF) + dist_extra_val;

            if (dist > out_pos) {
                out_buf.pos = out_pos;
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }

            copyMatchFast(buf, out_pos, dist, length);
            out_pos += length;
        }

        out_buf.pos = out_pos;

        // If we exited because output buffer needs to grow and fastloop can still run, loop back.
        if (bit_pos < fast_bit_end and out_buf.pos < (out_buf.max_output_bytes -| fastloop_out_slack)) {
            continue;
        }

        // === EXACT-CHECKED TAIL / NEAR-CAP SLOW LOOP ===
        while (true) {
            const sb = peekSafe(in, bit_pos);
            if (sb.avail == 0) {
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }
            var bitbuf = sb.bits;
            var avail = sb.avail;
            var consumed: u32 = 0;

            var entry = litlen_table[@as(usize, @truncate(bitbuf)) & litlen_mask];
            if ((entry & flag_exceptional) != 0 and (entry & flag_subtable) != 0) {
                if (avail <= litlen_tablebits) {
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
                bitbuf >>= litlen_tablebits;
                avail -= litlen_tablebits;
                consumed += litlen_tablebits;
                const sub_off: usize = (entry >> 12) & 0xFFFF;
                const sub_bits: u6 = @truncate(entry >> 6);
                const sub_mask: u64 = (@as(u64, 1) << sub_bits) - 1;
                entry = litlen_table[sub_off + @as(usize, @intCast(bitbuf & sub_mask))];
            }

            if ((entry & flag_literal) != 0) {
                const cb: u6 = @truncate(entry);
                if (cb > avail) {
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
                try out_buf.ensureAdditional(1);
                out_buf.buf[out_buf.pos] = @truncate(entry >> 12);
                out_buf.pos += 1;
                bit_pos += consumed + cb;
                continue;
            }

            if ((entry & flag_exceptional) != 0) {
                if ((entry & flag_eob) != 0) {
                    const cb: u6 = @truncate(entry);
                    if (cb > avail) {
                        bit_pos_ptr.* = bit_pos;
                        return .stop_partial;
                    }
                    bit_pos += consumed + cb;
                    bit_pos_ptr.* = bit_pos;
                    return .eob;
                }
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }

            // Length + extra bits (total_bits = code_bits + extra_bits).
            const len_total: u6 = @truncate(entry);
            if (len_total > avail) {
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }
            const len_eb: u6 = @truncate(entry >> 6);
            const len_cb: u6 = len_total - len_eb;
            const len_extra: usize = @intCast((bitbuf >> len_cb) & extra_mask[len_eb]);
            bitbuf >>= len_total;
            avail -= len_total;
            consumed += len_total;
            const length: usize = ((entry >> 12) & 0xFFFF) + len_extra;

            // Distance + extra bits (may need fresh peek if avail < 28).
            if (avail < 28) {
                const sb2 = peekSafe(in, bit_pos + consumed);
                bitbuf = sb2.bits;
                avail = sb2.avail;
            }
            if (avail == 0) {
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }

            var dist_entry = dist_table[@as(usize, @truncate(bitbuf)) & dist_mask];
            if ((dist_entry & flag_exceptional) != 0) {
                if ((dist_entry & flag_subtable) == 0) {
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
                if (avail <= dist_tablebits) {
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
                bitbuf >>= dist_tablebits;
                avail -= dist_tablebits;
                consumed += dist_tablebits;
                const dsub_off: usize = (dist_entry >> 12) & 0xFFFF;
                const dsub_bits: u6 = @truncate(dist_entry >> 6);
                const dsub_mask: u64 = extra_mask[dsub_bits];
                dist_entry = dist_table[dsub_off + @as(usize, @intCast(bitbuf & dsub_mask))];
                if ((dist_entry & flag_exceptional) != 0) {
                    bit_pos_ptr.* = bit_pos;
                    return .stop_partial;
                }
            }

            const dist_total: u6 = @truncate(dist_entry);
            if (dist_total > avail) {
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }
            const dist_eb: u6 = @truncate(dist_entry >> 6);
            const dist_cb: u6 = dist_total - dist_eb;
            const dist_extra_val: usize = @intCast((bitbuf >> dist_cb) & extra_mask[dist_eb]);
            consumed += dist_total;
            const dist: usize = ((dist_entry >> 12) & 0xFFFF) + dist_extra_val;

            if (dist > out_buf.pos) {
                bit_pos_ptr.* = bit_pos;
                return .stop_partial;
            }

            try out_buf.ensureAdditional(length);
            copyMatchSafe(out_buf.buf, out_buf.pos, dist, length);
            out_buf.pos += length;
            bit_pos += consumed;
        }
    }
}

fn decodeRawDeflate(
    out_alloc: std.mem.Allocator,
    scratch_alloc: std.mem.Allocator,
    slab: []u8,
    payload: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    if (payload.len == 0) return error.CorruptStream;

    var out_buf = try OutBuf.init(scratch_alloc, slab, payload.len, max_output_bytes);
    errdefer out_buf.deinit();

    var tables: DecodeTables = undefined;
    var bit_pos: usize = 0;

    while (true) {
        const hdr = readBitsSafe(payload, &bit_pos, 3) orelse {
            if (out_buf.pos > 0) return out_buf.finish(out_alloc);
            return error.CorruptStream;
        };
        const bfinal = (hdr & 1) != 0;
        const btype = hdr >> 1;

        switch (btype) {
            0 => {
                // Stored (uncompressed) block: align to byte boundary.
                const byte_pos = (bit_pos + 7) >> 3;
                if (byte_pos + 4 > payload.len) {
                    if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                    return error.CorruptStream;
                }
                const len = std.mem.readInt(u16, payload[byte_pos..][0..2], .little);
                const nlen = std.mem.readInt(u16, payload[byte_pos + 2 ..][0..2], .little);
                if (len != ~nlen) {
                    if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                    return error.CorruptStream;
                }
                const data_start = byte_pos + 4;
                const avail = payload.len - data_start;
                const to_copy: usize = @min(@as(usize, len), avail);

                if (to_copy > 0) {
                    try out_buf.ensureAdditional(to_copy);
                    @memcpy(out_buf.buf[out_buf.pos..][0..to_copy], payload[data_start..][0..to_copy]);
                    out_buf.pos += to_copy;
                }
                bit_pos = (data_start + to_copy) * 8;

                if (to_copy < len) {
                    // Truncated mid-stored-block: recover cleanly copied prefix.
                    if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                    return error.CorruptStream;
                }
            },
            1 => {
                const fixed_ptr: *const DecodeTables = if (builtin.mode == .ReleaseSmall) blk: {
                    buildFixedTables(&tables);
                    break :blk &tables;
                } else &comptime_fixed_tables;
                const status = try decodeHuffmanBlock(payload, &bit_pos, &out_buf, fixed_ptr);
                if (status == .stop_partial) {
                    if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                    return error.CorruptStream;
                }
            },
            2 => {
                switch (buildDynamicTables(payload, &bit_pos, &tables)) {
                    .ok => {},
                    .truncated, .corrupt => {
                        if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                        return error.CorruptStream;
                    },
                }
                const status = try decodeHuffmanBlock(payload, &bit_pos, &out_buf, &tables);
                if (status == .stop_partial) {
                    if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                    return error.CorruptStream;
                }
            },
            else => {
                // Reserved block type 3.
                if (out_buf.pos > 0) return out_buf.finish(out_alloc);
                return error.CorruptStream;
            },
        }

        if (bfinal) {
            return out_buf.finish(out_alloc);
        }
    }
}

// ============================================================================
// Unit & Differential Tests
// ============================================================================

fn testCompress(
    gpa: std.mem.Allocator,
    plain: []const u8,
    container: std.compress.flate.Container,
    level: std.compress.flate.Compress.Options,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 1024);
    errdefer aw.deinit();
    const win = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(win);
    const comp = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try std.compress.flate.Compress.init(&aw.writer, win, container, level);
    try comp.writer.writeAll(plain);
    try comp.finish();
    var list = aw.toArrayList();
    return list.toOwnedSlice(gpa);
}

test "flate_fast: signature matches filter.FlateDecodeFn" {
    const f: filter.FlateDecodeFn = flateDecodeFast;
    const gpa = std.testing.allocator;
    const empty = try f(gpa, "", 1024);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "flate_fast: stored blocks (single, multi-block, empty stored block)" {
    const gpa = std.testing.allocator;

    // Empty final stored block.
    const empty_stored = [_]u8{ 0x01, 0x00, 0x00, 0xFF, 0xFF };
    const out0 = try flateDecodeFast(gpa, &empty_stored, 1024);
    defer gpa.free(out0);
    try std.testing.expectEqual(@as(usize, 0), out0.len);

    // Two stored blocks chained together.
    const p1 = "First stored block! ";
    const p2 = "Second stored block with more data 0123456789.";
    const multi = [_]u8{
        0x00, p1.len, 0x00, @intCast(~@as(u8, p1.len)), 0xFF,
    } ++ p1.* ++ [_]u8{
        0x01, p2.len, 0x00, @intCast(~@as(u8, p2.len)), 0xFF,
    } ++ p2.*;

    const out = try flateDecodeFast(gpa, &multi, 1024);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(p1 ++ p2, out);
}

test "flate_fast: fixed Huffman block (empty and small payloads)" {
    const gpa = std.testing.allocator;

    // Empty fixed block: bfinal=1, btype=01, EOB=0000000 -> 0x03, 0x00.
    const empty_fixed = [_]u8{ 0x03, 0x00 };
    const out0 = try flateDecodeFast(gpa, &empty_fixed, 1024);
    defer gpa.free(out0);
    try std.testing.expectEqual(@as(usize, 0), out0.len);

    // Small payload with zlib wrapper (triggers fixed Huffman or dynamic).
    const plain = "Hello, fixed Huffman! AAAA BBBB CCCC";
    const z = try testCompress(gpa, plain, .zlib, .default);
    defer gpa.free(z);
    const out = try flateDecodeFast(gpa, z, 1024);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(plain, out);

    // Explicitly hand-crafted fixed Huffman block with literal + match (dist=1, len=5):
    // bfinal=1 (1), btype=1 (01) -> bits: 1, 1, 0 -> 0b011 (3 bits)
    // literal 'A' (65): 8-bit fixed code = 0x30 + 65 = 0x71 = 0b01110001 -> reversed: 0b10001110
    // length 5 (sym 259): 7-bit fixed code = 3 = 0b0000011 -> reversed: 0b1100000
    // dist 1 (sym 0): 5-bit fixed code = 0b00000
    // EOB (sym 256): 7-bit fixed code = 0b0000000
    // Total bits = 3 + 8 + 7 + 5 + 7 = 30 bits -> 4 bytes.
    var bits: u64 = 0;
    var nbits: u6 = 0;
    const push = struct {
        fn f(acc: *u64, nb: *u6, val: u32, width: u6) void {
            acc.* |= @as(u64, val) << nb.*;
            nb.* += width;
        }
    }.f;
    push(&bits, &nbits, 0b011, 3); // final=1, btype=1
    push(&bits, &nbits, 0b10001110, 8); // 'A'
    push(&bits, &nbits, 0b1100000, 7); // len=5 (sym 259)
    push(&bits, &nbits, 0b00000, 5); // dist=1 (sym 0)
    push(&bits, &nbits, 0b0000000, 7); // EOB
    var fixed_stream: [4]u8 = undefined;
    std.mem.writeInt(u32, &fixed_stream, @intCast(bits), .little);

    const out_fixed = try flateDecodeFast(gpa, &fixed_stream, 1024);
    defer gpa.free(out_fixed);
    try std.testing.expectEqualStrings("AAAAAA", out_fixed);
}

test "flate_fast: dynamic Huffman + overlapping matches (dist=1,2,3,4,5,6,7,8,16,32) + long subtable codes" {
    const gpa = std.testing.allocator;

    // Craft payload exercising every overlap distance (1..16, 32) and skewed byte frequencies
    // (to force long Huffman codes > 10 bits into subtables!).
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(gpa);

    // Repeating patterns of period 1, 2, 3, 4, 5, 6, 7, 8, 16, 32.
    const periods = [_]usize{ 1, 2, 3, 4, 5, 6, 7, 8, 16, 32 };
    for (periods) |p| {
        var pat: [32]u8 = undefined;
        for (0..p) |j| pat[j] = @intCast('A' + ((p * 7 + j) % 26));
        for (0..400) |k| {
            try plain.append(gpa, pat[k % p]);
        }
        try plain.append(gpa, '|');
    }

    // Add strongly skewed byte distribution to produce 11..15 bit Huffman codes (subtables!).
    var freq: usize = 1;
    var sym: usize = 0;
    while (sym < 256) : (sym += 1) {
        const copies = if (sym < 16) freq else 1;
        for (0..copies) |_| {
            try plain.append(gpa, @intCast(sym));
        }
        if (sym < 12) freq = @min(freq * 2, 2048);
    }

    // Add realistic PDF content stream text.
    for (0..200) |i| {
        var line_buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "BT /F{d} 10.5 Tf 1 0 0 1 72 {d} Tm (Line {d} of PDF content) Tj ET\n", .{ i % 5, 700 - (i % 600), i }) catch unreachable;
        try plain.appendSlice(gpa, line);
    }

    const compressed = try testCompress(gpa, plain.items, .zlib, .default);
    defer gpa.free(compressed);

    const out_fast = try flateDecodeFast(gpa, compressed, 4 * 1024 * 1024);
    defer gpa.free(out_fast);

    try std.testing.expectEqualSlices(u8, plain.items, out_fast);

    // Also test with reusable slab (fits in slab AND spills over slab).
    var small_slab: [1024]u8 = undefined;
    const out_spill = try flateDecodeFastWithSlab(gpa, gpa, &small_slab, compressed, 4 * 1024 * 1024);
    defer gpa.free(out_spill);
    try std.testing.expectEqualSlices(u8, plain.items, out_spill);

    const big_slab = try gpa.alloc(u8, plain.items.len + 1024);
    defer gpa.free(big_slab);
    const out_slab = try flateDecodeFastWithSlab(gpa, gpa, big_slab, compressed, 4 * 1024 * 1024);
    defer gpa.free(out_slab);
    try std.testing.expectEqualSlices(u8, plain.items, out_slab);
}

test "flate_fast: zlib tolerance (corrupt Adler-32, missing footer, trailing garbage, FDICT, raw)" {
    const gpa = std.testing.allocator;
    const plain = "Wild PDF FlateDecode tolerance test! Repeating repeating repeating 1234567890.";
    const z = try testCompress(gpa, plain, .zlib, .default);
    defer gpa.free(z);

    // 1. Corrupt Adler-32.
    var bad_adler = try gpa.dupe(u8, z);
    defer gpa.free(bad_adler);
    bad_adler[bad_adler.len - 1] ^= 0xFF;
    bad_adler[bad_adler.len - 2] ^= 0x55;
    const out1 = try flateDecodeFast(gpa, bad_adler, 1024);
    defer gpa.free(out1);
    try std.testing.expectEqualStrings(plain, out1);

    // 2. Missing Adler-32.
    const out2 = try flateDecodeFast(gpa, z[0 .. z.len - 4], 1024);
    defer gpa.free(out2);
    try std.testing.expectEqualStrings(plain, out2);

    // 3. Trailing garbage.
    var junk = try gpa.alloc(u8, z.len + 9);
    defer gpa.free(junk);
    @memcpy(junk[0..z.len], z);
    @memcpy(junk[z.len..], "GARBAGE\r\n");
    const out3 = try flateDecodeFast(gpa, junk, 1024);
    defer gpa.free(out3);
    try std.testing.expectEqualStrings(plain, out3);

    // 4. Raw deflate without zlib header.
    const raw = try testCompress(gpa, plain, .raw, .default);
    defer gpa.free(raw);
    const out4 = try flateDecodeFast(gpa, raw, 1024);
    defer gpa.free(out4);
    try std.testing.expectEqualStrings(plain, out4);

    // 5. Zlib with FDICT flag set (skips 4-byte DICTID).
    var with_fdict = try gpa.alloc(u8, 6 + raw.len);
    defer gpa.free(with_fdict);
    with_fdict[0] = 0x78;
    with_fdict[1] = 0x20;
    @memcpy(with_fdict[2..6], &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF });
    @memcpy(with_fdict[6..], raw);
    const out5 = try flateDecodeFast(gpa, with_fdict, 1024);
    defer gpa.free(out5);
    try std.testing.expectEqualStrings(plain, out5);
}

test "flate_fast: decompression bomb cap and exact boundary" {
    const gpa = std.testing.allocator;
    const bomb_plain = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(bomb_plain);
    @memset(bomb_plain, 0);

    const compressed = try testCompress(gpa, bomb_plain, .zlib, .default);
    defer gpa.free(compressed);

    try std.testing.expectError(error.StreamTooLarge, flateDecodeFast(gpa, compressed, 4096));
    try std.testing.expectError(error.StreamTooLarge, flateDecodeFast(gpa, compressed, 0));
    try std.testing.expectError(error.StreamTooLarge, flateDecodeFast(gpa, compressed, 256 * 1024 - 1));

    const exact = try flateDecodeFast(gpa, compressed, 256 * 1024);
    defer gpa.free(exact);
    try std.testing.expectEqual(bomb_plain.len, exact.len);
}

test "flate_fast: truncated dynamic, stored, and random fuzz streams never panic" {
    const gpa = std.testing.allocator;

    // 1. Dynamic Huffman stream truncated at every byte offset.
    var dynamic_plain: std.ArrayList(u8) = .empty;
    defer dynamic_plain.deinit(gpa);
    for (0..64) |i| {
        try dynamic_plain.appendSlice(gpa, "The quick brown fox jumps over the lazy dog! ");
        try dynamic_plain.append(gpa, @intCast('0' + (i % 10)));
        try dynamic_plain.append(gpa, '\n');
    }
    const zlib_dyn = try testCompress(gpa, dynamic_plain.items, .zlib, .default);
    defer gpa.free(zlib_dyn);

    var recovered_partial = false;
    for (1..zlib_dyn.len) |cut| {
        const res = flateDecodeFast(gpa, zlib_dyn[0..cut], 1024 * 1024);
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

    // 2. Stored block truncated at every byte offset.
    const stored_payload = "Stored block payload 0123456789abcdef!";
    var stored_stream = [_]u8{
        0x01,
        @intCast(stored_payload.len),
        0x00,
        @intCast(~@as(u8, @intCast(stored_payload.len))),
        0xFF,
    } ++ stored_payload.*;
    for (1..stored_stream.len) |cut| {
        const res = flateDecodeFast(gpa, stored_stream[0..cut], 1024);
        if (res) |out| {
            defer gpa.free(out);
            try std.testing.expect(out.len <= stored_payload.len);
            try std.testing.expectEqualSlices(u8, stored_payload[0..out.len], out);
        } else |err| {
            try std.testing.expectEqual(error.CorruptStream, err);
        }
    }

    // 3. Deterministic pseudo-random fuzz inputs (both raw and 0x78 0x9C prefixed).
    var prng = std.Random.DefaultPrng.init(0x5EED_F1A7_E001);
    const rand = prng.random();
    var fuzz_buf: [256]u8 = undefined;
    for (0..500) |iter| {
        const n = (iter % 255) + 1;
        rand.bytes(fuzz_buf[0..n]);
        if (iter % 3 == 0 and n >= 2) {
            fuzz_buf[0] = 0x78;
            fuzz_buf[1] = 0x9C;
        }
        const res = flateDecodeFast(gpa, fuzz_buf[0..n], 64 * 1024);
        if (res) |out| {
            gpa.free(out);
        } else |err| {
            try std.testing.expect(err == error.CorruptStream or err == error.StreamTooLarge);
        }
    }
}

test "flate_fast: ArenaAllocator and WithScratch zero-leak checks" {
    const gpa = std.testing.allocator;
    const plain = "BT /F1 12 Tf (Hello Arena Scratch) Tj ET";
    const compressed = try testCompress(gpa, plain, .zlib, .default);
    defer gpa.free(compressed);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    for (0..100) |_| {
        const out = try flateDecodeFastWithScratch(arena.allocator(), gpa, compressed, 64 * 1024);
        try std.testing.expectEqualStrings(plain, out);
    }
}
