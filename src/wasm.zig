const skive = @import("skive");

export fn skive_parse_header(ptr: [*]const u8, len: usize) i32 {
    const ver = skive.parseHeader(ptr[0..len]) catch return -1;
    return @as(i32, ver.major) * 10 + @as(i32, ver.minor);
}
