const std = @import("std");
const core = @import("../core/core.zig");
const font = @import("../font/font.zig");
const content = @import("../content/content.zig");
const resources = @import("resources.zig");

/// Per-page extraction result produced lock-free by a single worker.
pub const PageResult = struct {
    text: []u8,
    glyphs_extracted: u64,
    triage: core.PageTriage,
    needs_ocr: bool,
};

/// Returns the visible page rectangle (`CropBox ∩ MediaBox`, falling back to `CropBox` or `MediaBox`).
pub fn visiblePageBox(page: core.PageMeta) content.Rect {
    const media = content.Rect.fromArray(page.media_box);
    const crop = content.Rect.fromArray(page.crop_box);
    const inter = if (!media.isEmpty() and !crop.isEmpty()) crop.intersect(media) else crop;
    return if (!inter.isEmpty()) inter else if (!crop.isEmpty()) crop else media;
}

/// Resolves an indirect PDF reference, converting malformed-PDF errors to `.null_val`
/// while ALWAYS propagating `error.OutOfMemory` so memory budgets never fail silently.
pub fn resolveIndirectNonFatal(
    doc: *const core.Document,
    scratch: *core.PageScratch,
    val: core.Value,
) std.mem.Allocator.Error!core.Value {
    return doc.resolveIndirect(scratch, val) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null_val,
    };
}

const ResourceScope = struct {
    /// Ordered leaf-to-root resource dictionaries for the current page or Form XObject.
    dicts: []const core.DictView = &.{},
    /// Optional `/StructParents` key for `/MCID` -> `/StructTreeRoot /ParentTree` resolution.
    struct_parents: ?i64 = null,
};

const CachedForm = struct {
    stream_bytes: []const u8,
    matrix: content.Matrix,
    bbox: ?content.Rect,
    resource_token: usize,
};

const CachedImage = struct {
    width: u32 = 0,
    height: u32 = 0,
};

const CachedXObject = union(enum) {
    none,
    image: CachedImage,
    form: CachedForm,
};

const CachedLocalFont = struct {
    cat_dict_ptr: usize,
    key_b: u64,
    metrics: *const font.FontMetrics,
};

const ScopedResourceEntry = struct {
    val: core.Value,
    cat_dict_ptr: usize,
    name_id: u32,
};

const McidSparsePair = struct {
    mcid: i64,
    raw_bytes: []const u8,
};

const McidParentTable = struct {
    sp_key: i64,
    dense: []const ?[]const u8 = &.{},
    sparse: []const McidSparsePair = &.{},
};

/// Page-scoped resource resolver and bounded Form XObject cache implementing the
/// `PageTapeBuilder` resolver contract on `PageScratch`.
pub const PageResolver = struct {
    pub const max_scope_depth: usize = 20;
    pub const max_form_cache_entries: usize = 128;
    pub const max_form_cache_bytes: usize = 8 * 1024 * 1024;

    doc: *const core.Document,
    res_table: *const resources.ResourceTable,
    scratch: *core.PageScratch,
    page_ref: core.ObjRef = core.ObjRef.init(0, 0),
    page_struct_parents_loaded: bool = false,
    page_struct_parents: ?i64 = null,

    /// Resource scope stack (index 0 = page `/Resources` chain, deeper = Form XObject `/Resources`).
    scopes: [max_scope_depth]ResourceScope = undefined,
    scope_depth: usize = 0,
    /// Temporary Form XObject scope storage indexed by `resource_token`.
    form_scopes: std.ArrayListUnmanaged(ResourceScope) = .empty,
    /// Compact cache of inline or late-discovered indirect fonts on this page.
    local_fonts: std.ArrayListUnmanaged(CachedLocalFont) = .empty,
    /// Cache of resolved indirect category sub-dictionaries (e.g. `/Font 10 0 R`, `/XObject 11 0 R`).
    resolved_cat_dicts: std.AutoHashMapUnmanaged(u64, core.DictView) = .empty,
    /// Bounded page-scoped cache of decoded XObjects keyed by `ObjRef.toKey()` (`u64`).
    xobj_cache: std.AutoHashMapUnmanaged(u64, CachedXObject) = .empty,
    /// Bounded page-scoped cache of decoded annotation `/AP /N` streams keyed by `ObjRef.toKey()`.
    annot_stream_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    /// Lazily populated `/StructParents` -> `MCID` `/ActualText` lookup tables.
    mcid_tables: std.ArrayListUnmanaged(McidParentTable) = .empty,
    form_cache_bytes: usize = 0,
    /// Indirect `ObjRef` and pixel dimensions of the most recently resolved Image XObject.
    last_image_ref: ?core.ObjRef = null,
    last_image_dims: [2]u32 = .{ 0, 0 },
    /// When true (text-only `extractUtf8` path), skips decoding and executing Form XObjects when
    /// neither the Form nor any ancestor scope provides `/Font` or `/Properties`.
    skip_vector_forms: bool = false,
    /// Set to true if at least one vector-only Form XObject was skipped on this page.
    skipped_vector_forms: bool = false,
    /// Latched to true when a non-error-returning `Executor` sink callback (`lookupFont` /
    /// `lookupPropertyActualText`) hits `error.OutOfMemory`, then propagated immediately.
    oom: bool = false,

    pub fn init(
        doc: *const core.Document,
        res_table: *const resources.ResourceTable,
        scratch: *core.PageScratch,
        page: core.PageMeta,
    ) anyerror!PageResolver {
        var self = PageResolver{
            .doc = doc,
            .res_table = res_table,
            .scratch = scratch,
            .page_ref = page.ref,
        };

        // Resolve page's `/Resources` chain once into `scratch.allocator()`.
        var page_dicts: std.ArrayListUnmanaged(core.DictView) = .empty;
        if (page.resources_chain.len > 0) {
            for (page.resources_chain) |rv| {
                const resolved = try resolveIndirectNonFatal(doc, scratch, rv);
                if (resolved.asDict()) |d| {
                    try page_dicts.append(scratch.allocator(), d);
                }
            }
        } else if (page.resources) |rv| {
            const resolved = try resolveIndirectNonFatal(doc, scratch, rv);
            if (resolved.asDict()) |d| {
                try page_dicts.append(scratch.allocator(), d);
            }
        }

        self.scopes[0] = .{ .dicts = page_dicts.items };
        self.scope_depth = 1;
        return self;
    }

    fn currentScope(self: *const PageResolver) ResourceScope {
        if (self.scope_depth == 0) return .{};
        return self.scopes[self.scope_depth - 1];
    }

    fn hasAncestorFontOrProperties(self: *const PageResolver) bool {
        var s_idx: usize = self.scope_depth;
        while (s_idx > 0) {
            s_idx -= 1;
            for (self.scopes[s_idx].dicts) |res_dict| {
                if (res_dict.get(.Font) != null or res_dict.get(.Properties) != null) {
                    return true;
                }
            }
        }
        return false;
    }

    fn lookupDictDynamic(self: *const PageResolver, dict: core.DictView, key_name: []const u8) ?core.Value {
        const nid = self.scratch.local_names.lookup(key_name) orelse return null;
        return dict.get(nid);
    }

    fn extractStructParentsFromDict(self: *PageResolver, dict: core.DictView) std.mem.Allocator.Error!?i64 {
        const sp_val = self.lookupDictDynamic(dict, "StructParents") orelse return null;
        const direct = try resolveIndirectNonFatal(self.doc, self.scratch, sp_val);
        return direct.asInt();
    }

    fn ensurePageStructParents(self: *PageResolver) std.mem.Allocator.Error!?i64 {
        if (self.page_struct_parents_loaded) return self.page_struct_parents;
        self.page_struct_parents_loaded = true;
        if (self.page_ref.num == 0) return null;
        const page_val = self.doc.resolveObject(self.scratch, self.page_ref) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const page_dict = page_val.asDict() orelse return null;
        self.page_struct_parents = try self.extractStructParentsFromDict(page_dict);
        return self.page_struct_parents;
    }

    fn activeStructParents(self: *PageResolver) std.mem.Allocator.Error!?i64 {
        var s_idx: usize = self.scope_depth;
        while (s_idx > 1) {
            s_idx -= 1;
            if (self.scopes[s_idx].struct_parents) |sp| return sp;
        }
        return self.ensurePageStructParents();
    }

    /// Look up a named entry inside a sub-dictionary (e.g. `.Font`, `.XObject`, `.Properties`),
    /// searching current scope first and falling back to parent scopes if absent.
    fn findResourceEntryWithScope(
        self: *PageResolver,
        category: core.NameId,
        name: []const u8,
    ) std.mem.Allocator.Error!?ScopedResourceEntry {
        var cached_nid: ?core.NameId = self.scratch.local_names.lookup(name);
        var s_idx: usize = self.scope_depth;
        while (s_idx > 0) {
            s_idx -= 1;
            for (self.scopes[s_idx].dicts) |res_dict| {
                const cat_val = res_dict.get(category) orelse continue;
                const cat_dict: core.DictView = switch (cat_val) {
                    .dict => |d| d,
                    .indirect => |ref| blk: {
                        const key = ref.toKey();
                        if (self.resolved_cat_dicts.get(key)) |cached| break :blk cached;
                        const cat_direct = try resolveIndirectNonFatal(self.doc, self.scratch, cat_val);
                        const d = cat_direct.asDict() orelse continue;
                        try self.resolved_cat_dicts.put(self.scratch.allocator(), key, d);
                        break :blk d;
                    },
                    else => continue,
                };
                const nid = cached_nid orelse blk: {
                    const found = self.scratch.local_names.lookup(name) orelse continue;
                    cached_nid = found;
                    break :blk found;
                };
                if (cat_dict.get(nid)) |entry| {
                    return .{
                        .val = entry,
                        .cat_dict_ptr = @intFromPtr(cat_dict.entries.ptr),
                        .name_id = @intFromEnum(nid),
                    };
                }
            }
        }
        return null;
    }

    fn findResourceEntry(self: *PageResolver, category: core.NameId, name: []const u8) std.mem.Allocator.Error!?core.Value {
        if (try self.findResourceEntryWithScope(category, name)) |found| return found.val;
        return null;
    }

    pub fn lookupFont(self: *PageResolver, name: []const u8) ?*const font.FontMetrics {
        if (self.oom) return null;
        const found = (self.findResourceEntryWithScope(.Font, name) catch {
            self.oom = true;
            return null;
        }) orelse return null;
        const entry = found.val;
        if (entry == .indirect) {
            if (self.res_table.getFont(entry.indirect)) |fm| {
                return fm;
            }
            const ref_key = entry.indirect.toKey();
            for (self.local_fonts.items) |item| {
                if (item.cat_dict_ptr == 0 and item.key_b == ref_key) return item.metrics;
            }
            const direct = resolveIndirectNonFatal(self.doc, self.scratch, entry) catch {
                self.oom = true;
                return null;
            };
            const fdict = direct.asDict() orelse return null;
            const ptr = self.allocDecodedFont(fdict) orelse return null;
            self.local_fonts.append(self.scratch.allocator(), .{
                .cat_dict_ptr = 0,
                .key_b = ref_key,
                .metrics = ptr,
            }) catch {
                self.oom = true;
                return null;
            };
            return ptr;
        }
        if (entry.asDict()) |fdict| {
            const ptr_key = if (found.cat_dict_ptr != 0) found.cat_dict_ptr else 1;
            const nid_key: u64 = found.name_id;
            for (self.local_fonts.items) |item| {
                if (item.cat_dict_ptr == ptr_key and item.key_b == nid_key) return item.metrics;
            }
            const ptr = self.allocDecodedFont(fdict) orelse return null;
            self.local_fonts.append(self.scratch.allocator(), .{
                .cat_dict_ptr = ptr_key,
                .key_b = nid_key,
                .metrics = ptr,
            }) catch {
                self.oom = true;
                return null;
            };
            return ptr;
        }
        return null;
    }

    fn allocDecodedFont(self: *PageResolver, fdict: core.DictView) ?*const font.FontMetrics {
        const a = self.scratch.allocator();
        const fm_val = resources.decodeFontDict(self.doc, self.scratch, a, fdict) catch |err| {
            if (err == error.OutOfMemory) self.oom = true;
            return null;
        };
        const ptr = a.create(font.FontMetrics) catch {
            self.oom = true;
            return null;
        };
        ptr.* = fm_val;
        return ptr;
    }

    pub fn lookupPropertyActualText(self: *PageResolver, prop_name: []const u8) ?[]const u8 {
        if (self.oom) return null;
        const entry = (self.findResourceEntry(.Properties, prop_name) catch {
            self.oom = true;
            return null;
        }) orelse return null;
        const direct = resolveIndirectNonFatal(self.doc, self.scratch, entry) catch {
            self.oom = true;
            return null;
        };
        const pdict = direct.asDict() orelse return null;
        if (pdict.get(.ActualText)) |at_val| {
            const at_direct = resolveIndirectNonFatal(self.doc, self.scratch, at_val) catch {
                self.oom = true;
                return null;
            };
            if (at_direct.asString()) |s| return s.bytes;
        }
        if (self.lookupDictDynamic(pdict, "MCID")) |mcid_val| {
            const mcid_direct = resolveIndirectNonFatal(self.doc, self.scratch, mcid_val) catch {
                self.oom = true;
                return null;
            };
            if (mcid_direct.asInt()) |mcid| {
                if (mcid >= 0) return self.lookupMcidActualText(mcid);
            }
        }
        return null;
    }

    pub fn lookupMcidActualText(self: *PageResolver, mcid: i64) ?[]const u8 {
        if (self.oom or mcid < 0) return null;
        return self.lookupMcidActualTextImpl(mcid) catch |err| {
            if (err == error.OutOfMemory) self.oom = true;
            return null;
        };
    }

    fn lookupInMcidTable(tbl: McidParentTable, mcid: i64) ?[]const u8 {
        if (mcid >= 0 and @as(usize, @intCast(mcid)) < tbl.dense.len) {
            if (tbl.dense[@intCast(mcid)]) |s| return s;
        }
        for (tbl.sparse) |pair| {
            if (pair.mcid == mcid) return pair.raw_bytes;
        }
        return null;
    }

    fn lookupMcidActualTextImpl(self: *PageResolver, mcid: i64) std.mem.Allocator.Error!?[]const u8 {
        const sp_key = (try self.activeStructParents()) orelse return null;
        for (self.mcid_tables.items) |tbl| {
            if (tbl.sp_key == sp_key) return lookupInMcidTable(tbl, mcid);
        }

        const built = try self.buildMcidTableForStructParents(sp_key);
        try self.mcid_tables.append(self.scratch.allocator(), built);
        return lookupInMcidTable(built, mcid);
    }

    fn buildMcidTableForStructParents(self: *PageResolver, sp_key: i64) std.mem.Allocator.Error!McidParentTable {
        const empty_tbl = McidParentTable{ .sp_key = sp_key };
        const root_entry = self.doc.trailer.get(.Root) orelse return empty_tbl;
        const root_val = try resolveIndirectNonFatal(self.doc, self.scratch, root_entry);
        const root_dict = root_val.asDict() orelse return empty_tbl;
        const st_entry = root_dict.get(.StructTreeRoot) orelse return empty_tbl;
        const st_val = try resolveIndirectNonFatal(self.doc, self.scratch, st_entry);
        const st_dict = st_val.asDict() orelse return empty_tbl;
        const pt_entry = self.lookupDictDynamic(st_dict, "ParentTree") orelse return empty_tbl;
        const pt_val = try resolveIndirectNonFatal(self.doc, self.scratch, pt_entry);
        const pt_dict = pt_val.asDict() orelse return empty_tbl;

        const target_val = (try self.lookupNumberTree(pt_dict, sp_key, 0)) orelse return empty_tbl;
        const target_direct = try resolveIndirectNonFatal(self.doc, self.scratch, target_val);
        const a = self.scratch.allocator();

        switch (target_direct) {
            .array => |arr| {
                const cap = @min(arr.len, 4096);
                if (cap == 0) return empty_tbl;
                var dense: ?[]?[]const u8 = null;
                var sparse: std.ArrayListUnmanaged(McidSparsePair) = .empty;
                var elem_scratch = core.PageScratch{
                    .backing_allocator = self.scratch.backing_allocator,
                    .arena = std.heap.ArenaAllocator.init(self.scratch.backing_allocator),
                    .retain_limit = 64 * 1024,
                    .local_names = core.NameTable.initOverlay(self.scratch.backing_allocator, &self.doc.names),
                    .objstm_cache = self.scratch.objstm_cache,
                };
                defer {
                    self.scratch.objstm_cache = elem_scratch.objstm_cache;
                    elem_scratch.objstm_cache = .{};
                    elem_scratch.deinit();
                }
                for (arr[0..cap], 0..) |elem_entry, idx| {
                    elem_scratch.reset();
                    const elem_val = try resolveIndirectNonFatal(self.doc, &elem_scratch, elem_entry);
                    const elem_dict = elem_val.asDict() orelse continue;
                    const at_entry = elem_dict.get(.ActualText) orelse continue;
                    const at_val = try resolveIndirectNonFatal(self.doc, &elem_scratch, at_entry);
                    const s = at_val.asString() orelse continue;
                    const copied = try a.dupe(u8, s.bytes);
                    if (dense == null) {
                        const buf = try a.alloc(?[]const u8, cap);
                        @memset(buf, null);
                        dense = buf;
                    }
                    var wrote_sparse = false;
                    if (if (elem_scratch.local_names.lookup("K")) |k_nid| elem_dict.get(k_nid) else null) |k_entry| {
                        const k_val = try resolveIndirectNonFatal(self.doc, &elem_scratch, k_entry);
                        if (k_val.asInt()) |k_mcid| {
                            if (k_mcid >= 0 and k_mcid != @as(i64, @intCast(idx))) {
                                try sparse.append(a, .{ .mcid = k_mcid, .raw_bytes = copied });
                                wrote_sparse = true;
                            }
                        } else if (k_val.asArray()) |k_arr| {
                            for (k_arr) |k_item| {
                                const ki = try resolveIndirectNonFatal(self.doc, &elem_scratch, k_item);
                                if (ki.asInt()) |kv| {
                                    if (kv >= 0) {
                                        try sparse.append(a, .{ .mcid = kv, .raw_bytes = copied });
                                        wrote_sparse = true;
                                    }
                                }
                            }
                        }
                    }
                    if (!wrote_sparse) {
                        dense.?[idx] = copied;
                    }
                }
                if (dense) |buf| {
                    return .{ .sp_key = sp_key, .dense = buf, .sparse = sparse.items };
                }
                return empty_tbl;
            },
            .dict => |elem_dict| {
                const at_entry = elem_dict.get(.ActualText) orelse return empty_tbl;
                const at_val = try resolveIndirectNonFatal(self.doc, self.scratch, at_entry);
                const s = at_val.asString() orelse return empty_tbl;
                const k_entry = self.lookupDictDynamic(elem_dict, "K") orelse return empty_tbl;
                const k_val = try resolveIndirectNonFatal(self.doc, self.scratch, k_entry);
                if (k_val.asInt()) |kv| {
                    if (kv < 0) return empty_tbl;
                    const pair = try a.alloc(McidSparsePair, 1);
                    pair[0] = .{ .mcid = kv, .raw_bytes = s.bytes };
                    return .{ .sp_key = sp_key, .sparse = pair };
                } else if (k_val.asArray()) |k_arr| {
                    var pairs: std.ArrayListUnmanaged(McidSparsePair) = .empty;
                    for (k_arr) |k_item| {
                        const ki = try resolveIndirectNonFatal(self.doc, self.scratch, k_item);
                        if (ki.asInt()) |kv| {
                            if (kv >= 0) try pairs.append(a, .{ .mcid = kv, .raw_bytes = s.bytes });
                        }
                    }
                    if (pairs.items.len == 0) return empty_tbl;
                    return .{ .sp_key = sp_key, .sparse = pairs.items };
                }
                return empty_tbl;
            },
            else => return empty_tbl,
        }
    }

    fn lookupNumberTree(
        self: *PageResolver,
        node_dict: core.DictView,
        target_key: i64,
        depth: u8,
    ) std.mem.Allocator.Error!?core.Value {
        if (depth > 16) return null;

        if (self.lookupDictDynamic(node_dict, "Limits")) |lim_entry| {
            const lim_val = try resolveIndirectNonFatal(self.doc, self.scratch, lim_entry);
            if (lim_val.asArray()) |lim_arr| {
                if (lim_arr.len >= 2) {
                    const lo_v = try resolveIndirectNonFatal(self.doc, self.scratch, lim_arr[0]);
                    const hi_v = try resolveIndirectNonFatal(self.doc, self.scratch, lim_arr[1]);
                    if (lo_v.asInt()) |lo_i| {
                        if (target_key < lo_i) return null;
                    }
                    if (hi_v.asInt()) |hi_i| {
                        if (target_key > hi_i) return null;
                    }
                }
            }
        }

        if (self.lookupDictDynamic(node_dict, "Nums")) |nums_entry| {
            const nums_val = try resolveIndirectNonFatal(self.doc, self.scratch, nums_entry);
            if (nums_val.asArray()) |nums_arr| {
                var i: usize = 0;
                while (i + 1 < nums_arr.len) : (i += 2) {
                    const k_val = try resolveIndirectNonFatal(self.doc, self.scratch, nums_arr[i]);
                    if (k_val.asInt()) |k_int| {
                        if (k_int == target_key) return nums_arr[i + 1];
                    }
                }
            }
        }

        if (node_dict.get(.Kids)) |kids_entry| {
            const kids_val = try resolveIndirectNonFatal(self.doc, self.scratch, kids_entry);
            if (kids_val.asArray()) |kids_arr| {
                for (kids_arr) |kid_entry| {
                    const kid_val = try resolveIndirectNonFatal(self.doc, self.scratch, kid_entry);
                    const kid_dict = kid_val.asDict() orelse continue;
                    if (try self.lookupNumberTree(kid_dict, target_key, depth + 1)) |found| {
                        return found;
                    }
                }
            }
        }

        return null;
    }

    pub fn resolveXObject(self: *PageResolver, name: []const u8) anyerror!content.XObjectKind {
        if (self.oom) return error.OutOfMemory;
        self.last_image_ref = null;
        self.last_image_dims = .{ 0, 0 };
        const entry = (try self.findResourceEntry(.XObject, name)) orelse return .none;
        const obj_ref: ?core.ObjRef = if (entry == .indirect) entry.indirect else null;
        const obj_key: u64 = if (obj_ref) |r| r.toKey() else 0;

        if (obj_key != 0) {
            if (self.xobj_cache.get(obj_key)) |cached| {
                return switch (cached) {
                    .none => blk: {
                        self.skipped_vector_forms = true;
                        break :blk .none;
                    },
                    .image => |img| blk: {
                        self.last_image_ref = obj_ref;
                        self.last_image_dims = .{ img.width, img.height };
                        break :blk .image;
                    },
                    .form => |f| .{ .form = .{
                        .obj_key = obj_key,
                        .stream_bytes = f.stream_bytes,
                        .matrix = f.matrix,
                        .bbox = f.bbox,
                        .resource_token = f.resource_token,
                    } },
                };
            }
        }

        const direct = try resolveIndirectNonFatal(self.doc, self.scratch, entry);
        const st = direct.asStream() orelse return .none;
        const subtype = st.dict.getName(.Subtype) orelse return .none;

        if (subtype == .Image) {
            const w_val = if (st.dict.get(.Width)) |v| try resolveIndirectNonFatal(self.doc, self.scratch, v) else .null_val;
            const h_val = if (st.dict.get(.Height)) |v| try resolveIndirectNonFatal(self.doc, self.scratch, v) else .null_val;
            const pw: u32 = if (w_val.asInt()) |wi| (if (wi > 0) @intCast(@min(wi, std.math.maxInt(u32))) else 0) else 0;
            const ph: u32 = if (h_val.asInt()) |hi| (if (hi > 0) @intCast(@min(hi, std.math.maxInt(u32))) else 0) else 0;
            self.last_image_ref = obj_ref;
            self.last_image_dims = .{ pw, ph };
            if (obj_key != 0 and self.xobj_cache.count() < max_form_cache_entries) {
                try self.xobj_cache.put(self.scratch.allocator(), obj_key, .{ .image = .{ .width = pw, .height = ph } });
            }
            return .image;
        }
        if (subtype != .Form) return .none;

        const form_sp = try self.extractStructParentsFromDict(st.dict);
        var resolved_form_res: ?core.DictView = null;
        if (st.dict.get(.Resources)) |fres_val| {
            const fres_direct = try resolveIndirectNonFatal(self.doc, self.scratch, fres_val);
            if (fres_direct.asDict()) |fres_dict| {
                resolved_form_res = fres_dict;
                // Only skip decoding a Form XObject when neither its own `/Resources` nor any
                // ancestor scope provides `/Font` or `/Properties` (and no `/StructParents` applies).
                if (self.skip_vector_forms and
                    form_sp == null and
                    (try self.activeStructParents()) == null and
                    !self.hasAncestorFontOrProperties() and
                    fres_dict.get(.Font) == null and
                    fres_dict.get(.XObject) == null and
                    fres_dict.get(.Properties) == null)
                {
                    self.skipped_vector_forms = true;
                    if (obj_key != 0 and self.xobj_cache.count() < max_form_cache_entries) {
                        try self.xobj_cache.put(self.scratch.allocator(), obj_key, .none);
                    }
                    return .none;
                }
            }
        }

        const form_bytes = self.doc.decodeStream(self.scratch, st) catch |err| switch (err) {
            error.OutOfMemory, error.StreamTooLarge => return err,
            else => return .none,
        };

        var matrix = content.Matrix.identity;
        if (st.dict.get(.Matrix)) |m_val| {
            const m_direct = try resolveIndirectNonFatal(self.doc, self.scratch, m_val);
            if (m_direct.asArray()) |m_arr| {
                if (m_arr.len >= 6) {
                    var vals: [6]f64 = undefined;
                    var ok = true;
                    for (0..6) |k| {
                        const elem = try resolveIndirectNonFatal(self.doc, self.scratch, m_arr[k]);
                        vals[k] = elem.asNumber() orelse {
                            ok = false;
                            break;
                        };
                    }
                    if (ok) matrix = .{ .m = vals };
                }
            }
        }

        var bbox: ?content.Rect = null;
        if (st.dict.get(.BBox)) |b_val| {
            const b_direct = try resolveIndirectNonFatal(self.doc, self.scratch, b_val);
            if (b_direct.asArray()) |b_arr| {
                if (b_arr.len >= 4) {
                    var vals: [4]f64 = undefined;
                    var ok = true;
                    for (0..4) |k| {
                        const elem = try resolveIndirectNonFatal(self.doc, self.scratch, b_arr[k]);
                        vals[k] = elem.asNumber() orelse {
                            ok = false;
                            break;
                        };
                    }
                    if (ok) bbox = content.Rect.fromArray(vals);
                }
            }
        }

        var token: usize = 0;
        if (resolved_form_res != null or form_sp != null) {
            const dicts_slice: []const core.DictView = if (resolved_form_res) |fres_dict| blk: {
                const slice = try self.scratch.allocator().alloc(core.DictView, 1);
                slice[0] = fres_dict;
                break :blk slice;
            } else self.currentScope().dicts;
            try self.form_scopes.append(self.scratch.allocator(), .{
                .dicts = dicts_slice,
                .struct_parents = form_sp,
            });
            token = self.form_scopes.items.len;
        }

        if (obj_key != 0 and
            self.xobj_cache.count() < max_form_cache_entries and
            self.form_cache_bytes + form_bytes.len <= max_form_cache_bytes)
        {
            try self.xobj_cache.put(self.scratch.allocator(), obj_key, .{ .form = .{
                .stream_bytes = form_bytes,
                .matrix = matrix,
                .bbox = bbox,
                .resource_token = token,
            } });
            self.form_cache_bytes += form_bytes.len;
        }

        return .{ .form = .{
            .obj_key = obj_key,
            .stream_bytes = form_bytes,
            .matrix = matrix,
            .bbox = bbox,
            .resource_token = token,
        } };
    }

    pub fn lastImageObjRef(self: *const PageResolver) ?core.ObjRef {
        return self.last_image_ref;
    }

    pub fn lastImageDims(self: *const PageResolver) [2]u32 {
        return self.last_image_dims;
    }

    /// Registers a direct `/Resources` dictionary slice as a temporary scope token for annotation appearances.
    pub fn registerScopeDicts(self: *PageResolver, dicts: []const core.DictView) anyerror!usize {
        if (dicts.len == 0) return 0;
        const copy = try self.scratch.allocator().dupe(core.DictView, dicts);
        try self.form_scopes.append(self.scratch.allocator(), .{ .dicts = copy });
        return self.form_scopes.items.len;
    }

    /// Decodes a Form XObject stream (e.g. annotation appearance `/AP /N`) using the bounded page Form cache.
    pub fn decodeCachedFormStream(self: *PageResolver, obj_key: u64, st: core.StreamRef) anyerror![]const u8 {
        if (obj_key != 0) {
            if (self.annot_stream_cache.get(obj_key)) |cached_bytes| return cached_bytes;
            if (self.xobj_cache.get(obj_key)) |cached| {
                if (cached == .form) return cached.form.stream_bytes;
            }
        }
        const bytes = try self.doc.decodeStream(self.scratch, st);
        if (obj_key != 0 and
            self.annot_stream_cache.count() < max_form_cache_entries and
            self.form_cache_bytes + bytes.len <= max_form_cache_bytes)
        {
            try self.annot_stream_cache.put(self.scratch.allocator(), obj_key, bytes);
            self.form_cache_bytes += bytes.len;
        }
        return bytes;
    }

    pub fn pushResourceScope(self: *PageResolver, token: usize) void {
        if (self.scope_depth >= max_scope_depth) return;
        if (token > 0 and token <= self.form_scopes.items.len) {
            self.scopes[self.scope_depth] = self.form_scopes.items[token - 1];
        } else {
            self.scopes[self.scope_depth] = self.currentScope();
        }
        self.scope_depth += 1;
    }

    pub fn popResourceScope(self: *PageResolver) void {
        if (self.scope_depth > 1) {
            self.scope_depth -= 1;
        }
    }
};
