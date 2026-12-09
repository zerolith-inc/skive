const std = @import("std");
const types = @import("types.zig");
const lexer_mod = @import("lexer.zig");
const parser_mod = @import("parser.zig");
const xref_mod = @import("xref.zig");
const objstm_mod = @import("objstm.zig");

const ByteSource = types.ByteSource;
const Decryptor = types.Decryptor;
const DictEntry = types.DictEntry;
const DictView = types.DictView;
const NameId = types.NameId;
const NameTable = types.NameTable;
const ObjNum = types.ObjNum;
const ObjRef = types.ObjRef;
const PageIndex = types.PageIndex;
const PageMeta = types.PageMeta;
const PageScratch = types.PageScratch;
const StreamDecoder = types.StreamDecoder;
const StreamRef = types.StreamRef;
const Value = types.Value;
const Version = types.Version;
const VisitedSet = types.VisitedSet;
const XRefEntry = types.XRefEntry;
const Lexer = lexer_mod.Lexer;

pub const default_max_depth: u16 = 64;
pub const default_max_pages: usize = 200_000;

pub const OpenOptions = struct {
    stream_decoder: ?StreamDecoder = null,
    decryptor: ?Decryptor = null,
    max_objects: u32 = xref_mod.default_max_objects,
    max_pages: usize = default_max_pages,
    max_tree_depth: u16 = default_max_depth,
};

pub const DocumentError = error{
    MissingHeader,
    InvalidVersion,
    InvalidXRef,
    MissingRoot,
    MissingPages,
    MissingStreamDecoder,
    CyclicReference,
    MaxDepthExceeded,
    TooManyPages,
    InvalidObjStm,
    ObjectNotFoundInObjStm,
    OutOfMemory,
};

/// Immutable PDF document metadata, XRef table, interned names, and flattened page tree.
/// Safe for lock-free concurrent reads across worker threads when each worker uses its own `PageScratch`.
pub const Document = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    source: ByteSource,
    version: Version,
    header_offset: u64,
    xref_offset_base: u64,
    xref: []XRefEntry,
    trailer: DictView,
    names: NameTable,
    pages: []PageMeta,
    stream_decoder: ?StreamDecoder,
    decryptor: ?Decryptor,
    reconstructed_xref: bool,
    max_pages: usize,
    max_tree_depth: u16,

    /// Opens the PDF container (header, XRef/recovery, trailer) and flattens the page tree.
    pub fn open(gpa: std.mem.Allocator, source: ByteSource, opts: OpenOptions) anyerror!Document {
        var doc = try openContainer(gpa, source, opts);
        errdefer doc.close();

        try doc.buildPageTree();
        return doc;
    }

    /// Opens only the container layer (header, XRef/recovery, trailer) without flattening the page tree yet.
    /// Useful when the caller inspects `doc.trailer` (e.g. `/Encrypt` and `/ID`), attaches a `Decryptor`
    /// via `setDecryptor`, and then calls `buildPageTree()`.
    pub fn openContainer(gpa: std.mem.Allocator, source: ByteSource, opts: OpenOptions) anyerror!Document {
        const header = try xref_mod.parseHeader(source);

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        var names = NameTable.init(gpa);
        errdefer names.deinit();

        const xr = try xref_mod.loadXRef(
            gpa,
            arena.allocator(),
            &names,
            source,
            header,
            .{
                .stream_decoder = opts.stream_decoder,
                .max_objects = opts.max_objects,
            },
        );
        errdefer gpa.free(xr.entries);

        return Document{
            .gpa = gpa,
            .arena = arena,
            .source = source,
            .version = header.version,
            .header_offset = header.header_offset,
            .xref_offset_base = xr.xref_offset_base,
            .xref = xr.entries,
            .trailer = xr.trailer,
            .names = names,
            .pages = &.{},
            .stream_decoder = opts.stream_decoder,
            .decryptor = opts.decryptor,
            .reconstructed_xref = xr.reconstructed,
            .max_pages = opts.max_pages,
            .max_tree_depth = opts.max_tree_depth,
        };
    }

    pub fn close(self: *Document) void {
        if (self.pages.len > 0) {
            self.gpa.free(self.pages);
            self.pages = &.{};
        }
        if (self.xref.len > 0) {
            self.gpa.free(self.xref);
            self.xref = &.{};
        }
        self.names.deinit();
        self.arena.deinit();
    }

    pub fn setDecryptor(self: *Document, decryptor: ?Decryptor) void {
        self.decryptor = decryptor;
    }

    pub fn setStreamDecoder(self: *Document, decoder: ?StreamDecoder) void {
        self.stream_decoder = decoder;
    }

    pub fn pageCount(self: *const Document) usize {
        return self.pages.len;
    }

    pub fn pageMeta(self: *const Document, index: PageIndex) ?PageMeta {
        const idx = index.toInt();
        if (idx >= self.pages.len) return null;
        return self.pages[idx];
    }

    pub fn getXRefEntry(self: *const Document, obj_num: ObjNum) ?XRefEntry {
        const idx = obj_num.toInt();
        if (idx >= self.xref.len) return null;
        return self.xref[idx];
    }

    /// Creates a worker-owned `PageScratch` chained to this document's immutable `NameTable`.
    pub fn createScratch(self: *const Document, backing: std.mem.Allocator) PageScratch {
        return PageScratch.init(backing, &self.names);
    }

    /// Resolves an indirect object reference `ref` into `scratch`'s arena without mutating `Document`.
    pub fn resolveObject(self: *const Document, scratch: *PageScratch, ref: ObjRef) anyerror!Value {
        var visited: VisitedSet = .{};
        defer visited.deinit(scratch.backing_allocator);
        _ = try visited.insert(scratch.backing_allocator, ref.toKey());
        return self.resolveObjectInternal(scratch, &scratch.local_names, ref, 0, &visited);
    }

    /// Follows any `.indirect` reference chain until a direct `Value` is reached, guarded by `VisitedSet` and max depth.
    pub fn resolveIndirect(self: *const Document, scratch: *PageScratch, val: Value) anyerror!Value {
        var visited: VisitedSet = .{};
        defer visited.deinit(scratch.backing_allocator);
        return self.resolveIndirectInternal(scratch, &scratch.local_names, val, 0, &visited);
    }

    fn resolveIndirectInternal(
        self: *const Document,
        scratch: *PageScratch,
        names: *NameTable,
        initial: Value,
        start_depth: u16,
        visited: *VisitedSet,
    ) anyerror!Value {
        var cur = initial;
        var depth = start_depth;
        while (cur == .indirect) {
            if (depth >= self.max_tree_depth) return error.MaxDepthExceeded;
            const ref = cur.indirect;
            if (!try visited.insert(scratch.backing_allocator, ref.toKey())) {
                return error.CyclicReference;
            }
            cur = try self.resolveObjectInternal(scratch, names, ref, depth + 1, visited);
            depth += 1;
        }
        return cur;
    }

    fn resolveObjectInternal(
        self: *const Document,
        scratch: *PageScratch,
        names: *NameTable,
        ref: ObjRef,
        depth: u16,
        visited: *VisitedSet,
    ) anyerror!Value {
        if (depth >= self.max_tree_depth) return error.MaxDepthExceeded;
        if (ref.num >= self.xref.len) return .null_val;

        const entry = self.xref[ref.num];
        switch (entry.kind) {
            .free => return .null_val,
            .in_file => {
                // Generation check (tolerant when linear-scan or gen 0 matches).
                if (entry.gen != ref.gen and ref.gen != 0) {
                    return .null_val;
                }
                const abs_off = std.math.add(u64, self.xref_offset_base, entry.payload_a) catch return .null_val;
                if (abs_off >= self.source.len()) return .null_val;

                return self.parseInFileObject(scratch, names, abs_off, depth, visited);
            },
            .compressed => {
                const objstm_num = ObjNum.fromInt(@intCast(entry.payload_a));
                if (objstm_num == ref.objNum()) return error.CyclicReference;

                const ObjStmLoader = struct {
                    doc: *const Document,
                    scratch: *PageScratch,
                    names: *NameTable,
                    depth: u16,
                    visited: *VisitedSet,

                    fn load(
                        ctx_ptr: *anyopaque,
                        backing_alloc: std.mem.Allocator,
                        stm_num: ObjNum,
                    ) anyerror!objstm_mod.LoadedObjStm {
                        const lctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
                        if (lctx.depth >= lctx.doc.max_tree_depth) return error.MaxDepthExceeded;

                        const stm_entry = lctx.doc.getXRefEntry(stm_num) orelse return error.InvalidObjStm;
                        // ISO 32000-1 §7.5.7: an ObjStm cannot itself be stored in another ObjStm.
                        if (stm_entry.kind != .in_file) return error.InvalidObjStm;

                        const stm_abs = std.math.add(u64, lctx.doc.xref_offset_base, stm_entry.payload_a) catch {
                            return error.InvalidObjStm;
                        };
                        const stm_val = try lctx.doc.parseInFileObject(
                            lctx.scratch,
                            lctx.names,
                            stm_abs,
                            lctx.depth + 1,
                            lctx.visited,
                        );
                        const st = stm_val.asStream() orelse return error.InvalidObjStm;

                        const n_val = try lctx.doc.resolveIndirectInternal(
                            lctx.scratch,
                            lctx.names,
                            st.dict.get(.N) orelse return error.InvalidObjStm,
                            lctx.depth + 1,
                            lctx.visited,
                        );
                        const first_val = try lctx.doc.resolveIndirectInternal(
                            lctx.scratch,
                            lctx.names,
                            st.dict.get(.First) orelse return error.InvalidObjStm,
                            lctx.depth + 1,
                            lctx.visited,
                        );
                        const n_i64 = n_val.asInt() orelse return error.InvalidObjStm;
                        const first_i64 = first_val.asInt() orelse return error.InvalidObjStm;
                        if (n_i64 < 0 or first_i64 < 0) return error.InvalidObjStm;

                        const decoded = try lctx.doc.decodeStreamToAllocator(
                            backing_alloc,
                            lctx.scratch,
                            lctx.names,
                            st,
                            lctx.depth + 1,
                            lctx.visited,
                        );
                        return .{
                            .data = decoded,
                            .n = std.math.cast(u32, n_i64) orelse return error.InvalidObjStm,
                            .first = std.math.cast(u32, first_i64) orelse return error.InvalidObjStm,
                        };
                    }
                };

                var loader = ObjStmLoader{
                    .doc = self,
                    .scratch = scratch,
                    .names = names,
                    .depth = depth,
                    .visited = visited,
                };
                const cached = try objstm_mod.getOrLoad(scratch, objstm_num, &loader, ObjStmLoader.load);
                // Structural invariant: parseCompressedObject always runs with decryptor = null.
                return objstm_mod.parseCompressedObject(
                    cached,
                    entry.payload_b,
                    ref.objNum(),
                    scratch.allocator(),
                    names,
                );
            },
        }
    }

    fn parseInFileObject(
        self: *const Document,
        scratch: *PageScratch,
        names: *NameTable,
        abs_off: u64,
        depth: u16,
        visited: *VisitedSet,
    ) anyerror!Value {
        const LengthCtx = struct {
            doc: *const Document,
            scratch: *PageScratch,
            names: *NameTable,
            depth: u16,
            visited: *VisitedSet,

            fn resolve(ctx_ptr: *anyopaque, len_ref: ObjRef) anyerror!?u64 {
                const lctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
                if (lctx.depth + 1 >= lctx.doc.max_tree_depth) return null;
                if (lctx.visited.contains(len_ref.toKey())) return null;
                const v = lctx.doc.resolveIndirectInternal(
                    lctx.scratch,
                    lctx.names,
                    .{ .indirect = len_ref },
                    lctx.depth + 1,
                    lctx.visited,
                ) catch return null;
                const n = v.asInt() orelse return null;
                return if (n >= 0) @intCast(n) else null;
            }
        };

        var len_ctx = LengthCtx{
            .doc = self,
            .scratch = scratch,
            .names = names,
            .depth = depth,
            .visited = visited,
        };

        // Zero-copy slice for `.memory`; growing window starting at 64 KiB for `.paged`.
        var window_size: usize = 64 * 1024;
        while (true) {
            const view = switch (self.source) {
                .memory => |m| types.ByteView{ .bytes = m[@intCast(abs_off)..], .owned = false },
                .paged => try self.source.sliceAt(scratch.allocator(), abs_off, window_size),
            };

            var lex = Lexer.init(view.bytes);
            var pctx = parser_mod.ParseContext{
                .allocator = scratch.allocator(),
                .names = names,
                .max_depth = self.max_tree_depth,
                .base_offset = abs_off,
                .source = self.source,
                .length_resolver = .{ .ctx = &len_ctx, .resolve = LengthCtx.resolve },
                .decryptor = self.decryptor,
            };

            const parsed = parser_mod.parseIndirectObject(&lex, &pctx) catch |err| {
                if (self.source == .paged and err == error.UnexpectedEof and window_size < 8 * 1024 * 1024 and abs_off + window_size < self.source.len()) {
                    window_size *= 4;
                    continue;
                }
                return err;
            };
            return parsed.value;
        }
    }

    /// Reads, optionally decrypts, and decodes a `StreamRef` into `scratch.allocator()`.
    pub fn decodeStream(self: *const Document, scratch: *PageScratch, stream: StreamRef) anyerror![]u8 {
        var visited: VisitedSet = .{};
        defer visited.deinit(scratch.backing_allocator);
        return self.decodeStreamToAllocator(
            scratch.allocator(),
            scratch,
            &scratch.local_names,
            stream,
            0,
            &visited,
        );
    }

    fn decodeStreamToAllocator(
        self: *const Document,
        out_alloc: std.mem.Allocator,
        scratch: *PageScratch,
        names: *NameTable,
        stream: StreamRef,
        depth: u16,
        visited: *VisitedSet,
    ) anyerror![]u8 {
        const raw_len = std.math.cast(usize, stream.data_len) orelse return error.OutOfMemory;
        const raw_view = try self.source.sliceAt(scratch.backing_allocator, stream.data_offset, raw_len);
        defer raw_view.deinit(scratch.backing_allocator);

        // Step 1: Decrypt raw stream bytes once (if encrypted and not the `/Encrypt` object itself).
        var decrypted_temp: ?[]u8 = null;
        defer if (decrypted_temp) |d| scratch.backing_allocator.free(d);

        const after_decrypt: []const u8 = blk: {
            if (self.decryptor) |dec| {
                if (stream.obj_ref) |ref| {
                    const is_encrypt_obj = if (dec.encrypt_obj_ref) |er| ObjRef.eql(ref, er) else false;
                    if (!is_encrypt_obj) {
                        const dec_bytes = try dec.decrypt_stream(
                            dec.ctx,
                            scratch.backing_allocator,
                            ref,
                            stream.dict,
                            raw_view.bytes,
                        );
                        decrypted_temp = dec_bytes;
                        break :blk dec_bytes;
                    }
                }
            }
            break :blk raw_view.bytes;
        };

        // Step 2: Resolve indirect `/Filter` or `/DecodeParms` if necessary.
        const effective_dict = try self.resolveFilterDict(scratch, names, stream.dict, depth, visited);

        // Step 3: Decode via injected `StreamDecoder` if `/Filter` is present, else copy into `out_alloc`.
        if (effective_dict.contains(.Filter)) {
            const decoder = self.stream_decoder orelse return error.MissingStreamDecoder;
            return decoder.decode(decoder.ctx, out_alloc, effective_dict, after_decrypt);
        }

        return out_alloc.dupe(u8, after_decrypt);
    }

    fn resolveFilterDict(
        self: *const Document,
        scratch: *PageScratch,
        names: *NameTable,
        dict: DictView,
        depth: u16,
        visited: *VisitedSet,
    ) anyerror!DictView {
        const filter_val = dict.get(.Filter);
        const parms_val = dict.get(.DecodeParms);

        const needs_filter_resolve = if (filter_val) |v| needsResolve(v) else false;
        const needs_parms_resolve = if (parms_val) |v| needsResolve(v) else false;
        if (!needs_filter_resolve and !needs_parms_resolve) return dict;

        const copy = try scratch.allocator().alloc(DictEntry, dict.entries.len);
        @memcpy(copy, dict.entries);
        for (copy) |*e| {
            if (e.key == .Filter and needs_filter_resolve) {
                e.val = try self.resolveValueShallowArray(scratch, names, e.val, depth + 1, visited);
            } else if (e.key == .DecodeParms and needs_parms_resolve) {
                e.val = try self.resolveValueShallowArray(scratch, names, e.val, depth + 1, visited);
            }
        }
        return .{ .entries = copy };
    }

    fn needsResolve(val: Value) bool {
        return switch (val) {
            .indirect => true,
            .array => |arr| blk: {
                for (arr) |item| {
                    if (item == .indirect) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn resolveValueShallowArray(
        self: *const Document,
        scratch: *PageScratch,
        names: *NameTable,
        val: Value,
        depth: u16,
        visited: *VisitedSet,
    ) anyerror!Value {
        const direct = try self.resolveIndirectInternal(scratch, names, val, depth, visited);
        if (direct == .array) {
            const out = try scratch.allocator().alloc(Value, direct.array.len);
            for (direct.array, 0..) |item, i| {
                out[i] = try self.resolveIndirectInternal(scratch, names, item, depth + 1, visited);
            }
            return .{ .array = out };
        }
        return direct;
    }

    /// Flattens `/Root -> /Pages -> /Kids -> /Page` with cycle/depth guards and PDF attribute inheritance.
    pub fn buildPageTree(self: *Document) anyerror!void {
        if (self.pages.len > 0) {
            self.gpa.free(self.pages);
            self.pages = &.{};
        }

        const root_entry = self.trailer.get(.Root) orelse return error.MissingRoot;

        var scratch = PageScratch.init(self.gpa, null);
        defer scratch.deinit();

        var tree_visited: VisitedSet = .{};
        defer tree_visited.deinit(self.gpa);

        var resolve_visited: VisitedSet = .{};
        defer resolve_visited.deinit(self.gpa);

        const catalog_val = try self.resolveIndirectInternal(&scratch, &self.names, root_entry, 0, &resolve_visited);
        const catalog = catalog_val.asDict() orelse return error.MissingRoot;

        const pages_entry = catalog.get(.Pages) orelse return error.MissingPages;

        var page_list: std.ArrayListUnmanaged(PageMeta) = .empty;
        errdefer page_list.deinit(self.gpa);

        const initial_inherited = InheritedAttrs{};
        try self.walkPageNode(
            &scratch,
            pages_entry,
            initial_inherited,
            0,
            &tree_visited,
            &page_list,
        );

        self.pages = try page_list.toOwnedSlice(self.gpa);
    }

    const InheritedAttrs = struct {
        media_box: ?[4]f64 = null,
        crop_box: ?[4]f64 = null,
        rotate: ?i16 = null,
        resources: ?Value = null,
        resources_chain: []const Value = &.{},
    };

    fn walkPageNode(
        self: *Document,
        scratch: *PageScratch,
        node_val: Value,
        inherited: InheritedAttrs,
        depth: u16,
        tree_visited: *VisitedSet,
        out_pages: *std.ArrayListUnmanaged(PageMeta),
    ) anyerror!void {
        if (depth >= self.max_tree_depth) return error.MaxDepthExceeded;

        var node_ref: ObjRef = ObjRef.init(0, 0);
        if (node_val == .indirect) {
            node_ref = node_val.indirect;
            // Cycle & DAG guard: reject any node already visited in the page tree!
            if (!try tree_visited.insert(self.gpa, node_ref.toKey())) {
                return error.CyclicReference;
            }
        }

        var resolve_visited: VisitedSet = .{};
        defer resolve_visited.deinit(self.gpa);

        const resolved = self.resolveIndirectInternal(scratch, &self.names, node_val, 0, &resolve_visited) catch |err| switch (err) {
            error.OutOfMemory, error.CyclicReference, error.MaxDepthExceeded => return err,
            else => return,
        };
        const dict = resolved.asDict() orelse return;

        // Compute inherited attributes at this node.
        var attrs = inherited;

        if (dict.get(.MediaBox)) |mb_val| {
            if (try self.parseRect(scratch, mb_val)) |rect| {
                attrs.media_box = rect;
            }
        }
        if (dict.get(.CropBox)) |cb_val| {
            if (try self.parseRect(scratch, cb_val)) |rect| {
                attrs.crop_box = rect;
            }
        }
        if (dict.get(.Rotate)) |rot_val| {
            var rv_vis: VisitedSet = .{};
            defer rv_vis.deinit(self.gpa);
            const r_direct = self.resolveIndirectInternal(scratch, &self.names, rot_val, 0, &rv_vis) catch .null_val;
            if (r_direct.asInt()) |rot_i64| {
                attrs.rotate = normalizeRotate(rot_i64);
            }
        }
        if (dict.get(.Resources)) |res_val| {
            // Promote into `doc.arena` so `PageMeta` outlives temporary `scratch`.
            const cloned_res = try types.cloneValue(self.arena.allocator(), res_val);
            attrs.resources = cloned_res;

            const new_chain = try self.arena.allocator().alloc(Value, inherited.resources_chain.len + 1);
            new_chain[0] = cloned_res;
            if (inherited.resources_chain.len > 0) {
                @memcpy(new_chain[1..], inherited.resources_chain);
            }
            attrs.resources_chain = new_chain;
        }

        const node_type = dict.getName(.Type);
        const has_kids = dict.contains(.Kids);
        const is_pages_node = (node_type == .Pages) or (node_type != .Page and has_kids);

        if (is_pages_node) {
            const kids_entry = dict.get(.Kids) orelse return;
            var kv_vis: VisitedSet = .{};
            defer kv_vis.deinit(self.gpa);
            const kids_val = try self.resolveIndirectInternal(scratch, &self.names, kids_entry, 0, &kv_vis);
            const kids_arr = kids_val.asArray() orelse return;

            // Clone kids references to a local slice before recursing so scratch stays untouched.
            const kids_copy = try self.gpa.dupe(Value, kids_arr);
            defer self.gpa.free(kids_copy);

            for (kids_copy) |kid| {
                if (kid == .null_val) continue;
                try self.walkPageNode(scratch, kid, attrs, depth + 1, tree_visited, out_pages);
            }
        } else if (node_type == .Page or !has_kids) {
            if (out_pages.items.len >= self.max_pages) return error.TooManyPages;

            const media_box = attrs.media_box orelse [4]f64{ 0, 0, 612, 792 };
            const crop_box = attrs.crop_box orelse media_box;
            const rotate = attrs.rotate orelse 0;

            const contents: ?Value = if (dict.get(.Contents)) |c_val|
                try types.cloneValue(self.arena.allocator(), c_val)
            else
                null;

            try out_pages.append(self.gpa, .{
                .ref = node_ref,
                .index = PageIndex.fromInt(@intCast(out_pages.items.len)),
                .media_box = media_box,
                .crop_box = crop_box,
                .rotate = rotate,
                .contents = contents,
                .resources = attrs.resources,
                .resources_chain = attrs.resources_chain,
            });
        }
    }

    fn parseRect(self: *Document, scratch: *PageScratch, val: Value) anyerror!?[4]f64 {
        var vis: VisitedSet = .{};
        defer vis.deinit(self.gpa);
        const direct = self.resolveIndirectInternal(scratch, &self.names, val, 0, &vis) catch return null;
        const arr = direct.asArray() orelse return null;
        if (arr.len < 4) return null;

        var rect: [4]f64 = undefined;
        for (0..4) |i| {
            var item_vis: VisitedSet = .{};
            defer item_vis.deinit(self.gpa);
            const item = self.resolveIndirectInternal(scratch, &self.names, arr[i], 0, &item_vis) catch return null;
            rect[i] = item.asNumber() orelse return null;
        }
        return rect;
    }
};

fn normalizeRotate(raw: i64) i16 {
    const m = @mod(raw, 360);
    return switch (m) {
        0 => 0,
        90 => 90,
        180 => 180,
        270 => 270,
        else => 0,
    };
}

// =============================================================================
// Unit tests
// =============================================================================

test "Document flattens page tree with MediaBox, CropBox, Rotate, and Resources inheritance" {
    const pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Rotate 90 /Resources << /Font << /F1 7 0 R >> >> >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>
        \\endobj
        \\4 0 obj
        \\<< /Type /Pages /Parent 2 0 R /Kids [5 0 R] /Count 1 /CropBox [10 20 500 700] /Rotate -90 >>
        \\endobj
        \\5 0 obj
        \\<< /Type /Page /Parent 4 0 R /Resources << /Font << /F2 8 0 R >> >> >>
        \\endobj
        \\6 0 obj
        \\<< /Length 9 0 R >>
        \\stream
        \\BT (Hi) Tj ET
        \\endstream
        \\endobj
        \\7 0 obj
        \\<< /Type /Font /BaseFont /Helvetica >>
        \\endobj
        \\8 0 obj
        \\<< /Type /Font /BaseFont /Courier >>
        \\endobj
        \\9 0 obj
        \\13
        \\endobj
        \\trailer
        \\<< /Size 10 /Root 1 0 R >>
        \\%%EOF
    ;

    var doc = try Document.open(std.testing.allocator, ByteSource.fromMemory(pdf), .{});
    defer doc.close();

    // Linear scan recovered the missing xref cleanly!
    try std.testing.expect(doc.reconstructed_xref);
    try std.testing.expectEqual(@as(usize, 2), doc.pageCount());

    // Page 0 inherits MediaBox, Rotate=90, and /Resources from obj 2.
    const p0 = doc.pageMeta(PageIndex.fromInt(0)).?;
    try std.testing.expect(ObjRef.eql(ObjRef.init(3, 0), p0.ref));
    try std.testing.expectEqual([4]f64{ 0, 0, 612, 792 }, p0.media_box);
    try std.testing.expectEqual([4]f64{ 0, 0, 612, 792 }, p0.crop_box);
    try std.testing.expectEqual(@as(i16, 90), p0.rotate);
    try std.testing.expect(p0.resources != null);
    try std.testing.expectEqual(@as(usize, 1), p0.resources_chain.len);
    try std.testing.expect(ObjRef.eql(ObjRef.init(6, 0), p0.contents.?.asRef().?));

    // Page 1 inherits MediaBox from obj 2, CropBox & Rotate (-90 => 270) from obj 4, and overrides Resources.
    const p1 = doc.pageMeta(PageIndex.fromInt(1)).?;
    try std.testing.expect(ObjRef.eql(ObjRef.init(5, 0), p1.ref));
    try std.testing.expectEqual([4]f64{ 0, 0, 612, 792 }, p1.media_box);
    try std.testing.expectEqual([4]f64{ 10, 20, 500, 700 }, p1.crop_box);
    try std.testing.expectEqual(@as(i16, 270), p1.rotate);
    try std.testing.expectEqual(@as(usize, 2), p1.resources_chain.len);

    // Resolve indirect /Contents stream with indirect /Length (obj 9 = 13).
    var scratch = doc.createScratch(std.testing.allocator);
    defer scratch.deinit();

    const content_val = try doc.resolveIndirect(&scratch, p0.contents.?);
    const stream = content_val.asStream().?;
    try std.testing.expectEqual(@as(u64, 13), stream.data_len);
    const decoded = try doc.decodeStream(&scratch, stream);
    try std.testing.expectEqualStrings("BT (Hi) Tj ET", decoded);
}

test "Document rejects page tree cycles without infinite loop" {
    const cyclic_pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Pages /Kids [2 0 R] /Count 1 >>
        \\endobj
        \\trailer
        \\<< /Size 4 /Root 1 0 R >>
        \\%%EOF
    ;

    try std.testing.expectError(
        error.CyclicReference,
        Document.open(std.testing.allocator, ByteSource.fromMemory(cyclic_pdf), .{}),
    );
}

test "Document resolves compressed /ObjStm objects without double decryption" {
    // Build a PDF with an XRef stream pointing obj 3 into /ObjStm 4 (index 0),
    // and attach a mock Decryptor that XORs with 0x5A so double decryption would corrupt the string!
    const MockCrypto = struct {
        stream_decrypt_calls: usize = 0,
        string_decrypt_calls: usize = 0,

        fn xorCopy(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
            const out = try allocator.alloc(u8, data.len);
            for (data, 0..) |b, i| out[i] = b ^ 0x5A;
            return out;
        }

        fn decryptString(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, _: ObjRef, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.string_decrypt_calls += 1;
            return xorCopy(allocator, raw);
        }

        fn decryptStream(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, _: ObjRef, _: DictView, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.stream_decrypt_calls += 1;
            return xorCopy(allocator, raw);
        }
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;

    try buf.appendSlice(alloc, "%PDF-1.5\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");

    // ObjStm 4 holds obj 3: `(secret)` -> encrypted ONCE with XOR 0x5A!
    const plain_objstm = "3 0 (secret)";
    const enc_objstm = try MockCrypto.xorCopy(alloc, plain_objstm);
    defer alloc.free(enc_objstm);

    const off4 = buf.items.len;
    try buf.print(
        alloc,
        "4 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Length {d} >>\nstream\n",
        .{enc_objstm.len},
    );
    try buf.appendSlice(alloc, enc_objstm);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");

    // XRef stream (obj 5) covering objects 0..5.
    const off5 = buf.items.len;
    const xref_bytes = [_]u8{
        0, 0, 0, 0, // obj 0: free
        1, @truncate(off1 >> 8), @truncate(off1 & 0xFF), 0, // obj 1: in_file
        1, @truncate(off2 >> 8), @truncate(off2 & 0xFF), 0, // obj 2: in_file
        2, 0, 4, 0, // obj 3: compressed in ObjStm 4, index 0
        1, @truncate(off4 >> 8), @truncate(off4 & 0xFF), 0, // obj 4: in_file
    };
    try buf.print(
        alloc,
        "5 0 obj\n<< /Type /XRef /Size 6 /Root 1 0 R /W [1 2 1] /Index [0 5] /Length {d} >>\nstream\n",
        .{xref_bytes.len},
    );
    try buf.appendSlice(alloc, &xref_bytes);
    try buf.appendSlice(alloc, "\nendstream\nendobj\n");
    try buf.print(alloc, "startxref\n{d}\n%%EOF\n", .{off5});

    var crypto = MockCrypto{};
    const dec = Decryptor{
        .ctx = &crypto,
        .decrypt_string = MockCrypto.decryptString,
        .decrypt_stream = MockCrypto.decryptStream,
    };

    var doc = try Document.open(alloc, ByteSource.fromMemory(buf.items), .{
        .decryptor = dec,
    });
    defer doc.close();

    var scratch = doc.createScratch(alloc);
    defer scratch.deinit();

    // Resolving obj 3 decrypts ObjStm 4 ONCE (stream_decrypt_calls == 1) and NEVER calls decrypt_string!
    const obj3 = try doc.resolveObject(&scratch, ObjRef.init(3, 0));
    try std.testing.expectEqualStrings("secret", obj3.asString().?.bytes);
    try std.testing.expectEqual(@as(usize, 1), crypto.stream_decrypt_calls);
    try std.testing.expectEqual(@as(usize, 0), crypto.string_decrypt_calls);

    // Second lookup hits PageScratch's 4-slot ObjStm LRU cache: still only 1 stream decryption!
    const obj3_again = try doc.resolveObject(&scratch, ObjRef.init(3, 0));
    try std.testing.expectEqualStrings("secret", obj3_again.asString().?.bytes);
    try std.testing.expectEqual(@as(usize, 1), crypto.stream_decrypt_calls);
    try std.testing.expectEqual(@as(u64, 1), scratch.objstm_cache.hits);
}

test "Document works end-to-end over paged ByteSource inside BudgetAllocator with flat high-water memory" {
    const pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>
        \\endobj
        \\4 0 obj
        \\<< /Length 4 0 R >>
        \\stream
        \\BT (Paged) Tj ET
        \\endstream
        \\endobj
        \\trailer
        \\<< /Size 5 /Root 1 0 R >>
        \\%%EOF
    ;

    const MemPager = struct {
        data: []const u8,
        fn readAt(ctx_ptr: *anyopaque, offset: u64, dest: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (offset >= self.data.len) return 0;
            const start: usize = @intCast(offset);
            const take = @min(self.data.len - start, dest.len);
            @memcpy(dest[0..take], self.data[start .. start + take]);
            return take;
        }
    };

    const cache = try types.BlockCache.create(std.testing.allocator);
    defer cache.destroy(std.testing.allocator);

    var pager = MemPager{ .data = pdf };
    const src = ByteSource{
        .paged = .{
            .ctx = &pager,
            .len = pdf.len,
            .read_at = MemPager.readAt,
            .cache = cache,
        },
    };

    var budget = types.BudgetAllocator.init(std.testing.allocator, 256 * 1024);
    const alloc = budget.allocator();

    var doc = try Document.open(alloc, src, .{});
    defer doc.close();

    try std.testing.expectEqual(@as(usize, 1), doc.pageCount());
    const p0 = doc.pageMeta(PageIndex.fromInt(0)).?;

    var scratch = doc.createScratch(alloc);
    defer scratch.deinit();

    // Repeatedly parse & decode page 0 (including cyclic self-ref /Length 4 0 R -> safe fallback scan!).
    var peak_after_warmup: usize = 0;
    for (0..30) |iter| {
        scratch.reset();
        const cval = try doc.resolveIndirect(&scratch, p0.contents.?);
        const st = cval.asStream().?;
        const bytes = try doc.decodeStream(&scratch, st);
        try std.testing.expectEqualStrings("BT (Paged) Tj ET", bytes);
        if (iter == 2) peak_after_warmup = budget.peak_bytes;
    }

    // Flat high-water mark after warmup!
    try std.testing.expectEqual(peak_after_warmup, budget.peak_bytes);
}
