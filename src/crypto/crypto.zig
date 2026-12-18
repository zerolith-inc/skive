//! Pure-Zig PDF Standard Security Handler (ISO 32000-1 & ISO 32000-2, Revisions R2-R6).
//!
//! Zero C dependencies, zero OS/filesystem/`std.Io` instance dependencies,
//! and compatible with `wasm32-freestanding`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

/// Crypt filter cipher method (`/CFM` in `/Encrypt` `/CF` dictionary).
pub const CipherMethod = enum {
    none,
    v2_rc4,
    aes_v2_128,
    aes_v3_256,
};

/// Core-independent parameters extracted from a PDF `/Encrypt` dictionary and trailer `/ID`.
pub const EncryptParams = struct {
    v: u32,
    r: u32,
    key_length_bits: u32,
    p: i32,
    encrypt_metadata: bool = true,
    o: []const u8,
    u: []const u8,
    oe: []const u8 = "",
    ue: []const u8 = "",
    perms: []const u8 = "",
    file_id: []const u8 = "",
    stm_cfm: CipherMethod = .v2_rc4,
    str_cfm: CipherMethod = .v2_rc4,
};

pub const CryptoError = error{
    InvalidPassword,
    UnsupportedEncryption,
    InvalidEncryptParams,
};

/// Standard 32-byte PDF password padding string (ISO 32000-1, Algorithm 2).
const standard_padding = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41,
    0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80,
    0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

const aes_salt = [4]u8{ 0x73, 0x41, 0x6C, 0x54 }; // "sAlT"
const zero_iv = [_]u8{0} ** 16;

/// Immutable decryption context shared lock-free across page workers.
pub const DecryptContext = struct {
    file_key: [32]u8,
    key_len: u8,
    r: u32,
    encrypt_metadata: bool,
    stm_cfm: CipherMethod,
    str_cfm: CipherMethod,

    /// Authenticates `password` (user or owner; pass `""` for permission-locked PDFs)
    /// and derives the document's file encryption key for Standard Security Handler R2-R6.
    pub fn init(params: EncryptParams, password: []const u8) CryptoError!DecryptContext {
        const key_len = try validateParams(params);
        var file_key = [_]u8{0} ** 32;

        switch (params.r) {
            2, 3, 4 => try authenticateR2R4(params, key_len, password, &file_key),
            5 => try authenticateR5(params, password, &file_key),
            6 => try authenticateR6(params, password, &file_key),
            else => return error.UnsupportedEncryption,
        }

        return .{
            .file_key = file_key,
            .key_len = key_len,
            .r = params.r,
            .encrypt_metadata = params.encrypt_metadata,
            .stm_cfm = params.stm_cfm,
            .str_cfm = params.str_cfm,
        };
    }

    pub fn fileKey(self: *const DecryptContext) []const u8 {
        return self.file_key[0..self.key_len];
    }

    /// Decrypts a PDF string belonging to indirect object `(obj_num, gen_num)`.
    /// Always returns an allocator-owned slice (caller frees with `gpa.free`).
    pub fn decryptString(
        self: *const DecryptContext,
        gpa: Allocator,
        obj_num: u32,
        gen_num: u16,
        ciphertext: []const u8,
    ) Allocator.Error![]u8 {
        return self.decryptObject(gpa, obj_num, gen_num, self.str_cfm, ciphertext);
    }

    /// Decrypts a PDF stream belonging to indirect object `(obj_num, gen_num)`.
    /// Pass `cfm_override = .none` for `/Crypt` `/Identity` filters or unencrypted metadata streams.
    /// Always returns an allocator-owned slice (caller frees with `gpa.free`).
    pub fn decryptStream(
        self: *const DecryptContext,
        gpa: Allocator,
        obj_num: u32,
        gen_num: u16,
        cfm_override: ?CipherMethod,
        ciphertext: []const u8,
    ) Allocator.Error![]u8 {
        const cfm = cfm_override orelse self.stm_cfm;
        return self.decryptObject(gpa, obj_num, gen_num, cfm, ciphertext);
    }

    fn decryptObject(
        self: *const DecryptContext,
        gpa: Allocator,
        obj_num: u32,
        gen_num: u16,
        cfm: CipherMethod,
        ciphertext: []const u8,
    ) Allocator.Error![]u8 {
        if (ciphertext.len == 0) {
            return gpa.alloc(u8, 0);
        }

        return switch (cfm) {
            .none => gpa.dupe(u8, ciphertext),
            .v2_rc4 => {
                const derived = deriveObjectKey(self.fileKey(), obj_num, gen_num, false);
                const out = try gpa.alloc(u8, ciphertext.len);
                rc4Xor(derived.key[0..derived.len], ciphertext, out);
                return out;
            },
            .aes_v2_128 => {
                const derived = deriveObjectKey(self.fileKey(), obj_num, gen_num, true);
                return decryptAesObject(Aes128, gpa, derived.key, ciphertext);
            },
            .aes_v3_256 => {
                return decryptAesObject(Aes256, gpa, self.file_key, ciphertext);
            },
        };
    }
};

fn validateParams(params: EncryptParams) CryptoError!u8 {
    switch (params.r) {
        2, 3, 4 => {
            if (params.v != 1 and params.v != 2 and params.v != 4) {
                return error.UnsupportedEncryption;
            }
            if (params.v == 4 and params.r != 4) {
                return error.InvalidEncryptParams;
            }
            // ISO 32000-1 Table 20: V=1 is unconditionally 40 bits (even when R=3);
            // omitted /Length (key_length_bits == 0) defaults to 40 bits for V=2 and 128 bits for V=4.
            const bits: u32 = if (params.v == 1)
                40
            else if (params.key_length_bits == 0)
                (if (params.v == 4) @as(u32, 128) else @as(u32, 40))
            else
                params.key_length_bits;

            if (bits < 40 or bits > 128 or (bits % 8) != 0) {
                return error.InvalidEncryptParams;
            }
            const min_u: usize = if (params.r == 2) 32 else 16;
            if (params.o.len < 32 or params.u.len < min_u) {
                return error.InvalidEncryptParams;
            }
            return @intCast(bits / 8);
        },
        5, 6 => {
            if (params.v != 5) {
                return error.UnsupportedEncryption;
            }
            // ISO 32000-2 Table 20: V=5 (R=5/R=6, AES-256) unconditionally uses 256-bit keys;
            // ignore any stale top-level /Length != 256 left by PDF writers.
            if (params.u.len < 48 or params.ue.len < 32) {
                return error.InvalidEncryptParams;
            }
            return 32;
        },
        else => return error.UnsupportedEncryption,
    }
}

fn padPassword(password: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    const copy_len = @min(password.len, 32);
    @memcpy(out[0..copy_len], password[0..copy_len]);
    if (copy_len < 32) {
        @memcpy(out[copy_len..32], standard_padding[0 .. 32 - copy_len]);
    }
    return out;
}

/// ISO 32000-1 Algorithm 2: Computing an encryption key (R2, R3, R4).
fn deriveFileKeyR2R4(params: EncryptParams, key_len: u8, padded_pw: [32]u8) [16]u8 {
    var md5 = Md5.init(.{});
    md5.update(&padded_pw);
    md5.update(params.o[0..32]);

    var p_le: [4]u8 = undefined;
    std.mem.writeInt(u32, &p_le, @bitCast(params.p), .little);
    md5.update(&p_le);

    md5.update(params.file_id);

    if (params.r >= 4 and !params.encrypt_metadata) {
        md5.update(&[4]u8{ 0xFF, 0xFF, 0xFF, 0xFF });
    }

    var digest: [16]u8 = undefined;
    md5.final(&digest);

    if (params.r >= 3) {
        for (0..50) |_| {
            Md5.hash(digest[0..key_len], &digest, .{});
        }
    }

    return digest;
}

/// ISO 32000-1 Algorithms 4, 5, 6: Authenticate user password for R2, R3, R4.
fn tryUserPasswordR2R4(params: EncryptParams, key_len: u8, padded_pw: [32]u8, out_key: *[32]u8) bool {
    const digest = deriveFileKeyR2R4(params, key_len, padded_pw);
    const key = digest[0..key_len];

    if (params.r == 2) {
        var computed: [32]u8 = undefined;
        rc4Xor(key, &standard_padding, &computed);
        if (std.crypto.timing_safe.eql([32]u8, computed, params.u[0..32].*)) {
            @memcpy(out_key[0..key_len], key);
            return true;
        }
        return false;
    }

    // R3 and R4 (Algorithm 5)
    var md5 = Md5.init(.{});
    md5.update(&standard_padding);
    md5.update(params.file_id);
    var hash: [16]u8 = undefined;
    md5.final(&hash);

    rc4Xor(key, &hash, &hash);

    var iter_key: [16]u8 = undefined;
    for (1..20) |i| {
        const mask: u8 = @intCast(i);
        for (0..key_len) |j| {
            iter_key[j] = key[j] ^ mask;
        }
        rc4Xor(iter_key[0..key_len], &hash, &hash);
    }

    if (std.crypto.timing_safe.eql([16]u8, hash, params.u[0..16].*)) {
        @memcpy(out_key[0..key_len], key);
        return true;
    }
    return false;
}

/// ISO 32000-1 Algorithms 6 & 7: Try user password first, then recover user password via owner password.
fn authenticateR2R4(params: EncryptParams, key_len: u8, password: []const u8, out_key: *[32]u8) CryptoError!void {
    const padded = padPassword(password);
    if (tryUserPasswordR2R4(params, key_len, padded, out_key)) {
        return;
    }

    // Algorithm 7: Owner password authentication
    var owner_hash: [16]u8 = undefined;
    Md5.hash(&padded, &owner_hash, .{});
    if (params.r >= 3) {
        for (0..50) |_| {
            Md5.hash(&owner_hash, &owner_hash, .{});
        }
    }
    const owner_key = owner_hash[0..key_len];

    var recovered_user: [32]u8 = params.o[0..32].*;
    if (params.r == 2) {
        rc4Xor(owner_key, &recovered_user, &recovered_user);
    } else {
        var iter_key: [16]u8 = undefined;
        var i: usize = 20;
        while (i > 0) {
            i -= 1;
            const mask: u8 = @intCast(i);
            for (0..key_len) |j| {
                iter_key[j] = owner_key[j] ^ mask;
            }
            rc4Xor(iter_key[0..key_len], &recovered_user, &recovered_user);
        }
    }

    if (tryUserPasswordR2R4(params, key_len, recovered_user, out_key)) {
        return;
    }

    return error.InvalidPassword;
}

/// Adobe Extension Level 3 (V=5, R=5): SHA-256 validation and AES-256-CBC key unwrap.
fn authenticateR5(params: EncryptParams, password: []const u8, out_key: *[32]u8) CryptoError!void {
    const pw = password[0..@min(password.len, 127)];

    // User password check
    var u_val: [32]u8 = undefined;
    {
        var h = Sha256.init(.{});
        h.update(pw);
        h.update(params.u[32..40]);
        h.final(&u_val);
    }
    if (std.crypto.timing_safe.eql([32]u8, u_val, params.u[0..32].*)) {
        var wrap_key: [32]u8 = undefined;
        var h = Sha256.init(.{});
        h.update(pw);
        h.update(params.u[40..48]);
        h.final(&wrap_key);
        aesCbcDecryptBlocks(Aes256, wrap_key, zero_iv, params.ue[0..32], out_key);
        return;
    }

    // Owner password check
    if (params.o.len >= 48 and params.oe.len >= 32) {
        var o_val: [32]u8 = undefined;
        {
            var h = Sha256.init(.{});
            h.update(pw);
            h.update(params.o[32..40]);
            h.update(params.u[0..48]);
            h.final(&o_val);
        }
        if (std.crypto.timing_safe.eql([32]u8, o_val, params.o[0..32].*)) {
            var wrap_key: [32]u8 = undefined;
            var h = Sha256.init(.{});
            h.update(pw);
            h.update(params.o[40..48]);
            h.update(params.u[0..48]);
            h.final(&wrap_key);
            aesCbcDecryptBlocks(Aes256, wrap_key, zero_iv, params.oe[0..32], out_key);
            return;
        }
    }

    return error.InvalidPassword;
}

/// ISO 32000-2 §7.6.4.3.3 Algorithm 2.A: R6 authentication and AES-256-CBC key unwrap.
fn authenticateR6(params: EncryptParams, password: []const u8, out_key: *[32]u8) CryptoError!void {
    const pw = password[0..@min(password.len, 127)];

    // User password check
    const u_val = computeHash2B(pw, params.u[32..40], "");
    if (std.crypto.timing_safe.eql([32]u8, u_val, params.u[0..32].*)) {
        const wrap_key = computeHash2B(pw, params.u[40..48], "");
        aesCbcDecryptBlocks(Aes256, wrap_key, zero_iv, params.ue[0..32], out_key);
        return;
    }

    // Owner password check
    if (params.o.len >= 48 and params.oe.len >= 32) {
        const o_val = computeHash2B(pw, params.o[32..40], params.u[0..48]);
        if (std.crypto.timing_safe.eql([32]u8, o_val, params.o[0..32].*)) {
            const wrap_key = computeHash2B(pw, params.o[40..48], params.u[0..48]);
            aesCbcDecryptBlocks(Aes256, wrap_key, zero_iv, params.oe[0..32], out_key);
            return;
        }
    }

    return error.InvalidPassword;
}

/// ISO 32000-2 §7.6.4.3.4 Algorithm 2.B: Iterative SHA-256/384/512 + AES-128-CBC hash.
fn computeHash2B(pw: []const u8, salt: *const [8]u8, udata: []const u8) [32]u8 {
    var k_buf: [64]u8 = undefined;
    var k_len: usize = 32;

    {
        var h = Sha256.init(.{});
        h.update(pw);
        h.update(salt);
        h.update(udata);
        h.final(k_buf[0..32]);
    }

    // Max single chunk: 127 (pw) + 64 (SHA-512) + 48 (U) = 239 bytes; 64 reps = 15,296 bytes.
    var e_buf: [64 * (127 + 64 + 48)]u8 = undefined;
    var round: usize = 0;

    while (true) {
        const chunk_len = pw.len + k_len + udata.len;
        const total_len = 64 * chunk_len;
        const e = e_buf[0..total_len];

        // Fill first repetition, then replicate 63 more times.
        @memcpy(e[0..pw.len], pw);
        @memcpy(e[pw.len .. pw.len + k_len], k_buf[0..k_len]);
        @memcpy(e[pw.len + k_len .. chunk_len], udata);
        for (1..64) |rep| {
            @memcpy(e[rep * chunk_len .. (rep + 1) * chunk_len], e[0..chunk_len]);
        }

        aes128CbcEncryptInPlace(k_buf[0..16].*, k_buf[16..32].*, e);

        // Since 256 === 1 (mod 3), bigEndianU128(e[0..16]) % 3 == sum(e[0..16]) % 3,
        // avoiding 128-bit software division (__umodti3) in wasm32-freestanding.
        var byte_sum: u32 = 0;
        for (e[0..16]) |b| byte_sum += b;
        const selector: u2 = @intCast(byte_sum % 3);
        switch (selector) {
            0 => {
                Sha256.hash(e, k_buf[0..32], .{});
                k_len = 32;
            },
            1 => {
                Sha384.hash(e, k_buf[0..48], .{});
                k_len = 48;
            },
            2 => {
                Sha512.hash(e, k_buf[0..64], .{});
                k_len = 64;
            },
            3 => unreachable,
        }

        round += 1;
        if (round >= 64 and e[total_len - 1] <= round - 32) {
            break;
        }
    }

    return k_buf[0..32].*;
}

const ObjectKey = struct {
    key: [16]u8,
    len: usize,
};

/// ISO 32000-1 Algorithm 1: Per-object encryption key derivation for R2-R4.
fn deriveObjectKey(file_key: []const u8, obj_num: u32, gen_num: u16, is_aes: bool) ObjectKey {
    var md5 = Md5.init(.{});
    md5.update(file_key);
    const obj_gen = [5]u8{
        @truncate(obj_num),
        @truncate(obj_num >> 8),
        @truncate(obj_num >> 16),
        @truncate(gen_num),
        @truncate(gen_num >> 8),
    };
    md5.update(&obj_gen);
    if (is_aes) {
        md5.update(&aes_salt);
    }

    var digest: [16]u8 = undefined;
    md5.final(&digest);

    return .{
        .key = digest,
        .len = @min(file_key.len + 5, 16),
    };
}

/// Pure-Zig RC4 stream cipher (safe for both in-place and out-of-place operation).
fn rc4Xor(key: []const u8, src: []const u8, dst: []u8) void {
    std.debug.assert(dst.len == src.len);
    if (key.len == 0) {
        if (dst.ptr != src.ptr) @memcpy(dst, src);
        return;
    }

    var s: [256]u8 = undefined;
    for (0..256) |i| {
        s[i] = @intCast(i);
    }

    var j: u8 = 0;
    for (0..256) |i| {
        j +%= s[i] +% key[i % key.len];
        std.mem.swap(u8, &s[i], &s[j]);
    }

    var i_idx: u8 = 0;
    j = 0;
    for (src, dst) |b, *out_b| {
        i_idx +%= 1;
        j +%= s[i_idx];
        std.mem.swap(u8, &s[i_idx], &s[j]);
        const k = s[s[i_idx] +% s[j]];
        out_b.* = b ^ k;
    }
}

fn aes128CbcEncryptInPlace(key: [16]u8, iv: [16]u8, data: []u8) void {
    std.debug.assert(data.len % 16 == 0);
    const enc = Aes128.initEnc(key);
    var prev = iv;
    var off: usize = 0;
    while (off < data.len) : (off += 16) {
        var xored: [16]u8 = undefined;
        for (0..16) |k| {
            xored[k] = data[off + k] ^ prev[k];
        }
        enc.encrypt(&prev, &xored);
        @memcpy(data[off .. off + 16], &prev);
    }
}

fn aesCbcDecryptBlocks(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, src: []const u8, dst: []u8) void {
    std.debug.assert(src.len == dst.len and dst.len % 16 == 0);
    const dec = Aes.initDec(key);
    var prev = iv;
    var off: usize = 0;
    while (off < dst.len) : (off += 16) {
        const ct_block: [16]u8 = src[off..][0..16].*;
        var dec_block: [16]u8 = undefined;
        dec.decrypt(&dec_block, &ct_block);
        for (0..16) |k| {
            dst[off + k] = dec_block[k] ^ prev[k];
        }
        prev = ct_block;
    }
}

/// AES-CBC object decryption with 16-byte IV prefix and tolerant PKCS#7 unpadding.
/// Never panics on truncated ciphertext, trailing unaligned bytes, or malformed padding.
fn decryptAesObject(
    comptime Aes: type,
    gpa: Allocator,
    key: [Aes.key_bits / 8]u8,
    ciphertext: []const u8,
) Allocator.Error![]u8 {
    if (ciphertext.len < 32) {
        return gpa.alloc(u8, 0);
    }

    const iv: [16]u8 = ciphertext[0..16].*;
    const payload = ciphertext[16..];
    const aligned_len = (payload.len / 16) * 16;

    const out = try gpa.alloc(u8, aligned_len);
    errdefer gpa.free(out);

    aesCbcDecryptBlocks(Aes, key, iv, payload[0..aligned_len], out);

    const pad = out[aligned_len - 1];
    if (pad >= 1 and pad <= 16) {
        var valid = true;
        for (out[aligned_len - pad .. aligned_len]) |b| {
            if (b != pad) {
                valid = false;
                break;
            }
        }
        if (valid) {
            return gpa.realloc(out, aligned_len - pad);
        }
    }

    return out;
}

fn hexNibble(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => @compileError("invalid hex character"),
    };
}

fn hexComptime(comptime hex: []const u8) [hex.len / 2]u8 {
    if (hex.len % 2 != 0) @compileError("hex string length must be even");
    return comptime blk: {
        var out: [hex.len / 2]u8 = undefined;
        for (0..out.len) |i| {
            out[i] = (hexNibble(hex[i * 2]) << 4) | hexNibble(hex[i * 2 + 1]);
        }
        break :blk out;
    };
}

const expected_title = "Secret Title 12345";
const expected_stream = "BT /F1 12 Tf 72 720 Td (Hello Skive PDF Crypto!) Tj ET\n";
const test_file_id = hexComptime("0123456789abcdef0123456789abcdef");

test "RC4 known test vector" {
    var out: [9]u8 = undefined;
    rc4Xor("Key", "Plaintext", &out);
    const expected = hexComptime("bbf316e8d940af0ad3");
    try std.testing.expectEqualSlices(u8, &expected, &out);

    // Round-trip in-place
    rc4Xor("Key", &out, &out);
    try std.testing.expectEqualStrings("Plaintext", &out);
}

test "R2 40-bit RC4 empty user password, owner password, and wrong password" {
    const o = hexComptime("59a022f419a2a7064588e8e6056c5b021cc3a42b24ba36a9ea3128cd73a924ec");
    const u = hexComptime("da0b0ce321eda56d5852d4a15b746a7c23f4aef9c36f32c1d5e85f7ed93309a6");
    const title_ct = hexComptime("aabe5077ff447fa8ea8b68def7ba1337c1c6");
    const stream_ct = hexComptime("610d10c9d53199bb7b693e3f587c54962a0d555500f833ad5323369f8fbe3a5b0f5eb5c85d1a4a863d783c4632f00d9cc2e369c19c46d0");

    const params = EncryptParams{
        .v = 1,
        .r = 2,
        .key_length_bits = 40,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .file_id = &test_file_id,
        .stm_cfm = .v2_rc4,
        .str_cfm = .v2_rc4,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const owner_ctx = try DecryptContext.init(params, "owner_r2");
    try std.testing.expectEqualSlices(u8, ctx.fileKey(), owner_ctx.fileKey());

    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, "wrong"));
}

test "R3 128-bit RC4 empty user password, owner password, and wrong password" {
    const o = hexComptime("0ba0edb6df8d9b2ce053b91551513682e8edbb1cd1cf4ed18c44baeb2ccc1b7a");
    const u = hexComptime("2efaf8b9f683cb1b68d55225ac52fad00021446990b9e4114071a4d9104984c1");
    const title_ct = hexComptime("c2d3206e8969259f2d879002bcba319df3cb");
    const stream_ct = hexComptime("3440df115cde65630ac7fcf8b6eb9cad4a0a1954806469333ba807ed5456fb7dca1509bd58a1f878f051de06bddfe0cbbefd95c89b990d");

    const params = EncryptParams{
        .v = 2,
        .r = 3,
        .key_length_bits = 128,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .file_id = &test_file_id,
        .stm_cfm = .v2_rc4,
        .str_cfm = .v2_rc4,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const owner_ctx = try DecryptContext.init(params, "owner_r3");
    try std.testing.expectEqualSlices(u8, ctx.fileKey(), owner_ctx.fileKey());

    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, "wrong"));
}

test "R4 AES-128-CBC with EncryptMetadata=false and /Identity bypass" {
    const o = hexComptime("37888b9167c53ce94a3cc3920f5fb98aca82b1b3eeaa2e54de2d9499eefbd50d");
    const u = hexComptime("c6d01601fe8547736e6a03aca871998d0021446990b9e4114071a4d9104984c1");
    const title_ct = hexComptime("c9e83307f08f44459e5a4221956520d0a878968eedd49cb5275fbf24e834bc27ecfff2d32c0262aada1697aa38f19a44");
    const stream_ct = hexComptime("97d5a2b307a73015d96d439edd21f360f6f6d59d076ef9128e78375c619281fa643998edaa6011773c06e31accb22be3115ab5d3ff3ca05e433bfa61efb4d406594d9770d08cbda9f6203fb4ae60edfa");

    const params = EncryptParams{
        .v = 4,
        .r = 4,
        .key_length_bits = 128,
        .p = -4,
        .encrypt_metadata = false,
        .o = &o,
        .u = &u,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v2_128,
        .str_cfm = .aes_v2_128,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const meta_raw = "<x:xmpmeta>unencrypted metadata</x:xmpmeta>";
    const bypassed = try ctx.decryptStream(std.testing.allocator, 99, 0, .none, meta_raw);
    defer std.testing.allocator.free(bypassed);
    try std.testing.expectEqualStrings(meta_raw, bypassed);

    const owner_ctx = try DecryptContext.init(params, "owner_r4");
    try std.testing.expectEqualSlices(u8, ctx.fileKey(), owner_ctx.fileKey());

    var wrong_meta = params;
    wrong_meta.encrypt_metadata = true;
    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(wrong_meta, ""));
}

test "R4 AES-128-CBC with EncryptMetadata=true" {
    const o = hexComptime("068fddd5fb7a69a69d62550d830234a18e35fee3640508c87e4008b175b52456");
    const u = hexComptime("4e981c7965b9cddbabf3af168ce75d360021446990b9e4114071a4d9104984c1");
    const title_ct = hexComptime("1f593649776a3dfeaa32e0b714514248b6cebd2c6f3a27aabb50f6961a74752d1ad2301de00fd1d2ed87176ea41e4750");
    const stream_ct = hexComptime("e408f5a7e7d413304cfd8709a6223cc68b5877cdbe16fff349b467ee53d9cf03fc80140042d58d48ef3bdfeecc252264fc773f164c75c63d57072a5d113a35dbebc80decf022d8d9bb14bc9911202fdd");

    const params = EncryptParams{
        .v = 4,
        .r = 4,
        .key_length_bits = 128,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v2_128,
        .str_cfm = .aes_v2_128,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);
}

test "R5 AES-256-CBC empty user password, owner password, and wrong password" {
    const o = hexComptime("1b30d09deedbd9983b6479c9d0517f76f97e2d6ba758ed21f169e015200099b2579c7ad6172825cb4fe2e8676a849d1a");
    const u = hexComptime("27ea8e95f5337a17c2625a495448168daea935f1cd8fb7314e7dd95631f3ad904e20df9023914f3439584712e5baad2c");
    const oe = hexComptime("c8fb1915f3cc11b182fce9c10824ea3e03a85fc85a346ed7a8a42b759f356a37");
    const ue = hexComptime("ed1c2ad797afdc5a487b8b3644979ebe9432c436f176aaaf9b3e00160c12f146");
    const perms = hexComptime("f6a62cd131107721baaba86cd5f2ba21");
    const title_ct = hexComptime("ab492245603ab81034020e4435bce54d3a07b2adb054a8a221fb1cc9c55d6fba87fb0f8d96ed075f6a30f1a00cdbacda");
    const stream_ct = hexComptime("ad82971d2f4ec9e85250729d87be44a9811750a669d3238a6240e3dd448e47cddb2788b517665da4ffb1128b78e2eec6e90c0369430ca173593e2279593dcf5712f5692ea9a71d2ad37f314c2d11bf7b");

    const params = EncryptParams{
        .v = 5,
        .r = 5,
        .key_length_bits = 256,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .oe = &oe,
        .ue = &ue,
        .perms = &perms,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v3_256,
        .str_cfm = .aes_v3_256,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const owner_ctx = try DecryptContext.init(params, "owner_r5");
    try std.testing.expectEqualSlices(u8, ctx.fileKey(), owner_ctx.fileKey());

    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, "wrong"));
}

test "R6 Algorithm 2.B AES-256-CBC empty password and owner password" {
    const o = hexComptime("e99e8d677067c017b1ca42c7ad79644ba0476e798d0ed53ef77c6065eb07ce956cfd5b47c55ab6ffb1bd6705f1fe746e");
    const u = hexComptime("dbd7ca470b7ebb090a03aac72828cd1723b650da1877046fb8ea6f99c7d2c8aec1d481547c2894de3f9e2e9286288295");
    const oe = hexComptime("b1a1242de7cf01902f56c214e0ca121e1bf4d6b31dc65ea0ea8d3707218af701");
    const ue = hexComptime("1137ca9b7a610110ef1586cb96f02bd6f9e67e4828af70ee1da1d36e65fac726");
    const perms = hexComptime("2e05cbbbfb9116f3d47771b00a1e13fe");
    const title_ct = hexComptime("7496344f696ac1c40c255035f1c2d52bf0ef47f5627d822af46202eedbe7d968ef28912f5b1dc3f0d956cb0321f645aa");
    const stream_ct = hexComptime("abf60e57ecc6c823d967e1073373aedb8fe6165ebdb9d3a61e0042f67384c291d4fd1015c0ff6967eaef30685b50b7aeff399cb7e9d4909fa73658d27e0c451f79f84b3bb0429d4979f844f8af0448fd");

    const params = EncryptParams{
        .v = 5,
        .r = 6,
        .key_length_bits = 256,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .oe = &oe,
        .ue = &ue,
        .perms = &perms,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v3_256,
        .str_cfm = .aes_v3_256,
    };

    const ctx = try DecryptContext.init(params, "");
    const title = try ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const owner_ctx = try DecryptContext.init(params, "owner_r6");
    try std.testing.expectEqualSlices(u8, ctx.fileKey(), owner_ctx.fileKey());

    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, "wrong"));
}

test "R6 Algorithm 2.B AES-256-CBC non-empty user and owner passwords" {
    const o = hexComptime("5e765a8571cba3a19073366d36804c30ee2318e3fc6fb51c0eb95b621b875157e6156bc02f10ab42af6f92065c4b3428");
    const u = hexComptime("6c5dde27fa910ac0ce2bf674f8c1484e946687638409892a28f500178ea12237a1924e1d0fcf9d605cd0f7154d9d03a0");
    const oe = hexComptime("44bd665e902940120354df6229ceb123f214a7a85f452992b4ca0c4f20692ff9");
    const ue = hexComptime("ccc6061f55fe5957e12fbe8899ea0a3ea9c86e40bbe2acbef8d25cc3e27d54a8");
    const perms = hexComptime("1969ff79cca9c2c0865c299693279e3e");
    const title_ct = hexComptime("c878da4f37aabcb6490e6c63b779638535f4e8786b9ceaf56db4b6a49ccb953e1b40ff59bb641abbd8ddd9441128cee9");
    const stream_ct = hexComptime("e8fe1869f5a5d5667619fe03c140fe77f0e452a5e9c1d8550c7a76a9a4d9e353d4af97dd6ad09b99eb91f41acebc705bf5e338d9f06a95c5f93c75026e8fc9eb02094b6eb3e79b9784fe389b67aa8672");

    const params = EncryptParams{
        .v = 5,
        .r = 6,
        .key_length_bits = 256,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .oe = &oe,
        .ue = &ue,
        .perms = &perms,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v3_256,
        .str_cfm = .aes_v3_256,
    };

    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, ""));
    try std.testing.expectError(error.InvalidPassword, DecryptContext.init(params, "wrong"));

    const user_ctx = try DecryptContext.init(params, "userpass");
    const title = try user_ctx.decryptString(std.testing.allocator, 2, 0, &title_ct);
    defer std.testing.allocator.free(title);
    try std.testing.expectEqualStrings(expected_title, title);

    const stream = try user_ctx.decryptStream(std.testing.allocator, 5, 0, null, &stream_ct);
    defer std.testing.allocator.free(stream);
    try std.testing.expectEqualStrings(expected_stream, stream);

    const owner_ctx = try DecryptContext.init(params, "ownerpass");
    try std.testing.expectEqualSlices(u8, user_ctx.fileKey(), owner_ctx.fileKey());
}

test "AES edge cases: empty, full-block padding, truncated, non-block-aligned, and bad PKCS#7 padding" {
    const o = hexComptime("e99e8d677067c017b1ca42c7ad79644ba0476e798d0ed53ef77c6065eb07ce956cfd5b47c55ab6ffb1bd6705f1fe746e");
    const u = hexComptime("dbd7ca470b7ebb090a03aac72828cd1723b650da1877046fb8ea6f99c7d2c8aec1d481547c2894de3f9e2e9286288295");
    const oe = hexComptime("b1a1242de7cf01902f56c214e0ca121e1bf4d6b31dc65ea0ea8d3707218af701");
    const ue = hexComptime("1137ca9b7a610110ef1586cb96f02bd6f9e67e4828af70ee1da1d36e65fac726");

    const ctx = try DecryptContext.init(.{
        .v = 5,
        .r = 6,
        .key_length_bits = 256,
        .p = -4,
        .encrypt_metadata = true,
        .o = &o,
        .u = &u,
        .oe = &oe,
        .ue = &ue,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v3_256,
        .str_cfm = .aes_v3_256,
    }, "");

    // Empty ciphertext
    const empty = try ctx.decryptString(std.testing.allocator, 1, 0, "");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    // Truncated < 16 bytes (short IV)
    const short_iv = try ctx.decryptString(std.testing.allocator, 1, 0, "short_iv");
    defer std.testing.allocator.free(short_iv);
    try std.testing.expectEqual(@as(usize, 0), short_iv.len);

    // Exactly 16 bytes (IV only, zero payload blocks)
    const iv_only = try ctx.decryptString(std.testing.allocator, 1, 0, "0123456789abcdef");
    defer std.testing.allocator.free(iv_only);
    try std.testing.expectEqual(@as(usize, 0), iv_only.len);

    // Full 16-byte PKCS#7 padding block (encrypted empty string) -> 0 bytes, no leak
    var full_pad_ct: [32]u8 = undefined;
    const iv = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    @memcpy(full_pad_ct[0..16], &iv);
    var pad_block: [16]u8 = [_]u8{16} ** 16;
    for (0..16) |k| pad_block[k] ^= iv[k];
    const enc256 = Aes256.initEnc(ctx.file_key);
    enc256.encrypt(full_pad_ct[16..32], &pad_block);

    const unpadded_empty = try ctx.decryptString(std.testing.allocator, 1, 0, &full_pad_ct);
    defer std.testing.allocator.free(unpadded_empty);
    try std.testing.expectEqual(@as(usize, 0), unpadded_empty.len);

    // Explicit bad PKCS#7 padding (last byte = 2, second-to-last byte = 1) -> kept intact without panic
    var bad_pad_ct: [32]u8 = undefined;
    @memcpy(bad_pad_ct[0..16], &iv);
    var bad_block = [16]u8{ 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 0x01, 0x02 };
    var xored_bad: [16]u8 = undefined;
    for (0..16) |k| xored_bad[k] = bad_block[k] ^ iv[k];
    enc256.encrypt(bad_pad_ct[16..32], &xored_bad);

    const bad_pad_out = try ctx.decryptString(std.testing.allocator, 1, 0, &bad_pad_ct);
    defer std.testing.allocator.free(bad_pad_out);
    try std.testing.expectEqualSlices(u8, &bad_block, bad_pad_out);

    // 16-byte IV + 16-byte block + 5 trailing garbage bytes (tolerant)
    const trailing = try ctx.decryptStream(std.testing.allocator, 1, 0, null, "0123456789abcdef" ++ "fedcba9876543210" ++ "extra");
    defer std.testing.allocator.free(trailing);
    try std.testing.expect(trailing.len <= 16);
}

test "Per-object key derivation uses full 24-bit obj_num and 16-bit gen_num" {
    const file_key = [_]u8{ 0x10, 0x20, 0x30, 0x40, 0x50 };
    const k1 = deriveObjectKey(&file_key, 0x010203, 0x0405, false);
    const k2 = deriveObjectKey(&file_key, 0x010203, 0x0406, false);
    const k3 = deriveObjectKey(&file_key, 0x020203, 0x0405, false);
    const k4 = deriveObjectKey(&file_key, 0x010203, 0x0405, true);

    try std.testing.expectEqual(@as(usize, 10), k1.len);
    try std.testing.expect(!std.mem.eql(u8, k1.key[0..k1.len], k2.key[0..k2.len]));
    try std.testing.expect(!std.mem.eql(u8, k1.key[0..k1.len], k3.key[0..k3.len]));
    try std.testing.expect(!std.mem.eql(u8, k1.key[0..k1.len], k4.key[0..k4.len]));
}

test "Invalid or unsupported EncryptParams return clean errors" {
    try std.testing.expectError(error.UnsupportedEncryption, DecryptContext.init(.{
        .v = 3,
        .r = 3,
        .key_length_bits = 128,
        .p = -4,
        .o = "short",
        .u = "short",
    }, ""));

    try std.testing.expectError(error.InvalidEncryptParams, DecryptContext.init(.{
        .v = 1,
        .r = 2,
        .key_length_bits = 40,
        .p = -4,
        .o = "too_short",
        .u = "too_short",
    }, ""));

    try std.testing.expectError(error.InvalidEncryptParams, DecryptContext.init(.{
        .v = 2,
        .r = 3,
        .key_length_bits = 45,
        .p = -4,
        .o = &([_]u8{0} ** 32),
        .u = &([_]u8{0} ** 32),
    }, ""));

    try std.testing.expectError(error.InvalidEncryptParams, DecryptContext.init(.{
        .v = 5,
        .r = 6,
        .key_length_bits = 256,
        .p = -4,
        .o = &([_]u8{0} ** 32),
        .u = &([_]u8{0} ** 32),
        .ue = &([_]u8{0} ** 16),
    }, ""));
}

test "ISO 32000-1/2 Table 20 key lengths: V=1 R=3 40-bit, V=2 R=3 default 40-bit, and R=5/6 ignoring stale top-level Length" {
    const r3_40_o = hexComptime("50f9e8134ae59c50015f92c4c6765e93e655d728c5ea024a614b8ea765a58c78");
    const r3_40_u = hexComptime("86cba49a62f83f712b2798676457bfdc00000000000000000000000000000000");

    const ctx_v1_omitted = try DecryptContext.init(.{
        .v = 1,
        .r = 3,
        .key_length_bits = 0,
        .p = -3904,
        .o = &r3_40_o,
        .u = &r3_40_u,
        .file_id = &test_file_id,
    }, "");
    try std.testing.expectEqual(@as(u8, 5), ctx_v1_omitted.key_len);

    const ctx_v1_len128 = try DecryptContext.init(.{
        .v = 1,
        .r = 3,
        .key_length_bits = 128,
        .p = -3904,
        .o = &r3_40_o,
        .u = &r3_40_u,
        .file_id = &test_file_id,
    }, "");
    try std.testing.expectEqual(@as(u8, 5), ctx_v1_len128.key_len);

    const ctx_v2_omitted = try DecryptContext.init(.{
        .v = 2,
        .r = 3,
        .key_length_bits = 0,
        .p = -3904,
        .o = &r3_40_o,
        .u = &r3_40_u,
        .file_id = &test_file_id,
    }, "");
    try std.testing.expectEqual(@as(u8, 5), ctx_v2_omitted.key_len);

    const r4_o = hexComptime("068fddd5fb7a69a69d62550d830234a18e35fee3640508c87e4008b175b52456");
    const r4_u = hexComptime("4e981c7965b9cddbabf3af168ce75d360021446990b9e4114071a4d9104984c1");
    const ctx_v4_omitted = try DecryptContext.init(.{
        .v = 4,
        .r = 4,
        .key_length_bits = 0,
        .p = -4,
        .o = &r4_o,
        .u = &r4_u,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v2_128,
        .str_cfm = .aes_v2_128,
    }, "");
    try std.testing.expectEqual(@as(u8, 16), ctx_v4_omitted.key_len);

    const r6_o = hexComptime("e99e8d677067c017b1ca42c7ad79644ba0476e798d0ed53ef77c6065eb07ce956cfd5b47c55ab6ffb1bd6705f1fe746e");
    const r6_u = hexComptime("dbd7ca470b7ebb090a03aac72828cd1723b650da1877046fb8ea6f99c7d2c8aec1d481547c2894de3f9e2e9286288295");
    const r6_oe = hexComptime("b1a1242de7cf01902f56c214e0ca121e1bf4d6b31dc65ea0ea8d3707218af701");
    const r6_ue = hexComptime("1137ca9b7a610110ef1586cb96f02bd6f9e67e4828af70ee1da1d36e65fac726");
    const ctx_r6_stale_len = try DecryptContext.init(.{
        .v = 5,
        .r = 6,
        .key_length_bits = 128,
        .p = -4,
        .o = &r6_o,
        .u = &r6_u,
        .oe = &r6_oe,
        .ue = &r6_ue,
        .file_id = &test_file_id,
        .stm_cfm = .aes_v3_256,
        .str_cfm = .aes_v3_256,
    }, "");
    try std.testing.expectEqual(@as(u8, 32), ctx_r6_stale_len.key_len);
}
