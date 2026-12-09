const std = @import("std");
const flate = std.compress.flate;
const filter = @import("filter.zig");

pub const Error = filter.Error;

const PaddedReader = struct {
    src: []const u8,
    src_pos: usize = 0,
    pad_sent: usize = 0,
    reader: std.Io.Reader,

    // 4 trailing zero bytes keep std.compress.flate.Decompress on its u32 peek path
    // throughout all of `src`, and returning `error.ReadFailed` past padding prevents
    // Zig 0.16 stdlib `peekBitsEnding`/`tossBitsShort` from ever running (which has
    // an integer underflow panic on truncated dynamic blocks). Exact bit consumption
    // is tracked against `src.len * 8`.
    const pad_total: usize = 4;

    fn init(src: []const u8, buf: []u8) PaddedReader {
        return .{
            .src = src,
            .reader = .{
                .vtable = &.{ .stream = stream },
                .buffer = buf,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn bytesConsumed(self: *const PaddedReader) usize {
        return (self.src_pos + self.pad_sent) - self.reader.bufferedLen();
    }

    fn bitsConsumed(self: *const PaddedReader, decomp: *const flate.Decompress) u64 {
        return @as(u64, self.bytesConsumed()) * 8 + @as(u64, decomp.consumed_bits);
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *PaddedReader = @alignCast(@fieldParentPtr("reader", r));
        const max_n = @intFromEnum(limit);
        if (max_n == 0) return 0;

        if (self.src_pos < self.src.len) {
            const n = @min(max_n, self.src.len - self.src_pos);
            try w.writeAll(self.src[self.src_pos..][0..n]);
            self.src_pos += n;
            return n;
        }
        if (self.pad_sent < pad_total) {
            const zeros = [_]u8{0} ** pad_total;
            const n = @min(max_n, pad_total - self.pad_sent);
            try w.writeAll(zeros[0..n]);
            self.pad_sent += n;
            return n;
        }
        return error.ReadFailed;
    }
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

/// Tolerant FlateDecode backed by Zig 0.16 `std.compress.flate.Decompress`.
///
/// Strips valid zlib headers (including optional 4-byte FDICT) and decodes raw
/// deflate so missing/corrupted Adler-32 footers or trailing garbage never fail.
/// Falls back to raw deflate when no valid zlib header is present, recovers cleanly
/// decoded partial output on truncated streams, and enforces `max_output_bytes`.
pub fn flateDecodeStd(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    if (input.len == 0) {
        return try gpa.alloc(u8, 0);
    }

    if (parseZlibHeader(input)) |header_len| {
        const payload = input[header_len..];
        if (payload.len > 0) {
            if (decodeRawDeflate(gpa, payload, max_output_bytes)) |decoded| {
                return decoded;
            } else |err| switch (err) {
                error.StreamTooLarge => return error.StreamTooLarge,
                error.OutOfMemory => return error.OutOfMemory,
                error.CorruptStream => {},
                else => return err,
            }
        }
    }

    return decodeRawDeflate(gpa, input, max_output_bytes);
}

fn decodeRawDeflate(
    gpa: std.mem.Allocator,
    payload: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    if (payload.len == 0) return error.CorruptStream;

    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);

    var in_buf: [1024]u8 = undefined;
    var padded = PaddedReader.init(payload, &in_buf);
    var decompress: flate.Decompress = .init(&padded.reader, .raw, window);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var hit_error = false;
    while (true) {
        const avail = decompress.reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                const partial = decompress.reader.buffered();
                if (partial.len > 0) {
                    if (partial.len > max_output_bytes - out.items.len) {
                        return error.StreamTooLarge;
                    }
                    try out.appendSlice(gpa, partial);
                    decompress.reader.toss(partial.len);
                }
                hit_error = true;
                break;
            },
        };
        if (avail.len > max_output_bytes - out.items.len) {
            return error.StreamTooLarge;
        }
        try out.appendSlice(gpa, avail);
        decompress.reader.toss(avail.len);
    }

    const payload_bits: u64 = @as(u64, payload.len) * 8;
    const bits_used = padded.bitsConsumed(&decompress);

    // Fast path: clean end-of-block strictly within `payload`.
    if (!hit_error and bits_used <= payload_bits) {
        return out.toOwnedSlice(gpa);
    }

    // Immediate failure with zero output and no padding overrun: definitely corrupt.
    if (hit_error and bits_used <= payload_bits and out.items.len == 0) {
        return error.CorruptStream;
    }

    // Stream was truncated (crossed into padding) or errored after partial decode.
    // Re-decode step-by-step to keep only bytes cleanly decoded strictly within `payload`.
    out.deinit(gpa);
    out = .empty;
    return decodeTruncatedExact(gpa, payload, max_output_bytes);
}

fn decodeTruncatedExact(
    gpa: std.mem.Allocator,
    payload: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    var in_buf: [1024]u8 = undefined;
    var padded = PaddedReader.init(payload, &in_buf);
    var decompress: flate.Decompress = .init(&padded.reader, .raw, &.{});

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    const payload_bits: u64 = @as(u64, payload.len) * 8;
    var safe_len: usize = 0;

    while (true) {
        const before_end = aw.writer.end;
        const n1 = decompress.reader.stream(&aw.writer, .limited(1)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => break,
            error.WriteFailed => return error.OutOfMemory,
        };
        if (n1 == 0) {
            if (decompress.state == .end) break;
            // Match token longer than 1 byte (up to 258 bytes): allow one match step.
            const n2 = decompress.reader.stream(&aw.writer, .limited(258)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => break,
                error.WriteFailed => return error.OutOfMemory,
            };
            if (n2 == 0) break;
        }

        if (padded.bitsConsumed(&decompress) > payload_bits) {
            // Reached into padding bytes; discard bytes produced from this step.
            aw.writer.end = before_end;
            break;
        }

        if (aw.writer.end > max_output_bytes) {
            return error.StreamTooLarge;
        }
        safe_len = aw.writer.end;
    }

    if (safe_len == 0) return error.CorruptStream;
    aw.writer.end = safe_len;
    var list = aw.toArrayList();
    errdefer list.deinit(gpa);
    return list.toOwnedSlice(gpa);
}
