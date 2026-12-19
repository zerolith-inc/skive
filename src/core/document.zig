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

pub const default_max_depth: u16 = 256;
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

    /// Fast zero-allocation pre-check returning `true` only when indirect object `ref`
    /// is proven to be a `/Subtype /Link` dictionary with no top-level `/AP` entry and no
    /// `#XX` hex-escaped names. Any ambiguous, huge, encrypted-in-file, or non-Link object
    /// returns `false` so callers fall back to full parsing.
    pub fn isLinkAnnotWithoutAp(self: *const Document, scratch: *PageScratch, ref: ObjRef) bool {
        return self.isLinkAnnotWithoutApChecked(scratch, ref) catch false;
    }

    pub fn isLinkAnnotWithoutApChecked(self: *const Document, scratch: *PageScratch, ref: ObjRef) std.mem.Allocator.Error!bool {
        if (ref.num >= self.xref.len) return false;
        const entry = self.xref[ref.num];
        switch (entry.kind) {
            .free => return false,
            .compressed => {
                const objstm_num = ObjNum.fromInt(@intCast(entry.payload_a));
                if (objstm_num == ref.objNum()) return false;

                var visited: VisitedSet = .{};
                defer visited.deinit(scratch.backing_allocator);
                const ObjStmLoader = struct {
                    doc: *const Document,
                    scratch: *PageScratch,
                    visited: *VisitedSet,

                    fn load(
                        ctx_ptr: *anyopaque,
                        backing_alloc: std.mem.Allocator,
                        stm_num: ObjNum,
                    ) anyerror!objstm_mod.LoadedObjStm {
                        const lctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
                        const stm_entry = lctx.doc.getXRefEntry(stm_num) orelse return error.InvalidObjStm;
                        if (stm_entry.kind != .in_file) return error.InvalidObjStm;
                        const stm_abs = std.math.add(u64, lctx.doc.xref_offset_base, stm_entry.payload_a) catch return error.InvalidObjStm;
                        if (stm_abs >= lctx.doc.source.len()) return error.InvalidObjStm;
                        const stm_val = try lctx.doc.parseInFileObject(lctx.scratch, &lctx.scratch.local_names, stm_abs, 1, lctx.visited);
                        const st = stm_val.asStream() orelse return error.InvalidObjStm;
                        const n_val = try lctx.doc.resolveIndirectInternal(lctx.scratch, &lctx.scratch.local_names, st.dict.get(.N) orelse return error.InvalidObjStm, 1, lctx.visited);
                        const first_val = try lctx.doc.resolveIndirectInternal(lctx.scratch, &lctx.scratch.local_names, st.dict.get(.First) orelse return error.InvalidObjStm, 1, lctx.visited);
                        const n_i64 = n_val.asInt() orelse return error.InvalidObjStm;
                        const first_i64 = first_val.asInt() orelse return error.InvalidObjStm;
                        if (n_i64 < 0 or first_i64 < 0) return error.InvalidObjStm;
                        const decoded = try lctx.doc.decodeStreamToAllocator(backing_alloc, lctx.scratch, &lctx.scratch.local_names, st, 1, lctx.visited, false);
                        return .{
                            .data = decoded,
                            .n = std.math.cast(u32, n_i64) orelse return error.InvalidObjStm,
                            .first = std.math.cast(u32, first_i64) orelse return error.InvalidObjStm,
                        };
                    }
                };
                var loader = ObjStmLoader{ .doc = self, .scratch = scratch, .visited = &visited };
                const cached = objstm_mod.getOrLoad(scratch, objstm_num, &loader, ObjStmLoader.load) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return false,
                };
                const slice = objstm_mod.findObjectSlice(cached, entry.payload_b, ref.objNum()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return false,
                };
                return sliceIsLinkAnnotWithoutAp(slice);
            },
            .in_file => {
                if (entry.gen != ref.gen and ref.gen != 0) return false;
                const mem = switch (self.source) {
                    .memory => |m| m,
                    .paged => return false,
                };
                const abs_off = std.math.add(u64, self.xref_offset_base, entry.payload_a) catch return false;
                const off = std.math.cast(usize, abs_off) orelse return false;
                if (off >= mem.len) return false;
                const body = skipIndirectObjHeader(mem[off..]) orelse return false;
                return sliceIsLinkAnnotWithoutAp(body);
            },
        }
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
                        if (stm_abs >= lctx.doc.source.len()) return error.InvalidObjStm;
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
                            false,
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
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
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

        // Zero-copy slice for `.memory`; stack-buffered 2 KiB window (growing on `backing_allocator`
        // and freed immediately) for `.paged` so `scratch.allocator()` never accumulates raw windows.
        var stack_buf: [2048]u8 = undefined;
        var window_size: usize = stack_buf.len;
        while (true) {
            var heap_view: ?types.ByteView = null;
            defer if (heap_view) |hv| hv.deinit(scratch.backing_allocator);

            const slice: []const u8 = switch (self.source) {
                .memory => |m| blk: {
                    const off = std.math.cast(usize, abs_off) orelse return error.InvalidIndirectObject;
                    if (off >= m.len) return error.InvalidIndirectObject;
                    break :blk m[off..];
                },
                .paged => blk: {
                    if (window_size <= stack_buf.len) {
                        const got = try self.source.readRange(abs_off, &stack_buf);
                        break :blk stack_buf[0..got];
                    }
                    const hv = try self.source.sliceAt(scratch.backing_allocator, abs_off, window_size);
                    heap_view = hv;
                    break :blk hv.bytes;
                },
            };

            const is_truncated = (self.source == .paged) and (abs_off + slice.len < self.source.len());
            var lex = Lexer.init(slice);
            var pctx = parser_mod.ParseContext{
                .allocator = scratch.allocator(),
                .names = names,
                .max_depth = self.max_tree_depth,
                .base_offset = abs_off,
                .source = self.source,
                .length_resolver = .{ .ctx = &len_ctx, .resolve = LengthCtx.resolve },
                .decryptor = self.decryptor,
                .copy_strings = self.source == .paged,
                .truncated_window = is_truncated,
            };

            const parsed = parser_mod.parseIndirectObject(&lex, &pctx) catch |err| {
                const retryable_truncation = switch (err) {
                    error.UnexpectedEof,
                    error.UnterminatedString,
                    error.UnterminatedHexString,
                    error.UnexpectedToken,
                    error.InvalidIndirectObject,
                    error.InvalidDictKey,
                    => true,
                    else => false,
                };
                if (is_truncated and retryable_truncation and window_size < 8 * 1024 * 1024) {
                    window_size *= 4;
                    continue;
                }
                return err;
            };
            return parsed.value;
        }
    }

    /// Reads, optionally decrypts, and decodes a `StreamRef` into `scratch.allocator()`.
    /// Transient filter/decompression buffers run on `scratch.backing_allocator` so they
    /// never leak into `scratch`'s per-page `ArenaAllocator`.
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
            true,
        );
    }

    /// Reads, optionally decrypts, and decodes a `StreamRef` directly into `scratch.backing_allocator`.
    /// Caller owns the returned slice and must free it with `scratch.backing_allocator.free(bytes)`.
    pub fn decodeStreamToBacking(self: *const Document, scratch: *PageScratch, stream: StreamRef) anyerror![]u8 {
        var visited: VisitedSet = .{};
        defer visited.deinit(scratch.backing_allocator);
        return self.decodeStreamToAllocator(
            scratch.backing_allocator,
            scratch,
            &scratch.local_names,
            stream,
            0,
            &visited,
            false,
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
        decode_via_backing: bool,
    ) anyerror![]u8 {
        // Step 1: Resolve indirect `/Filter` and `/DecodeParms` (including indirect fields inside
        // `/DecodeParms` dicts) BEFORE `decrypt_stream` so `/Crypt` filters are visible during decryption.
        const effective_dict = try self.resolveFilterDict(scratch, names, stream.dict, depth, visited);

        const raw_len = std.math.cast(usize, stream.data_len) orelse return error.OutOfMemory;
        const raw_view = try self.source.sliceAt(scratch.backing_allocator, stream.data_offset, raw_len);
        defer raw_view.deinit(scratch.backing_allocator);

        // Step 2: Decrypt raw stream bytes once (if encrypted and not the `/Encrypt` object itself).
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
                            effective_dict,
                            raw_view.bytes,
                        );
                        decrypted_temp = dec_bytes;
                        break :blk dec_bytes;
                    }
                }
            }
            break :blk raw_view.bytes;
        };

        // Step 3: Decode via injected `StreamDecoder` if `/Filter` is present, else copy into `out_alloc`.
        if (effective_dict.contains(.Filter)) {
            const decoder = self.stream_decoder orelse return error.MissingStreamDecoder;
            if (decode_via_backing) {
                const tmp = try decoder.decode(decoder.ctx, scratch.backing_allocator, effective_dict, after_decrypt);
                defer scratch.backing_allocator.free(tmp);
                return out_alloc.dupe(u8, tmp);
            }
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
        visited: *const VisitedSet,
    ) anyerror!DictView {
        const Ctx = struct {
            doc: *const Document,
            scratch: *PageScratch,
            names: *NameTable,
            base_depth: u16,
            outer_visited: *const VisitedSet,

            pub fn onBudgetExceeded(_: @This()) anyerror!Value {
                return error.MaxDepthExceeded;
            }

            pub fn resolveDirect(
                c: @This(),
                val: Value,
                container_depth: u8,
                chain_anc: *[32]u64,
                chain_len: *u8,
            ) anyerror!Value {
                if (val != .indirect) return val;
                var branch_vis = try cloneVisitedSet(c.scratch.backing_allocator, c.outer_visited);
                defer branch_vis.deinit(c.scratch.backing_allocator);
                for (chain_anc[0..chain_len.*]) |anc_key| {
                    _ = try branch_vis.insert(c.scratch.backing_allocator, anc_key);
                }
                var cur = val;
                var cur_depth = c.base_depth + 1 + container_depth;
                while (cur == .indirect) {
                    if (cur_depth >= c.doc.max_tree_depth) return error.MaxDepthExceeded;
                    const ref = cur.indirect;
                    const key = ref.toKey();
                    if (!try branch_vis.insert(c.scratch.backing_allocator, key)) {
                        return error.CyclicReference;
                    }
                    if (chain_len.* >= chain_anc.len) return error.MaxDepthExceeded;
                    chain_anc[chain_len.*] = key;
                    chain_len.* += 1;
                    cur = try c.doc.resolveObjectInternal(c.scratch, c.names, ref, cur_depth + 1, &branch_vis);
                    cur_depth += 1;
                }
                return cur;
            }
        };
        return types.resolveFilterDict(scratch.allocator(), dict, Ctx{
            .doc = self,
            .scratch = scratch,
            .names = names,
            .base_depth = depth,
            .outer_visited = visited,
        });
    }

    fn cloneVisitedSet(allocator: std.mem.Allocator, src: *const VisitedSet) std.mem.Allocator.Error!VisitedSet {
        if (!src.spilled) {
            return .{
                .inline_buf = src.inline_buf,
                .inline_len = src.inline_len,
                .spilled = false,
            };
        }
        return .{
            .overflow = try src.overflow.clone(allocator),
            .spilled = true,
        };
    }

    /// Flattens `/Root -> /Pages -> /Kids -> /Page` iteratively with resilient cycle/depth guards,
    /// PDF attribute inheritance, on-demand XRef reconstruction when standard XRef has broken page refs,
    /// and XRef `/Type /Page` fallback when the page tree is broken or empty.
    pub fn buildPageTree(self: *Document) anyerror!void {
        if (self.pages.len > 0) {
            self.gpa.free(self.pages);
            self.pages = &.{};
        }

        const root_entry = self.trailer.get(.Root) orelse return error.MissingRoot;

        var scratch = PageScratch.init(self.gpa, null);
        defer scratch.deinit();

        var resolve_visited: VisitedSet = .{};
        defer resolve_visited.deinit(self.gpa);

        const catalog_val = self.resolveIndirectInternal(&scratch, &self.names, root_entry, 0, &resolve_visited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => Value.null_val,
        };
        var catalog_opt = valueAsPageTreeDict(catalog_val);

        var page_list: std.ArrayListUnmanaged(PageMeta) = .empty;
        errdefer page_list.deinit(self.gpa);

        var pages_entry: ?Value = if (catalog_opt) |cat| cat.get(.Pages) else null;
        var tree_had_issue = (pages_entry == null);
        var had_broken_ref = (catalog_opt == null and root_entry == .indirect);
        if (pages_entry) |pe| {
            const outcome = try self.walkPageTreeIterative(&scratch, pe, &page_list);
            tree_had_issue = outcome.had_issue;
            had_broken_ref = had_broken_ref or outcome.had_broken_ref;
        }

        // If the standard XRef passed O(1) spot-checking (or hit a broken /Prev chain) yet
        // page-tree traversal encountered an unresolvable/corrupt indirect ref, run linear-scan
        // XRef reconstruction on demand and adopt it whenever it recovers strictly more pages.
        if (!self.reconstructed_xref and had_broken_ref) {
            try self.tryRebuildXRefForPageTree(&scratch, &page_list, &catalog_opt, &pages_entry, &tree_had_issue);
        }

        // Fallback: if `/Pages` tree was missing/broken, claimed `/Count > 0`, or hit an error
        // and yielded 0 pages, recover `/Type /Page` objects directly by scanning XRef in
        // ascending object-number order.
        if (page_list.items.len == 0 and tree_had_issue) {
            try self.scanXRefForPages(&scratch, &page_list);
        }

        if (page_list.items.len == 0) {
            if (catalog_opt == null) return error.MissingRoot;
            if (pages_entry == null) return error.MissingPages;
        }

        self.pages = try page_list.toOwnedSlice(self.gpa);
    }

    fn tryRebuildXRefForPageTree(
        self: *Document,
        scratch: *PageScratch,
        page_list: *std.ArrayListUnmanaged(PageMeta),
        catalog_opt: *?DictView,
        pages_entry: *?Value,
        tree_had_issue: *bool,
    ) anyerror!void {
        const max_objs: u32 = @intCast(@max(self.xref.len, xref_mod.default_max_objects));
        const rebuilt_raw = xref_mod.rebuildXRefLinearScan(
            self.gpa,
            self.arena.allocator(),
            &self.names,
            self.source,
            .{
                .stream_decoder = self.stream_decoder,
                .max_objects = max_objs,
            },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };

        var rebuilt_entries: []XRefEntry = rebuilt_raw.entries;
        errdefer self.gpa.free(rebuilt_entries);

        // Preserve any `.compressed` (/ObjStm) entries from the original XRef when linear scan
        // did not populate those object slots (e.g. encrypted or skipped ObjStms).
        if (self.xref.len > rebuilt_entries.len) {
            const grown = try self.gpa.alloc(XRefEntry, self.xref.len);
            @memcpy(grown[0..rebuilt_entries.len], rebuilt_entries);
            @memset(grown[rebuilt_entries.len..], XRefEntry{});
            self.gpa.free(rebuilt_entries);
            rebuilt_entries = grown;
        }
        for (self.xref, 0..) |old_e, idx| {
            if (old_e.kind == .compressed and !rebuilt_entries[idx].isPopulated()) {
                rebuilt_entries[idx] = old_e;
            }
        }

        const old_xref = self.xref;
        const old_trailer = self.trailer;
        const old_base = self.xref_offset_base;

        self.xref = rebuilt_entries;
        self.trailer = rebuilt_raw.trailer;
        self.xref_offset_base = 0;
        self.reconstructed_xref = true;

        var rebuilt_pages: std.ArrayListUnmanaged(PageMeta) = .empty;
        errdefer {
            rebuilt_pages.deinit(self.gpa);
            self.xref = old_xref;
            self.trailer = old_trailer;
            self.xref_offset_base = old_base;
            self.reconstructed_xref = false;
        }

        scratch.reset();
        const new_root = self.trailer.get(.Root) orelse old_trailer.get(.Root);
        var new_cat_opt: ?DictView = null;
        if (new_root) |nr| {
            var rv: VisitedSet = .{};
            defer rv.deinit(self.gpa);
            const cv = self.resolveIndirectInternal(scratch, &self.names, nr, 0, &rv) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => Value.null_val,
            };
            new_cat_opt = valueAsPageTreeDict(cv);
        }

        const new_pages_entry: ?Value = if (new_cat_opt) |cat| cat.get(.Pages) else null;
        var new_had_issue = (new_pages_entry == null);
        if (new_pages_entry) |pe| {
            const out = try self.walkPageTreeIterative(scratch, pe, &rebuilt_pages);
            new_had_issue = out.had_issue;
        }
        if (rebuilt_pages.items.len == 0 and new_had_issue) {
            try self.scanXRefForPages(scratch, &rebuilt_pages);
        }

        if (rebuilt_pages.items.len > page_list.items.len) {
            self.gpa.free(old_xref);
            page_list.deinit(self.gpa);
            page_list.* = rebuilt_pages;
            catalog_opt.* = new_cat_opt;
            pages_entry.* = new_pages_entry;
            tree_had_issue.* = new_had_issue;
        } else {
            rebuilt_pages.deinit(self.gpa);
            self.xref = old_xref;
            self.trailer = old_trailer;
            self.xref_offset_base = old_base;
            self.reconstructed_xref = false;
            self.gpa.free(rebuilt_entries);
        }
    }

    const InheritedAttrs = struct {
        media_box: ?[4]f64 = null,
        crop_box: ?[4]f64 = null,
        rotate: ?i16 = null,
        resources: ?Value = null,
        resources_chain: []const Value = &.{},
    };

    const WalkFrame = struct {
        node_val: Value,
        inherited: InheritedAttrs,
        depth: u16,
    };

    const WalkOutcome = struct {
        had_issue: bool = false,
        had_broken_ref: bool = false,
    };

    /// Walks `/Pages -> /Kids -> /Page` iteratively, reporting any traversal anomaly (`had_issue`)
    /// and whether an indirect reference failed to resolve to a valid page-tree dict (`had_broken_ref`).
    fn walkPageTreeIterative(
        self: *Document,
        scratch: *PageScratch,
        root_pages_entry: Value,
        out_pages: *std.ArrayListUnmanaged(PageMeta),
    ) anyerror!WalkOutcome {
        // Tracks visited intermediate `/Pages` branch nodes so cycles and shared `/Pages` DAG
        // subtrees are skipped cleanly while duplicate leaf `/Page` refs are still emitted.
        var visited_pages_nodes: VisitedSet = .{};
        defer visited_pages_nodes.deinit(self.gpa);

        var stack: std.ArrayListUnmanaged(WalkFrame) = .empty;
        defer stack.deinit(self.gpa);

        // Promote root entry so it remains valid across periodic `scratch.reset()`.
        const cloned_root = try types.cloneValue(self.arena.allocator(), root_pages_entry);
        try stack.append(self.gpa, .{
            .node_val = cloned_root,
            .inherited = .{},
            .depth = 0,
        });

        var outcome: WalkOutcome = .{};
        var steps_since_reset: usize = 0;
        while (stack.pop()) |frame| {
            if (frame.depth >= self.max_tree_depth) {
                outcome.had_issue = true;
                continue;
            }

            var node_ref: ObjRef = ObjRef.init(0, 0);
            if (frame.node_val == .indirect) {
                node_ref = frame.node_val.indirect;
                if (visited_pages_nodes.contains(node_ref.toKey())) {
                    outcome.had_issue = true;
                    continue;
                }
            }

            steps_since_reset += 1;
            if (steps_since_reset >= 64) {
                scratch.reset();
                steps_since_reset = 0;
            }

            var resolve_visited: VisitedSet = .{};
            defer resolve_visited.deinit(self.gpa);

            const resolved = self.resolveIndirectInternal(scratch, &self.names, frame.node_val, 0, &resolve_visited) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    outcome.had_issue = true;
                    if (frame.node_val == .indirect) outcome.had_broken_ref = true;
                    continue;
                },
            };
            const dict = valueAsPageTreeDict(resolved) orelse {
                outcome.had_issue = true;
                if (frame.node_val == .indirect) outcome.had_broken_ref = true;
                continue;
            };

            const attrs = try self.mergeInheritedAttrs(scratch, dict, frame.inherited);

            const node_type = dict.getName(.Type);
            const has_kids = dict.contains(.Kids);
            const is_pages_node = (node_type == .Pages) or (node_type != .Page and has_kids);

            if (is_pages_node) {
                if (dict.getInt(.Count)) |cnt| {
                    if (cnt > 0) outcome.had_issue = true;
                }
                if (frame.node_val == .indirect) {
                    if (!try visited_pages_nodes.insert(self.gpa, node_ref.toKey())) {
                        outcome.had_issue = true;
                        continue;
                    }
                }
                if (frame.depth + 1 >= self.max_tree_depth) {
                    outcome.had_issue = true;
                    continue;
                }

                const kids_entry = dict.get(.Kids) orelse {
                    outcome.had_issue = true;
                    continue;
                };
                var kv_vis: VisitedSet = .{};
                defer kv_vis.deinit(self.gpa);
                const kids_val = self.resolveIndirectInternal(scratch, &self.names, kids_entry, 0, &kv_vis) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        outcome.had_issue = true;
                        if (kids_entry == .indirect) outcome.had_broken_ref = true;
                        continue;
                    },
                };
                const kids_arr = kids_val.asArray() orelse {
                    if (node_type != .Pages and (dict.contains(.Contents) or dict.contains(.MediaBox))) {
                        if (out_pages.items.len >= self.max_pages) return error.TooManyPages;
                        try self.appendPageMeta(node_ref, dict, attrs, out_pages);
                        continue;
                    }
                    outcome.had_issue = true;
                    if (kids_entry == .indirect) outcome.had_broken_ref = true;
                    continue;
                };

                // Push kids in reverse order onto LIFO stack so traversal preserves left-to-right page order.
                var i = kids_arr.len;
                while (i > 0) {
                    i -= 1;
                    const kid = kids_arr[i];
                    if (kid == .null_val) {
                        outcome.had_issue = true;
                        continue;
                    }
                    const stored_kid = if (kid == .indirect)
                        kid
                    else
                        try types.cloneValue(self.arena.allocator(), kid);
                    try stack.append(self.gpa, .{
                        .node_val = stored_kid,
                        .inherited = attrs,
                        .depth = frame.depth + 1,
                    });
                }
            } else if (node_type == .Page or !has_kids) {
                if (out_pages.items.len >= self.max_pages) return error.TooManyPages;
                try self.appendPageMeta(node_ref, dict, attrs, out_pages);
            }
        }

        return outcome;
    }

    fn scanXRefForPages(
        self: *Document,
        scratch: *PageScratch,
        out_pages: *std.ArrayListUnmanaged(PageMeta),
    ) anyerror!void {
        var steps_since_reset: usize = 0;
        for (self.xref, 0..) |entry, idx| {
            if (idx == 0) continue;
            if (entry.kind == .free) continue;

            steps_since_reset += 1;
            if (steps_since_reset >= 32) {
                scratch.reset();
                steps_since_reset = 0;
            }

            const ref = ObjRef.init(@intCast(idx), entry.gen);
            var vis: VisitedSet = .{};
            defer vis.deinit(self.gpa);
            _ = try vis.insert(self.gpa, ref.toKey());

            const val = self.resolveObjectInternal(scratch, &self.names, ref, 0, &vis) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const dict = valueAsPageTreeDict(val) orelse continue;
            // Strictly require `/Type /Page` (skip `/Type /Pages` and non-page dicts).
            if (dict.getName(.Type) != .Page) continue;

            if (out_pages.items.len >= self.max_pages) return error.TooManyPages;

            // Collect inherited attributes by walking `/Parent` upward if present.
            const parent_attrs = try self.collectParentAttrs(scratch, dict.get(.Parent));
            const attrs = try self.mergeInheritedAttrs(scratch, dict, parent_attrs);
            try self.appendPageMeta(ref, dict, attrs, out_pages);
        }
    }

    fn collectParentAttrs(
        self: *Document,
        scratch: *PageScratch,
        first_parent: ?Value,
    ) anyerror!InheritedAttrs {
        var chain: [32]DictView = undefined;
        var chain_len: usize = 0;

        var visited: VisitedSet = .{};
        defer visited.deinit(self.gpa);

        var cur_opt = first_parent;
        while (cur_opt) |cur| {
            if (chain_len >= chain.len) break;
            if (cur == .indirect) {
                if (!try visited.insert(self.gpa, cur.indirect.toKey())) break;
            }
            var rv: VisitedSet = .{};
            defer rv.deinit(self.gpa);
            const resolved = self.resolveIndirectInternal(scratch, &self.names, cur, 0, &rv) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break,
            };
            const pdict = valueAsPageTreeDict(resolved) orelse break;
            chain[chain_len] = pdict;
            chain_len += 1;
            cur_opt = pdict.get(.Parent);
        }

        // Apply ancestors root-to-leaf so closer ancestors override outer ones.
        var attrs = InheritedAttrs{};
        var i = chain_len;
        while (i > 0) {
            i -= 1;
            attrs = try self.mergeInheritedAttrs(scratch, chain[i], attrs);
        }
        return attrs;
    }

    fn mergeInheritedAttrs(
        self: *Document,
        scratch: *PageScratch,
        dict: DictView,
        inherited: InheritedAttrs,
    ) anyerror!InheritedAttrs {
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
            const r_direct = self.resolveIndirectInternal(scratch, &self.names, rot_val, 0, &rv_vis) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => Value.null_val,
            };
            if (r_direct.asInt()) |rot_i64| {
                attrs.rotate = @intCast(types.normalizeRotate(rot_i64));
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

        return attrs;
    }

    fn appendPageMeta(
        self: *Document,
        node_ref: ObjRef,
        dict: DictView,
        attrs: InheritedAttrs,
        out_pages: *std.ArrayListUnmanaged(PageMeta),
    ) anyerror!void {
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

    fn parseRect(self: *Document, scratch: *PageScratch, val: Value) anyerror!?[4]f64 {
        var vis: VisitedSet = .{};
        defer vis.deinit(self.gpa);
        const direct = self.resolveIndirectInternal(scratch, &self.names, val, 0, &vis) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const arr = direct.asArray() orelse return null;
        if (arr.len < 4) return null;

        var rect: [4]f64 = undefined;
        for (0..4) |i| {
            var item_vis: VisitedSet = .{};
            defer item_vis.deinit(self.gpa);
            const item = self.resolveIndirectInternal(scratch, &self.names, arr[i], 0, &item_vis) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            rect[i] = item.asNumber() orelse return null;
        }
        return rect;
    }
};

fn valueAsPageTreeDict(val: Value) ?DictView {
    return switch (val) {
        .dict => |d| d,
        .stream => |s| blk: {
            const ty = s.dict.getName(.Type);
            if (ty == .Page or ty == .Pages or ty == .Catalog or s.dict.contains(.Kids) or s.dict.contains(.Pages)) {
                break :blk s.dict;
            }
            break :blk null;
        },
        else => null,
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

test "Document skips pure page tree cycles without infinite loop" {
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

    var doc = try Document.open(std.testing.allocator, ByteSource.fromMemory(cyclic_pdf), .{});
    defer doc.close();
    try std.testing.expectEqual(@as(usize, 0), doc.pageCount());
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

    // Second lookup hits PageScratch's 24-slot / 8 MiB ObjStm LRU cache: still only 1 stream decryption!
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
        if (iter == 2) peak_after_warmup = budget.peakBytes();
    }

    // Flat high-water mark after warmup!
    try std.testing.expectEqual(peak_after_warmup, budget.peakBytes());
}

test "Document skips cyclic /Pages cleanly, emits duplicate leaf /Page, handles depth 120, and recovers via XRef /Page fallback" {
    const alloc = std.testing.allocator;

    // 1. Cyclic /Pages branch + valid page (like pages-loop.pdf): skips cycle, recovers 1 page.
    const loop_pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R 2 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>
        \\endobj
        \\trailer
        \\<< /Size 4 /Root 1 0 R >>
        \\%%EOF
    ;
    var doc_loop = try Document.open(alloc, ByteSource.fromMemory(loop_pdf), .{});
    defer doc_loop.close();
    try std.testing.expectEqual(@as(usize, 1), doc_loop.pageCount());
    try std.testing.expect(ObjRef.eql(ObjRef.init(3, 0), doc_loop.pageMeta(PageIndex.fromInt(0)).?.ref));

    // 2. Duplicate leaf /Page in /Kids (like duplicate-page-inherited.pdf): emits 2 pages.
    const dup_pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R 3 0 R] /Count 2 /MediaBox [0 0 612 792] >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R >>
        \\endobj
        \\trailer
        \\<< /Size 4 /Root 1 0 R >>
        \\%%EOF
    ;
    var doc_dup = try Document.open(alloc, ByteSource.fromMemory(dup_pdf), .{});
    defer doc_dup.close();
    try std.testing.expectEqual(@as(usize, 2), doc_dup.pageCount());

    // 3. Deep page tree (depth 120 > old 64 limit, <= 256).
    var deep_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer deep_buf.deinit(alloc);
    try deep_buf.appendSlice(alloc, "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const depth: usize = 120;
    for (2..depth + 2) |obj_id| {
        try deep_buf.print(alloc, "{d} 0 obj\n<< /Type /Pages /Kids [{d} 0 R] /Count 1 >>\nendobj\n", .{ obj_id, obj_id + 1 });
    }
    try deep_buf.print(alloc, "{d} 0 obj\n<< /Type /Page /MediaBox [0 0 500 700] >>\nendobj\n", .{depth + 2});
    try deep_buf.print(alloc, "trailer\n<< /Size {d} /Root 1 0 R >>\n%%EOF\n", .{depth + 3});

    var doc_deep = try Document.open(alloc, ByteSource.fromMemory(deep_buf.items), .{});
    defer doc_deep.close();
    try std.testing.expectEqual(@as(usize, 1), doc_deep.pageCount());

    // 4. Broken /Pages (points to missing object 99 0 R): fallback scans XRef for /Type /Page in object order!
    const broken_pages_pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 99 0 R >>
        \\endobj
        \\5 0 obj
        \\<< /Type /Pages /Kids [] /MediaBox [0 0 400 600] >>
        \\endobj
        \\7 0 obj
        \\<< /Type /Page /Parent 5 0 R >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /MediaBox [0 0 300 400] >>
        \\endobj
        \\trailer
        \\<< /Size 10 /Root 1 0 R >>
        \\%%EOF
    ;
    var doc_fb = try Document.open(alloc, ByteSource.fromMemory(broken_pages_pdf), .{});
    defer doc_fb.close();
    try std.testing.expectEqual(@as(usize, 2), doc_fb.pageCount());
    // Must be in object-number order: obj 3 first, then obj 7 (skipping /Type /Pages obj 5).
    try std.testing.expect(ObjRef.eql(ObjRef.init(3, 0), doc_fb.pageMeta(PageIndex.fromInt(0)).?.ref));
    try std.testing.expect(ObjRef.eql(ObjRef.init(7, 0), doc_fb.pageMeta(PageIndex.fromInt(1)).?.ref));
    try std.testing.expectEqual([4]f64{ 0, 0, 400, 600 }, doc_fb.pageMeta(PageIndex.fromInt(1)).?.media_box);
}

test "Document.decodeStream does not leak decoder temporary buffers into PageScratch arena" {
    // Mock decoder that allocates and frees a 64 KiB temp scratch buffer on every call (simulating Flate/filter pipeline).
    const TempAllocDecoder = struct {
        fn decode(_: *anyopaque, allocator: std.mem.Allocator, _: DictView, raw: []const u8) anyerror![]u8 {
            const temp = try allocator.alloc(u8, 64 * 1024);
            defer allocator.free(temp);
            temp[0] = 0x42;
            return try allocator.dupe(u8, raw);
        }
    };

    const pdf =
        \\%PDF-1.7
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>
        \\endobj
        \\4 0 obj
        \\<< /Filter /FlateDecode /Length 13 >>
        \\stream
        \\BT (Hi) Tj ET
        \\endstream
        \\endobj
        \\trailer
        \\<< /Size 5 /Root 1 0 R >>
        \\%%EOF
    ;

    // 512 KiB budget: 100 calls * 64 KiB temp = 6.4 MiB if leaked into scratch.arena!
    var budget = types.BudgetAllocator.init(std.testing.allocator, 512 * 1024);
    const alloc = budget.allocator();

    var dec_ctx: u8 = 0;
    var doc = try Document.open(alloc, ByteSource.fromMemory(pdf), .{
        .stream_decoder = .{ .ctx = &dec_ctx, .decode = TempAllocDecoder.decode },
    });
    defer doc.close();

    var scratch = doc.createScratch(alloc);
    defer scratch.deinit();

    const p0 = doc.pageMeta(PageIndex.fromInt(0)).?;
    const st = (try doc.resolveIndirect(&scratch, p0.contents.?)).asStream().?;

    // Call decodeStream 100 times WITHOUT resetting scratch (simulating 100 Form XObjects on one page).
    for (0..100) |_| {
        const bytes = try doc.decodeStream(&scratch, st);
        try std.testing.expectEqualStrings("BT (Hi) Tj ET", bytes);
    }

    // Also verify decodeStreamToBacking frees cleanly via backing_allocator.
    const owned = try doc.decodeStreamToBacking(&scratch, st);
    defer scratch.backing_allocator.free(owned);
    try std.testing.expectEqualStrings("BT (Hi) Tj ET", owned);
}

test "Document accepts stream-wrapped /Page dictionary and rebuilds XRef when standard XRef has corrupt page offsets" {
    const alloc = std.testing.allocator;

    // 1. Page dictionary wrapped as a stream (SafeDocs Dialect-DictIsStream.pdf).
    const stream_page_pdf =
        \\%PDF-1.5
        \\1 0 obj
        \\<< /Type /Catalog /Pages 2 0 R >>
        \\endobj
        \\2 0 obj
        \\<< /Type /Pages /Kids [3 0 R] /Count 1 >>
        \\endobj
        \\3 0 obj
        \\<< /Type /Page /Parent 2 0 R /MediaBox [0 0 130 130] /Length 0 >>
        \\stream
        \\
        \\endstream
        \\endobj
        \\trailer
        \\<< /Size 4 /Root 1 0 R >>
        \\%%EOF
    ;
    var doc_stream = try Document.open(alloc, ByteSource.fromMemory(stream_page_pdf), .{});
    defer doc_stream.close();
    try std.testing.expectEqual(@as(usize, 1), doc_stream.pageCount());
    try std.testing.expectEqual([4]f64{ 0, 0, 130, 130 }, doc_stream.pageMeta(PageIndex.fromInt(0)).?.media_box);

    // 2. Standard XRef passes O(1) spot-check, but a page entry is swapped with a content stream (bad34.pdf)
    //    or has a corrupt offset (JHOVE PDF-HUL-35): buildPageTree rebuilds XRef and recovers all pages!
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "%PDF-1.4\n");
    const off1 = buf.items.len;
    try buf.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = buf.items.len;
    try buf.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>\nendobj\n");
    const off4 = buf.items.len;
    try buf.appendSlice(alloc, "4 0 obj\n<< /Length 13 >>\nstream\nBT (Hi) Tj ET\nendstream\nendobj\n");
    const off3 = buf.items.len;
    try buf.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>\nendobj\n");
    const off5 = buf.items.len;
    try buf.appendSlice(alloc, "5 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 500 700] >>\nendobj\n");
    const off6 = buf.items.len;
    try buf.appendSlice(alloc, "6 0 obj\n<< /Type /Font /BaseFont /Helvetica >>\nendobj\n");
    const off7 = buf.items.len;
    try buf.appendSlice(alloc, "7 0 obj\n<< /Type /Font /BaseFont /Courier >>\nendobj\n");
    const xref_off = buf.items.len;
    try buf.appendSlice(alloc, "xref\n0 8\n0000000000 65535 f \n");
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off1});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off2});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off4}); // SWAPPED: obj 3 points to content stream obj 4!
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off3}); // SWAPPED: obj 4 points to page obj 3!
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off5 + 9}); // CORRUPT offset for page obj 5!
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off6});
    try buf.print(alloc, "{d:0>10} 00000 n \n", .{off7});
    try buf.print(alloc, "trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{xref_off});

    var doc_rec = try Document.open(alloc, ByteSource.fromMemory(buf.items), .{});
    defer doc_rec.close();
    try std.testing.expect(doc_rec.reconstructed_xref);
    try std.testing.expectEqual(@as(usize, 2), doc_rec.pageCount());
    try std.testing.expect(ObjRef.eql(ObjRef.init(3, 0), doc_rec.pageMeta(PageIndex.fromInt(0)).?.ref));
    try std.testing.expect(ObjRef.eql(ObjRef.init(5, 0), doc_rec.pageMeta(PageIndex.fromInt(1)).?.ref));
}

fn skipIndirectObjHeader(slice: []const u8) ?[]const u8 {
    var p: usize = 0;
    while (p < slice.len and lexer_mod.isWhitespace(slice[p])) : (p += 1) {}
    const n_start = p;
    while (p < slice.len and slice[p] >= '0' and slice[p] <= '9') : (p += 1) {}
    if (p == n_start) return null;
    while (p < slice.len and lexer_mod.isWhitespace(slice[p])) : (p += 1) {}
    const g_start = p;
    while (p < slice.len and slice[p] >= '0' and slice[p] <= '9') : (p += 1) {}
    if (p == g_start) return null;
    while (p < slice.len and lexer_mod.isWhitespace(slice[p])) : (p += 1) {}
    if (p + 3 > slice.len or !std.mem.eql(u8, slice[p .. p + 3], "obj")) return null;
    p += 3;
    if (p < slice.len and lexer_mod.isRegular(slice[p])) return null;
    return slice[p..];
}

pub fn sliceIsLinkAnnotWithoutAp(slice: []const u8) bool {
    const limit = @min(slice.len, 4096);
    var p: usize = 0;
    while (p < limit and lexer_mod.isWhitespace(slice[p])) : (p += 1) {}
    if (p + 2 > limit or slice[p] != '<' or slice[p + 1] != '<') return false;
    p += 2;

    var dict_depth: usize = 1;
    var arr_depth: usize = 0;
    var is_link = false;

    while (p < limit and dict_depth > 0) {
        const c = slice[p];
        switch (c) {
            '<' => {
                if (p + 1 < limit and slice[p + 1] == '<') {
                    dict_depth += 1;
                    p += 2;
                } else {
                    p += 1;
                    while (p < limit and slice[p] != '>') : (p += 1) {}
                    if (p >= limit) return false;
                    p += 1;
                }
            },
            '>' => {
                if (p + 1 < limit and slice[p + 1] == '>') {
                    dict_depth -= 1;
                    p += 2;
                } else {
                    p += 1;
                }
            },
            '[' => {
                arr_depth += 1;
                p += 1;
            },
            ']' => {
                if (arr_depth > 0) arr_depth -= 1;
                p += 1;
            },
            '(' => {
                p += 1;
                var paren_depth: usize = 1;
                while (p < limit and paren_depth > 0) {
                    const ch = slice[p];
                    if (ch == '\\') {
                        p += 2;
                    } else if (ch == '(') {
                        paren_depth += 1;
                        p += 1;
                    } else if (ch == ')') {
                        paren_depth -= 1;
                        p += 1;
                    } else {
                        p += 1;
                    }
                }
                if (paren_depth != 0) return false;
            },
            '%' => {
                p += 1;
                while (p < limit and slice[p] != '\n' and slice[p] != '\r') : (p += 1) {}
            },
            '/' => {
                p += 1;
                const name_start = p;
                var has_hash = false;
                while (p < limit and lexer_mod.isRegular(slice[p])) : (p += 1) {
                    if (slice[p] == '#') has_hash = true;
                }
                if (dict_depth == 1 and arr_depth == 0) {
                    if (has_hash) return false;
                    const name = slice[name_start..p];
                    if (std.mem.eql(u8, name, "AP")) return false;
                    if (std.mem.eql(u8, name, "Subtype")) {
                        while (p < limit and lexer_mod.isWhitespace(slice[p])) : (p += 1) {}
                        if (p >= limit or slice[p] != '/') return false;
                        p += 1;
                        const val_start = p;
                        while (p < limit and lexer_mod.isRegular(slice[p])) : (p += 1) {
                            if (slice[p] == '#') return false;
                        }
                        if (!std.mem.eql(u8, slice[val_start..p], "Link")) return false;
                        is_link = true;
                    }
                }
            },
            else => {
                p += 1;
            },
        }
    }

    return dict_depth == 0 and is_link;
}

test "sliceIsLinkAnnotWithoutAp accurately classifies Link, AP, hex-escape, Widget, and nested dicts" {
    try std.testing.expect(sliceIsLinkAnnotWithoutAp("<< /Type /Annot /Subtype /Link /Border [0 0 0] /Rect [1 2 3 4] /A << /S /GoTo /D (foo /AP) >> >>"));
    try std.testing.expect(sliceIsLinkAnnotWithoutAp("  <</Subtype/Link/A<</S/URI/URI(https://example.com)>>>>"));
    try std.testing.expect(!sliceIsLinkAnnotWithoutAp("<< /Type /Annot /Subtype /Link /AP << /N 5 0 R >> >>"));
    try std.testing.expect(!sliceIsLinkAnnotWithoutAp("<< /Type /Annot /Subtype /Link /#41P << /N 5 0 R >> >>"));
    try std.testing.expect(!sliceIsLinkAnnotWithoutAp("<< /Type /Annot /Subtype /Widget /Rect [0 0 10 10] >>"));
    try std.testing.expect(!sliceIsLinkAnnotWithoutAp("<< /Type /Annot /Subtype 10 0 R >>"));
}

test "Document.resolveObject over paged ByteSource grows window across string and stream boundaries" {
    const gpa = std.testing.allocator;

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

    var pdf: std.ArrayListUnmanaged(u8) = .empty;
    defer pdf.deinit(gpa);

    var offsets: [8]usize = @splat(0);
    try pdf.appendSlice(gpa, "%PDF-1.4\n");

    offsets[1] = pdf.items.len;
    try pdf.appendSlice(gpa, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");

    offsets[2] = pdf.items.len;
    try pdf.appendSlice(gpa, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");

    offsets[3] = pdf.items.len;
    try pdf.appendSlice(gpa, "3 0 obj << /Type /Page /Parent 2 0 R /Annots [4 0 R 5 0 R] /Contents 6 0 R >> endobj\n");

    // Object 4: dictionary > 2048 bytes whose 2048-byte window boundary lands inside a literal string `(...)`.
    offsets[4] = pdf.items.len;
    try pdf.appendSlice(gpa, "4 0 obj << /Type /Annot /Subtype /FreeText /RC (");
    try pdf.appendNTimes(gpa, 'A', 2200);
    try pdf.appendSlice(gpa, ") /AP << /N 7 0 R >> >> endobj\n");

    // Object 5: dictionary > 2048 bytes whose 2048-byte window boundary lands inside a hex string `<...>`.
    offsets[5] = pdf.items.len;
    try pdf.appendSlice(gpa, "5 0 obj << /Type /Annot /Data <");
    try pdf.appendNTimes(gpa, '4', 2200);
    try pdf.appendSlice(gpa, "> /F 4 >> endobj\n");

    // Object 6: stream object whose `stream\r\n` keyword straddles the 2048-byte window boundary.
    offsets[6] = pdf.items.len;
    const obj6_prefix = "6 0 obj << /Pad (";
    try pdf.appendSlice(gpa, obj6_prefix);
    const obj6_suffix = ") /Length 16 >>\n";
    // Place `stream\r\n` starting at relative offset 2045 so `"str"` is inside 2048 and `"eam\r\n"` is past 2048.
    const pad_len = 2045 - obj6_prefix.len - obj6_suffix.len;
    try pdf.appendNTimes(gpa, 'P', pad_len);
    try pdf.appendSlice(gpa, obj6_suffix);
    try pdf.appendSlice(gpa, "stream\r\nBT (Split!) Tj ET\nendstream\nendobj\n");

    offsets[7] = pdf.items.len;
    try pdf.appendSlice(gpa, "7 0 obj << /Length 15 >>\nstream\nBT (ApOk) Tj ET\nendstream\nendobj\n");

    const xref_off = pdf.items.len;
    try pdf.appendSlice(gpa, "xref\n0 8\n0000000000 65535 f \n");
    for (1..8) |obj_i| {
        var line: [20]u8 = undefined;
        _ = std.fmt.bufPrint(&line, "{d:0>10} 00000 n \n", .{offsets[obj_i]}) catch unreachable;
        try pdf.appendSlice(gpa, &line);
    }
    var trailer_buf: [128]u8 = undefined;
    const trailer_str = std.fmt.bufPrint(
        &trailer_buf,
        "trailer << /Size 8 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{xref_off},
    ) catch unreachable;
    try pdf.appendSlice(gpa, trailer_str);

    const cache = try types.BlockCache.create(gpa);
    defer cache.destroy(gpa);
    var pager = MemPager{ .data = pdf.items };
    const src = ByteSource{
        .paged = .{
            .ctx = &pager,
            .len = pdf.items.len,
            .read_at = MemPager.readAt,
            .cache = cache,
        },
    };

    var doc = try Document.open(gpa, src, .{});
    defer doc.close();

    var scratch = doc.createScratch(gpa);
    defer scratch.deinit();

    // Verify Object 4 (literal string spanning 2048-byte window) resolves /AP /N 7 0 R.
    const obj4 = try doc.resolveObject(&scratch, ObjRef.init(4, 0));
    const dict4 = obj4.asDict().?;
    const ap4 = dict4.getDict(.AP).?;
    try std.testing.expect(ObjRef.eql(ObjRef.init(7, 0), ap4.get(.N).?.asRef().?));

    // Verify Object 5 (hex string spanning 2048-byte window) resolves /F 4.
    const obj5 = try doc.resolveObject(&scratch, ObjRef.init(5, 0));
    const dict5 = obj5.asDict().?;
    try std.testing.expectEqual(@as(?i64, 4), dict5.getInt(.F));

    // Verify Object 6 (stream keyword straddling 2048-byte window) resolves as a stream, not a plain dict!
    const obj6 = try doc.resolveObject(&scratch, ObjRef.init(6, 0));
    const st6 = obj6.asStream() orelse return error.TestUnexpectedResult;
    const decoded6 = try doc.decodeStream(&scratch, st6);
    try std.testing.expectEqualStrings("BT (Split!) Tj ET", decoded6);
}

test "Document.open propagates OutOfMemory from indirect CropBox, MediaBox, Rotate, and stream Length" {
    const SpikeDecoder = struct {
        fn decode(_: *anyopaque, allocator: std.mem.Allocator, _: DictView, raw: []const u8) anyerror![]u8 {
            // Simulate 64 KiB Flate decompression buffer spike that trips BudgetAllocator
            // while leaving small post-error allocations within budget!
            const spike = try allocator.alloc(u8, 64 * 1024);
            defer allocator.free(spike);
            spike[0] = 1;
            return allocator.dupe(u8, raw);
        }
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    var offs: [25]usize = @splat(0);
    try buf.appendSlice(gpa, "%PDF-1.7\n");
    offs[1] = buf.items.len;
    try buf.appendSlice(gpa, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
    offs[2] = buf.items.len;
    try buf.appendSlice(gpa, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n");
    offs[3] = buf.items.len;
    try buf.appendSlice(gpa, "3 0 obj << /Type /Page /Parent 2 0 R /CropBox 12 0 R /Rotate 13 0 R /Contents 4 0 R >> endobj\n");
    // Stream 4 contains "endstream" inside its 15-byte payload so swallowing OOM on indirect /Length 14 0 R
    // falls back to forward scan and truncates the stream to 3 bytes ("abc") instead of failing with OutOfMemory!
    offs[4] = buf.items.len;
    try buf.appendSlice(gpa, "4 0 obj\n<< /Length 14 0 R >>\nstream\nabcendstreamxyz\nendstream\nendobj\n");

    const stm20 = "12 0 [50 60 300 400]";
    offs[20] = buf.items.len;
    try buf.print(gpa, "20 0 obj\n<< /Type /ObjStm /Filter /FlateDecode /N 1 /First 5 /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ stm20.len, stm20 });

    const stm21 = "13 0 90";
    offs[21] = buf.items.len;
    try buf.print(gpa, "21 0 obj\n<< /Type /ObjStm /Filter /FlateDecode /N 1 /First 5 /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ stm21.len, stm21 });

    const stm22 = "14 0 15";
    offs[22] = buf.items.len;
    try buf.print(gpa, "22 0 obj\n<< /Type /ObjStm /Filter /FlateDecode /N 1 /First 5 /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ stm22.len, stm22 });

    const xref_off = buf.items.len;
    var xbytes: [24 * 5]u8 = @splat(0);
    for ([_]usize{ 1, 2, 3, 4, 20, 21, 22 }) |id| {
        const p = id * 5;
        xbytes[p] = 1;
        std.mem.writeInt(u32, xbytes[p + 1 ..][0..4], @intCast(offs[id]), .big);
    }
    for ([_][2]u32{ .{ 12, 20 }, .{ 13, 21 }, .{ 14, 22 } }) |pair| {
        const p = pair[0] * 5;
        xbytes[p] = 2;
        std.mem.writeInt(u32, xbytes[p + 1 ..][0..4], pair[1], .big);
    }
    try buf.print(gpa, "23 0 obj\n<< /Type /XRef /Size 24 /Root 1 0 R /W [1 4 0] /Length {d} >>\nstream\n", .{xbytes.len});
    try buf.appendSlice(gpa, &xbytes);
    try buf.appendSlice(gpa, "\nendstream\nendobj\n");
    try buf.print(gpa, "startxref\n{d}\n%%EOF\n", .{xref_off});

    var dummy_ctx: u8 = 0;
    const sdec = StreamDecoder{ .ctx = &dummy_ctx, .decode = SpikeDecoder.decode };

    // 32 KiB budget: enough for Document.open container + small metadata, NOT enough for 64 KiB ObjStm decode spike!
    // Must fail with error.OutOfMemory, NEVER succeed with fallback CropBox [0,0,612,792] or Rotate 0!
    var tight_budget = types.BudgetAllocator.init(gpa, 32 * 1024);
    try std.testing.expectError(
        error.OutOfMemory,
        Document.open(tight_budget.allocator(), ByteSource.fromMemory(buf.items), .{ .stream_decoder = sdec }),
    );

    // Open with generous budget, then resolve stream 4 under tight budget so indirect /Length 14 0 R hits OOM:
    // Must return error.OutOfMemory rather than silently falling back to truncated scan length 3!
    var doc = try Document.open(gpa, ByteSource.fromMemory(buf.items), .{ .stream_decoder = sdec });
    defer doc.close();
    const p0 = doc.pageMeta(PageIndex.fromInt(0)).?;
    try std.testing.expectEqual([4]f64{ 50, 60, 300, 400 }, p0.crop_box);
    try std.testing.expectEqual(@as(i16, 90), p0.rotate);

    var len_budget = types.BudgetAllocator.init(gpa, 16 * 1024);
    var scratch = doc.createScratch(len_budget.allocator());
    defer scratch.deinit();
    try std.testing.expectError(error.OutOfMemory, doc.resolveIndirect(&scratch, p0.contents.?));
}

test "Document.decodeStream resolves indirect Filter, DecodeParms, and nested DecodeParms fields before decrypt_stream" {
    const MockHandlers = struct {
        saw_resolved_crypt_filter: bool = false,
        saw_resolved_stdcf_parms: bool = false,
        saw_predictor: i64 = 0,
        saw_columns: i64 = 0,

        fn decryptString(_: *anyopaque, allocator: std.mem.Allocator, _: ObjRef, raw: []const u8) anyerror![]u8 {
            return allocator.dupe(u8, raw);
        }

        fn decryptStream(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, ref: ObjRef, dict: DictView, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (ref.num == 5) {
                if (dict.getArray(.Filter)) |farr| {
                    if (farr.len == 2 and farr[0].asName() == .Crypt and farr[1].asName() == .FlateDecode) {
                        self.saw_resolved_crypt_filter = true;
                        return allocator.dupe(u8, raw);
                    }
                }
                const bad = try allocator.dupe(u8, raw);
                for (bad) |*b| b.* ^= 0xFF;
                return bad;
            }
            if (ref.num == 6) {
                if (dict.getArray(.DecodeParms)) |parr| {
                    if (parr.len >= 1) {
                        if (parr[0].asDict()) |pdict| {
                            if (pdict.getName(.Name) == .StdCF) {
                                self.saw_resolved_stdcf_parms = true;
                                const out = try allocator.dupe(u8, raw);
                                for (out) |*b| b.* ^= 0x55;
                                return out;
                            }
                        }
                    }
                }
                return allocator.dupe(u8, raw);
            }
            return allocator.dupe(u8, raw);
        }

        fn decodeStream(ctx_ptr: *anyopaque, allocator: std.mem.Allocator, dict: DictView, raw: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (dict.getDict(.DecodeParms)) |pdict| {
                self.saw_predictor = pdict.getInt(.Predictor) orelse -1;
                self.saw_columns = pdict.getInt(.Columns) orelse -1;
            } else if (dict.getArray(.DecodeParms)) |parr| {
                if (parr.len == 2 and parr[0].asDict() != null and parr[1].asDict() != null) {
                    self.saw_predictor = parr[0].asDict().?.getInt(.Predictor) orelse -1;
                    self.saw_columns = parr[1].asDict().?.getInt(.Columns) orelse -1;
                }
            }
            return allocator.dupe(u8, raw);
        }
    };

    const pdf =
        "%PDF-1.7\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n" ++
        "5 0 obj\n<< /Filter 10 0 R /DecodeParms [<< /Name /Identity >> null] /Length 5 >>\nstream\nPLAIN\nendstream\nendobj\n" ++
        "6 0 obj\n<< /Filter [/Crypt /FlateDecode] /DecodeParms [11 0 R null] /Length 5 >>\nstream\n\x06\x01\x11\x16\x13\nendstream\nendobj\n" ++
        "7 0 obj\n<< /Filter /FlateDecode /DecodeParms << /Predictor 13 0 R /Columns 14 0 R >> /Length 4 >>\nstream\nPRED\nendstream\nendobj\n" ++
        "8 0 obj\n<< /Filter [/FlateDecode /FlateDecode] /DecodeParms [15 0 R 15 0 R] /Length 3 >>\nstream\nDAG\nendstream\nendobj\n" ++
        "10 0 obj [/Crypt /FlateDecode] endobj\n" ++
        "11 0 obj << /Name 12 0 R >> endobj\n" ++
        "12 0 obj /StdCF endobj\n" ++
        "13 0 obj 12 endobj\n" ++
        "14 0 obj 4 endobj\n" ++
        "15 0 obj << /Predictor 13 0 R /Columns 14 0 R >> endobj\n" ++
        "trailer << /Size 16 /Root 1 0 R >>\n%%EOF\n";

    var handlers = MockHandlers{};
    var doc = try Document.open(std.testing.allocator, ByteSource.fromMemory(pdf), .{
        .decryptor = .{
            .ctx = &handlers,
            .decrypt_string = MockHandlers.decryptString,
            .decrypt_stream = MockHandlers.decryptStream,
        },
        .stream_decoder = .{
            .ctx = &handlers,
            .decode = MockHandlers.decodeStream,
        },
    });
    defer doc.close();

    var scratch = doc.createScratch(std.testing.allocator);
    defer scratch.deinit();

    const s5 = (try doc.resolveObject(&scratch, ObjRef.init(5, 0))).asStream().?;
    const d5 = try doc.decodeStream(&scratch, s5);
    try std.testing.expect(handlers.saw_resolved_crypt_filter);
    try std.testing.expectEqualStrings("PLAIN", d5);

    const s6 = (try doc.resolveObject(&scratch, ObjRef.init(6, 0))).asStream().?;
    const d6 = try doc.decodeStream(&scratch, s6);
    try std.testing.expect(handlers.saw_resolved_stdcf_parms);
    try std.testing.expectEqualStrings("STDCF", d6);

    const s7 = (try doc.resolveObject(&scratch, ObjRef.init(7, 0))).asStream().?;
    _ = try doc.decodeStream(&scratch, s7);
    try std.testing.expectEqual(@as(i64, 12), handlers.saw_predictor);
    try std.testing.expectEqual(@as(i64, 4), handlers.saw_columns);

    handlers.saw_predictor = 0;
    handlers.saw_columns = 0;
    const s8 = (try doc.resolveObject(&scratch, ObjRef.init(8, 0))).asStream().?;
    const d8 = try doc.decodeStream(&scratch, s8);
    try std.testing.expectEqualStrings("DAG", d8);
    try std.testing.expectEqual(@as(i64, 12), handlers.saw_predictor);
    try std.testing.expectEqual(@as(i64, 4), handlers.saw_columns);

    // Cyclic indirect reference inside DecodeParms must fail cleanly with error.CyclicReference.
    const cyc_pdf =
        "%PDF-1.7\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
        "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n" ++
        "5 0 obj\n<< /Filter /FlateDecode /DecodeParms 6 0 R /Length 3 >>\nstream\nABC\nendstream\nendobj\n" ++
        "6 0 obj << /Predictor 6 0 R >> endobj\n" ++
        "trailer << /Size 7 /Root 1 0 R >>\n%%EOF\n";
    var cyc_doc = try Document.open(std.testing.allocator, ByteSource.fromMemory(cyc_pdf), .{
        .stream_decoder = .{ .ctx = &handlers, .decode = MockHandlers.decodeStream },
    });
    defer cyc_doc.close();
    var cyc_scratch = cyc_doc.createScratch(std.testing.allocator);
    defer cyc_scratch.deinit();
    const cyc_st = (try cyc_doc.resolveObject(&cyc_scratch, ObjRef.init(5, 0))).asStream().?;
    try std.testing.expectError(error.CyclicReference, cyc_doc.decodeStream(&cyc_scratch, cyc_st));
}

test "Document guards out-of-bounds ObjStm offsets and propagates OOM in isLinkAnnotWithoutApChecked" {
    const gpa = std.testing.allocator;

    // 1. Out-of-bounds /ObjStm offset in xref must return error cleanly (no ReleaseSafe slice panic).
    {
        const pdf =
            "%PDF-1.5\n" ++
            "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
            "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
            "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n" ++
            "trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n";
        var doc = try Document.open(gpa, ByteSource.fromMemory(pdf), .{});
        defer doc.close();

        var patched = try gpa.alloc(XRefEntry, 6);
        @memset(patched, XRefEntry{});
        for (doc.xref, 0..) |e, i| patched[i] = e;
        // Obj 4 is an in_file ObjStm with an out-of-bounds offset; Obj 5 is compressed inside Obj 4.
        patched[4] = .{ .payload_a = pdf.len + 1024, .payload_b = 0, .gen = 0, .kind = .in_file, ._flags = XRefEntry.flag_populated };
        patched[5] = .{ .payload_a = 4, .payload_b = 0, .gen = 0, .kind = .compressed, ._flags = XRefEntry.flag_populated };
        gpa.free(doc.xref);
        doc.xref = patched;

        var scratch = doc.createScratch(gpa);
        defer scratch.deinit();
        try std.testing.expectError(error.InvalidObjStm, doc.resolveObject(&scratch, ObjRef.init(5, 0)));
    }

    // 2. OOM propagation in isLinkAnnotWithoutApChecked over an ObjStm link annotation.
    {
        const objstm_body = "5 0 << /Subtype /Link /Rect [0 0 10 10] >>";
        const first_off = "5 0 ".len;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(gpa);
        try buf.appendSlice(gpa, "%PDF-1.5\n");
        try buf.appendSlice(gpa, "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n");
        try buf.appendSlice(gpa, "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n");
        try buf.appendSlice(gpa, "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n");
        const stm_off = buf.items.len;
        try buf.print(gpa, "4 0 obj\n<< /Type /ObjStm /N 1 /First {d} /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ first_off, objstm_body.len, objstm_body });
        try buf.appendSlice(gpa, "trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n");

        var doc = try Document.open(gpa, ByteSource.fromMemory(buf.items), .{});
        defer doc.close();

        var patched = try gpa.alloc(XRefEntry, 6);
        @memset(patched, XRefEntry{});
        for (doc.xref, 0..) |e, i| patched[i] = e;
        patched[4] = .{ .payload_a = stm_off, .payload_b = 0, .gen = 0, .kind = .in_file, ._flags = XRefEntry.flag_populated };
        patched[5] = .{ .payload_a = 4, .payload_b = 0, .gen = 0, .kind = .compressed, ._flags = XRefEntry.flag_populated };
        gpa.free(doc.xref);
        doc.xref = patched;

        const OomCheck = struct {
            fn run(alloc: std.mem.Allocator, d: *const Document) !void {
                var sc = d.createScratch(alloc);
                defer sc.deinit();
                const is_link = try d.isLinkAnnotWithoutApChecked(&sc, ObjRef.init(5, 0));
                try std.testing.expect(is_link);
            }
        };
        try std.testing.checkAllAllocationFailures(gpa, OomCheck.run, .{&doc});
    }
}

test "Document recovers Page leaf whose indirect /Kids resolves to a non-array (PagesDocument07)" {
    const gpa = std.testing.allocator;
    const pdf =
        "%PDF-1.7\n" ++
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
        "2 0 obj << /Type /Pages /Kids [4 0 R 6 0 R] /Count 2 >> endobj\n" ++
        "4 0 obj << /Contents 5 0 R /MediaBox [0 0 612 792] /Parent 2 0 R >> endobj\n" ++
        "6 0 obj << /Contents 7 0 R /MediaBox [0 0 612 792] /Parent 2 0 R /Kids 8 0 R >> endobj\n" ++
        "8 0 obj << /Contents 9 0 R /MediaBox [0 0 612 792] /Parent 6 0 R >> endobj\n" ++
        "5 0 obj << /Length 0 >> stream\n\nendstream endobj\n" ++
        "7 0 obj << /Length 0 >> stream\n\nendstream endobj\n" ++
        "9 0 obj << /Length 0 >> stream\n\nendstream endobj\n" ++
        "trailer << /Size 10 /Root 1 0 R >>\n%%EOF\n";
    var doc = try Document.open(gpa, ByteSource.fromMemory(pdf), .{});
    defer doc.close();
    try std.testing.expectEqual(@as(usize, 2), doc.pageCount());
}
