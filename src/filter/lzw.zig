const std = @import("std");
const filter = @import("filter.zig");

pub const Error = filter.Error;

const max_table_size = 4096;
const clear_code: u16 = 256;
const eod_code: u16 = 257;
const first_dynamic_code: u16 = 258;
const no_prefix: u16 = 0xFFFF;

const Entry = struct {
    prefix: u16,
    length: u16,
    suffix: u8,
    first: u8,
};

const BitReaderMsb = struct {
    input: []const u8,
    pos: usize = 0,
    acc: u32 = 0,
    bits: u6 = 0,

    fn readCode(self: *BitReaderMsb, width: u4) ?u16 {
        while (self.bits < width) {
            if (self.pos >= self.input.len) return null;
            self.acc = (self.acc << 8) | @as(u32, self.input[self.pos]);
            self.pos += 1;
            self.bits += 8;
        }
        self.bits -= width;
        const mask: u32 = (@as(u32, 1) << width) - 1;
        return @intCast((self.acc >> @intCast(self.bits)) & mask);
    }
};

pub fn decode(
    gpa: std.mem.Allocator,
    input: []const u8,
    early_change: u8,
    max_output_bytes: usize,
) Error![]u8 {
    if (early_change > 1) return error.InvalidDecodeParms;
    if (input.len == 0) return try gpa.alloc(u8, 0);

    const table = try gpa.alloc(Entry, max_table_size);
    defer gpa.free(table);

    for (0..256) |i| {
        const b: u8 = @intCast(i);
        table[i] = .{
            .prefix = no_prefix,
            .length = 1,
            .suffix = b,
            .first = b,
        };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var br: BitReaderMsb = .{ .input = input };
    var code_bits: u4 = 9;
    var next_code: u16 = first_dynamic_code;
    var prev_code: ?u16 = null;

    while (br.readCode(code_bits)) |code| {
        if (code == clear_code) {
            code_bits = 9;
            next_code = first_dynamic_code;
            prev_code = null;
            continue;
        }
        if (code == eod_code) {
            break;
        }

        if (prev_code == null) {
            if (code >= 256) return error.CorruptStream;
            if (1 > max_output_bytes - out.items.len) return error.StreamTooLarge;
            try out.append(gpa, @intCast(code));
            prev_code = code;
            continue;
        }

        const prev = prev_code.?;
        var first_byte: u8 = undefined;

        if (code < next_code) {
            const entry = table[code];
            const len: usize = entry.length;
            if (len > max_output_bytes - out.items.len) return error.StreamTooLarge;
            const dest = try out.addManyAsSlice(gpa, len);
            writeChain(table, code, dest);
            first_byte = entry.first;
        } else if (code == next_code) {
            const prev_entry = table[prev];
            const len: usize = @as(usize, prev_entry.length) + 1;
            if (len > max_output_bytes - out.items.len) return error.StreamTooLarge;
            const dest = try out.addManyAsSlice(gpa, len);
            first_byte = prev_entry.first;
            dest[len - 1] = first_byte;
            writeChain(table, prev, dest[0 .. len - 1]);
        } else {
            return error.CorruptStream;
        }

        if (next_code < max_table_size) {
            const prev_entry = table[prev];
            table[next_code] = .{
                .prefix = prev,
                .length = prev_entry.length + 1,
                .suffix = first_byte,
                .first = prev_entry.first,
            };
            next_code += 1;
            if (code_bits < 12 and next_code + @as(u16, early_change) == (@as(u16, 1) << code_bits)) {
                code_bits += 1;
            }
        }

        prev_code = code;
    }

    return out.toOwnedSlice(gpa);
}

fn writeChain(table: []const Entry, start_code: u16, dest: []u8) void {
    var code = start_code;
    var idx = dest.len;
    while (idx > 0) {
        idx -= 1;
        const entry = table[code];
        dest[idx] = entry.suffix;
        code = entry.prefix;
    }
}
