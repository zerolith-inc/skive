const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core/core.zig");
const crypto = @import("../crypto/crypto.zig");
const filter = @import("../filter/filter.zig");
const font = @import("../font/font.zig");

pub const AdapterError = error{
    Encrypted,
    UnsupportedEncryption,
    InvalidPdf,
    MemoryBudgetExceeded,
};

/// Thread-safe `core.StreamDecoder` adapter backed by `src/filter` with atomic
/// `streams_decompressed_bytes` accounting and document-wide decompression bomb caps.
pub const FilterStreamDecoder = struct {
    max_stream_bytes: usize = 64 * 1024 * 1024,
    max_doc_bytes: usize = 512 * 1024 * 1024,
    decompressed_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Reusable 256 KiB Flate slab on single-threaded/WASM targets (allocated from
    /// caller's `BudgetAllocator` so it stays budget-tracked with zero `PT_TLS`/`.bss` bloat).
    slab: ?[]u8 = null,
    slab_alloc: ?std.mem.Allocator = null,

    pub fn deinit(self: *FilterStreamDecoder) void {
        if (self.slab) |s| {
            if (self.slab_alloc) |a| a.free(s);
            self.slab = null;
            self.slab_alloc = null;
        }
    }

    pub fn streamDecoder(self: *FilterStreamDecoder) core.StreamDecoder {
        return .{
            .ctx = self,
            .decode = decodeCallback,
        };
    }

    pub fn totalDecompressedBytes(self: *const FilterStreamDecoder) u64 {
        return @as(u64, self.decompressed_bytes.load(.monotonic));
    }

    fn decodeCallback(
        ctx_ptr: *anyopaque,
        allocator: std.mem.Allocator,
        dict: core.DictView,
        raw_bytes: []const u8,
    ) anyerror![]u8 {
        const self: *FilterStreamDecoder = @ptrCast(@alignCast(ctx_ptr));

        const filter_val = dict.get(.Filter) orelse {
            return allocator.dupe(u8, raw_bytes);
        };

        var steps_buf: [64]filter.FilterStep = undefined;
        var step_count: usize = 0;

        switch (filter_val) {
            .name => |nid| {
                steps_buf[0] = .{ .kind = mapFilterKind(nid) };
                step_count = 1;
            },
            .array => |arr| {
                if (arr.len > steps_buf.len) return error.CorruptStream;
                for (arr) |item| {
                    const nid = item.asName() orelse return error.CorruptStream;
                    steps_buf[step_count] = .{ .kind = mapFilterKind(nid) };
                    step_count += 1;
                }
            },
            else => return allocator.dupe(u8, raw_bytes),
        }

        if (step_count == 0) return allocator.dupe(u8, raw_bytes);

        if (dict.get(.DecodeParms)) |parms_val| {
            switch (parms_val) {
                .dict => |pdict| {
                    steps_buf[0].parms = parseDecodeParms(pdict);
                },
                .array => |parr| {
                    const n = @min(parr.len, step_count);
                    for (0..n) |i| {
                        if (parr[i].asDict()) |pdict| {
                            steps_buf[i].parms = parseDecodeParms(pdict);
                        }
                    }
                },
                else => {},
            }
        }

        const already = self.decompressed_bytes.load(.monotonic);
        if (already >= self.max_doc_bytes) return error.StreamTooLarge;
        const remaining: usize = @min(
            self.max_stream_bytes,
            self.max_doc_bytes - already,
        );

        const out = if (builtin.single_threaded or builtin.target.cpu.arch == .wasm32) blk: {
            if (self.slab == null) {
                self.slab = try allocator.alloc(u8, filter.flate_fast.default_slab_len);
                self.slab_alloc = allocator;
            }
            break :blk try filter.decodePipelineWithSlab(
                allocator,
                allocator,
                self.slab.?,
                raw_bytes,
                steps_buf[0..step_count],
                .{ .max_output_bytes = remaining },
            );
        } else try filter.decodePipelineWithScratch(
            allocator,
            allocator,
            raw_bytes,
            steps_buf[0..step_count],
            .{ .max_output_bytes = remaining },
        );
        var cur = self.decompressed_bytes.load(.monotonic);
        while (true) {
            if (out.len > self.max_doc_bytes or cur > self.max_doc_bytes - out.len) {
                allocator.free(out);
                return error.StreamTooLarge;
            }
            if (self.decompressed_bytes.cmpxchgWeak(cur, cur + out.len, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        return out;
    }
};

fn mapFilterKind(nid: core.NameId) filter.FilterKind {
    return switch (nid) {
        .FlateDecode, .Fl => .flate,
        .ASCIIHexDecode, .AHx => .ascii_hex,
        .ASCII85Decode, .A85 => .ascii85,
        .RunLengthDecode, .RL => .run_length,
        .LZWDecode, .LZW => .lzw,
        .Crypt => .passthrough,
        else => .unsupported,
    };
}

fn parseDecodeParms(dict: core.DictView) filter.DecodeParms {
    var parms = filter.DecodeParms{};
    if (dict.getInt(.Predictor)) |v| {
        if (v >= 0 and v <= std.math.maxInt(u16)) parms.predictor = @intCast(v);
    }
    if (dict.getInt(.Columns)) |v| {
        if (v >= 0 and v <= std.math.maxInt(u32)) parms.columns = @intCast(v);
    }
    if (dict.getInt(.Colors)) |v| {
        if (v >= 0 and v <= std.math.maxInt(u16)) parms.colors = @intCast(v);
    }
    if (dict.getInt(.BitsPerComponent)) |v| {
        if (v >= 0 and v <= std.math.maxInt(u16)) parms.bits_per_component = @intCast(v);
    }
    if (dict.getInt(.EarlyChange)) |v| {
        if (v >= 0 and v <= 255) parms.early_change = @intCast(v);
    }
    return parms;
}

/// Immutable `core.Decryptor` adapter backed by `src/crypto` (`DecryptContext`),
/// supporting R2-R6 empty-password unlock, `/EncryptMetadata false`, and `/Crypt` `/Identity`.
pub const NamedCryptFilter = struct {
    name: core.NameId,
    cfm: crypto.CipherMethod,
};

pub const CryptoAdapter = struct {
    ctx: crypto.DecryptContext,
    encrypt_obj_ref: ?core.ObjRef = null,
    cf_entries: []NamedCryptFilter = &.{},
    cf_len: usize = 0,

    pub fn deinit(self: *CryptoAdapter, gpa: std.mem.Allocator) void {
        if (self.cf_entries.len > 0) {
            gpa.free(self.cf_entries);
            self.cf_entries = &.{};
            self.cf_len = 0;
        }
    }

    pub fn initFromDocument(doc: *const core.Document, gpa: std.mem.Allocator, password: []const u8) anyerror!?CryptoAdapter {
        const enc_entry = doc.trailer.get(.Encrypt) orelse return null;
        if (enc_entry == .null_val) return null;

        var scratch = doc.createScratch(gpa);
        defer scratch.deinit();

        const encrypt_obj_ref = enc_entry.asRef();
        const enc_val = try doc.resolveIndirect(&scratch, enc_entry);
        if (enc_val == .null_val) return null;
        const enc_dict = enc_val.asDict() orelse return error.InvalidPdf;

        // Only Standard Security Handler is supported in Slice 1.
        if (enc_dict.get(.Filter)) |f_val| {
            const f_direct = try doc.resolveIndirect(&scratch, f_val);
            if (f_direct.asName()) |fname_id| {
                if (scratch.local_names.resolve(fname_id)) |fname| {
                    if (!std.mem.eql(u8, fname, "Standard")) {
                        return error.UnsupportedEncryption;
                    }
                }
            }
        }

        const v_i64 = (try resolveInt(doc, &scratch, enc_dict.get(.V))) orelse 0;
        const r_i64 = (try resolveInt(doc, &scratch, enc_dict.get(.R))) orelse return error.InvalidPdf;
        const p_i64 = (try resolveInt(doc, &scratch, enc_dict.get(.P))) orelse -4;
        if (v_i64 < 0 or r_i64 < 0) return error.UnsupportedEncryption;

        const v: u32 = std.math.cast(u32, v_i64) orelse return error.UnsupportedEncryption;
        const r: u32 = std.math.cast(u32, r_i64) orelse return error.UnsupportedEncryption;
        const p: i32 = @truncate(p_i64);

        var key_len_bits: u32 = 0;
        if (try resolveInt(doc, &scratch, enc_dict.get(.Length))) |l_val| {
            key_len_bits = if (l_val > 0 and l_val <= 256) @intCast(l_val) else 1;
        }

        const encrypt_metadata: bool = if (enc_dict.get(.EncryptMetadata)) |em_val| blk: {
            const d = try resolveOrNull(doc, &scratch, em_val);
            break :blk d.asBool() orelse true;
        } else true;

        const o_bytes = (try resolveString(doc, &scratch, enc_dict.get(.O))) orelse "";
        const u_bytes = (try resolveString(doc, &scratch, enc_dict.get(.U))) orelse "";
        const oe_bytes = (try resolveString(doc, &scratch, enc_dict.get(.OE))) orelse "";
        const ue_bytes = (try resolveString(doc, &scratch, enc_dict.get(.UE))) orelse "";
        const perms_bytes = (try resolveString(doc, &scratch, enc_dict.get(.Perms))) orelse "";

        var file_id: []const u8 = "";
        if (doc.trailer.get(.ID)) |id_entry| {
            const id_val = try resolveOrNull(doc, &scratch, id_entry);
            if (id_val.asArray()) |arr| {
                if (arr.len > 0) {
                    if (try resolveString(doc, &scratch, arr[0])) |first_id| {
                        file_id = first_id;
                    }
                }
            }
        }

        var stm_cfm: crypto.CipherMethod = .v2_rc4;
        var str_cfm: crypto.CipherMethod = .v2_rc4;
        var cf_list: std.ArrayListUnmanaged(NamedCryptFilter) = .empty;
        errdefer cf_list.deinit(gpa);
        if (v == 4 or v == 5) {
            const cf_dict: ?core.DictView = if (enc_dict.get(.CF)) |cf_v| blk: {
                const resolved_cf: core.Value = try resolveOrNull(doc, &scratch, cf_v);
                break :blk resolved_cf.asDict();
            } else null;

            const default_cfm: crypto.CipherMethod = if (v == 5) .aes_v3_256 else .none;
            var cf_key_bits: ?u32 = null;
            stm_cfm = try resolveCryptFilterCfm(doc, &scratch, cf_dict, enc_dict.get(.StmF), default_cfm, v, &cf_key_bits);
            str_cfm = try resolveCryptFilterCfm(doc, &scratch, cf_dict, enc_dict.get(.StrF), default_cfm, v, &cf_key_bits);

            if (cf_dict) |cf| {
                for (cf.entries) |entry| {
                    const shared_nid: core.NameId = if (entry.key.isStatic())
                        entry.key
                    else if (scratch.local_names.resolve(entry.key)) |kstr|
                        try @constCast(&doc.names).intern(kstr)
                    else
                        continue;
                    const entry_cfm = try resolveCryptFilterCfm(doc, &scratch, cf_dict, .{ .name = entry.key }, default_cfm, v, &cf_key_bits);
                    try cf_list.append(gpa, .{ .name = shared_nid, .cfm = entry_cfm });
                }
            }

            // ISO 32000-1 §7.6.1 Table 20 & CryptoParams.lean (`resolveKeyBits`):
            // When V=4, `/CF /<Name> /Length` takes precedence over any legacy top-level `/Length`.
            if (v == 4) {
                if (cf_key_bits) |bits| {
                    key_len_bits = bits;
                }
            } else if (v == 5) {
                if (cf_key_bits) |bits| {
                    if (bits == 1) return error.InvalidPdf;
                }
            }
        }

        const params = crypto.EncryptParams{
            .v = v,
            .r = r,
            .key_length_bits = key_len_bits,
            .p = p,
            .encrypt_metadata = encrypt_metadata,
            .o = o_bytes,
            .u = u_bytes,
            .oe = oe_bytes,
            .ue = ue_bytes,
            .perms = perms_bytes,
            .file_id = file_id,
            .stm_cfm = stm_cfm,
            .str_cfm = str_cfm,
        };

        const dctx = crypto.DecryptContext.init(params, password) catch |err| switch (err) {
            error.InvalidPassword => {
                // ISO 32000-1 §7.6.5: V4/V5 PDFs with /StmF /Identity and /StrF /Identity
                // (e.g. /EFF-only password-protected attachments) leave document content unencrypted.
                if (v >= 4 and stm_cfm == .none and str_cfm == .none) {
                    cf_list.deinit(gpa);
                    return null;
                }
                return error.Encrypted;
            },
            error.UnsupportedEncryption => return error.UnsupportedEncryption,
            error.InvalidEncryptParams => {
                if (v >= 4 and stm_cfm == .none and str_cfm == .none) {
                    cf_list.deinit(gpa);
                    return null;
                }
                return error.InvalidPdf;
            },
        };

        const cf_slice: []NamedCryptFilter = if (cf_list.items.len > 0) try cf_list.toOwnedSlice(gpa) else @constCast(@as([]const NamedCryptFilter, &.{}));
        return CryptoAdapter{
            .ctx = dctx,
            .encrypt_obj_ref = encrypt_obj_ref,
            .cf_entries = cf_slice,
            .cf_len = cf_slice.len,
        };
    }

    pub fn decryptor(self: *const CryptoAdapter) core.Decryptor {
        return .{
            .ctx = @constCast(self),
            .decrypt_string = decryptStringCallback,
            .decrypt_stream = decryptStreamCallback,
            .encrypt_obj_ref = self.encrypt_obj_ref,
        };
    }

    fn decryptStringCallback(
        ctx_ptr: *anyopaque,
        allocator: std.mem.Allocator,
        obj_ref: core.ObjRef,
        raw_bytes: []const u8,
    ) anyerror![]u8 {
        const self: *const CryptoAdapter = @ptrCast(@alignCast(ctx_ptr));
        return self.ctx.decryptString(allocator, obj_ref.num, obj_ref.gen, raw_bytes);
    }

    fn decryptStreamCallback(
        ctx_ptr: *anyopaque,
        allocator: std.mem.Allocator,
        obj_ref: core.ObjRef,
        stream_dict: core.DictView,
        raw_bytes: []const u8,
    ) anyerror![]u8 {
        const self: *const CryptoAdapter = @ptrCast(@alignCast(ctx_ptr));
        var cfm_override: ?crypto.CipherMethod = null;

        if (!self.ctx.encrypt_metadata and stream_dict.getName(.Type) == .Metadata) {
            cfm_override = .none;
        } else if (extractStreamCryptFilterName(stream_dict)) |cname| {
            if (cname == .Identity) {
                cfm_override = .none;
            } else {
                for (self.cf_entries[0..self.cf_len]) |ce| {
                    if (ce.name == cname) {
                        cfm_override = ce.cfm;
                        break;
                    }
                }
                if (cfm_override == null) return error.UnsupportedEncryption;
            }
        }

        return self.ctx.decryptStream(allocator, obj_ref.num, obj_ref.gen, cfm_override, raw_bytes);
    }
};

/// Returns the `/Crypt` filter's `/Name` (`NameId.Identity` by default per ISO 32000-1 Table 14)
/// when `/Crypt` is present in `dict`'s `/Filter`, or `null` if no `/Crypt` filter is present.
fn extractStreamCryptFilterName(dict: core.DictView) ?core.NameId {
    const f_val = dict.get(.Filter) orelse return null;
    switch (f_val) {
        .name => |nid| {
            if (nid != .Crypt) return null;
            const parms = dict.getDict(.DecodeParms) orelse return .Identity;
            return parms.getName(.Name) orelse .Identity;
        },
        .array => |arr| {
            for (arr, 0..) |item, idx| {
                if (item.asName() == .Crypt) {
                    if (dict.getArray(.DecodeParms)) |parr| {
                        if (idx < parr.len) {
                            if (parr[idx].asDict()) |pdict| {
                                return pdict.getName(.Name) orelse .Identity;
                            }
                        }
                    } else if (idx == 0) {
                        if (dict.getDict(.DecodeParms)) |pdict| {
                            return pdict.getName(.Name) orelse .Identity;
                        }
                    }
                    return .Identity;
                }
            }
            return null;
        },
        else => return null,
    }
}

fn resolveCryptFilterCfm(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    cf_dict: ?core.DictView,
    target_val: ?core.Value,
    default_cfm: crypto.CipherMethod,
    v: u32,
    cf_key_bits: *?u32,
) std.mem.Allocator.Error!crypto.CipherMethod {
    const tv = target_val orelse return default_cfm;
    const direct = try resolveOrNull(doc, scratch, tv);
    const nid = direct.asName() orelse return default_cfm;
    if (nid == .Identity) return .none;

    const cf = cf_dict orelse return default_cfm;
    const entry_val = cf.get(nid) orelse return default_cfm;
    const entry_dict = (try resolveOrNull(doc, scratch, entry_val)).asDict() orelse return default_cfm;

    if (cf_key_bits.* == null) {
        if (try resolveInt(doc, scratch, entry_dict.get(.Length))) |cf_len| {
            if (v == 4) {
                if (cf_len >= 5 and cf_len <= 16) {
                    cf_key_bits.* = @intCast(cf_len * 8);
                } else if (cf_len >= 40 and cf_len <= 128 and @rem(cf_len, 8) == 0) {
                    cf_key_bits.* = @intCast(cf_len);
                } else {
                    cf_key_bits.* = 1;
                }
            } else if (v == 5) {
                cf_key_bits.* = if (cf_len == 32 or cf_len == 256) 256 else 1;
            }
        }
    }

    const cfm_val = entry_dict.get(.CFM) orelse return default_cfm;
    const cfm_name_id = (try resolveOrNull(doc, scratch, cfm_val)).asName() orelse return default_cfm;
    const cfm_str = scratch.local_names.resolve(cfm_name_id) orelse return default_cfm;
    if (std.mem.eql(u8, cfm_str, "V2")) return .v2_rc4;
    if (std.mem.eql(u8, cfm_str, "AESV2")) return .aes_v2_128;
    if (std.mem.eql(u8, cfm_str, "AESV3")) return .aes_v3_256;
    if (std.mem.eql(u8, cfm_str, "None")) return .none;
    return default_cfm;
}

/// Static UTF-16BE BMP identity CMap for predefined `Uni*-UTF16-*` / `Uni*-UCS2-*` CIDFonts
/// when no explicit `/ToUnicode` stream is provided.
const utf16_codespaces = [_]font.cmap.CodeSpaceRange{
    .{ .byte_len = 2, .low = .{ 0x00, 0x00, 0x00, 0x00 }, .high = .{ 0xFF, 0xFF, 0x00, 0x00 } },
};
const utf16_bf_ranges = [_]font.cmap.BfRangeEntry{
    .{ .start_code = 0x0001, .end_code = 0xD7FF, .base_cp = 0x0001, .code_len = 2 },
    .{ .start_code = 0xE000, .end_code = 0xFFFD, .base_cp = 0xE000, .code_len = 2 },
};
const utf16_bmp_cmap: font.cmap.CMap = .{
    .writing_mode = .horizontal,
    .is_identity = true,
    .codespaces = &utf16_codespaces,
    .bf_ranges = &utf16_bf_ranges,
    .owns_memory = false,
};

/// Immutable pre-decoded font metrics shared lock-free across Phase 3 page workers.
/// All owned allocations (CMap tables, CidWidths, embedded TrueType bytes & reverse cmaps)
/// live in `arena` so `deinit()` frees everything deterministically in O(1).
pub const ResourceTable = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    fonts: std.AutoHashMapUnmanaged(u64, font.FontMetrics) = .empty,
    /// Packed per-page bitset: bit `p` is 1 iff page `p` has at least one visible annotation
    /// with `/AP` or `/Subtype /Widget` (or unknown/fallback annotation requiring Phase 3 execution).
    page_annot_bits: []const u64 = &.{},
    page_annot_count: usize = 0,

    pub inline fn pageHasTextAnnots(self: *const ResourceTable, page_idx: usize) bool {
        if (page_idx >= self.page_annot_count) return true;
        return (self.page_annot_bits[page_idx >> 6] & (@as(u64, 1) << @as(u6, @intCast(page_idx & 63)))) != 0;
    }

    /// Phase 1 (resource discovery) + Phase 2 (decode unique font `ObjRef`s into immutable table).
    pub fn buildForDocument(doc: *const core.Document, gpa: std.mem.Allocator) anyerror!ResourceTable {
        var table = ResourceTable{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .fonts = .empty,
        };
        errdefer table.deinit();

        const page_count = doc.pages.len;
        const bit_words = (page_count + 63) / 64;
        const page_annot_bits_mut: []u64 = if (bit_words > 0) blk: {
            const w = try table.arena.allocator().alloc(u64, bit_words);
            @memset(w, 0);
            break :blk w;
        } else &.{};
        table.page_annot_bits = page_annot_bits_mut;
        table.page_annot_count = page_count;

        // Phase 1: Walk every page's `/Resources` chain and Form XObject `/Resources` (depth <= 16)
        // to collect unique indirect font `ObjRef`s.
        var font_refs: std.AutoHashMapUnmanaged(u64, core.ObjRef) = .empty;
        defer font_refs.deinit(gpa);

        var seen_res: core.VisitedSet = .{};
        defer seen_res.deinit(gpa);
        var seen_forms: core.VisitedSet = .{};
        defer seen_forms.deinit(gpa);

        var scratch = doc.createScratch(gpa);
        defer scratch.deinit();

        // Also discover default form resources in `/Catalog -> /AcroForm -> /DR` once per document.
        if (doc.trailer.get(.Root)) |root_entry| {
            const root_val = try resolveOrNull(doc, &scratch, root_entry);
            if (root_val.asDict()) |root_dict| {
                if (root_dict.get(.AcroForm)) |af_entry| {
                    const af_val = try resolveOrNull(doc, &scratch, af_entry);
                    if (af_val.asDict()) |af_dict| {
                        if (af_dict.get(.DR)) |dr_entry| {
                            try discoverResources(doc, &scratch, gpa, dr_entry, 0, &seen_res, &seen_forms, &font_refs);
                        }
                    }
                }
            }
        }

        for (doc.pages) |page| {
            scratch.reset();
            if (page.resources_chain.len > 0) {
                for (page.resources_chain) |res_val| {
                    try discoverResources(doc, &scratch, gpa, res_val, 0, &seen_res, &seen_forms, &font_refs);
                }
            } else if (page.resources) |res_val| {
                try discoverResources(doc, &scratch, gpa, res_val, 0, &seen_res, &seen_forms, &font_refs);
            }
        }

        // Discover annotation appearance resources in /ObjStm-grouped order so `ObjStmCache` does not thrash,
        // and record which pages actually have visible `/AP` or `/Widget` annotations.
        {
            const PageRefIdx = struct {
                ref: core.ObjRef,
                page_idx: usize,
            };
            var page_refs: std.ArrayListUnmanaged(PageRefIdx) = .empty;
            defer page_refs.deinit(gpa);
            try page_refs.ensureTotalCapacity(gpa, doc.pages.len);
            for (doc.pages) |page| {
                if (page.ref.num != 0) {
                    page_refs.appendAssumeCapacity(.{ .ref = page.ref, .page_idx = page.index.toInt() });
                }
            }
            if (page_refs.items.len > 1) {
                std.sort.heap(PageRefIdx, page_refs.items, doc, struct {
                    fn lt(d: *const core.Document, a: PageRefIdx, b: PageRefIdx) bool {
                        return objSortKey(d, a.ref) < objSortKey(d, b.ref);
                    }
                }.lt);
            }

            const AnnotPageLink = struct {
                ref: core.ObjRef,
                page_idx: usize,
            };
            var annot_links: std.ArrayListUnmanaged(AnnotPageLink) = .empty;
            defer annot_links.deinit(gpa);

            for (page_refs.items) |pr| {
                scratch.reset();
                const page_val = doc.resolveObject(&scratch, pr.ref) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                const page_dict = page_val.asDict() orelse continue;
                const annots_entry = page_dict.get(.Annots) orelse continue;
                const annots_val = doc.resolveIndirect(&scratch, annots_entry) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                const annots_arr = annots_val.asArray() orelse continue;

                for (annots_arr) |annot_item| {
                    switch (annot_item) {
                        .indirect => |ref| {
                            try annot_links.append(gpa, .{ .ref = ref, .page_idx = pr.page_idx });
                        },
                        .dict => |annot_dict| {
                            if (try inspectAndDiscoverAnnotDict(doc, &scratch, gpa, annot_dict, &seen_res, &seen_forms, &font_refs)) {
                                setPageAnnotBit(page_annot_bits_mut, pr.page_idx);
                            }
                        },
                        else => {},
                    }
                }
            }

            if (annot_links.items.len > 1) {
                std.sort.heap(AnnotPageLink, annot_links.items, doc, struct {
                    fn lt(d: *const core.Document, a: AnnotPageLink, b: AnnotPageLink) bool {
                        const ka = objSortKey(d, a.ref);
                        const kb = objSortKey(d, b.ref);
                        if (ka != kb) return ka < kb;
                        return a.ref.toKey() < b.ref.toKey();
                    }
                }.lt);
            }

            var resolved_since_reset: usize = 0;
            var i: usize = 0;
            while (i < annot_links.items.len) {
                const ref = annot_links.items[i].ref;
                const key = ref.toKey();
                var group_end = i + 1;
                while (group_end < annot_links.items.len and annot_links.items[group_end].ref.toKey() == key) : (group_end += 1) {}

                if (!try doc.isLinkAnnotWithoutApChecked(&scratch, ref)) {
                    resolved_since_reset += 1;
                    if (resolved_since_reset >= 64) {
                        scratch.reset();
                        resolved_since_reset = 0;
                    }
                    const annot_val = doc.resolveObject(&scratch, ref) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => {
                            i = group_end;
                            continue;
                        },
                    };
                    if (annot_val.asDict()) |annot_dict| {
                        if (try inspectAndDiscoverAnnotDict(doc, &scratch, gpa, annot_dict, &seen_res, &seen_forms, &font_refs)) {
                            for (annot_links.items[i..group_end]) |link| {
                                setPageAnnotBit(page_annot_bits_mut, link.page_idx);
                            }
                        }
                    }
                }
                i = group_end;
            }
        }

        // Phase 2: Decode each unique indirect font into `table.arena` in /ObjStm-grouped order.
        const out_alloc = table.arena.allocator();
        try table.fonts.ensureTotalCapacity(gpa, font_refs.count());

        const sorted_fonts = try gpa.alloc(core.ObjRef, font_refs.count());
        defer gpa.free(sorted_fonts);
        {
            var idx: usize = 0;
            var it = font_refs.valueIterator();
            while (it.next()) |v| : (idx += 1) {
                sorted_fonts[idx] = v.*;
            }
            sortObjRefsByLocality(doc, sorted_fonts);
        }

        for (sorted_fonts) |fref| {
            scratch.reset();
            const fval = doc.resolveObject(&scratch, fref) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            const fdict = fval.asDict() orelse continue;
            const fm = decodeFontDict(doc, &scratch, out_alloc, fdict) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            table.fonts.putAssumeCapacity(fref.toKey(), fm);
        }

        return table;
    }

    pub fn deinit(self: *ResourceTable) void {
        self.fonts.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn getFont(self: *const ResourceTable, ref: core.ObjRef) ?*const font.FontMetrics {
        return self.fonts.getPtr(ref.toKey());
    }
};

fn discoverResources(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    gpa: std.mem.Allocator,
    res_val: core.Value,
    depth: u8,
    seen_res: *core.VisitedSet,
    seen_forms: *core.VisitedSet,
    font_refs: *std.AutoHashMapUnmanaged(u64, core.ObjRef),
) anyerror!void {
    if (depth > 16) return;

    if (res_val == .indirect) {
        if (!try seen_res.insert(gpa, res_val.indirect.toKey())) return;
    }

    const resolved = doc.resolveIndirect(scratch, res_val) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    const res_dict = resolved.asDict() orelse return;

    // Collect indirect `/Font` entries.
    if (res_dict.get(.Font)) |font_entry| {
        const font_dir_val = doc.resolveIndirect(scratch, font_entry) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => .null_val,
        };
        if (font_dir_val.asDict()) |font_dir| {
            for (font_dir.entries) |e| {
                if (e.val == .indirect) {
                    try font_refs.put(gpa, e.val.indirect.toKey(), e.val.indirect);
                }
            }
        }
    }

    // Recurse into `/XObject` streams with `/Subtype /Form` (never decode `/Subtype /Image`!).
    if (depth < 16) {
        if (res_dict.get(.XObject)) |xobj_entry| {
            const xobj_dir_val = doc.resolveIndirect(scratch, xobj_entry) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => .null_val,
            };
            if (xobj_dir_val.asDict()) |xobj_dir| {
                for (xobj_dir.entries) |e| {
                    if (e.val == .indirect) {
                        if (!try seen_forms.insert(gpa, e.val.indirect.toKey())) continue;
                    }
                    const xv = doc.resolveIndirect(scratch, e.val) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    const st = xv.asStream() orelse continue;
                    if (st.dict.getName(.Subtype) != .Form) continue;
                    if (st.dict.get(.Resources)) |form_res| {
                        try discoverResources(doc, scratch, gpa, form_res, depth + 1, seen_res, seen_forms, font_refs);
                    }
                }
            }
        }
    }
}

fn objSortKey(doc: *const core.Document, ref: core.ObjRef) u64 {
    if (doc.getXRefEntry(ref.objNum())) |e| {
        if (e.kind == .compressed) {
            return (@as(u64, 1) << 63) | ((e.payload_a & 0x7FFF_FFFF) << 32) | e.payload_b;
        }
    }
    return ref.num;
}

fn sortObjRefsByLocality(doc: *const core.Document, refs: []core.ObjRef) void {
    if (refs.len <= 1) return;
    std.sort.heap(core.ObjRef, refs, doc, struct {
        fn lt(d: *const core.Document, a: core.ObjRef, b: core.ObjRef) bool {
            return objSortKey(d, a) < objSortKey(d, b);
        }
    }.lt);
}

inline fn setPageAnnotBit(bits: []u64, page_idx: usize) void {
    const word = page_idx >> 6;
    if (word < bits.len) {
        bits[word] |= (@as(u64, 1) << @as(u6, @intCast(page_idx & 63)));
    }
}

/// Inspects an annotation dictionary, discovers any `/AP /N` Form XObject fonts, and returns
/// `true` iff this annotation can emit text during Phase 3 (visible with `/AP` or `/Subtype /Widget`).
fn inspectAndDiscoverAnnotDict(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    gpa: std.mem.Allocator,
    annot_dict: core.DictView,
    seen_res: *core.VisitedSet,
    seen_forms: *core.VisitedSet,
    font_refs: *std.AutoHashMapUnmanaged(u64, core.ObjRef),
) anyerror!bool {
    const ap_entry_opt = annot_dict.get(.AP);
    const is_widget = annot_dict.getName(.Subtype) == .Widget;
    if (ap_entry_opt == null and !is_widget) return false;

    const flags = (try resolveInt(doc, scratch, annot_dict.get(.F))) orelse 0;
    // Skip Hidden (bit 2 = 0x02) and NoView (bit 6 = 0x20) annotations.
    if ((flags & 0x22) != 0) return false;

    const ap_entry = ap_entry_opt orelse return true;
    const ap_val = doc.resolveIndirect(scratch, ap_entry) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return is_widget,
    };
    const ap_dict = ap_val.asDict() orelse return is_widget;
    const n_entry = ap_dict.get(.N) orelse return is_widget;

    var target_entry: core.Value = n_entry;
    const n_val = doc.resolveIndirect(scratch, n_entry) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return is_widget,
    };
    const st: core.StreamRef = switch (n_val) {
        .stream => |s| s,
        .dict => |state_dict| blk: {
            const as_val = annot_dict.get(.AS) orelse return is_widget;
            const as_direct = try resolveOrNull(doc, scratch, as_val);
            const as_nid = as_direct.asName() orelse return is_widget;
            const chosen = state_dict.get(as_nid) orelse return is_widget;
            target_entry = chosen;
            const chosen_val = doc.resolveIndirect(scratch, chosen) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return is_widget,
            };
            break :blk chosen_val.asStream() orelse return is_widget;
        },
        else => return is_widget,
    };

    if (target_entry == .indirect) {
        if (!try seen_forms.insert(gpa, target_entry.indirect.toKey())) return true;
    }
    if (st.dict.get(.Resources)) |form_res| {
        try discoverResources(doc, scratch, gpa, form_res, 1, seen_res, seen_forms, font_refs);
    }
    return true;
}

/// Decodes a PDF font dictionary (Type0/CIDFont, Type1, MMType1, TrueType, Type3) into `FontMetrics`.
/// All long-lived slices/tables are allocated from `out_alloc` (either `ResourceTable.arena`
/// for Phase 2 indirect fonts or `PageScratch.allocator()` for rare inline fonts).
pub fn decodeFontDict(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    font_dict: core.DictView,
) anyerror!font.FontMetrics {
    var fm = font.FontMetrics{};

    const subtype_str = (try resolveNameStr(doc, scratch, font_dict.get(.Subtype))) orelse "";
    const base_font_str = (try resolveNameStr(doc, scratch, font_dict.get(.BaseFont))) orelse "";

    // Parse `/ToUnicode` CMap stream if present (supporting `/UseCMap` / `usecmap`).
    if (font_dict.get(.ToUnicode)) |tu_entry| {
        const tu_val = try resolveOrNull(doc, scratch, tu_entry);
        if (tu_val.asStream()) |st| {
            if (parseCMapStreamWithUseCMap(doc, scratch, out_alloc, st, 0)) |maybe_parsed| {
                if (maybe_parsed) |parsed_tu| {
                    fm.to_unicode = parsed_tu.cmap;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            }
        }
    }
    const tu_missing_or_empty = (fm.to_unicode == null or fm.to_unicode.?.isEmpty());

    if (std.mem.eql(u8, subtype_str, "Type0")) {
        fm.is_cid = true;
        fm.default_width = 1000.0;

        // Parse `/Encoding` (predefined CMap name or embedded CMap stream with `/UseCMap`).
        if (font_dict.get(.Encoding)) |enc_entry| {
            const enc_val = try resolveOrNull(doc, scratch, enc_entry);
            switch (enc_val) {
                .name => |nid| {
                    if (scratch.local_names.resolve(nid)) |ename| {
                        if (font.cjk.PredefinedCMap.fromName(ename)) |pc| {
                            fm.predefined_cmap = pc;
                            fm.writing_mode = pc.writingMode();
                            fm.is_identity_cmap = pc.isIdentity();
                        } else {
                            if (std.mem.endsWith(u8, ename, "-V") or std.mem.eql(u8, ename, "V")) {
                                fm.writing_mode = .vertical;
                            }
                            if (isUtf16PredefinedCMap(ename)) {
                                fm.is_identity_cmap = true;
                                if (tu_missing_or_empty) {
                                    var cm = utf16_bmp_cmap;
                                    cm.writing_mode = fm.writing_mode;
                                    fm.to_unicode = cm;
                                }
                            }
                        }
                    }
                },
                .stream => |st| {
                    if (try parseCMapStreamWithUseCMap(doc, scratch, out_alloc, st, 0)) |parsed_enc| {
                        fm.writing_mode = parsed_enc.cmap.writing_mode;
                        fm.is_identity_cmap = parsed_enc.cmap.is_identity;
                        if (parsed_enc.predefined_fallback) |pc| {
                            fm.predefined_cmap = pc;
                        }
                        fm.encoding_cmap = parsed_enc.cmap;
                    }
                },
                else => {},
            }
        } else {
            fm.is_identity_cmap = true;
        }

        // Parse first descendant CIDFont in `/DescendantFonts`.
        if (font_dict.get(.DescendantFonts)) |df_entry| {
            const df_val = try resolveOrNull(doc, scratch, df_entry);
            if (df_val.asArray()) |arr| {
                if (arr.len > 0) {
                    const desc_val = try resolveOrNull(doc, scratch, arr[0]);
                    if (desc_val.asDict()) |desc_dict| {
                        if (desc_dict.get(.CIDSystemInfo)) |csi_entry| {
                            const csi_val = try resolveOrNull(doc, scratch, csi_entry);
                            if (csi_val.asDict()) |csi_dict| {
                                const reg = (try resolveString(doc, scratch, csi_dict.get(.Registry))) orelse "";
                                const ord = (try resolveString(doc, scratch, csi_dict.get(.Ordering))) orelse "";
                                fm.cid_ros = font.cjk.RosKind.fromRegistryOrdering(reg, ord);
                            }
                        }
                        if (try resolveNumber(doc, scratch, desc_dict.get(.DW))) |dw| {
                            fm.default_width = @floatCast(dw);
                        }
                        if (desc_dict.get(.DW2)) |dw2_entry| {
                            const dw2_val = try resolveOrNull(doc, scratch, dw2_entry);
                            if (dw2_val.asArray()) |dw2_arr| {
                                if (dw2_arr.len >= 2) {
                                    if (try resolveNumber(doc, scratch, dw2_arr[0])) |vy| fm.default_v_origin_y = @floatCast(vy);
                                    if (try resolveNumber(doc, scratch, dw2_arr[1])) |w1y| fm.default_v_advance = @floatCast(w1y);
                                }
                            }
                        }
                        if (desc_dict.get(.W)) |w_entry| {
                            const w_val = try resolveOrNull(doc, scratch, w_entry);
                            if (w_val.asArray()) |w_arr| {
                                fm.cid_widths = parseCidWidths(doc, scratch, out_alloc, w_arr) catch |err| switch (err) {
                                    error.OutOfMemory => return err,
                                    else => .{},
                                };
                            }
                        }
                        if (desc_dict.get(.W2)) |w2_entry| {
                            const w2_val = try resolveOrNull(doc, scratch, w2_entry);
                            if (w2_val.asArray()) |w2_arr| {
                                fm.cid_v_metrics = parseCidVerticalMetrics(doc, scratch, out_alloc, w2_arr) catch |err| switch (err) {
                                    error.OutOfMemory => return err,
                                    else => .{},
                                };
                            }
                        }
                        // Load embedded `/FontFile2` reverse cmap (even when `/ToUnicode` is present,
                        // so partial `/ToUnicode` tables fall through to TrueType `cmap` instead of U+FFFD)
                        // and hmtx widths when needed.
                        const has_explicit_dw = (desc_dict.get(.DW) != null);
                        const has_predefined_unicode = (fm.predefined_cmap != null and fm.predefined_cmap.?.isUnicode());
                        const need_tt_cmap = !has_predefined_unicode;
                        const need_tt_widths = (fm.cid_widths.ranges.len == 0 and !has_explicit_dw);
                        if (need_tt_cmap or need_tt_widths) {
                            loadEmbeddedTrueType(doc, scratch, out_alloc, desc_dict, &fm, need_tt_cmap, need_tt_widths, true) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => {},
                            };
                            if (fm.tt_gid_to_unicode != null or fm.tt_font != null) {
                                if (desc_dict.get(.CIDToGIDMap)) |cgm_entry| {
                                    const cgm_val = try resolveOrNull(doc, scratch, cgm_entry);
                                    if (cgm_val.asStream()) |st| {
                                        if (doc.decodeStreamToBacking(scratch, st)) |raw_cgm| {
                                            defer scratch.backing_allocator.free(raw_cgm);
                                            fm.cid_to_gid_map = try font.CidToGidMap.parse(out_alloc, raw_cgm);
                                        } else |err| {
                                            if (err == error.OutOfMemory) return err;
                                        }
                                    }
                                }
                            }
                        }
                        if (fm.cid_ros == null) {
                            fm.cid_ros = loadEmbeddedCffRos(doc, scratch, desc_dict) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => null,
                            };
                        }
                    }
                }
            }
        }

        fm.space_width = resolveCidSpaceWidth(&fm);
        return fm;
    }

    // Simple fonts: Type1, MMType1, TrueType, Type3, or untyped.
    fm.is_cid = false;
    const is_type3 = std.mem.eql(u8, subtype_str, "Type3");
    const is_truetype = std.mem.eql(u8, subtype_str, "TrueType");

    if (base_font_str.len > 0) {
        fm.std14_fallback = font.std14.Standard14Font.fromFontName(base_font_str);
    }

    var is_symbolic = false;
    if (font_dict.get(.FontDescriptor)) |fd_entry| {
        const fd_val = try resolveOrNull(doc, scratch, fd_entry);
        if (fd_val.asDict()) |fd_dict| {
            if (try resolveNumber(doc, scratch, fd_dict.get(.MissingWidth))) |mw| {
                if (mw > 0.0) fm.default_width = @floatCast(mw);
            }
            if (try resolveInt(doc, scratch, fd_dict.get(.Flags))) |flags| {
                is_symbolic = (flags & 4) != 0;
            }
        }
    }

    // Parse `/Encoding` (name or dict with `/BaseEncoding` + `/Differences`).
    if (font_dict.get(.Encoding)) |enc_entry| {
        const enc_val = try resolveOrNull(doc, scratch, enc_entry);
        switch (enc_val) {
            .name => |nid| {
                if (scratch.local_names.resolve(nid)) |ename| {
                    if (font.encoding.BaseEncoding.fromPdfName(ename)) |base| {
                        fm.encoding_table = font.encoding.EncodingTable.fromBase(base);
                    }
                }
            },
            .dict => |enc_dict| {
                var enc_table: font.encoding.EncodingTable = blk: {
                    if (try resolveNameStr(doc, scratch, enc_dict.get(.BaseEncoding))) |bname| {
                        if (font.encoding.BaseEncoding.fromPdfName(bname)) |b| {
                            break :blk font.encoding.EncodingTable.fromBase(b);
                        }
                    }
                    // ISO 32000-1 §9.6.6.1: omitted /BaseEncoding starts from embedded font program encoding.
                    if (!is_truetype and !is_type3) {
                        if (try loadEmbeddedType1OrCffEncoding(doc, scratch, font_dict, tu_missing_or_empty)) |embedded_enc| {
                            break :blk embedded_enc;
                        }
                    }
                    const fallback_base: font.encoding.BaseEncoding = if (fm.std14_fallback) |s14|
                        s14.defaultEncoding()
                    else if (is_truetype)
                        .win_ansi
                    else
                        .standard;
                    break :blk font.encoding.EncodingTable.fromBase(fallback_base);
                };

                if (enc_dict.get(.Differences)) |diff_entry| {
                    const diff_val = try resolveOrNull(doc, scratch, diff_entry);
                    if (diff_val.asArray()) |diffs| {
                        var cur_code: usize = 0;
                        for (diffs) |item| {
                            switch (item) {
                                .int => |n| {
                                    if (n >= 0 and n <= 255) {
                                        cur_code = @intCast(n);
                                    } else {
                                        cur_code = 256;
                                    }
                                },
                                .name => |gnid| {
                                    if (cur_code < 256) {
                                        if (scratch.local_names.resolve(gnid)) |gname| {
                                            const mapped = font.agl.lookupGlyphName(gname);
                                            if (!mapped.isEmpty()) {
                                                enc_table.entries[cur_code] = mapped;
                                            } else if (fm.tt_gid_to_unicode != null and std.mem.startsWith(u8, gname, "gid") and gname.len > 3) {
                                                if (std.fmt.parseInt(u16, gname[3..], 10)) |gid| {
                                                    if (fm.tt_gid_to_unicode.?.lookup(gid)) |cp| {
                                                        if (cp != 0) {
                                                            enc_table.entries[cur_code] = font.agl.UnicodeMapping.fromCodepoint(cp);
                                                        }
                                                    }
                                                } else |_| {}
                                            } else if (is_type3 and cur_code >= 0x20 and cur_code <= 0x7E and enc_table.entries[cur_code].isEmpty()) {
                                                enc_table.entries[cur_code] = font.agl.UnicodeMapping.fromCodepoint(@intCast(cur_code));
                                            }
                                        }
                                        cur_code += 1;
                                    }
                                },
                                else => {},
                            }
                        }
                    }
                }
                fm.encoding_table = enc_table;
            },
            else => {},
        }
    } else {
        if (!is_truetype and !is_type3) {
            if (try loadEmbeddedType1OrCffEncoding(doc, scratch, font_dict, tu_missing_or_empty)) |embedded_enc| {
                fm.encoding_table = embedded_enc;
            }
        }
        if (fm.encoding_table == null) {
            if (fm.std14_fallback) |s14| {
                fm.encoding_table = font.encoding.EncodingTable.fromBase(s14.defaultEncoding());
            } else if (!is_symbolic) {
                fm.encoding_table = font.encoding.EncodingTable.fromBase(if (is_truetype) .win_ansi else .standard);
            }
        }
    }

    // Parse `/FirstChar` + `/Widths` (scaled by `/FontMatrix[0] * 1000` for Type 3).
    var width_scale: f64 = 1.0;
    if (is_type3) {
        if (font_dict.get(.FontMatrix)) |fm_entry| {
            const fm_val = try resolveOrNull(doc, scratch, fm_entry);
            if (fm_val.asArray()) |marr| {
                if (marr.len >= 1) {
                    if (try resolveNumber(doc, scratch, marr[0])) |m0| {
                        if (@abs(m0) > 1e-9) width_scale = @abs(m0) * 1000.0;
                    }
                }
            }
        }
    }

    const first_char: i64 = (try resolveInt(doc, scratch, font_dict.get(.FirstChar))) orelse 0;
    var has_explicit_widths = false;
    if (font_dict.get(.Widths)) |w_entry| {
        const w_val = try resolveOrNull(doc, scratch, w_entry);
        if (w_val.asArray()) |w_arr| {
            has_explicit_widths = w_arr.len > 0;
            for (w_arr, 0..) |item, i| {
                const code_i = first_char + @as(i64, @intCast(i));
                if (code_i < 0 or code_i > 255) continue;
                if (try resolveNumber(doc, scratch, item)) |w| {
                    fm.setSimpleWidth(@intCast(code_i), @floatCast(w * width_scale));
                }
            }
        }
    }

    // Load embedded TrueType `/FontFile2` when encoding is absent (including partial `/ToUnicode` fallback) or widths are missing.
    const need_tt_cmap = (fm.encoding_table == null);
    const need_tt_widths = (!has_explicit_widths and fm.std14_fallback == null);
    if (need_tt_cmap or need_tt_widths) {
        loadEmbeddedTrueType(doc, scratch, out_alloc, font_dict, &fm, need_tt_cmap, need_tt_widths, tu_missing_or_empty) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    }

    // Ensure non-CID fonts always have an encoding fallback when ToUnicode & TrueType cmap are absent.
    if (fm.encoding_table == null and tu_missing_or_empty and fm.tt_gid_to_unicode == null) {
        fm.encoding_table = font.encoding.EncodingTable.fromBase(.win_ansi);
    }

    fm.space_width = blk: {
        if (fm.hasSimpleWidth(' ') and fm.simple_widths[' '] > 0.0) break :blk fm.simple_widths[' '];
        if (fm.std14_fallback) |s14| break :blk s14.spaceWidth1000();
        break :blk 250.0;
    };

    return fm;
}

const max_partial_tu_type1_stream_bytes: u64 = 128 * 1024;
const max_partial_tu_sfnt_compressed_bytes: u64 = 4 * 1024 * 1024;

const ParsedCMapStream = struct {
    cmap: font.cmap.CMap,
    predefined_fallback: ?font.cjk.PredefinedCMap = null,
};

fn parseCMapStreamWithUseCMap(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    st: core.StreamRef,
    depth: u8,
) anyerror!?ParsedCMapStream {
    const decoded = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer scratch.backing_allocator.free(decoded);

    var cm = try font.cmap.CMap.parse(out_alloc, decoded);
    errdefer cm.deinit(out_alloc);

    var predefined_fallback: ?font.cjk.PredefinedCMap = null;
    var base_name: ?[]const u8 = null;

    if (st.dict.get(.UseCMap)) |uc_entry| {
        const uc_val = try resolveOrNull(doc, scratch, uc_entry);
        switch (uc_val) {
            .name => |nid| {
                base_name = scratch.local_names.resolve(nid);
            },
            .stream => |base_st| {
                if (depth < 16) {
                    if (try parseCMapStreamWithUseCMap(doc, scratch, out_alloc, base_st, depth + 1)) |base_parsed_in| {
                        var base_parsed = base_parsed_in;
                        defer base_parsed.cmap.deinit(out_alloc);
                        try cm.inheritBase(out_alloc, &base_parsed.cmap);
                        predefined_fallback = base_parsed.predefined_fallback;
                    }
                }
            },
            else => {},
        }
    }

    if (base_name == null and cm.use_cmap_name.len > 0) {
        base_name = cm.use_cmap_name;
    }

    if (base_name) |bname| {
        if (font.cjk.PredefinedCMap.fromName(bname)) |pc| {
            predefined_fallback = pc;
            if (!cm.has_explicit_wmode) cm.writing_mode = pc.writingMode();
            if (pc.isIdentity()) {
                cm.is_identity = true;
                var id_cm = font.cmap.CMap.identity(cm.writing_mode);
                try cm.inheritBase(out_alloc, &id_cm);
            }
        } else {
            if (!cm.has_explicit_wmode and (std.mem.endsWith(u8, bname, "-V") or std.mem.eql(u8, bname, "V"))) {
                cm.writing_mode = .vertical;
            }
            if (isUtf16PredefinedCMap(bname)) {
                cm.is_identity = true;
                var id_cm = font.cmap.CMap.identity(cm.writing_mode);
                try cm.inheritBase(out_alloc, &id_cm);
            }
        }
    }

    return .{
        .cmap = cm,
        .predefined_fallback = predefined_fallback,
    };
}

fn resolveCidForCode(fm: *const font.FontMetrics, code_len: u8, code: u32) u32 {
    if (fm.encoding_cmap) |*enc_cm| {
        if (enc_cm.lookupCid(code_len, code)) |cid| return cid;
    }
    if (fm.predefined_cmap) |pcmap| {
        var raw: [4]u8 = .{ 0, 0, 0, 0 };
        const clen: usize = @min(@max(@as(usize, code_len), 1), 4);
        for (0..clen) |idx| {
            const shift: u5 = @intCast((clen - 1 - idx) * 8);
            raw[idx] = @truncate(code >> shift);
        }
        return pcmap.nextStep(raw[0..clen]).cid;
    }
    return code;
}

fn resolveCidSpaceWidth(fm: *const font.FontMetrics) f32 {
    if (fm.to_unicode) |*tu| {
        if (!tu.isEmpty()) {
            for (tu.bf_single) |e| {
                const is_space = (e.pool_len == 0 and e.payload == 0x20) or
                    (e.pool_len == 1 and e.payload < tu.utf8_pool.len and tu.utf8_pool[e.payload] == ' ');
                if (is_space) {
                    const cid = resolveCidForCode(fm, e.code_len, e.code);
                    const sw = fm.glyphWidth1000(e.code, cid);
                    if (sw >= 50.0 and sw <= 750.0) return sw;
                }
            }
            for (tu.bf_ranges) |e| {
                if (e.base_cp <= 0x20 and (0x20 - @as(u32, e.base_cp)) <= (e.end_code - e.start_code)) {
                    const code = e.start_code + (0x20 - @as(u32, e.base_cp));
                    const cid = resolveCidForCode(fm, e.code_len, code);
                    const sw = fm.glyphWidth1000(code, cid);
                    if (sw >= 50.0 and sw <= 750.0) return sw;
                }
            }
        }
    }

    const candidates = [_][]const u8{ &.{ 0x00, 0x20 }, &.{0x20} };
    for (candidates) |cand| {
        var it = fm.iterateGlyphs(cand);
        if (it.next()) |g| {
            if (it.next() == null and !g.unmapped and std.mem.eql(u8, g.utf8Slice(), " ")) {
                const sw = g.width_em * 1000.0;
                if (sw >= 50.0 and sw <= 750.0) return sw;
            }
        }
    }

    return @min(@max(fm.default_width * 0.25, 200.0), 300.0);
}

fn loadEmbeddedCffRos(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    dict: core.DictView,
) anyerror!?font.cjk.RosKind {
    const fd_entry = dict.get(.FontDescriptor) orelse return null;
    const fd_val = try resolveOrNull(doc, scratch, fd_entry);
    const fd_dict = fd_val.asDict() orelse return null;
    const ff3_entry = fd_dict.get(.FontFile3) orelse return null;
    const ff3_val = try resolveOrNull(doc, scratch, ff3_entry);
    const st = ff3_val.asStream() orelse return null;
    if (st.data_len > max_partial_tu_type1_stream_bytes) return null;
    const raw = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer scratch.backing_allocator.free(raw);
    const ros = font.type1.parseCffRos(raw) orelse return null;
    return font.cjk.RosKind.fromRegistryOrdering(ros.registry, ros.ordering);
}

fn loadEmbeddedType1OrCffEncoding(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    font_dict: core.DictView,
    tu_missing_or_empty: bool,
) anyerror!?font.encoding.EncodingTable {
    const fd_entry = font_dict.get(.FontDescriptor) orelse return null;
    const fd_val = try resolveOrNull(doc, scratch, fd_entry);
    const fd_dict = fd_val.asDict() orelse return null;

    var is_type1_stream = false;
    const ff_entry = if (fd_dict.get(.FontFile)) |e| blk: {
        is_type1_stream = true;
        break :blk e;
    } else fd_dict.get(.FontFile3) orelse return null;

    const ff_val = try resolveOrNull(doc, scratch, ff_entry);
    const st = ff_val.asStream() orelse return null;

    if (!is_type1_stream) {
        if (try resolveNameStr(doc, scratch, st.dict.get(.Subtype))) |sub| {
            if (std.mem.eql(u8, sub, "CIDFontType0C")) return null;
        }
    }
    if (!tu_missing_or_empty and st.data_len >= max_partial_tu_type1_stream_bytes) return null;

    const raw = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer scratch.backing_allocator.free(raw);

    return font.type1.parseFontProgramEncoding(raw);
}

fn loadEmbeddedTrueType(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    dict: core.DictView,
    fm: *font.FontMetrics,
    build_rev_cmap: bool,
    keep_hmtx: bool,
    allow_large_sfnt: bool,
) anyerror!void {
    const fd_entry = dict.get(.FontDescriptor) orelse return;
    const fd_val = try resolveOrNull(doc, scratch, fd_entry);
    const fd_dict = fd_val.asDict() orelse return;

    const ff2_entry = fd_dict.get(.FontFile2) orelse return;
    const ff2_val = try resolveOrNull(doc, scratch, ff2_entry);
    const st = ff2_val.asStream() orelse return;
    if (!allow_large_sfnt and !keep_hmtx and st.data_len > max_partial_tu_sfnt_compressed_bytes) return;

    // Decode SFNT into backing allocator and free immediately so 14 MiB glyf binaries never bloat ResourceTable.arena.
    const raw = doc.decodeStreamToBacking(scratch, st) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer scratch.backing_allocator.free(raw);
    if (raw.len < 12) return;

    const tt = font.truetype.TrueTypeFont.parse(raw) catch return;
    if (build_rev_cmap) {
        if (!fm.is_cid) {
            if (try tt.buildSimpleEncodingTable(scratch.backing_allocator)) |enc_table| {
                fm.encoding_table = enc_table;
            } else {
                fm.tt_gid_to_unicode = try tt.buildGidToUnicode(out_alloc);
            }
        } else {
            fm.tt_gid_to_unicode = try tt.buildGidToUnicode(out_alloc);
        }
    }
    if (keep_hmtx and tt.hmtx.len >= 4 and tt.number_of_h_metrics > 0) {
        const owned_hmtx = try out_alloc.dupe(u8, tt.hmtx);
        const owned_cmap: []const u8 = if (!fm.is_cid and tt.cmap.len > 0) try out_alloc.dupe(u8, tt.cmap) else &.{};
        fm.tt_font = .{
            .data = &.{},
            .units_per_em = tt.units_per_em,
            .num_glyphs = tt.num_glyphs,
            .number_of_h_metrics = tt.number_of_h_metrics,
            .hmtx = owned_hmtx,
            .cmap = owned_cmap,
            .post = &.{},
        };
    }
}

fn parseCidWidths(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    arr: []const core.Value,
) anyerror!font.CidWidths {
    var ranges: std.ArrayListUnmanaged(font.CidWidthRange) = .empty;
    defer ranges.deinit(scratch.backing_allocator);

    var i: usize = 0;
    while (i + 1 < arr.len) {
        const c_first_i = (try resolveInt(doc, scratch, arr[i])) orelse {
            i += 1;
            continue;
        };
        if (c_first_i < 0 or c_first_i > std.math.maxInt(u32)) {
            i += 1;
            continue;
        }
        const c_first: u32 = @intCast(c_first_i);
        const second = try resolveOrNull(doc, scratch, arr[i + 1]);
        if (second.asArray()) |w_list| {
            // Format 1: `c [w1 w2 ... wn]`
            for (w_list, 0..) |w_item, offset| {
                const cid = std.math.add(u32, c_first, @intCast(offset)) catch break;
                const w = (try resolveNumber(doc, scratch, w_item)) orelse continue;
                try ranges.append(scratch.backing_allocator, .{
                    .first_cid = cid,
                    .last_cid = cid,
                    .width_1000 = @floatCast(w),
                });
            }
            i += 2;
        } else if (i + 2 < arr.len) {
            // Format 2: `c_first c_last w`
            const c_last_i = second.asInt() orelse {
                i += 1;
                continue;
            };
            const w = (try resolveNumber(doc, scratch, arr[i + 2])) orelse {
                i += 3;
                continue;
            };
            if (c_last_i >= c_first_i and c_last_i <= std.math.maxInt(u32)) {
                try ranges.append(scratch.backing_allocator, .{
                    .first_cid = c_first,
                    .last_cid = @intCast(c_last_i),
                    .width_1000 = @floatCast(w),
                });
            }
            i += 3;
        } else {
            break;
        }
    }

    return font.CidWidths.build(out_alloc, ranges.items);
}

fn parseCidVerticalMetrics(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    out_alloc: std.mem.Allocator,
    arr: []const core.Value,
) anyerror!font.CidVerticalMetrics {
    var ranges: std.ArrayListUnmanaged(font.CidVerticalRange) = .empty;
    defer ranges.deinit(scratch.backing_allocator);

    var i: usize = 0;
    while (i + 1 < arr.len) {
        const c_first_i = (try resolveInt(doc, scratch, arr[i])) orelse {
            i += 1;
            continue;
        };
        if (c_first_i < 0 or c_first_i > std.math.maxInt(u32)) {
            i += 1;
            continue;
        }
        const c_first: u32 = @intCast(c_first_i);
        const second = try resolveOrNull(doc, scratch, arr[i + 1]);
        if (second.asArray()) |v_list| {
            // Format 1: `c [w1y vx vy ...]`
            var k: usize = 0;
            var offset: u32 = 0;
            while (k + 2 < v_list.len) : ({
                k += 3;
                offset += 1;
            }) {
                const cid = std.math.add(u32, c_first, offset) catch break;
                const w1y = (try resolveNumber(doc, scratch, v_list[k])) orelse continue;
                const vx = (try resolveNumber(doc, scratch, v_list[k + 1])) orelse continue;
                const vy = (try resolveNumber(doc, scratch, v_list[k + 2])) orelse continue;
                try ranges.append(scratch.backing_allocator, .{
                    .first_cid = cid,
                    .last_cid = cid,
                    .w1y_1000 = @floatCast(w1y),
                    .vx_1000 = @floatCast(vx),
                    .vy_1000 = @floatCast(vy),
                });
            }
            i += 2;
        } else if (i + 4 < arr.len) {
            // Format 2: `c_first c_last w1y vx vy`
            const c_last_i = second.asInt() orelse {
                i += 1;
                continue;
            };
            const w1y = (try resolveNumber(doc, scratch, arr[i + 2])) orelse {
                i += 5;
                continue;
            };
            const vx = (try resolveNumber(doc, scratch, arr[i + 3])) orelse {
                i += 5;
                continue;
            };
            const vy = (try resolveNumber(doc, scratch, arr[i + 4])) orelse {
                i += 5;
                continue;
            };
            if (c_last_i >= c_first_i and c_last_i <= std.math.maxInt(u32)) {
                try ranges.append(scratch.backing_allocator, .{
                    .first_cid = c_first,
                    .last_cid = @intCast(c_last_i),
                    .w1y_1000 = @floatCast(w1y),
                    .vx_1000 = @floatCast(vx),
                    .vy_1000 = @floatCast(vy),
                });
            }
            i += 5;
        } else {
            break;
        }
    }

    return font.CidVerticalMetrics.build(out_alloc, ranges.items);
}

fn isUtf16PredefinedCMap(name: []const u8) bool {
    return std.mem.indexOf(u8, name, "UTF16") != null or std.mem.indexOf(u8, name, "UCS2") != null;
}

fn resolveOrNull(doc: *const core.Document, scratch: *core.PageScratch, val: core.Value) std.mem.Allocator.Error!core.Value {
    return doc.resolveIndirect(scratch, val) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null_val,
    };
}

fn resolveInt(doc: *const core.Document, scratch: *core.PageScratch, maybe_val: ?core.Value) std.mem.Allocator.Error!?i64 {
    const val = maybe_val orelse return null;
    const direct = try resolveOrNull(doc, scratch, val);
    return direct.asInt();
}

fn resolveNumber(doc: *const core.Document, scratch: *core.PageScratch, maybe_val: ?core.Value) std.mem.Allocator.Error!?f64 {
    const val = maybe_val orelse return null;
    const direct = try resolveOrNull(doc, scratch, val);
    return direct.asNumber();
}

fn resolveString(doc: *const core.Document, scratch: *core.PageScratch, maybe_val: ?core.Value) std.mem.Allocator.Error!?[]const u8 {
    const val = maybe_val orelse return null;
    const direct = try resolveOrNull(doc, scratch, val);
    const s = direct.asString() orelse return null;
    return s.bytes;
}

fn resolveNameStr(doc: *const core.Document, scratch: *core.PageScratch, maybe_val: ?core.Value) std.mem.Allocator.Error!?[]const u8 {
    const val = maybe_val orelse return null;
    const direct = try resolveOrNull(doc, scratch, val);
    const nid = direct.asName() orelse return null;
    return scratch.local_names.resolve(nid);
}

fn buildTestPdf(allocator: std.mem.Allocator, objects: []const []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "%PDF-1.4\n");

    const offsets = try allocator.alloc(usize, objects.len);
    defer allocator.free(offsets);

    for (objects, 0..) |body, idx| {
        offsets[idx] = out.items.len;
        var hdr: [32]u8 = undefined;
        const h = try std.fmt.bufPrint(&hdr, "{d} 0 obj\n", .{idx + 1});
        try out.appendSlice(allocator, h);
        try out.appendSlice(allocator, body);
        try out.appendSlice(allocator, "\nendobj\n");
    }

    const xref_off = out.items.len;
    var xhdr: [64]u8 = undefined;
    const xh = try std.fmt.bufPrint(&xhdr, "xref\n0 {d}\n0000000000 65535 f \n", .{objects.len + 1});
    try out.appendSlice(allocator, xh);
    for (offsets) |off| {
        var line: [32]u8 = undefined;
        const l = try std.fmt.bufPrint(&line, "{d:0>10} 00000 n \n", .{off});
        try out.appendSlice(allocator, l);
    }
    var tr: [128]u8 = undefined;
    const t = try std.fmt.bufPrint(
        &tr,
        "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ objects.len + 1, xref_off },
    );
    try out.appendSlice(allocator, t);
    return out.toOwnedSlice(allocator);
}

fn buildSymbolicMacFormat6TestSfnt(allocator: std.mem.Allocator) ![]u8 {
    // Mirrors tracemonkey.pdf Calibri subsets (206/221/797 0 R):
    // numGlyphs = 51, only cmap subtable is (platform=1 Mac, encoding=0 Roman, format=6)
    // covering 0x21..0x4C where 0x21->GID 38, 0x22->GID 50, 0x23->GID 1, 0x4C->GID 2.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    const w16 = struct {
        fn put(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
            var b: [2]u8 = undefined;
            std.mem.writeInt(u16, &b, v, .big);
            try list.appendSlice(alloc, &b);
        }
    }.put;
    const w32 = struct {
        fn put(list: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .big);
            try list.appendSlice(alloc, &b);
        }
    }.put;

    var head = [_]u8{0} ** 54;
    std.mem.writeInt(u16, head[18..20], 2048, .big);
    var maxp = [_]u8{0} ** 6;
    std.mem.writeInt(u16, maxp[4..6], 51, .big);

    const first_code: u16 = 0x21;
    const entry_count: u16 = 44; // 0x21..0x4C inclusive
    var cmap_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer cmap_buf.deinit(allocator);
    try w16(&cmap_buf, allocator, 0); // version
    try w16(&cmap_buf, allocator, 1); // numTables
    try w16(&cmap_buf, allocator, 1); // platformID = Mac
    try w16(&cmap_buf, allocator, 0); // encodingID = Roman
    try w32(&cmap_buf, allocator, 12); // offset
    try w16(&cmap_buf, allocator, 6); // format 6
    try w16(&cmap_buf, allocator, 10 + entry_count * 2); // length
    try w16(&cmap_buf, allocator, 0); // language
    try w16(&cmap_buf, allocator, first_code);
    try w16(&cmap_buf, allocator, entry_count);
    var i: u16 = 0;
    while (i < entry_count) : (i += 1) {
        const gid: u16 = switch (first_code + i) {
            0x21 => 38,
            0x22 => 50,
            0x23 => 1,
            0x2E => 33,
            0x33 => 34,
            0x36 => 35,
            0x4C => 2,
            else => @intCast(3 + (i % 40)),
        };
        try w16(&cmap_buf, allocator, gid);
    }

    const TableSpec = struct { tag: *const [4]u8, bytes: []const u8 };
    const tables = [_]TableSpec{
        .{ .tag = "cmap", .bytes = cmap_buf.items },
        .{ .tag = "head", .bytes = &head },
        .{ .tag = "maxp", .bytes = &maxp },
    };

    try w32(&out, allocator, 0x00010000);
    try w16(&out, allocator, tables.len);
    try w16(&out, allocator, 32);
    try w16(&out, allocator, 1);
    try w16(&out, allocator, 16);

    var cur_off: u32 = 12 + tables.len * 16;
    for (tables) |t| {
        try out.appendSlice(allocator, t.tag);
        try w32(&out, allocator, 0);
        try w32(&out, allocator, cur_off);
        try w32(&out, allocator, @intCast(t.bytes.len));
        cur_off += @intCast((t.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |t| {
        try out.appendSlice(allocator, t.bytes);
        while (out.items.len % 4 != 0) try out.append(allocator, 0);
    }
    return out.toOwnedSlice(allocator);
}

test "decodeFontDict decodes symbolic TrueType with MacRoman format 6 cmap and empty ToUnicode" {
    const gpa = std.testing.allocator;
    const sfnt = try buildSymbolicMacFormat6TestSfnt(gpa);
    defer gpa.free(sfnt);

    var ff2_obj: std.ArrayListUnmanaged(u8) = .empty;
    defer ff2_obj.deinit(gpa);
    {
        var hdr: [64]u8 = undefined;
        const h = try std.fmt.bufPrint(&hdr, "<< /Length {d} >>\nstream\n", .{sfnt.len});
        try ff2_obj.appendSlice(gpa, h);
        try ff2_obj.appendSlice(gpa, sfnt);
        try ff2_obj.appendSlice(gpa, "\nendstream");
    }

    const empty_tu_stream =
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n";
    var tu_obj: std.ArrayListUnmanaged(u8) = .empty;
    defer tu_obj.deinit(gpa);
    {
        var hdr: [64]u8 = undefined;
        const h = try std.fmt.bufPrint(&hdr, "<< /Length {d} >>\nstream\n", .{empty_tu_stream.len});
        try tu_obj.appendSlice(gpa, h);
        try tu_obj.appendSlice(gpa, empty_tu_stream);
        try tu_obj.appendSlice(gpa, "\nendstream");
    }

    const pdf_bytes = try buildTestPdf(gpa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> >>",
        "<< /Type /Font /Subtype /TrueType /BaseFont /BTMOLE+Calibri /FirstChar 33 /LastChar 76 /FontDescriptor 5 0 R /ToUnicode 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /BTMOLE+Calibri /Flags 4 /FontFile2 7 0 R >>",
        tu_obj.items,
        ff2_obj.items,
    });
    defer gpa.free(pdf_bytes);

    var doc = try core.Document.open(gpa, core.ByteSource.fromMemory(pdf_bytes), .{});
    defer doc.close();

    var table = try ResourceTable.buildForDocument(&doc, gpa);
    defer table.deinit();

    const fm = table.getFont(.{ .num = 4, .gen = 0 }) orelse return error.TestUnexpectedResult;
    var glyphs: std.ArrayListUnmanaged(font.DecodedGlyph) = .empty;
    defer glyphs.deinit(gpa);
    try fm.decodeString(&.{ 0x21, 0x22, 0x23, 0x4C }, gpa, &glyphs);
    try std.testing.expectEqual(@as(usize, 4), glyphs.items.len);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    for (glyphs.items) |g| {
        try std.testing.expect(!g.unmapped);
        try out.appendSlice(gpa, g.utf8Slice());
    }
    try std.testing.expectEqualStrings("!\"#L", out.items);
}

test "decodeFontDict propagates error.OutOfMemory instead of silently dropping ToUnicode" {
    const gpa = std.testing.allocator;
    const tu_body =
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n1 beginbfchar\n<01> <65E5>\nendbfchar\n";
    var tu_obj: std.ArrayListUnmanaged(u8) = .empty;
    defer tu_obj.deinit(gpa);
    {
        var hdr: [64]u8 = undefined;
        const h = try std.fmt.bufPrint(&hdr, "<< /Length {d} >>\nstream\n", .{tu_body.len});
        try tu_obj.appendSlice(gpa, h);
        try tu_obj.appendSlice(gpa, tu_body);
        try tu_obj.appendSlice(gpa, "\nendstream");
    }

    const pdf_bytes = try buildTestPdf(gpa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /CustomFont /ToUnicode 5 0 R >>",
        tu_obj.items,
    });
    defer gpa.free(pdf_bytes);

    var doc = try core.Document.open(gpa, core.ByteSource.fromMemory(pdf_bytes), .{});
    defer doc.close();

    var ref_scratch = doc.createScratch(gpa);
    defer ref_scratch.deinit();
    const font_val = try doc.resolveObject(&ref_scratch, .{ .num = 4, .gen = 0 });
    const font_dict = font_val.asDict() orelse return error.TestUnexpectedResult;

    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const fa = failing.allocator();
        var scratch = doc.createScratch(fa);
        defer scratch.deinit();
        var arena = std.heap.ArenaAllocator.init(fa);
        defer arena.deinit();

        const fm = decodeFontDict(&doc, &scratch, arena.allocator(), font_dict) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        // If decodeFontDict succeeded without returning OOM, /ToUnicode MUST NOT have been silently dropped.
        try std.testing.expect(fm.to_unicode != null);
        var glyphs: std.ArrayListUnmanaged(font.DecodedGlyph) = .empty;
        defer glyphs.deinit(gpa);
        try fm.decodeString(&.{0x01}, gpa, &glyphs);
        try std.testing.expectEqualStrings("日", glyphs.items[0].utf8Slice());
        break;
    }
}
