const std = @import("std");
const filter = @import("filter.zig");

pub const Error = filter.Error;

inline fn isPdfWhitespace(b: u8) bool {
    return switch (b) {
        0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20 => true,
        else => false,
    };
}

inline fn hexDigit(b: u8) ?u4 {
    return switch (b) {
        '0'...'9' => @intCast(b - '0'),
        'A'...'F' => @intCast(b - 'A' + 10),
        'a'...'f' => @intCast(b - 'a' + 10),
        else => null,
    };
}

pub fn decodeHex(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var high: ?u4 = null;
    for (input) |b| {
        if (isPdfWhitespace(b)) continue;
        if (b == '>') break;
        const nibble = hexDigit(b) orelse return error.CorruptStream;
        if (high) |hi| {
            if (out.items.len >= max_output_bytes) return error.StreamTooLarge;
            try out.append(gpa, (@as(u8, hi) << 4) | @as(u8, nibble));
            high = null;
        } else {
            high = nibble;
        }
    }

    if (high) |hi| {
        if (out.items.len >= max_output_bytes) return error.StreamTooLarge;
        try out.append(gpa, @as(u8, hi) << 4);
    }

    return out.toOwnedSlice(gpa);
}

pub fn decode85(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var group: [5]u8 = undefined;
    var count: usize = 0;

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const b = input[i];
        if (isPdfWhitespace(b)) continue;

        if (b == '~') {
            // ISO 32000-1 §7.4.3: EOD marker is the contiguous two-byte sequence '~>'.
            if (i + 1 >= input.len or input[i + 1] != '>') return error.CorruptStream;
            break;
        }

        if (b == 'z') {
            if (count != 0) return error.CorruptStream;
            if (4 > max_output_bytes - out.items.len) return error.StreamTooLarge;
            try out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0 });
            continue;
        }

        if (b < '!' or b > 'u') return error.CorruptStream;
        group[count] = b - '!';
        count += 1;

        if (count == 5) {
            const val = computeBase85Value(group);
            if (val > std.math.maxInt(u32)) return error.CorruptStream;
            if (4 > max_output_bytes - out.items.len) return error.StreamTooLarge;
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, @intCast(val), .big);
            try out.appendSlice(gpa, &bytes);
            count = 0;
        }
    }

    if (count == 1) return error.CorruptStream;
    if (count > 1) {
        for (count..5) |k| group[k] = 84; // Pad with 'u' (84) per ISO 32000-1 §7.4.3.
        const val = computeBase85Value(group);
        if (val > std.math.maxInt(u32)) return error.CorruptStream;
        const emit_len = count - 1;
        if (emit_len > max_output_bytes - out.items.len) return error.StreamTooLarge;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @intCast(val), .big);
        try out.appendSlice(gpa, bytes[0..emit_len]);
    }

    return out.toOwnedSlice(gpa);
}

inline fn computeBase85Value(group: [5]u8) u64 {
    var acc: u64 = 0;
    for (group) |digit| {
        acc = acc * 85 + @as(u64, digit);
    }
    return acc;
}

test "decode85 requires contiguous ~> EOD marker" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.CorruptStream, decode85(gpa, "9jqo^~ >", 1024));
    try std.testing.expectError(error.CorruptStream, decode85(gpa, "9jqo^~\n>", 1024));
    try std.testing.expectError(error.CorruptStream, decode85(gpa, "9jqo^~x", 1024));
    try std.testing.expectError(error.CorruptStream, decode85(gpa, "9jqo^~", 1024));
}
