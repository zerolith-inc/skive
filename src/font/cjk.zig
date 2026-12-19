const std = @import("std");
const cmap = @import("cmap.zig");
const data = @import("cjk_data.zig");

pub const RosKind = enum(u8) {
    adobe_japan1,
    adobe_gb1,
    adobe_cns1,
    adobe_korea1,

    /// Resolve a PDF `/CIDSystemInfo` `(Registry, Ordering)` pair to a known Adobe CJK ROS.
    /// Returns `null` for `Identity`, `UCS`, or unknown character collections.
    pub fn fromRegistryOrdering(registry: []const u8, ordering: []const u8) ?RosKind {
        _ = registry;
        if (std.mem.eql(u8, ordering, "Japan1")) return .adobe_japan1;
        if (std.mem.eql(u8, ordering, "GB1")) return .adobe_gb1;
        if (std.mem.eql(u8, ordering, "CNS1")) return .adobe_cns1;
        if (std.mem.eql(u8, ordering, "Korea1")) return .adobe_korea1;
        return null;
    }
};

/// Map a CID in a standard Adobe CJK character collection (ROS) to its Unicode scalar value.
pub fn cidToUnicode(ros: RosKind, cid: u32) ?u21 {
    if (cid == 0) return null;
    return switch (ros) {
        .adobe_japan1 => data.adobe_japan1.lookup(cid),
        .adobe_gb1 => data.adobe_gb1.lookup(cid),
        .adobe_cns1 => data.adobe_cns1.lookup(cid),
        .adobe_korea1 => data.adobe_korea1.lookup(cid),
    };
}

/// Map a CID in a standard Adobe CJK ROS to its UTF-8 string, including multi-scalar
/// ligature/symbol CIDs (e.g. Adobe-Japan1 `sec`, `XIII`, `株式会社`; Adobe-Korea1 `((`, `))`).
pub fn cidToUtf8(ros: RosKind, cid: u32, buf: *[4]u8) ?[]const u8 {
    if (cid == 0) return null;
    if (cidToUnicode(ros, cid)) |cp| {
        const len = std.unicode.utf8Encode(cp, buf) catch return null;
        return buf[0..len];
    }
    return switch (ros) {
        .adobe_japan1 => data.adobe_japan1_multi.lookup(cid),
        .adobe_gb1 => data.adobe_gb1_multi.lookup(cid),
        .adobe_cns1 => data.adobe_cns1_multi.lookup(cid),
        .adobe_korea1 => data.adobe_korea1_multi.lookup(cid),
    };
}

pub const PredefinedStep = struct {
    code: u32,
    cid: u32,
    byte_len: u8,
    matched: bool,
    /// Non-null for `Uni*-UTF16/UCS2-*` CMaps when `bytes` decodes directly to a Unicode scalar value.
    direct_unicode: ?u21 = null,
};

pub const PredefinedCMap = enum(u8) {
    identity_h,
    identity_v,
    unijis_utf16_h,
    unijis_utf16_v,
    unijis_ucs2_h,
    unijis_ucs2_v,
    unigb_utf16_h,
    unigb_utf16_v,
    unigb_ucs2_h,
    unigb_ucs2_v,
    unicns_utf16_h,
    unicns_utf16_v,
    unicns_ucs2_h,
    unicns_ucs2_v,
    uniks_utf16_h,
    uniks_utf16_v,
    uniks_ucs2_h,
    uniks_ucs2_v,
    gbk_euc_h,
    gbk_euc_v,
    gbk2k_h,
    gbk2k_v,
    rksj_90ms_h,
    rksj_90ms_v,
    rksj_90pv_h,
    rksj_90pv_v,
    rksj_ext_h,
    rksj_ext_v,
    euc_h,
    euc_v,
    jis_7bit_h,
    jis_7bit_v,
    gb_7bit_h,
    gb_7bit_v,
    ksc_7bit_h,
    ksc_7bit_v,
    b5pc_h,
    b5pc_v,
    eten_b5_h,
    eten_b5_v,
    hkscs_b5_h,
    hkscs_b5_v,
    cns_euc_h,
    cns_euc_v,
    kscms_uhc_h,
    kscms_uhc_v,
    ksc_euc_h,
    ksc_euc_v,
    kscpc_euc_h,
    kscpc_euc_v,
    uni_utf8_h,
    uni_utf8_v,
    uni_utf32_h,
    uni_utf32_v,

    pub fn fromName(name: []const u8) ?PredefinedCMap {
        if (std.mem.eql(u8, name, "Identity-H")) return .identity_h;
        if (std.mem.eql(u8, name, "Identity-V")) return .identity_v;

        // Adobe Unicode UTF-8 / UTF-32 CMaps
        if (std.mem.eql(u8, name, "UniJIS-UTF8-H") or std.mem.eql(u8, name, "UniJIS2004-UTF8-H") or
            std.mem.eql(u8, name, "UniGB-UTF8-H") or std.mem.eql(u8, name, "UniCNS-UTF8-H") or
            std.mem.eql(u8, name, "UniKS-UTF8-H"))
            return .uni_utf8_h;
        if (std.mem.eql(u8, name, "UniJIS-UTF8-V") or std.mem.eql(u8, name, "UniJIS2004-UTF8-V") or
            std.mem.eql(u8, name, "UniJISPro-UTF8-V") or std.mem.eql(u8, name, "UniGB-UTF8-V") or
            std.mem.eql(u8, name, "UniCNS-UTF8-V") or std.mem.eql(u8, name, "UniKS-UTF8-V"))
            return .uni_utf8_v;
        if (std.mem.eql(u8, name, "UniJIS-UTF32-H") or std.mem.eql(u8, name, "UniJIS2004-UTF32-H") or
            std.mem.eql(u8, name, "UniJISX0213-UTF32-H") or std.mem.eql(u8, name, "UniJISX02132004-UTF32-H") or
            std.mem.eql(u8, name, "UniGB-UTF32-H") or std.mem.eql(u8, name, "UniCNS-UTF32-H") or
            std.mem.eql(u8, name, "UniKS-UTF32-H"))
            return .uni_utf32_h;
        if (std.mem.eql(u8, name, "UniJIS-UTF32-V") or std.mem.eql(u8, name, "UniJIS2004-UTF32-V") or
            std.mem.eql(u8, name, "UniJISX0213-UTF32-V") or std.mem.eql(u8, name, "UniJISX02132004-UTF32-V") or
            std.mem.eql(u8, name, "UniGB-UTF32-V") or std.mem.eql(u8, name, "UniCNS-UTF32-V") or
            std.mem.eql(u8, name, "UniKS-UTF32-V"))
            return .uni_utf32_v;

        // Adobe-Japan1 Unicode CMaps
        if (std.mem.eql(u8, name, "UniJIS-UTF16-H") or std.mem.eql(u8, name, "UniJIS2004-UTF16-H")) return .unijis_utf16_h;
        if (std.mem.eql(u8, name, "UniJIS-UTF16-V") or std.mem.eql(u8, name, "UniJIS2004-UTF16-V")) return .unijis_utf16_v;
        if (std.mem.eql(u8, name, "UniJIS-UCS2-H") or std.mem.eql(u8, name, "UniJIS-UCS2-HW-H")) return .unijis_ucs2_h;
        if (std.mem.eql(u8, name, "UniJIS-UCS2-V") or std.mem.eql(u8, name, "UniJIS-UCS2-HW-V") or
            std.mem.eql(u8, name, "UniJISPro-UCS2-V") or std.mem.eql(u8, name, "UniJISPro-UCS2-HW-V"))
            return .unijis_ucs2_v;

        // Adobe-GB1 Unicode CMaps
        if (std.mem.eql(u8, name, "UniGB-UTF16-H")) return .unigb_utf16_h;
        if (std.mem.eql(u8, name, "UniGB-UTF16-V")) return .unigb_utf16_v;
        if (std.mem.eql(u8, name, "UniGB-UCS2-H")) return .unigb_ucs2_h;
        if (std.mem.eql(u8, name, "UniGB-UCS2-V")) return .unigb_ucs2_v;

        // Adobe-CNS1 Unicode CMaps
        if (std.mem.eql(u8, name, "UniCNS-UTF16-H")) return .unicns_utf16_h;
        if (std.mem.eql(u8, name, "UniCNS-UTF16-V")) return .unicns_utf16_v;
        if (std.mem.eql(u8, name, "UniCNS-UCS2-H")) return .unicns_ucs2_h;
        if (std.mem.eql(u8, name, "UniCNS-UCS2-V")) return .unicns_ucs2_v;

        // Adobe-Korea1 Unicode CMaps
        if (std.mem.eql(u8, name, "UniKS-UTF16-H")) return .uniks_utf16_h;
        if (std.mem.eql(u8, name, "UniKS-UTF16-V")) return .uniks_utf16_v;
        if (std.mem.eql(u8, name, "UniKS-UCS2-H")) return .uniks_ucs2_h;
        if (std.mem.eql(u8, name, "UniKS-UCS2-V")) return .uniks_ucs2_v;

        // Legacy Adobe-GB1 CMaps
        if (std.mem.eql(u8, name, "GBK2K-H")) return .gbk2k_h;
        if (std.mem.eql(u8, name, "GBK2K-V")) return .gbk2k_v;
        if (std.mem.eql(u8, name, "GBK-EUC-H") or std.mem.eql(u8, name, "GBKp-EUC-H") or
            std.mem.eql(u8, name, "GB-EUC-H") or
            std.mem.eql(u8, name, "GBpc-EUC-H") or std.mem.eql(u8, name, "GBT-EUC-H") or
            std.mem.eql(u8, name, "GBTpc-EUC-H"))
            return .gbk_euc_h;
        if (std.mem.eql(u8, name, "GBK-EUC-V") or std.mem.eql(u8, name, "GBKp-EUC-V") or
            std.mem.eql(u8, name, "GB-EUC-V") or
            std.mem.eql(u8, name, "GBpc-EUC-V") or std.mem.eql(u8, name, "GBT-EUC-V") or
            std.mem.eql(u8, name, "GBTpc-EUC-V"))
            return .gbk_euc_v;
        if (std.mem.eql(u8, name, "GB-H") or std.mem.eql(u8, name, "GBT-H")) return .gb_7bit_h;
        if (std.mem.eql(u8, name, "GB-V") or std.mem.eql(u8, name, "GBT-V")) return .gb_7bit_v;

        // Legacy Adobe-Japan1 Shift-JIS CMaps
        if (std.mem.eql(u8, name, "90pv-RKSJ-H")) return .rksj_90pv_h;
        if (std.mem.eql(u8, name, "90pv-RKSJ-V")) return .rksj_90pv_v;
        if (std.mem.eql(u8, name, "Ext-RKSJ-H")) return .rksj_ext_h;
        if (std.mem.eql(u8, name, "Ext-RKSJ-V")) return .rksj_ext_v;
        if (std.mem.eql(u8, name, "90ms-RKSJ-H") or std.mem.eql(u8, name, "90msp-RKSJ-H") or
            std.mem.eql(u8, name, "83pv-RKSJ-H") or
            std.mem.eql(u8, name, "RKSJ-H") or std.mem.eql(u8, name, "78ms-RKSJ-H") or
            std.mem.eql(u8, name, "78-RKSJ-H") or std.mem.eql(u8, name, "Add-RKSJ-H") or std.mem.eql(u8, name, "WINP-RKSJ-H"))
            return .rksj_90ms_h;
        if (std.mem.eql(u8, name, "90ms-RKSJ-V") or std.mem.eql(u8, name, "90msp-RKSJ-V") or
            std.mem.eql(u8, name, "RKSJ-V") or
            std.mem.eql(u8, name, "78ms-RKSJ-V") or std.mem.eql(u8, name, "78-RKSJ-V") or
            std.mem.eql(u8, name, "Add-RKSJ-V") or
            std.mem.eql(u8, name, "WINP-RKSJ-V"))
            return .rksj_90ms_v;

        // Legacy Adobe-Japan1 EUC-JP & 7-bit JIS CMaps
        if (std.mem.eql(u8, name, "EUC-H") or std.mem.eql(u8, name, "78-EUC-H")) return .euc_h;
        if (std.mem.eql(u8, name, "EUC-V") or std.mem.eql(u8, name, "78-EUC-V")) return .euc_v;
        if (std.mem.eql(u8, name, "H") or std.mem.eql(u8, name, "78-H") or
            std.mem.eql(u8, name, "Add-H") or std.mem.eql(u8, name, "Ext-H"))
            return .jis_7bit_h;
        if (std.mem.eql(u8, name, "V") or std.mem.eql(u8, name, "78-V") or
            std.mem.eql(u8, name, "Add-V") or std.mem.eql(u8, name, "Ext-V"))
            return .jis_7bit_v;

        // Legacy Adobe-CNS1 Big5 / CNS-EUC CMaps
        if (std.mem.eql(u8, name, "ETen-B5-H")) return .eten_b5_h;
        if (std.mem.eql(u8, name, "ETen-B5-V")) return .eten_b5_v;
        if (std.mem.eql(u8, name, "HKscs-B5-H")) return .hkscs_b5_h;
        if (std.mem.eql(u8, name, "HKscs-B5-V")) return .hkscs_b5_v;
        if (std.mem.eql(u8, name, "CNS-EUC-H")) return .cns_euc_h;
        if (std.mem.eql(u8, name, "CNS-EUC-V")) return .cns_euc_v;
        if (std.mem.eql(u8, name, "B5pc-H") or std.mem.eql(u8, name, "ETenms-B5-H") or std.mem.eql(u8, name, "HKgccs-B5-H") or std.mem.eql(u8, name, "HKm314-B5-H") or
            std.mem.eql(u8, name, "HKm471-B5-H"))
            return .b5pc_h;
        if (std.mem.eql(u8, name, "B5pc-V") or std.mem.eql(u8, name, "ETenms-B5-V") or std.mem.eql(u8, name, "HKgccs-B5-V") or std.mem.eql(u8, name, "HKm314-B5-V") or
            std.mem.eql(u8, name, "HKm471-B5-V"))
            return .b5pc_v;

        // Legacy Adobe-Korea1 UHC / EUC-KR / 7-bit KSC CMaps
        if (std.mem.eql(u8, name, "KSC-EUC-H")) return .ksc_euc_h;
        if (std.mem.eql(u8, name, "KSC-EUC-V")) return .ksc_euc_v;
        if (std.mem.eql(u8, name, "KSCpc-EUC-H")) return .kscpc_euc_h;
        if (std.mem.eql(u8, name, "KSCpc-EUC-V")) return .kscpc_euc_v;
        if (std.mem.eql(u8, name, "KSCms-UHC-H") or std.mem.eql(u8, name, "KSCms-UHC-HW-H"))
            return .kscms_uhc_h;
        if (std.mem.eql(u8, name, "KSCms-UHC-V") or std.mem.eql(u8, name, "KSCms-UHC-HW-V"))
            return .kscms_uhc_v;
        if (std.mem.eql(u8, name, "KSC-H")) return .ksc_7bit_h;
        if (std.mem.eql(u8, name, "KSC-V")) return .ksc_7bit_v;

        return null;
    }

    pub fn writingMode(self: PredefinedCMap) cmap.WritingMode {
        return switch (self) {
            .identity_v,
            .unijis_utf16_v,
            .unijis_ucs2_v,
            .unigb_utf16_v,
            .unigb_ucs2_v,
            .unicns_utf16_v,
            .unicns_ucs2_v,
            .uniks_utf16_v,
            .uniks_ucs2_v,
            .gbk_euc_v,
            .gbk2k_v,
            .rksj_90ms_v,
            .rksj_90pv_v,
            .rksj_ext_v,
            .euc_v,
            .jis_7bit_v,
            .gb_7bit_v,
            .ksc_7bit_v,
            .b5pc_v,
            .eten_b5_v,
            .hkscs_b5_v,
            .cns_euc_v,
            .kscms_uhc_v,
            .ksc_euc_v,
            .kscpc_euc_v,
            .uni_utf8_v,
            .uni_utf32_v,
            => .vertical,
            else => .horizontal,
        };
    }

    pub fn isIdentity(self: PredefinedCMap) bool {
        return self == .identity_h or self == .identity_v;
    }

    pub fn isUnicode(self: PredefinedCMap) bool {
        return switch (self) {
            .unijis_utf16_h,
            .unijis_utf16_v,
            .unijis_ucs2_h,
            .unijis_ucs2_v,
            .unigb_utf16_h,
            .unigb_utf16_v,
            .unigb_ucs2_h,
            .unigb_ucs2_v,
            .unicns_utf16_h,
            .unicns_utf16_v,
            .unicns_ucs2_h,
            .unicns_ucs2_v,
            .uniks_utf16_h,
            .uniks_utf16_v,
            .uniks_ucs2_h,
            .uniks_ucs2_v,
            .uni_utf8_h,
            .uni_utf8_v,
            .uni_utf32_h,
            .uni_utf32_v,
            => true,
            else => false,
        };
    }

    pub fn isUtf16(self: PredefinedCMap) bool {
        return switch (self) {
            .unijis_utf16_h,
            .unijis_utf16_v,
            .unigb_utf16_h,
            .unigb_utf16_v,
            .unicns_utf16_h,
            .unicns_utf16_v,
            .uniks_utf16_h,
            .uniks_utf16_v,
            => true,
            else => false,
        };
    }

    pub fn defaultRos(self: PredefinedCMap) ?RosKind {
        return switch (self) {
            .identity_h, .identity_v => null,
            .unijis_utf16_h, .unijis_utf16_v, .unijis_ucs2_h, .unijis_ucs2_v, .rksj_90ms_h, .rksj_90ms_v, .rksj_90pv_h, .rksj_90pv_v, .rksj_ext_h, .rksj_ext_v, .euc_h, .euc_v, .jis_7bit_h, .jis_7bit_v => .adobe_japan1,
            .unigb_utf16_h, .unigb_utf16_v, .unigb_ucs2_h, .unigb_ucs2_v, .gbk_euc_h, .gbk_euc_v, .gbk2k_h, .gbk2k_v, .gb_7bit_h, .gb_7bit_v => .adobe_gb1,
            .unicns_utf16_h, .unicns_utf16_v, .unicns_ucs2_h, .unicns_ucs2_v, .b5pc_h, .b5pc_v, .eten_b5_h, .eten_b5_v, .hkscs_b5_h, .hkscs_b5_v, .cns_euc_h, .cns_euc_v => .adobe_cns1,
            .uniks_utf16_h, .uniks_utf16_v, .uniks_ucs2_h, .uniks_ucs2_v, .kscms_uhc_h, .kscms_uhc_v, .ksc_euc_h, .ksc_euc_v, .kscpc_euc_h, .kscpc_euc_v, .ksc_7bit_h, .ksc_7bit_v => .adobe_korea1,
            .uni_utf8_h, .uni_utf8_v, .uni_utf32_h, .uni_utf32_v => null,
        };
    }

    /// Consume the next character code from `bytes` per this predefined CMap's codespace rules
    /// and map it to a CID (or directly to a Unicode scalar value for `Uni*-UTF16/UCS2-*`).
    pub fn nextStep(self: PredefinedCMap, bytes: []const u8) PredefinedStep {
        if (bytes.len == 0) return .{ .code = 0, .cid = 0, .byte_len = 0, .matched = false };

        if (self.isIdentity()) {
            if (bytes.len >= 2) {
                const code = (@as(u32, bytes[0]) << 8) | bytes[1];
                return .{ .code = code, .cid = code, .byte_len = 2, .matched = true };
            }
            return .{ .code = bytes[0], .cid = bytes[0], .byte_len = 1, .matched = false };
        }

        if (self == .uni_utf8_h or self == .uni_utf8_v) {
            return stepUtf8(bytes);
        }

        if (self == .uni_utf32_h or self == .uni_utf32_v) {
            return stepUtf32(bytes);
        }

        if (self.isUnicode()) {
            if (bytes.len < 2) {
                return .{ .code = bytes[0], .cid = bytes[0], .byte_len = 1, .matched = false };
            }
            const unit0: u16 = (@as(u16, bytes[0]) << 8) | bytes[1];
            if (self.isUtf16() and unit0 >= 0xD800 and unit0 <= 0xDBFF and bytes.len >= 4) {
                const unit1: u16 = (@as(u16, bytes[2]) << 8) | bytes[3];
                if (unit1 >= 0xDC00 and unit1 <= 0xDFFF) {
                    const cp: u21 = 0x10000 + ((@as(u21, unit0 - 0xD800) << 10) | @as(u21, unit1 - 0xDC00));
                    const code: u32 = (@as(u32, unit0) << 16) | unit1;
                    return .{ .code = code, .cid = code, .byte_len = 4, .matched = true, .direct_unicode = cp };
                }
            }
            const valid_bmp = (unit0 != 0) and !(unit0 >= 0xD800 and unit0 <= 0xDFFF);
            const defined_in_cmap = switch (self) {
                .unijis_ucs2_h, .unijis_ucs2_v => data.unijis_ucs2_bmp.contains(unit0),
                .unigb_ucs2_h, .unigb_ucs2_v => data.unigb_ucs2_bmp.contains(unit0),
                else => true,
            };
            const mapped = valid_bmp and defined_in_cmap;
            return .{
                .code = unit0,
                .cid = if (mapped) unit0 else 0,
                .byte_len = 2,
                .matched = true,
                .direct_unicode = if (mapped) @as(u21, unit0) else null,
            };
        }

        return switch (self) {
            .gbk_euc_h, .gbk_euc_v => stepGbkEuc(bytes),
            .gbk2k_h, .gbk2k_v => stepGbk2k(bytes),
            .rksj_90ms_h, .rksj_90ms_v => stepRksjTable(bytes, data.cmap_90ms_rksj),
            .rksj_90pv_h, .rksj_90pv_v => stepRksjTable(bytes, data.cmap_90pv_rksj),
            .rksj_ext_h, .rksj_ext_v => stepRksjTable(bytes, data.cmap_ext_rksj),
            .euc_h, .euc_v => stepEucJp(bytes),
            .jis_7bit_h, .jis_7bit_v => step7BitEuc(bytes, data.cmap_euc_jp),
            .gb_7bit_h, .gb_7bit_v => step7BitEuc(bytes, data.cmap_gbk_euc),
            .ksc_7bit_h, .ksc_7bit_v => step7BitEuc(bytes, data.cmap_kscms_uhc),
            .b5pc_h, .b5pc_v => stepB5Table(bytes, data.cmap_b5pc, true),
            .eten_b5_h, .eten_b5_v => stepB5Table(bytes, data.cmap_eten_b5, false),
            .hkscs_b5_h, .hkscs_b5_v => stepB5Table(bytes, data.cmap_hkscs_b5, false),
            .cns_euc_h, .cns_euc_v => stepCnsEuc(bytes),
            .kscms_uhc_h, .kscms_uhc_v => stepKscTable(bytes, data.cmap_kscms_uhc),
            .ksc_euc_h, .ksc_euc_v => stepKscTable(bytes, data.cmap_ksc_euc),
            .kscpc_euc_h, .kscpc_euc_v => stepKscTable(bytes, data.cmap_kscpc_euc),
            else => unreachable,
        };
    }
};


fn stepGbk2k(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 == 0x20) 7716 else if (b0 >= 0x21 and b0 <= 0x7E) 814 + @as(u32, b0 - 0x21) else 0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    // 4-byte GB 18030 codespace: 0x81..0xFE, 0x30..0x39, 0x81..0xFE, 0x30..0x39
    if (bytes.len >= 4 and b0 >= 0x81 and b0 <= 0xFE and
        bytes[1] >= 0x30 and bytes[1] <= 0x39 and
        bytes[2] >= 0x81 and bytes[2] <= 0xFE and
        bytes[3] >= 0x30 and bytes[3] <= 0x39)
    {
        const code: u32 = (@as(u32, b0) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
        const cid: u32 = data.cmap_gbk2k_4byte.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 4, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0x81 and b0 <= 0xFE and bytes[1] >= 0x40 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_gbk2k.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepRksjTable(bytes: []const u8, tbl: data.CompactRangeTable) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7D)
            231 + @as(u32, b0 - 0x20)
        else if (b0 == 0x7E)
            631
        else
            0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (b0 >= 0xA0 and b0 <= 0xDF) {
        return .{ .code = b0, .cid = 326 + @as(u32, b0 - 0xA0), .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and ((b0 >= 0x81 and b0 <= 0x9F) or (b0 >= 0xE0 and b0 <= 0xFC)) and
        bytes[1] >= 0x40 and bytes[1] <= 0xFC)
    {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = tbl.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepB5Table(bytes: []const u8, tbl: data.CompactRangeTable, is_b5pc: bool) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E)
            1 + @as(u32, b0 - 0x20)
        else if (is_b5pc and b0 == 0x80)
            61
        else
            0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (is_b5pc and b0 >= 0xFD) {
        return .{ .code = b0, .cid = 96 + @as(u32, b0 - 0xFD), .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0x81 and b0 <= 0xFE and
        ((bytes[1] >= 0x40 and bytes[1] <= 0x7E) or (bytes[1] >= 0xA1 and bytes[1] <= 0xFE)))
    {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = tbl.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepCnsEuc(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x7F) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E) 1 + @as(u32, b0 - 0x20) else 0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    // 4-byte EUC-TW Plane 2+ codespace: 0x8E, 0xA2..0xB0, 0xA1..0xFE, 0xA1..0xFE
    if (bytes.len >= 4 and b0 == 0x8E and bytes[1] >= 0xA1 and bytes[1] <= 0xB0 and
        bytes[2] >= 0xA1 and bytes[2] <= 0xFE and bytes[3] >= 0xA1 and bytes[3] <= 0xFE)
    {
        const code: u32 = (@as(u32, b0) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
        const cid: u32 = data.cmap_cns_euc_4byte.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 4, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0xA1 and b0 <= 0xFE and bytes[1] >= 0xA1 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_cns_euc.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepKscTable(bytes: []const u8, tbl: data.CompactRangeTable) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E) 1 + @as(u32, b0 - 0x20) else 0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0x81 and b0 <= 0xFE and bytes[1] >= 0x41 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = tbl.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepGbkEuc(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 == 0x20)
            7716
        else if (b0 >= 0x21 and b0 <= 0x7E)
            814 + @as(u32, b0 - 0x21)
        else
            0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0x81 and b0 <= 0xFE and bytes[1] >= 0x40 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_gbk_euc.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn step90msRksj(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7D)
            231 + @as(u32, b0 - 0x20)
        else if (b0 == 0x7E)
            631
        else
            0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (b0 >= 0xA0 and b0 <= 0xDF) {
        return .{ .code = b0, .cid = 326 + @as(u32, b0 - 0xA0), .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and ((b0 >= 0x81 and b0 <= 0x9F) or (b0 >= 0xE0 and b0 <= 0xFC)) and
        bytes[1] >= 0x40 and bytes[1] <= 0xFC)
    {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_90ms_rksj.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepEucJp(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E) 231 + @as(u32, b0 - 0x20) else 0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2) {
        const b1 = bytes[1];
        if ((b0 == 0x8E and b1 >= 0xA0 and b1 <= 0xDF) or
            (b0 >= 0xA1 and b0 <= 0xFE and b1 >= 0xA1 and b1 <= 0xFE))
        {
            const code: u16 = (@as(u16, b0) << 8) | b1;
            const cid: u32 = data.cmap_euc_jp.lookup(code) orelse 0;
            return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
        }
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepB5pc(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E)
            1 + @as(u32, b0 - 0x20)
        else if (b0 == 0x80)
            61
        else
            0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (b0 >= 0xFD) {
        return .{ .code = b0, .cid = 96 + @as(u32, b0 - 0xFD), .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0xA1 and b0 <= 0xFC and bytes[1] >= 0x40 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_b5pc.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

fn stepUtf8(bytes: []const u8) PredefinedStep {
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch {
        return .{ .code = bytes[0], .cid = 0, .byte_len = 1, .matched = false };
    };
    if (bytes.len < seq_len) {
        return .{ .code = bytes[0], .cid = 0, .byte_len = 1, .matched = false };
    }
    const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch {
        return .{ .code = bytes[0], .cid = 0, .byte_len = 1, .matched = false };
    };
    var code: u32 = 0;
    for (bytes[0..seq_len]) |b| code = (code << 8) | b;
    return .{ .code = code, .cid = cp, .byte_len = @intCast(seq_len), .matched = true, .direct_unicode = if (cp == 0) null else cp };
}

fn stepUtf32(bytes: []const u8) PredefinedStep {
    if (bytes.len < 4) {
        return .{ .code = bytes[0], .cid = 0, .byte_len = 1, .matched = false };
    }
    const code: u32 = (@as(u32, bytes[0]) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
    const valid = code != 0 and code <= 0x10FFFF and !(code >= 0xD800 and code <= 0xDFFF);
    return .{
        .code = code,
        .cid = if (valid) code else 0,
        .byte_len = 4,
        .matched = true,
        .direct_unicode = if (valid) @intCast(code) else null,
    };
}

fn step7BitEuc(bytes: []const u8, table: data.CompactRangeTable) PredefinedStep {
    if (bytes.len >= 2 and bytes[0] >= 0x21 and bytes[0] <= 0x7E and bytes[1] >= 0x21 and bytes[1] <= 0x7E) {
        const euc_code: u16 = (@as(u16, bytes[0] | 0x80) << 8) | @as(u16, bytes[1] | 0x80);
        const orig_code: u16 = (@as(u16, bytes[0]) << 8) | bytes[1];
        const cid: u32 = table.lookup(euc_code) orelse 0;
        return .{ .code = orig_code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = bytes[0], .cid = 0, .byte_len = 1, .matched = false };
}

fn stepKscmsUhc(bytes: []const u8) PredefinedStep {
    const b0 = bytes[0];
    if (b0 <= 0x80) {
        const cid: u32 = if (b0 >= 0x20 and b0 <= 0x7E) 1 + @as(u32, b0 - 0x20) else 0;
        return .{ .code = b0, .cid = cid, .byte_len = 1, .matched = true };
    }
    if (bytes.len >= 2 and b0 >= 0x81 and b0 <= 0xFE and bytes[1] >= 0x41 and bytes[1] <= 0xFE) {
        const code: u16 = (@as(u16, b0) << 8) | bytes[1];
        const cid: u32 = data.cmap_kscms_uhc.lookup(code) orelse 0;
        return .{ .code = code, .cid = cid, .byte_len = 2, .matched = true };
    }
    return .{ .code = b0, .cid = 0, .byte_len = 1, .matched = false };
}

test "Adobe-Japan1 CID-to-Unicode decodes vertical.pdf, arial_unicode_en_cidfont, and ShinGoPr6N" {
    try std.testing.expectEqual(@as(?RosKind, .adobe_japan1), RosKind.fromRegistryOrdering("Adobe", "Japan1"));
    try std.testing.expectEqual(@as(?RosKind, null), RosKind.fromRegistryOrdering("Adobe", "Identity"));

    // vertical.pdf exact CIDs: あいうえお日本語
    const vert_cids = [_]u32{ 0x034B, 0x034D, 0x034F, 0x0351, 0x0353, 0x0CD4, 0x0E8A, 0x07A0 };
    var out: [32]u8 = undefined;
    var len: usize = 0;
    for (vert_cids) |cid| {
        const cp = cidToUnicode(.adobe_japan1, cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("あいうえお日本語", out[0..len]);

    // arial_unicode_en_cidfont.pdf exact CIDs: "This is"
    const en_cids = [_]u32{ 53, 73, 74, 84, 1, 74, 84 };
    len = 0;
    for (en_cids) |cid| {
        const cp = cidToUnicode(.adobe_japan1, cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("This is", out[0..len]);

    // Non-BMP Adobe-Japan1 supplementary ideograph (CID 13706 -> U+20BB7 𠮷)
    try std.testing.expectEqual(@as(?u21, 0x20BB7), cidToUnicode(.adobe_japan1, 13706));
}

test "GBK-EUC-H decodes perf_text_cjk_nonembedded.pdf Chinese and mixed 1-byte/2-byte stream" {
    const pc = PredefinedCMap.fromName("GBK-EUC-H") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(cmap.WritingMode.horizontal, pc.writingMode());
    try std.testing.expectEqual(@as(?RosKind, .adobe_gb1), pc.defaultRos());

    // First bytes from perf_text_cjk_nonembedded.pdf /F2 STSong-Light: "喘挥御搽锅中...全U箭"
    const raw = [_]u8{
        0xB4, 0xAD, 0xBB, 0xD3, 0xD3, 0xF9, 0xB2, 0xEB, 0xB9, 0xF8, 0xD6, 0xD0,
        0xC8, 0xAB, 0x55, 0xBC, 0xFD,
    };
    var out: [64]u8 = undefined;
    var len: usize = 0;
    var pos: usize = 0;
    while (pos < raw.len) {
        const st = pc.nextStep(raw[pos..]);
        pos += st.byte_len;
        const cp = cidToUnicode(.adobe_gb1, st.cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("喘挥御搽锅中全U箭", out[0..len]);
}

test "PredefinedCMap handles 90ms-RKSJ-H, EUC-H, KSCms-UHC-H, B5pc-H, and Uni*-UTF16/UCS2" {
    // 90ms-RKSJ-H (Shift-JIS): 'A', halfwidth 'ｱ' (0xB1), 'あ' (0x82A0), '日本' (0x93FA 0x967B)
    const sjis = PredefinedCMap.fromName("90ms-RKSJ-H").?;
    const sjis_bytes = [_]u8{ 'A', 0xB1, 0x82, 0xA0, 0x93, 0xFA, 0x96, 0x7B };
    var out: [64]u8 = undefined;
    var len: usize = 0;
    var pos: usize = 0;
    while (pos < sjis_bytes.len) {
        const st = sjis.nextStep(sjis_bytes[pos..]);
        pos += st.byte_len;
        const cp = cidToUnicode(.adobe_japan1, st.cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("Aｱあ日本", out[0..len]);

    // EUC-H (EUC-JP): 'A', 'あ' (0xA4A2), '日本' (0xC6FC 0xCBDC)
    const euc = PredefinedCMap.fromName("EUC-H").?;
    const euc_bytes = [_]u8{ 'A', 0xA4, 0xA2, 0xC6, 0xFC, 0xCB, 0xDC };
    len = 0;
    pos = 0;
    while (pos < euc_bytes.len) {
        const st = euc.nextStep(euc_bytes[pos..]);
        pos += st.byte_len;
        const cp = cidToUnicode(.adobe_japan1, st.cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("Aあ日本", out[0..len]);

    // KSCms-UHC-H: '한글' (0xC7D1 0xB1DB) + ASCII '!'
    const uhc = PredefinedCMap.fromName("KSCms-UHC-H").?;
    const uhc_bytes = [_]u8{ 0xC7, 0xD1, 0xB1, 0xDB, '!' };
    len = 0;
    pos = 0;
    while (pos < uhc_bytes.len) {
        const st = uhc.nextStep(uhc_bytes[pos..]);
        pos += st.byte_len;
        const cp = cidToUnicode(.adobe_korea1, st.cid) orelse return error.TestUnexpectedResult;
        len += try std.unicode.utf8Encode(cp, out[len..]);
    }
    try std.testing.expectEqualStrings("한글!", out[0..len]);

    // UniJIS-UTF16-V: BMP 'あ' + surrogate pair '𠮷' (D842 DFB7)
    const utf16v = PredefinedCMap.fromName("UniJIS-UTF16-V").?;
    try std.testing.expectEqual(cmap.WritingMode.vertical, utf16v.writingMode());
    try std.testing.expect(utf16v.isUnicode());
    const u16_bytes = [_]u8{ 0x30, 0x42, 0xD8, 0x42, 0xDF, 0xB7 };
    const s0 = utf16v.nextStep(u16_bytes[0..]);
    try std.testing.expectEqual(@as(u8, 2), s0.byte_len);
    try std.testing.expectEqual(@as(?u21, 0x3042), s0.direct_unicode);
    const s1 = utf16v.nextStep(u16_bytes[2..]);
    try std.testing.expectEqual(@as(u8, 4), s1.byte_len);
    try std.testing.expectEqual(@as(?u21, 0x20BB7), s1.direct_unicode);
}

test "UniJIS-UCS2-H rejects undefined BMP codepoints while keeping defined Japanese characters" {
    const unijis = PredefinedCMap.fromName("UniJIS-UCS2-H").?;
    // Defined in UniJIS-UCS2-H: に (0x306B), 侊 (0x4F8A), ASCII A (0x0041)
    for ([_]u16{ 0x306B, 0x4F8A, 0x0041 }) |cp| {
        const bytes = [_]u8{ @intCast(cp >> 8), @intCast(cp & 0xFF) };
        const st = unijis.nextStep(&bytes);
        try std.testing.expectEqual(@as(u8, 2), st.byte_len);
        try std.testing.expectEqual(@as(?u21, cp), st.direct_unicode);
    }
    // Undefined in UniJIS-UCS2-H (from perf_text_cjk_nonembedded.pdf): 偞 (0x505E), 朊 (0x670A), 疘 (0x7598), 姭 (0x59ED)
    for ([_]u16{ 0x505E, 0x670A, 0x7598, 0x59ED }) |cp| {
        const bytes = [_]u8{ @intCast(cp >> 8), @intCast(cp & 0xFF) };
        const st = unijis.nextStep(&bytes);
        try std.testing.expectEqual(@as(u8, 2), st.byte_len);
        try std.testing.expectEqual(@as(?u21, null), st.direct_unicode);
        try std.testing.expectEqual(@as(u32, 0), st.cid);
    }
}

test "Adobe-CNS1 CID-to-Unicode decodes Big5 Level 1 Traditional Chinese CIDs" {
    try std.testing.expectEqual(@as(?RosKind, .adobe_cns1), RosKind.fromRegistryOrdering("Adobe", "CNS1"));
    try std.testing.expectEqual(@as(?u21, 0x0041), cidToUnicode(.adobe_cns1, 34));
    try std.testing.expectEqual(@as(?u21, 0x6C5D), cidToUnicode(.adobe_cns1, 999));
    try std.testing.expectEqual(@as(?u21, 0x6C57), cidToUnicode(.adobe_cns1, 1000));
    try std.testing.expectEqual(@as(?u21, 0x626F), cidToUnicode(.adobe_cns1, 1200));
    try std.testing.expectEqual(@as(?u21, 0x7D09), cidToUnicode(.adobe_cns1, 2000));
    try std.testing.expectEqual(@as(?u21, 0x5718), cidToUnicode(.adobe_cns1, 4000));
    try std.testing.expectEqual(@as(?u21, 0x7ACA), cidToUnicode(.adobe_cns1, 5887));
}

test "Adobe-CNS1 decodes high-CID Big5 Level 2 and supplementary non-BMP ideographs" {
    // High-CID BMP (Big5 Level 2 / Extension A / rare Traditional Chinese)
    try std.testing.expectEqual(@as(?u21, 0x4F4C), cidToUnicode(.adobe_cns1, 6400)); // 佌
    try std.testing.expectEqual(@as(?u21, 0x6EFC), cidToUnicode(.adobe_cns1, 10000)); // 滼
    try std.testing.expectEqual(@as(?u21, 0x3B42), cidToUnicode(.adobe_cns1, 18000)); // 㭂
    try std.testing.expectEqual(@as(?u21, 0x9C47), cidToUnicode(.adobe_cns1, 19178)); // 鱇

    // Non-BMP SIP ideographs (> 0xFFFF from UniCNS-UTF32-H / Adobe-CNS1-UCS2)
    try std.testing.expectEqual(@as(?u21, 0x200CC), cidToUnicode(.adobe_cns1, 14000));
    try std.testing.expectEqual(@as(?u21, 0x2008A), cidToUnicode(.adobe_cns1, 14002));
    try std.testing.expectEqual(@as(?u21, 0x2ADFF), cidToUnicode(.adobe_cns1, 19152));
}

test "Adobe-Korea1 decodes KS X 1001 Korean Hanja in CID 4000..9332" {
    try std.testing.expectEqual(@as(?u21, 0x7845), cidToUnicode(.adobe_korea1, 4000)); // 硅
    try std.testing.expectEqual(@as(?u21, 0x756A), cidToUnicode(.adobe_korea1, 5000)); // 番
    try std.testing.expectEqual(@as(?u21, 0x71C1), cidToUnicode(.adobe_korea1, 6000)); // 燁
    try std.testing.expectEqual(@as(?u21, 0x6689), cidToUnicode(.adobe_korea1, 8000)); // 暉
    try std.testing.expectEqual(@as(?u21, 0x3002), cidToUnicode(.adobe_korea1, 9332)); // 。
}

test "PredefinedCMap covers UTF-8, UTF-32, WINP-RKSJ, and 7-bit JIS/GB/KSC" {
    try std.testing.expectEqual(@as(?PredefinedCMap, .rksj_90ms_h), PredefinedCMap.fromName("WINP-RKSJ-H"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .rksj_90ms_v), PredefinedCMap.fromName("WINP-RKSJ-V"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .uni_utf8_h), PredefinedCMap.fromName("UniJIS-UTF8-H"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .uni_utf8_v), PredefinedCMap.fromName("UniJISPro-UTF8-V"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .uni_utf32_h), PredefinedCMap.fromName("UniJIS2004-UTF32-H"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .uni_utf32_v), PredefinedCMap.fromName("UniGB-UTF32-V"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .jis_7bit_h), PredefinedCMap.fromName("78-H"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .jis_7bit_v), PredefinedCMap.fromName("V"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .gb_7bit_h), PredefinedCMap.fromName("GB-H"));
    try std.testing.expectEqual(@as(?PredefinedCMap, .ksc_7bit_h), PredefinedCMap.fromName("KSC-H"));

    const u8m = PredefinedCMap.fromName("UniJIS-UTF8-H").?;
    const s8 = u8m.nextStep("あ");
    try std.testing.expectEqual(@as(u8, 3), s8.byte_len);
    try std.testing.expectEqual(@as(?u21, 0x3042), s8.direct_unicode);

    const u32m = PredefinedCMap.fromName("UniJIS-UTF32-H").?;
    const s32 = u32m.nextStep(&[_]u8{ 0x00, 0x00, 0x30, 0x42 });
    try std.testing.expectEqual(@as(u8, 4), s32.byte_len);
    try std.testing.expectEqual(@as(?u21, 0x3042), s32.direct_unicode);

    // 7-bit JIS "日" = 0x46 0x7C
    const j7 = PredefinedCMap.fromName("H").?;
    const sj = j7.nextStep(&[_]u8{ 0x46, 0x7C });
    try std.testing.expectEqual(@as(u8, 2), sj.byte_len);
    try std.testing.expectEqual(@as(?u21, 0x65E5), cidToUnicode(.adobe_japan1, sj.cid));
}

test "B5pc-H preserves 1-byte 0x80 and 0xFD..0xFF mappings" {
    const s80 = PredefinedCMap.b5pc_h.nextStep(&.{0x80});
    try std.testing.expect(s80.matched);
    try std.testing.expectEqual(@as(u8, 1), s80.byte_len);
    try std.testing.expectEqual(@as(u32, 61), s80.cid);

    const sfd = PredefinedCMap.b5pc_h.nextStep(&.{0xFD});
    try std.testing.expect(sfd.matched);
    try std.testing.expectEqual(@as(u8, 1), sfd.byte_len);
    try std.testing.expectEqual(@as(u32, 96), sfd.cid);

    const sff = PredefinedCMap.b5pc_h.nextStep(&.{0xFF});
    try std.testing.expect(sff.matched);
    try std.testing.expectEqual(@as(u8, 1), sff.byte_len);
    try std.testing.expectEqual(@as(u32, 98), sff.cid);
}
