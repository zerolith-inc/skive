const std = @import("std");
const filter = @import("filter.zig");

pub const Error = filter.Error;

pub fn decode(
    gpa: std.mem.Allocator,
    input: []const u8,
    max_output_bytes: usize,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var i: usize = 0;
    while (i < input.len) {
        const ctrl = input[i];
        i += 1;

        if (ctrl == 128) {
            break; // EOD
        } else if (ctrl < 128) {
            const count: usize = @as(usize, ctrl) + 1;
            if (i + count > input.len) return error.CorruptStream;
            if (count > max_output_bytes - out.items.len) return error.StreamTooLarge;
            try out.appendSlice(gpa, input[i .. i + count]);
            i += count;
        } else {
            if (i >= input.len) return error.CorruptStream;
            const count: usize = 257 - @as(usize, ctrl);
            const byte = input[i];
            i += 1;
            if (count > max_output_bytes - out.items.len) return error.StreamTooLarge;
            try out.appendNTimes(gpa, byte, count);
        }
    }

    return out.toOwnedSlice(gpa);
}
