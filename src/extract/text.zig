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
};

const CachedForm = struct {
    stream_bytes: []const u8,
    matrix: content.Matrix,
    bbox: ?content.Rect,
    resource_token: usize,
};

const CachedXObject = union(enum) {
    none,
    image,
    form: CachedForm,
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

    /// Resource scope stack (index 0 = page `/Resources` chain, deeper = Form XObject `/Resources`).
    scopes: [max_scope_depth]ResourceScope = undefined,
    scope_depth: usize = 0,
    /// Temporary Form XObject scope storage indexed by `resource_token`.
    form_scopes: std.ArrayListUnmanaged(ResourceScope) = .empty,
    /// Cache of rare inline (direct, non-indirect) fonts decoded lazily into `scratch.allocator()`.
    inline_fonts: std.StringHashMapUnmanaged(*const font.FontMetrics) = .empty,
    /// Cache of resolved indirect category sub-dictionaries (e.g. `/Font 10 0 R`, `/XObject 11 0 R`).
    resolved_cat_dicts: std.AutoHashMapUnmanaged(u64, core.DictView) = .empty,
    /// Bounded page-scoped cache of decoded XObjects keyed by `ObjRef.toKey()` (`u64`).
    xobj_cache: std.AutoHashMapUnmanaged(u64, CachedXObject) = .empty,
    /// Bounded page-scoped cache of decoded annotation `/AP /N` streams keyed by `ObjRef.toKey()`.
    annot_stream_cache: std.AutoHashMapUnmanaged(u64, []const u8) = .empty,
    form_cache_bytes: usize = 0,
    /// Indirect `ObjRef` of the most recently resolved Image XObject (for `PageTape.images`).
    last_image_ref: ?core.ObjRef = null,
    /// When true (text-only `extractUtf8` path), skips decoding and executing Form XObjects whose
    /// explicit `/Resources` dictionary contains no `/Font`, `/XObject`, or `/Properties` entries.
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

    /// Look up a named entry inside a sub-dictionary (e.g. `.Font`, `.XObject`, `.Properties`),
    /// searching current scope first and falling back to parent scopes if absent.
    /// Indirect category dictionaries (e.g. `/Font 10 0 R`) are resolved BEFORE looking up `name`
    /// in `scratch.local_names` so dynamic names inside indirect dicts are interned first.
    fn findResourceEntry(self: *PageResolver, category: core.NameId, name: []const u8) std.mem.Allocator.Error!?core.Value {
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
                    return entry;
                }
            }
        }
        return null;
    }

    pub fn lookupFont(self: *PageResolver, name: []const u8) ?*const font.FontMetrics {
        if (self.oom) return null;
        const entry = (self.findResourceEntry(.Font, name) catch {
            self.oom = true;
            return null;
        }) orelse return null;
        if (entry == .indirect) {
            if (self.res_table.getFont(entry.indirect)) |fm| {
                return fm;
            }
            // Fallback: decode indirect font not discovered in Phase 1 (e.g. deeply nested or late resource).
            const direct = resolveIndirectNonFatal(self.doc, self.scratch, entry) catch {
                self.oom = true;
                return null;
            };
            const fdict = direct.asDict() orelse return null;
            return self.decodeInlineFont(name, fdict);
        }
        if (entry.asDict()) |fdict| {
            return self.decodeInlineFont(name, fdict);
        }
        return null;
    }

    fn decodeInlineFont(self: *PageResolver, name: []const u8, fdict: core.DictView) ?*const font.FontMetrics {
        if (self.inline_fonts.get(name)) |cached| return cached;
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
        const owned_name = a.dupe(u8, name) catch {
            self.oom = true;
            return null;
        };
        self.inline_fonts.put(a, owned_name, ptr) catch {
            self.oom = true;
            return null;
        };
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
        const at_val = pdict.get(.ActualText) orelse return null;
        const at_direct = resolveIndirectNonFatal(self.doc, self.scratch, at_val) catch {
            self.oom = true;
            return null;
        };
        const s = at_direct.asString() orelse return null;
        return s.bytes;
    }

    pub fn resolveXObject(self: *PageResolver, name: []const u8) anyerror!content.XObjectKind {
        if (self.oom) return error.OutOfMemory;
        self.last_image_ref = null;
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
                    .image => blk: {
                        self.last_image_ref = obj_ref;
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
            self.last_image_ref = obj_ref;
            if (obj_key != 0 and self.xobj_cache.count() < max_form_cache_entries) {
                try self.xobj_cache.put(self.scratch.allocator(), obj_key, .image);
            }
            return .image;
        }
        if (subtype != .Form) return .none;

        var resolved_form_res: ?core.DictView = null;
        if (st.dict.get(.Resources)) |fres_val| {
            const fres_direct = try resolveIndirectNonFatal(self.doc, self.scratch, fres_val);
            if (fres_direct.asDict()) |fres_dict| {
                resolved_form_res = fres_dict;
                // In text-only extraction (`extractUtf8`), skip decoding and executing pure vector
                // Form XObjects whose explicit `/Resources` has no `/Font`, `/XObject`, or `/Properties`.
                if (self.skip_vector_forms and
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
        if (resolved_form_res) |fres_dict| {
            const slice = try self.scratch.allocator().alloc(core.DictView, 1);
            slice[0] = fres_dict;
            try self.form_scopes.append(self.scratch.allocator(), .{ .dicts = slice });
            token = self.form_scopes.items.len; // 1-based token (`0` = inherit parent scope)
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
