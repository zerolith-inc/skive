const std = @import("std");

/// Branded PDF object number.
pub const ObjNum = enum(u32) {
    _,

    pub inline fn fromInt(n: u32) ObjNum {
        return @enumFromInt(n);
    }

    pub inline fn toInt(self: ObjNum) u32 {
        return @intFromEnum(self);
    }
};

/// PDF generation number.
pub const GenNum = u16;

/// Branded zero-based page index.
pub const PageIndex = enum(u32) {
    _,

    pub inline fn fromInt(n: u32) PageIndex {
        return @enumFromInt(n);
    }

    pub inline fn toInt(self: PageIndex) u32 {
        return @intFromEnum(self);
    }
};

/// PDF version parsed from `%PDF-M.m`.
pub const Version = struct {
    major: u8,
    minor: u8,
};

/// Indirect object reference (`N G R`).
pub const ObjRef = packed struct(u64) {
    num: u32,
    gen: u16,
    _pad: u16 = 0,

    pub inline fn init(num: u32, gen: u16) ObjRef {
        return .{ .num = num, .gen = gen, ._pad = 0 };
    }

    pub inline fn objNum(self: ObjRef) ObjNum {
        return @enumFromInt(self.num);
    }

    pub inline fn toKey(self: ObjRef) u64 {
        return (@as(u64, self.num) << 16) | @as(u64, self.gen);
    }

    pub inline fn eql(a: ObjRef, b: ObjRef) bool {
        return a.num == b.num and a.gen == b.gen;
    }
};

comptime {
    std.debug.assert(@sizeOf(ObjRef) == 8);
}

/// Comptime-interned PDF names plus open range for dynamically interned names.
pub const NameId = enum(u32) {
    // Document & page tree
    Type,
    Catalog,
    Pages,
    Page,
    Kids,
    Count,
    Parent,
    Root,
    Info,
    ID,
    Size,
    Prev,
    XRef,
    XRefStm,
    W,
    Index,
    ObjStm,
    N,
    First,
    Contents,
    Resources,
    MediaBox,
    CropBox,
    TrimBox,
    BleedBox,
    ArtBox,
    Rotate,
    StructTreeRoot,
    Annots,
    Metadata,
    Linearized,
    AP,
    AS,
    F,
    D,
    Rect,
    Widget,
    FreeText,
    AcroForm,
    Fields,
    T,
    DA,
    DR,
    NeedAppearances,

    // Resource categories & XObjects
    Font,
    XObject,
    ExtGState,
    ColorSpace,
    Pattern,
    Shading,
    Properties,
    ProcSet,
    Subtype,
    Form,
    Image,
    BBox,
    Matrix,
    Width,
    Height,

    // Streams & filters
    Length,
    Filter,
    DecodeParms,
    Predictor,
    Columns,
    Colors,
    BitsPerComponent,
    EarlyChange,
    FlateDecode,
    Fl,
    ASCIIHexDecode,
    AHx,
    ASCII85Decode,
    A85,
    RunLengthDecode,
    RL,
    LZWDecode,
    LZW,
    DCTDecode,
    JPXDecode,
    CCITTFaxDecode,
    JBIG2Decode,
    Crypt,

    // Fonts & text extraction
    ToUnicode,
    Encoding,
    Differences,
    BaseEncoding,
    BaseFont,
    DescendantFonts,
    CIDSystemInfo,
    Registry,
    Ordering,
    Supplement,
    W2,
    DW,
    DW2,
    FontDescriptor,
    FontFile,
    FontFile2,
    FontFile3,
    FontName,
    Flags,
    ItalicAngle,
    Ascent,
    Descent,
    CapHeight,
    MissingWidth,
    FirstChar,
    LastChar,
    Widths,
    FontBBox,
    FontMatrix,
    CharProcs,
    ActualText,
    CIDToGIDMap,
    CMapName,
    WMode,
    UseCMap,

    // Encryption / Security Handler
    Encrypt,
    V,
    R,
    O,
    U,
    OE,
    UE,
    P,
    EncryptMetadata,
    CF,
    StmF,
    StrF,
    CFM,
    Identity,
    Perms,
    AuthEvent,
    Name,
    EFF,
    Standard,
    StdCF,
    V2,
    AESV2,
    AESV3,
    None,

    _,

    pub const static_count: u32 = @typeInfo(NameId).@"enum".fields.len;
    pub const local_offset: u32 = 0x8000_0000;

    const static_entries = blk: {
        const fields = @typeInfo(NameId).@"enum".fields;
        var entries: [fields.len]struct { []const u8, NameId } = undefined;
        for (fields, 0..) |f, i| {
            entries[i] = .{ f.name, @enumFromInt(f.value) };
        }
        break :blk entries;
    };

    const static_names: [static_count][]const u8 = blk: {
        const fields = @typeInfo(NameId).@"enum".fields;
        var names: [fields.len][]const u8 = undefined;
        for (fields, 0..) |f, i| {
            names[i] = f.name;
        }
        break :blk names;
    };

    const static_map = std.StaticStringMap(NameId).initComptime(static_entries);

    pub fn fromStatic(name: []const u8) ?NameId {
        return static_map.get(name);
    }

    pub fn staticName(self: NameId) ?[]const u8 {
        const idx = @intFromEnum(self);
        if (idx < static_count) return static_names[idx];
        return null;
    }

    pub inline fn isStatic(self: NameId) bool {
        return @intFromEnum(self) < static_count;
    }
};

/// Interning table for dynamic PDF names outside comptime `NameId`.
/// Supports read-only parent chaining so worker-local `PageScratch` tables can
/// intern unknown page names without mutating an immutable shared `Document`.
pub const NameTable = struct {
    gpa: std.mem.Allocator,
    parent: ?*const NameTable = null,
    base_offset: u32 = NameId.static_count,
    map: std.StringHashMapUnmanaged(NameId) = .empty,
    names: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) NameTable {
        return .{
            .gpa = gpa,
            .parent = null,
            .base_offset = NameId.static_count,
        };
    }

    pub fn initOverlay(gpa: std.mem.Allocator, parent: *const NameTable) NameTable {
        return .{
            .gpa = gpa,
            .parent = parent,
            .base_offset = NameId.local_offset,
        };
    }

    pub fn deinit(self: *NameTable) void {
        for (self.names.items) |s| {
            self.gpa.free(s);
        }
        self.names.deinit(self.gpa);
        self.map.deinit(self.gpa);
    }

    pub fn clearRetainingCapacity(self: *NameTable) void {
        for (self.names.items) |s| {
            self.gpa.free(s);
        }
        self.names.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
    }

    /// Lock-free lookup without mutating the table.
    pub fn lookup(self: *const NameTable, name: []const u8) ?NameId {
        if (NameId.fromStatic(name)) |id| return id;
        if (self.parent) |p| {
            if (p.map.get(name)) |id| return id;
        }
        return self.map.get(name);
    }

    /// Interns `name`, returning a comptime `NameId`, parent `NameId`, or newly assigned dynamic `NameId`.
    pub fn intern(self: *NameTable, name: []const u8) std.mem.Allocator.Error!NameId {
        if (NameId.fromStatic(name)) |id| return id;
        if (self.parent) |p| {
            if (p.map.get(name)) |id| return id;
        }
        if (self.map.get(name)) |id| return id;

        const next_idx: u32 = @intCast(self.names.items.len);
        const raw_id = std.math.add(u32, self.base_offset, next_idx) catch return error.OutOfMemory;
        const id: NameId = @enumFromInt(raw_id);

        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);

        try self.names.append(self.gpa, owned);
        errdefer _ = self.names.pop();

        try self.map.put(self.gpa, owned, id);
        return id;
    }

    /// Resolves a `NameId` back to its unescaped UTF-8/byte slice.
    pub fn resolve(self: *const NameTable, id: NameId) ?[]const u8 {
        if (id.staticName()) |s| return s;
        const raw = @intFromEnum(id);
        if (raw >= self.base_offset) {
            const idx = raw - self.base_offset;
            if (idx < self.names.items.len) return self.names.items[idx];
        }
        if (self.parent) |p| {
            return p.resolve(id);
        }
        return null;
    }

    pub fn dynamicCount(self: *const NameTable) usize {
        return self.names.items.len;
    }
};

/// Fixed 2 MiB LRU block cache (64 KiB x 32 slots) for paged `ByteSource` inputs.
pub const BlockCache = struct {
    pub const block_size: usize = 64 * 1024;
    pub const num_slots: usize = 32;
    pub const invalid_block: u64 = std.math.maxInt(u64);

    block_indices: [num_slots]u64,
    valid_lens: [num_slots]u32,
    last_used: [num_slots]u64,
    tick: u64,
    hits: u64,
    misses: u64,
    evictions: u64,
    blocks: [num_slots][block_size]u8,

    /// Initializes metadata in-place without forcing a 2 MiB stack copy.
    pub fn initInPlace(self: *BlockCache) void {
        @memset(&self.block_indices, invalid_block);
        @memset(&self.valid_lens, 0);
        @memset(&self.last_used, 0);
        self.tick = 0;
        self.hits = 0;
        self.misses = 0;
        self.evictions = 0;
    }

    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*BlockCache {
        const self = try allocator.create(BlockCache);
        self.initInPlace();
        return self;
    }

    pub fn destroy(self: *BlockCache, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    pub fn reset(self: *BlockCache) void {
        self.initInPlace();
    }

    fn findSlot(self: *const BlockCache, block_idx: u64) ?usize {
        for (self.block_indices, 0..) |idx, slot| {
            if (idx == block_idx) return slot;
        }
        return null;
    }

    fn selectVictim(self: *const BlockCache) usize {
        var victim: usize = 0;
        var min_tick: u64 = std.math.maxInt(u64);
        for (self.block_indices, 0..) |idx, slot| {
            if (idx == invalid_block) return slot;
            if (self.last_used[slot] < min_tick) {
                min_tick = self.last_used[slot];
                victim = slot;
            }
        }
        return victim;
    }

    pub fn fetchBlock(
        self: *BlockCache,
        block_idx: u64,
        total_len: u64,
        ctx: *anyopaque,
        read_at: *const fn (ctx: *anyopaque, offset: u64, dest: []u8) anyerror!usize,
    ) anyerror![]const u8 {
        if (self.findSlot(block_idx)) |slot| {
            self.tick += 1;
            self.last_used[slot] = self.tick;
            self.hits += 1;
            return self.blocks[slot][0..self.valid_lens[slot]];
        }

        const block_offset = std.math.mul(u64, block_idx, block_size) catch return error.OutOfBounds;
        if (block_offset >= total_len) return &.{};

        const victim = self.selectVictim();
        const was_occupied = self.block_indices[victim] != invalid_block;

        const expected: usize = @intCast(@min(total_len - block_offset, block_size));
        var filled: usize = 0;
        while (filled < expected) {
            const n = try read_at(ctx, block_offset + filled, self.blocks[victim][filled..expected]);
            if (n == 0) break;
            filled += n;
        }

        self.tick += 1;
        self.block_indices[victim] = block_idx;
        self.valid_lens[victim] = @intCast(filled);
        self.last_used[victim] = self.tick;
        self.misses += 1;
        if (was_occupied) self.evictions += 1;

        return self.blocks[victim][0..filled];
    }
};

/// A zero-copy or arena/heap-backed slice returned by `ByteSource.sliceAt`.
pub const ByteView = struct {
    bytes: []const u8,
    owned: bool,

    pub fn deinit(self: ByteView, allocator: std.mem.Allocator) void {
        if (self.owned) {
            allocator.free(self.bytes);
        }
    }
};

/// Immutable PDF byte source: either an in-memory slice or paged random-access reader with a 2 MiB LRU cache.
pub const ByteSource = union(enum) {
    memory: []const u8,
    paged: Paged,

    pub const Paged = struct {
        ctx: *anyopaque,
        len: u64,
        read_at: *const fn (ctx: *anyopaque, offset: u64, dest: []u8) anyerror!usize,
        cache: *BlockCache,
    };

    pub fn fromMemory(bytes: []const u8) ByteSource {
        return .{ .memory = bytes };
    }

    pub fn len(self: ByteSource) u64 {
        return switch (self) {
            .memory => |m| m.len,
            .paged => |p| p.len,
        };
    }

    /// Reads up to `dest.len` bytes starting at absolute offset `abs_offset`.
    pub fn readRange(self: ByteSource, abs_offset: u64, dest: []u8) anyerror!usize {
        if (dest.len == 0) return 0;
        switch (self) {
            .memory => |m| {
                if (abs_offset >= m.len) return 0;
                const start: usize = @intCast(abs_offset);
                const avail = m.len - start;
                const count = @min(avail, dest.len);
                @memcpy(dest[0..count], m[start .. start + count]);
                return count;
            },
            .paged => |p| {
                if (abs_offset >= p.len) return 0;
                const max_read: usize = @intCast(@min(p.len - abs_offset, @as(u64, dest.len)));
                var copied: usize = 0;
                while (copied < max_read) {
                    const cur_off = abs_offset + copied;
                    const block_idx = cur_off / BlockCache.block_size;
                    const in_block: usize = @intCast(cur_off % BlockCache.block_size);
                    const block_data = try p.cache.fetchBlock(block_idx, p.len, p.ctx, p.read_at);
                    if (in_block >= block_data.len) break;
                    const take = @min(block_data.len - in_block, max_read - copied);
                    @memcpy(dest[copied .. copied + take], block_data[in_block .. in_block + take]);
                    copied += take;
                }
                return copied;
            },
        }
    }

    /// Reads starting at `header_offset + pdf_offset` with checked overflow.
    pub fn readRangeWithHeaderOffset(
        self: ByteSource,
        header_offset: u64,
        pdf_offset: u64,
        dest: []u8,
    ) anyerror!usize {
        const abs_offset = std.math.add(u64, header_offset, pdf_offset) catch return 0;
        return self.readRange(abs_offset, dest);
    }

    /// Returns a zero-copy view for `.memory` or a freshly allocated copy for `.paged`.
    pub fn sliceAt(
        self: ByteSource,
        allocator: std.mem.Allocator,
        abs_offset: u64,
        max_len: usize,
    ) anyerror!ByteView {
        if (max_len == 0) return .{ .bytes = &.{}, .owned = false };
        switch (self) {
            .memory => |m| {
                if (abs_offset >= m.len) return .{ .bytes = &.{}, .owned = false };
                const start: usize = @intCast(abs_offset);
                const count = @min(m.len - start, max_len);
                return .{ .bytes = m[start .. start + count], .owned = false };
            },
            .paged => |p| {
                if (abs_offset >= p.len) return .{ .bytes = &.{}, .owned = false };
                const count: usize = @intCast(@min(p.len - abs_offset, @as(u64, max_len)));
                const buf = try allocator.alloc(u8, count);
                errdefer allocator.free(buf);
                const got = try self.readRange(abs_offset, buf);
                if (got == count) {
                    return .{ .bytes = buf, .owned = true };
                }
                const shrunk = try allocator.realloc(buf, got);
                return .{ .bytes = shrunk, .owned = true };
            },
        }
    }

    /// Header-offset-aware `sliceAt`.
    pub fn sliceAtPdfOffset(
        self: ByteSource,
        allocator: std.mem.Allocator,
        header_offset: u64,
        pdf_offset: u64,
        max_len: usize,
    ) anyerror!ByteView {
        const abs_offset = std.math.add(u64, header_offset, pdf_offset) catch {
            return .{ .bytes = &.{}, .owned = false };
        };
        return self.sliceAt(allocator, abs_offset, max_len);
    }

    pub fn byteAt(self: ByteSource, abs_offset: u64) anyerror!?u8 {
        var b: [1]u8 = undefined;
        const n = try self.readRange(abs_offset, &b);
        if (n == 0) return null;
        return b[0];
    }
};

/// Lock-free thread-safe allocator wrapper with a hard byte ceiling (`0` = unlimited,
/// `default_wasm_limit` = 64 MiB for WASM). Tracks live and peak bytes via atomics
/// and cleanly returns `error.OutOfMemory` on overflow.
pub const BudgetAllocator = struct {
    pub const default_wasm_limit: usize = 64 * 1024 * 1024;

    backing: std.mem.Allocator,
    limit_bytes: usize,
    current_bytes: std.atomic.Value(usize),
    peak_bytes: std.atomic.Value(usize),

    pub fn init(backing: std.mem.Allocator, limit_bytes: usize) BudgetAllocator {
        return .{
            .backing = backing,
            .limit_bytes = limit_bytes,
            .current_bytes = std.atomic.Value(usize).init(0),
            .peak_bytes = std.atomic.Value(usize).init(0),
        };
    }

    pub fn allocator(self: *BudgetAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn currentBytes(self: *const BudgetAllocator) usize {
        return self.current_bytes.load(.monotonic);
    }

    pub fn peakBytes(self: *const BudgetAllocator) usize {
        return self.peak_bytes.load(.monotonic);
    }

    pub fn resetPeak(self: *BudgetAllocator) void {
        self.peak_bytes.store(self.current_bytes.load(.monotonic), .monotonic);
    }

    fn tryReserve(self: *BudgetAllocator, delta: usize) bool {
        var cur = self.current_bytes.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, cur, delta) catch return false;
            if (self.limit_bytes > 0 and next > self.limit_bytes) return false;
            if (self.current_bytes.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                var peak = self.peak_bytes.load(.monotonic);
                while (next > peak) {
                    if (self.peak_bytes.cmpxchgWeak(peak, next, .monotonic, .monotonic)) |actual_peak| {
                        peak = actual_peak;
                    } else {
                        break;
                    }
                }
                return true;
            }
        }
    }

    fn release(self: *BudgetAllocator, delta: usize) void {
        var cur = self.current_bytes.load(.monotonic);
        while (true) {
            const next = cur -| delta;
            if (self.current_bytes.cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                cur = actual;
            } else {
                return;
            }
        }
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (!self.tryReserve(len)) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse {
            self.release(len);
            return null;
        };
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (!self.tryReserve(delta)) return false;
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) {
                self.release(delta);
                return false;
            }
            return true;
        } else {
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.release(memory.len - new_len);
            return true;
        }
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            if (!self.tryReserve(delta)) return null;
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse {
                self.release(delta);
                return null;
            };
            return ptr;
        } else {
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.release(memory.len - new_len);
            return ptr;
        }
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.release(memory.len);
    }
};

/// 16-byte XRef table entry (250,000 objects occupy 4 MiB).
pub const XRefEntry = extern struct {
    pub const Kind = enum(u8) { free, in_file, compressed };
    pub const flag_populated: u8 = 0x01;

    payload_a: u64 = 0, // in_file: byte offset | compressed: objstm ObjNum
    payload_b: u32 = 0, // in_file: 0           | compressed: index inside /ObjStm
    gen: u16 = 0, // always 0 for compressed objects
    kind: Kind = .free,
    _flags: u8 = 0,

    pub inline fn isPopulated(self: XRefEntry) bool {
        return (self._flags & flag_populated) != 0;
    }

    pub inline fn setPopulated(self: *XRefEntry) void {
        self._flags |= flag_populated;
    }
};

comptime {
    std.debug.assert(@sizeOf(XRefEntry) == 16);
}

/// PDF string payload (zero-copy slice when unescaped/unencrypted, or arena slice after unescape/decrypt).
pub const PdfString = struct {
    bytes: []const u8,
    is_hex: bool = false,
};

/// Dictionary key-value pair.
pub const DictEntry = struct {
    key: NameId,
    val: Value,
};

/// Sorted `(NameId, Value)` dictionary view with O(log N) lookup.
pub const DictView = struct {
    entries: []const DictEntry = &.{},

    pub const empty: DictView = .{ .entries = &.{} };

    pub fn len(self: DictView) usize {
        return self.entries.len;
    }

    pub fn get(self: DictView, key: NameId) ?Value {
        const target = @intFromEnum(key);
        if (self.entries.len <= 8) {
            for (self.entries) |e| {
                const k = @intFromEnum(e.key);
                if (k == target) return e.val;
                if (k > target) return null;
            }
            return null;
        }
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const k = @intFromEnum(self.entries[mid].key);
            if (k == target) return self.entries[mid].val;
            if (k < target) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    pub fn contains(self: DictView, key: NameId) bool {
        return self.get(key) != null;
    }

    pub fn getInt(self: DictView, key: NameId) ?i64 {
        const v = self.get(key) orelse return null;
        return v.asInt();
    }

    pub fn getNumber(self: DictView, key: NameId) ?f64 {
        const v = self.get(key) orelse return null;
        return v.asNumber();
    }

    pub fn getName(self: DictView, key: NameId) ?NameId {
        const v = self.get(key) orelse return null;
        return v.asName();
    }

    pub fn getBool(self: DictView, key: NameId) ?bool {
        const v = self.get(key) orelse return null;
        return v.asBool();
    }

    pub fn getString(self: DictView, key: NameId) ?PdfString {
        const v = self.get(key) orelse return null;
        return v.asString();
    }

    pub fn getArray(self: DictView, key: NameId) ?[]const Value {
        const v = self.get(key) orelse return null;
        return v.asArray();
    }

    pub fn getDict(self: DictView, key: NameId) ?DictView {
        const v = self.get(key) orelse return null;
        return v.asDict();
    }

    pub fn getRef(self: DictView, key: NameId) ?ObjRef {
        const v = self.get(key) orelse return null;
        return v.asRef();
    }
};

/// Lazy stream reference: dictionary plus verified raw byte range inside `ByteSource`.
pub const StreamRef = struct {
    dict: DictView,
    /// Absolute byte offset in `ByteSource` (already includes `header_offset` / `xref_offset_base`).
    data_offset: u64,
    /// Raw byte length of stream payload inside `ByteSource`.
    data_len: u64,
    /// Owning indirect object reference, used for per-object stream decryption.
    obj_ref: ?ObjRef = null,
};

/// Core PDF object value representation.
pub const Value = union(enum) {
    null_val,
    bool_val: bool,
    int: i64,
    real: f64,
    name: NameId,
    string: PdfString,
    array: []const Value,
    dict: DictView,
    stream: StreamRef,
    indirect: ObjRef,

    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int => |v| v,
            else => null,
        };
    }

    pub fn asNumber(self: Value) ?f64 {
        return switch (self) {
            .int => |v| @floatFromInt(v),
            .real => |v| v,
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .bool_val => |v| v,
            else => null,
        };
    }

    pub fn asName(self: Value) ?NameId {
        return switch (self) {
            .name => |v| v,
            else => null,
        };
    }

    pub fn asString(self: Value) ?PdfString {
        return switch (self) {
            .string => |v| v,
            else => null,
        };
    }

    pub fn asArray(self: Value) ?[]const Value {
        return switch (self) {
            .array => |v| v,
            else => null,
        };
    }

    pub fn asDict(self: Value) ?DictView {
        return switch (self) {
            .dict => |v| v,
            else => null,
        };
    }

    pub fn asStream(self: Value) ?StreamRef {
        return switch (self) {
            .stream => |v| v,
            else => null,
        };
    }

    pub fn asRef(self: Value) ?ObjRef {
        return switch (self) {
            .indirect => |v| v,
            else => null,
        };
    }
};

/// Deep-clones a `Value` into `allocator` (used when promoting values out of `PageScratch` into `Document.arena`).
pub fn cloneValue(allocator: std.mem.Allocator, val: Value) std.mem.Allocator.Error!Value {
    return cloneValueDepth(allocator, val, 0);
}

fn cloneValueDepth(allocator: std.mem.Allocator, val: Value, depth: u16) std.mem.Allocator.Error!Value {
    if (depth >= 64) return .null_val;
    return switch (val) {
        .null_val, .bool_val, .int, .real, .name, .indirect => val,
        .string => |s| .{
            .string = .{
                .bytes = try allocator.dupe(u8, s.bytes),
                .is_hex = s.is_hex,
            },
        },
        .array => |items| blk: {
            const out = try allocator.alloc(Value, items.len);
            for (items, 0..) |item, i| {
                out[i] = try cloneValueDepth(allocator, item, depth + 1);
            }
            break :blk .{ .array = out };
        },
        .dict => |d| blk: {
            const out = try allocator.alloc(DictEntry, d.entries.len);
            for (d.entries, 0..) |e, i| {
                out[i] = .{
                    .key = e.key,
                    .val = try cloneValueDepth(allocator, e.val, depth + 1),
                };
            }
            break :blk .{ .dict = .{ .entries = out } };
        },
        .stream => |st| blk: {
            const cloned_dict = try cloneValueDepth(allocator, .{ .dict = st.dict }, depth + 1);
            break :blk .{
                .stream = .{
                    .dict = cloned_dict.dict,
                    .data_offset = st.data_offset,
                    .data_len = st.data_len,
                    .obj_ref = st.obj_ref,
                },
            };
        },
    };
}

/// Deterministic extraction locator for Semantics evidence grounding.
pub const GroundedSpan = struct {
    page: PageIndex,
    bbox_pt: [4]f32, // [x0, y0, x1, y1] normalized to CropBox in f32
    utf8_offset: u32, // Byte offset inside normalized UTF-8 or Markdown output
    utf8_len: u32,
    source_stream: ObjRef, // Source content stream for redaction and debugging
};

/// Five-class page triage classification for downstream OCR routing.
pub const PageTriage = enum(u8) {
    born_digital, // Valid Unicode text extracted; needs_ocr = false
    image_only_scan, // Zero text plus large image coverage; needs_ocr = true
    vector_outlined_text, // Zero text plus >= 300 small closed subpaths; needs_ocr = true
    garbled_encoding, // Glyphs present but PUA or U+FFFD ratio exceeds threshold; needs_ocr = true
    hybrid_partial_scan, // Born-digital text mixed with large scanned image regions; needs_ocr = true
};

/// Normalizes a PDF `/Rotate` integer to `{0, 90, 180, 270}` per ISO 32000-1 §7.7.3.3.
pub fn normalizeRotate(raw: i64) u16 {
    return switch (@mod(raw, 360)) {
        90 => 90,
        180 => 180,
        270 => 270,
        else => 0,
    };
}

pub const max_filter_container_depth: u8 = 8;
pub const max_filter_resolve_steps: usize = 256;

pub fn needsFilterResolve(val: Value, container_depth: u8) bool {
    if (container_depth >= max_filter_container_depth) return false;
    return switch (val) {
        .indirect => true,
        .array => |arr| blk: {
            for (arr) |item| {
                if (needsFilterResolve(item, container_depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .dict => |d| blk: {
            for (d.entries) |e| {
                if (needsFilterResolve(e.val, container_depth + 1)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// Shared bounded `/Filter` and `/DecodeParms` indirect-value resolver parameterized by `ctx`
/// (`ctx.onBudgetExceeded()` and `ctx.resolveDirect(val, container_depth, chain_anc, chain_len)`).
pub fn resolveFilterDict(
    arena: std.mem.Allocator,
    dict: DictView,
    ctx: anytype,
) !DictView {
    const nf = if (dict.get(.Filter)) |v| needsFilterResolve(v, 0) else false;
    const np = if (dict.get(.DecodeParms)) |v| needsFilterResolve(v, 0) else false;
    if (!nf and !np) return dict;

    var step_budget: usize = max_filter_resolve_steps;
    const empty_anc: [32]u64 = @splat(0);
    const copy = try arena.alloc(DictEntry, dict.entries.len);
    @memcpy(copy, dict.entries);
    for (copy) |*e| {
        if ((e.key == .Filter and nf) or (e.key == .DecodeParms and np)) {
            e.val = try resolveFilterValWith(arena, ctx, e.val, 0, empty_anc, 0, &step_budget);
        }
    }
    return .{ .entries = copy };
}

fn resolveFilterValWith(
    arena: std.mem.Allocator,
    ctx: anytype,
    val: Value,
    container_depth: u8,
    ancestors: [32]u64,
    anc_len: u8,
    step_budget: *usize,
) !Value {
    if (container_depth >= max_filter_container_depth) return val;
    if (step_budget.* == 0) return ctx.onBudgetExceeded();
    step_budget.* -= 1;

    var chain_anc = ancestors;
    var chain_len = anc_len;
    const direct = try ctx.resolveDirect(val, container_depth, &chain_anc, &chain_len);
    return switch (direct) {
        .array => |arr| blk: {
            if (!needsFilterResolve(direct, container_depth)) break :blk direct;
            const out = try arena.alloc(Value, arr.len);
            for (arr, 0..) |item, i| {
                out[i] = try resolveFilterValWith(arena, ctx, item, container_depth + 1, chain_anc, chain_len, step_budget);
            }
            break :blk .{ .array = out };
        },
        .dict => |d| blk: {
            if (!needsFilterResolve(direct, container_depth)) break :blk direct;
            const out = try arena.alloc(DictEntry, d.entries.len);
            for (d.entries, 0..) |e, i| {
                out[i] = .{
                    .key = e.key,
                    .val = if (needsFilterResolve(e.val, container_depth + 1))
                        try resolveFilterValWith(arena, ctx, e.val, container_depth + 1, chain_anc, chain_len, step_budget)
                    else
                        e.val,
                };
            }
            break :blk .{ .dict = .{ .entries = out } };
        },
        else => direct,
    };
}

/// Flattened immutable per-page metadata produced during `Document.open`.
pub const PageMeta = struct {
    ref: ObjRef,
    index: PageIndex,
    media_box: [4]f64,
    crop_box: [4]f64,
    rotate: i16,
    /// Page `/Contents` entry (indirect stream ref, indirect array ref, or direct array of stream refs).
    contents: ?Value = null,
    /// Effective `/Resources` entry (nearest non-null from page or inherited `/Pages` ancestor).
    resources: ?Value = null,
    /// Full inheritance chain of `/Resources` values ordered leaf-to-root (optional fallback for partial dicts).
    resources_chain: []const Value = &.{},
};

/// Decoupled stream decoder callback (wired to `src/filter` in Slice 1B).
pub const StreamDecoder = struct {
    ctx: *anyopaque,
    decode: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        dict: DictView,
        raw_bytes: []const u8,
    ) anyerror![]u8,
};

/// Decoupled security handler callback (wired to `src/crypto` in Slice 1B).
pub const Decryptor = struct {
    ctx: *anyopaque,
    decrypt_string: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        obj_ref: ObjRef,
        raw_bytes: []const u8,
    ) anyerror![]u8,
    decrypt_stream: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        obj_ref: ObjRef,
        stream_dict: DictView,
        raw_bytes: []const u8,
    ) anyerror![]u8,
    /// Object reference of the `/Encrypt` dictionary itself, which must never be decrypted.
    encrypt_obj_ref: ?ObjRef = null,
};

/// Cycle-detection set with inline zero-allocation fast path up to 64 items,
/// spilling automatically to a hash map for large graphs (e.g. 1,600+ page trees).
pub const VisitedSet = struct {
    pub const inline_cap: usize = 64;

    inline_buf: [inline_cap]u64 = undefined,
    inline_len: usize = 0,
    overflow: std.AutoHashMapUnmanaged(u64, void) = .empty,
    spilled: bool = false,

    pub fn deinit(self: *VisitedSet, allocator: std.mem.Allocator) void {
        self.overflow.deinit(allocator);
    }

    pub fn contains(self: *const VisitedSet, key: u64) bool {
        if (!self.spilled) {
            for (self.inline_buf[0..self.inline_len]) |v| {
                if (v == key) return true;
            }
            return false;
        }
        return self.overflow.contains(key);
    }

    /// Inserts `key`. Returns `true` if `key` was newly inserted, `false` if already present.
    pub fn insert(self: *VisitedSet, allocator: std.mem.Allocator, key: u64) std.mem.Allocator.Error!bool {
        if (!self.spilled) {
            for (self.inline_buf[0..self.inline_len]) |v| {
                if (v == key) return false;
            }
            if (self.inline_len < inline_cap) {
                self.inline_buf[self.inline_len] = key;
                self.inline_len += 1;
                return true;
            }
            try self.overflow.ensureTotalCapacity(allocator, inline_cap * 2);
            for (self.inline_buf[0..self.inline_len]) |v| {
                self.overflow.putAssumeCapacity(v, {});
            }
            self.spilled = true;
        }
        const gop = try self.overflow.getOrPut(allocator, key);
        return !gop.found_existing;
    }

    pub fn count(self: *const VisitedSet) usize {
        if (!self.spilled) return self.inline_len;
        return self.overflow.count();
    }
};

/// Single `(obj_num, rel_offset)` index entry inside an `/ObjStm`.
pub const ObjStmEntry = struct {
    obj_num: ObjNum,
    rel_offset: u32,
};

/// Decoded `/ObjStm` slot stored inside `PageScratch`'s 24-slot / 8 MiB mini-LRU cache.
pub const CachedObjStm = struct {
    objstm_num: ?ObjNum = null,
    first: u32 = 0,
    data: []u8 = &.{},
    entries: []ObjStmEntry = &.{},
    last_used: u64 = 0,

    pub fn clear(self: *CachedObjStm, allocator: std.mem.Allocator) void {
        if (self.data.len > 0) allocator.free(self.data);
        if (self.entries.len > 0) allocator.free(self.entries);
        self.* = .{};
    }
};

/// Bounded 24-slot / 8 MiB mini-LRU cache for decoded `/ObjStm` streams, owned by `PageScratch`.
pub const ObjStmCache = struct {
    pub const num_slots: usize = 24;
    pub const max_bytes: usize = 8 * 1024 * 1024;

    slots: [num_slots]CachedObjStm = [_]CachedObjStm{.{}} ** num_slots,
    oversized: CachedObjStm = .{},
    byte_limit: usize = max_bytes,
    total_bytes: usize = 0,
    tick: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    fn slotBytes(slot: CachedObjStm) usize {
        return slot.data.len + slot.entries.len * @sizeOf(ObjStmEntry);
    }

    pub fn deinit(self: *ObjStmCache, allocator: std.mem.Allocator) void {
        for (&self.slots) |*slot| {
            slot.clear(allocator);
        }
        self.oversized.clear(allocator);
        self.total_bytes = 0;
    }

    pub fn lookup(self: *ObjStmCache, objstm_num: ObjNum) ?*const CachedObjStm {
        for (&self.slots) |*slot| {
            if (slot.objstm_num) |num| {
                if (num == objstm_num) {
                    self.tick += 1;
                    slot.last_used = self.tick;
                    self.hits += 1;
                    return slot;
                }
            }
        }
        return null;
    }

    pub fn insert(
        self: *ObjStmCache,
        allocator: std.mem.Allocator,
        objstm_num: ObjNum,
        first: u32,
        data: []u8,
        entries: []ObjStmEntry,
    ) *const CachedObjStm {
        const entries_bytes = std.math.mul(usize, entries.len, @sizeOf(ObjStmEntry)) catch null;
        const incoming_opt = if (entries_bytes) |eb| std.math.add(usize, data.len, eb) catch null else null;

        // Skip LRU insertion if incoming entry overflows usize, exceeds byte_limit, or cache has 0 slots.
        // Hold it in the uncached transient `oversized` slot so caller ownership stays leak-free and
        // `self.total_bytes <= self.byte_limit` holds as a hard invariant.
        if (incoming_opt == null or incoming_opt.? > self.byte_limit or num_slots == 0) {
            self.oversized.clear(allocator);
            self.tick += 1;
            self.oversized = .{
                .objstm_num = objstm_num,
                .first = first,
                .data = data,
                .entries = entries,
                .last_used = self.tick,
            };
            self.misses += 1;
            return &self.oversized;
        }
        const incoming_bytes = incoming_opt.?;

        // Enforce byte cap using overflow-free subtraction.
        while (self.total_bytes > self.byte_limit - incoming_bytes) {
            var lru_idx: ?usize = null;
            var min_t: u64 = std.math.maxInt(u64);
            for (self.slots, 0..) |slot, i| {
                if (slot.objstm_num != null and slot.last_used < min_t) {
                    min_t = slot.last_used;
                    lru_idx = i;
                }
            }
            const idx = lru_idx orelse break;
            self.total_bytes -|= slotBytes(self.slots[idx]);
            self.slots[idx].clear(allocator);
            self.evictions += 1;
        }

        var victim: usize = 0;
        var min_tick: u64 = std.math.maxInt(u64);
        for (self.slots, 0..) |slot, i| {
            if (slot.objstm_num == null) {
                victim = i;
                break;
            }
            if (slot.last_used < min_tick) {
                min_tick = slot.last_used;
                victim = i;
            }
        }

        const was_occupied = self.slots[victim].objstm_num != null;
        if (was_occupied) {
            self.total_bytes -|= slotBytes(self.slots[victim]);
        }
        self.slots[victim].clear(allocator);

        self.tick += 1;
        self.slots[victim] = .{
            .objstm_num = objstm_num,
            .first = first,
            .data = data,
            .entries = entries,
            .last_used = self.tick,
        };
        self.total_bytes += incoming_bytes;
        self.misses += 1;
        if (was_occupied) self.evictions += 1;
        return &self.slots[victim];
    }
};

/// Worker-owned per-page scratch state.
/// Reset between pages with `retain_with_limit = 4 MiB` while keeping the 24-slot / 8 MiB `/ObjStm` mini-LRU warm.
pub const PageScratch = struct {
    pub const default_retain_limit: usize = 4 * 1024 * 1024;

    backing_allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    retain_limit: usize = default_retain_limit,
    local_names: NameTable,
    objstm_cache: ObjStmCache = .{},

    pub fn init(backing: std.mem.Allocator, parent_names: ?*const NameTable) PageScratch {
        return .{
            .backing_allocator = backing,
            .arena = std.heap.ArenaAllocator.init(backing),
            .retain_limit = default_retain_limit,
            .local_names = if (parent_names) |p|
                NameTable.initOverlay(backing, p)
            else
                NameTable.init(backing),
            .objstm_cache = .{},
        };
    }

    pub fn deinit(self: *PageScratch) void {
        self.objstm_cache.deinit(self.backing_allocator);
        self.local_names.deinit();
        self.arena.deinit();
    }

    pub fn allocator(self: *PageScratch) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Resets per-page arena memory (retaining up to `retain_limit` = 4 MiB) and clears local names.
    /// Keeps the 24-slot / 8 MiB `/ObjStm` mini-LRU warm across pages processed by the same worker.
    pub fn reset(self: *PageScratch) void {
        _ = self.arena.reset(.{ .retain_with_limit = self.retain_limit });
        self.local_names.clearRetainingCapacity();
        self.objstm_cache.oversized.clear(self.backing_allocator);
    }
};

// =============================================================================
// Unit tests
// =============================================================================

test "XRefEntry and ObjRef binary layouts match architecture invariants" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(XRefEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(ObjRef));

    const ref = ObjRef.init(42, 3);
    try std.testing.expectEqual(ObjNum.fromInt(42), ref.objNum());
    try std.testing.expectEqual(@as(u16, 3), ref.gen);
    try std.testing.expect(ObjRef.eql(ref, ObjRef.init(42, 3)));
    try std.testing.expect(!ObjRef.eql(ref, ObjRef.init(42, 4)));
}

test "NameId comptime table and NameTable dynamic + overlay interning" {
    try std.testing.expectEqual(NameId.Type, NameId.fromStatic("Type").?);
    try std.testing.expectEqual(NameId.FlateDecode, NameId.fromStatic("FlateDecode").?);
    try std.testing.expectEqual(NameId.EncryptMetadata, NameId.fromStatic("EncryptMetadata").?);
    try std.testing.expectEqualStrings("ToUnicode", NameId.ToUnicode.staticName().?);
    try std.testing.expect(NameId.fromStatic("CustomFontName_F1") == null);

    var doc_names = NameTable.init(std.testing.allocator);
    defer doc_names.deinit();

    const static_id = try doc_names.intern("MediaBox");
    try std.testing.expectEqual(NameId.MediaBox, static_id);
    try std.testing.expectEqual(@as(usize, 0), doc_names.dynamicCount());

    const f1 = try doc_names.intern("F1");
    const f1_again = try doc_names.intern("F1");
    try std.testing.expectEqual(f1, f1_again);
    try std.testing.expectEqualStrings("F1", doc_names.resolve(f1).?);

    // Worker overlay sees doc_names read-only without mutating it.
    var local = NameTable.initOverlay(std.testing.allocator, &doc_names);
    defer local.deinit();

    try std.testing.expectEqual(f1, try local.intern("F1"));
    try std.testing.expectEqual(@as(usize, 0), local.dynamicCount());

    const local_only = try local.intern("Im99");
    try std.testing.expect(@intFromEnum(local_only) >= NameId.local_offset);
    try std.testing.expectEqualStrings("Im99", local.resolve(local_only).?);
    try std.testing.expect(doc_names.lookup("Im99") == null);
    try std.testing.expectEqual(@as(usize, 1), doc_names.dynamicCount());
}

test "ByteSource memory and paged BlockCache LRU eviction" {
    const raw = "0123456789ABCDEF";
    const mem_src = ByteSource.fromMemory(raw);
    try std.testing.expectEqual(@as(u64, 16), mem_src.len());

    const view = try mem_src.sliceAtPdfOffset(std.testing.allocator, 4, 2, 4);
    defer view.deinit(std.testing.allocator);
    try std.testing.expect(!view.owned);
    try std.testing.expectEqualStrings("6789", view.bytes);

    // Paged ByteSource spanning 35 blocks (> 32 slots) to force LRU eviction.
    const PagedCtx = struct {
        total_blocks: usize,
        read_calls: usize = 0,

        fn readAt(ctx_ptr: *anyopaque, offset: u64, dest: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.read_calls += 1;
            const total_len: u64 = @as(u64, self.total_blocks) * BlockCache.block_size;
            if (offset >= total_len) return 0;
            const avail: usize = @intCast(@min(total_len - offset, @as(u64, dest.len)));
            for (0..avail) |i| {
                const pos = offset + i;
                const blk = pos / BlockCache.block_size;
                dest[i] = @truncate(blk * 13 + (pos % 251));
            }
            return avail;
        }
    };

    const cache = try BlockCache.create(std.testing.allocator);
    defer cache.destroy(std.testing.allocator);

    var ctx = PagedCtx{ .total_blocks = 35 };
    const paged_src = ByteSource{
        .paged = .{
            .ctx = &ctx,
            .len = 35 * BlockCache.block_size,
            .read_at = PagedCtx.readAt,
            .cache = cache,
        },
    };

    // Touch blocks 0..31 to fill all 32 slots.
    var buf: [16]u8 = undefined;
    for (0..32) |blk| {
        const pos = blk * BlockCache.block_size + 5;
        const n = try paged_src.readRange(pos, &buf);
        try std.testing.expectEqual(@as(usize, 16), n);
        try std.testing.expectEqual(@as(u8, @truncate(blk * 13 + (pos % 251))), buf[0]);
    }
    try std.testing.expectEqual(@as(u64, 32), cache.misses);
    try std.testing.expectEqual(@as(u64, 0), cache.hits);
    try std.testing.expectEqual(@as(u64, 0), cache.evictions);

    // Re-touch block 0 so block 1 becomes the LRU victim.
    _ = try paged_src.readRange(10, &buf);
    try std.testing.expectEqual(@as(u64, 1), cache.hits);

    // Reading block 32 must evict block 1, NOT block 0.
    _ = try paged_src.readRange(32 * BlockCache.block_size, &buf);
    try std.testing.expectEqual(@as(u64, 1), cache.evictions);

    // Block 0 must still be a cache hit!
    const hits_before = cache.hits;
    _ = try paged_src.readRange(20, &buf);
    try std.testing.expectEqual(hits_before + 1, cache.hits);

    // Cross-block read via sliceAt.
    const cross = try paged_src.sliceAt(std.testing.allocator, BlockCache.block_size - 4, 8);
    defer cross.deinit(std.testing.allocator);
    try std.testing.expect(cross.owned);
    try std.testing.expectEqual(@as(usize, 8), cross.bytes.len);
}

test "BudgetAllocator enforces hard ceiling and tracks current/peak bytes" {
    var budget = BudgetAllocator.init(std.testing.allocator, 1024);
    const alloc = budget.allocator();

    const a = try alloc.alloc(u8, 600);
    try std.testing.expectEqual(@as(usize, 600), budget.currentBytes());
    try std.testing.expectEqual(@as(usize, 600), budget.peakBytes());

    // Exceeding 1024 must fail cleanly with error.OutOfMemory.
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 500));
    try std.testing.expectEqual(@as(usize, 600), budget.currentBytes());

    // Allocation within remaining budget succeeds.
    const b = try alloc.alloc(u8, 424);
    try std.testing.expectEqual(@as(usize, 1024), budget.currentBytes());
    try std.testing.expectEqual(@as(usize, 1024), budget.peakBytes());

    alloc.free(a);
    try std.testing.expectEqual(@as(usize, 424), budget.currentBytes());
    try std.testing.expectEqual(@as(usize, 1024), budget.peakBytes());

    budget.resetPeak();
    try std.testing.expectEqual(@as(usize, 424), budget.peakBytes());

    // After freeing `a`, 600 bytes fit again.
    const c = try alloc.alloc(u8, 600);
    alloc.free(c);
    alloc.free(b);
    try std.testing.expectEqual(@as(usize, 0), budget.currentBytes());
}

test "BudgetAllocator treats limit_bytes == 0 as unlimited and is thread-safe" {
    // limit_bytes == 0 must allow allocations without failing OOM.
    var unbounded = BudgetAllocator.init(std.testing.allocator, 0);
    const ualloc = unbounded.allocator();
    const u = try ualloc.alloc(u8, 128);
    ualloc.free(u);

    // Multi-threaded alloc/free stress test must never corrupt counters or exceed limit.
    var shared = BudgetAllocator.init(std.testing.allocator, 64 * 1024);
    const Worker = struct {
        fn run(b: *BudgetAllocator) void {
            const a = b.allocator();
            for (0..256) |i| {
                const sz = (i % 7 + 1) * 64;
                if (a.alloc(u8, sz)) |buf| {
                    buf[0] = @truncate(i);
                    a.free(buf);
                } else |_| {}
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{&shared});
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 0), shared.currentBytes());
    try std.testing.expect(shared.peakBytes() > 0);
    try std.testing.expect(shared.peakBytes() <= 64 * 1024);
}

test "VisitedSet inline fast path and spill to hash map" {
    var set: VisitedSet = .{};
    defer set.deinit(std.testing.allocator);

    for (0..64) |i| {
        try std.testing.expect(try set.insert(std.testing.allocator, i));
        try std.testing.expect(!try set.insert(std.testing.allocator, i));
    }
    try std.testing.expect(!set.spilled);

    // 65th item triggers spill.
    try std.testing.expect(try set.insert(std.testing.allocator, 64));
    try std.testing.expect(set.spilled);
    try std.testing.expect(set.contains(0));
    try std.testing.expect(set.contains(64));
    try std.testing.expect(!set.contains(999));
    try std.testing.expectEqual(@as(usize, 65), set.count());
}

test "PageScratch resets arena while retaining ObjStm mini-LRU" {
    var scratch = PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    // Populate all slots + 1 eviction.
    const count_plus_one = ObjStmCache.num_slots + 1;
    for (1..count_plus_one + 1) |n| {
        const data = try std.testing.allocator.dupe(u8, "123");
        const entries = try std.testing.allocator.alloc(ObjStmEntry, 1);
        entries[0] = .{ .obj_num = ObjNum.fromInt(@intCast(n * 10)), .rel_offset = 0 };
        _ = scratch.objstm_cache.insert(
            std.testing.allocator,
            ObjNum.fromInt(@intCast(n)),
            0,
            data,
            entries,
        );
    }
    try std.testing.expectEqual(@as(u64, 1), scratch.objstm_cache.evictions);
    try std.testing.expect(scratch.objstm_cache.lookup(ObjNum.fromInt(1)) == null);
    try std.testing.expect(scratch.objstm_cache.lookup(ObjNum.fromInt(@intCast(count_plus_one))) != null);
    try std.testing.expectEqual(@as(u64, 1), scratch.objstm_cache.hits);

    // Allocate in page arena, then reset; ObjStm cache remains intact.
    _ = try scratch.allocator().alloc(u8, 2048);
    scratch.reset();
    try std.testing.expect(scratch.objstm_cache.lookup(ObjNum.fromInt(@intCast(count_plus_one))) != null);
    try std.testing.expectEqual(@as(u64, 2), scratch.objstm_cache.hits);

    // Verify Slice 1 Track 3A static NameId additions.
    try std.testing.expectEqual(NameId.AP, NameId.fromStatic("AP").?);
    try std.testing.expectEqual(NameId.AS, NameId.fromStatic("AS").?);
    try std.testing.expectEqual(NameId.F, NameId.fromStatic("F").?);
    try std.testing.expectEqual(NameId.CIDToGIDMap, NameId.fromStatic("CIDToGIDMap").?);
    try std.testing.expectEqual(NameId.EFF, NameId.fromStatic("EFF").?);
    try std.testing.expectEqual(NameId.Standard, NameId.fromStatic("Standard").?);
    try std.testing.expectEqual(NameId.StdCF, NameId.fromStatic("StdCF").?);
}

test "ObjStmCache.insert skips LRU insertion for oversized entries and preserves byte_limit invariant" {
    var cache = ObjStmCache{ .byte_limit = 128 };
    defer cache.deinit(std.testing.allocator);

    const small_data = try std.testing.allocator.alloc(u8, 32);
    const small_entries = try std.testing.allocator.alloc(ObjStmEntry, 1);
    small_entries[0] = .{ .obj_num = ObjNum.fromInt(10), .rel_offset = 0 };
    _ = cache.insert(std.testing.allocator, ObjNum.fromInt(1), 0, small_data, small_entries);
    try std.testing.expect(cache.total_bytes <= cache.byte_limit);
    try std.testing.expect(cache.lookup(ObjNum.fromInt(1)) != null);

    // Oversized entry (> byte_limit) must not be cached in LRU, must not evict obj 1, and must preserve total_bytes <= byte_limit.
    const big_data = try std.testing.allocator.alloc(u8, 256);
    const big_entries = try std.testing.allocator.alloc(ObjStmEntry, 1);
    big_entries[0] = .{ .obj_num = ObjNum.fromInt(20), .rel_offset = 0 };
    _ = cache.insert(std.testing.allocator, ObjNum.fromInt(2), 0, big_data, big_entries);

    try std.testing.expect(cache.total_bytes <= cache.byte_limit);
    try std.testing.expect(cache.lookup(ObjNum.fromInt(2)) == null);
    try std.testing.expect(cache.lookup(ObjNum.fromInt(1)) != null);
}
