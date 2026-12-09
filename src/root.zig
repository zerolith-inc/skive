const std = @import("std");

pub const Version = struct {
    major: u8,
    minor: u8,
};

pub const HeaderError = error{
    MissingHeader,
    InvalidVersion,
};

pub fn parseHeader(bytes: []const u8) HeaderError!Version {
    const scan_len = @min(bytes.len, 1024);
    const prefix = "%PDF-";
    const start = std.mem.indexOf(u8, bytes[0..scan_len], prefix) orelse return error.MissingHeader;
    const ver_start = start + prefix.len;
    if (ver_start + 3 > bytes.len) return error.InvalidVersion;

    const major = bytes[ver_start];
    const dot = bytes[ver_start + 1];
    const minor = bytes[ver_start + 2];
    if (dot != '.' or major < '0' or major > '9' or minor < '0' or minor > '9') {
        return error.InvalidVersion;
    }

    return .{
        .major = major - '0',
        .minor = minor - '0',
    };
}

test "parseHeader parses valid header" {
    const ver = try parseHeader("%PDF-1.7\n");
    try std.testing.expectEqual(@as(u8, 1), ver.major);
    try std.testing.expectEqual(@as(u8, 7), ver.minor);
}

test "parseHeader accepts leading garbage within first 1024 bytes" {
    const ver = try parseHeader("junk%PDF-2.0\r\n");
    try std.testing.expectEqual(@as(u8, 2), ver.major);
    try std.testing.expectEqual(@as(u8, 0), ver.minor);
}

test "parseHeader rejects missing or malformed header" {
    try std.testing.expectError(error.MissingHeader, parseHeader("not a pdf"));
    try std.testing.expectError(error.InvalidVersion, parseHeader("%PDF-1x7"));
}
