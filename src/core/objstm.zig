const std = @import("std");
const types = @import("types.zig");
const lexer_mod = @import("lexer.zig");
const parser_mod = @import("parser.zig");

const CachedObjStm = types.CachedObjStm;
const NameTable = types.NameTable;
const ObjNum = types.ObjNum;
const ObjStmEntry = types.ObjStmEntry;
const PageScratch = types.PageScratch;
const Value = types.Value;
const Lexer = lexer_mod.Lexer;

pub const ObjStmError = error{
    InvalidObjStm,
    ObjectNotFoundInObjStm,
    OutOfMemory,
};

pub const LoadedObjStm = struct {
    /// Decompressed (and already decrypted if encrypted) `/ObjStm` bytes owned by `backing_allocator`.
    data: []u8,
    /// Number of compressed objects (`/N`).
    n: u32,
    /// Byte offset of first object (`/First`).
    first: u32,
};

/// Parses the `/ObjStm` header (`decoded_data[0..first_offset]`) into `n_objects` `(obj_num, rel_offset)` pairs.
pub fn parseObjStmHeader(
    allocator: std.mem.Allocator,
    decoded_data: []const u8,
    n_objects: u32,
    first_offset: u32,
) (ObjStmError)![]ObjStmEntry {
    if (first_offset > decoded_data.len) return error.InvalidObjStm;

    const entries = try allocator.alloc(ObjStmEntry, n_objects);
    errdefer allocator.free(entries);

    var lex = Lexer.init(decoded_data[0..first_offset]);
    var parsed: usize = 0;
    while (parsed < n_objects) : (parsed += 1) {
        const num_tok = lex.next() catch return error.InvalidObjStm;
        const num_i64 = switch (num_tok) {
            .int => |v| v,
            else => return error.InvalidObjStm,
        };
        if (num_i64 < 0 or num_i64 > std.math.maxInt(u32)) return error.InvalidObjStm;

        const off_tok = lex.next() catch return error.InvalidObjStm;
        const off_i64 = switch (off_tok) {
            .int => |v| v,
            else => return error.InvalidObjStm,
        };
        if (off_i64 < 0 or off_i64 > std.math.maxInt(u32)) return error.InvalidObjStm;

        entries[parsed] = .{
            .obj_num = ObjNum.fromInt(@intCast(num_i64)),
            .rel_offset = @intCast(off_i64),
        };
    }

    return entries;
}

/// Locates the raw byte slice for `expected_obj_num` inside a cached `/ObjStm`.
/// Checks `index_in_objstm` in O(1) first and falls back to linear scan by `expected_obj_num`.
pub fn findObjectSlice(
    cached: *const CachedObjStm,
    index_in_objstm: u32,
    expected_obj_num: ObjNum,
) ObjStmError![]const u8 {
    var entry_opt: ?ObjStmEntry = null;

    if (index_in_objstm < cached.entries.len) {
        const candidate = cached.entries[index_in_objstm];
        if (candidate.obj_num == expected_obj_num) {
            entry_opt = candidate;
        }
    }

    if (entry_opt == null) {
        for (cached.entries) |e| {
            if (e.obj_num == expected_obj_num) {
                entry_opt = e;
                break;
            }
        }
    }

    const entry = entry_opt orelse return error.ObjectNotFoundInObjStm;
    const start = std.math.add(usize, cached.first, entry.rel_offset) catch return error.InvalidObjStm;
    if (start > cached.data.len) return error.InvalidObjStm;
    return cached.data[start..];
}

/// Parses a compressed object out of a cached `/ObjStm` into `scratch_arena`.
/// Always runs with `decryptor = null` so `/ObjStm` members are never double-decrypted.
pub fn parseCompressedObject(
    cached: *const CachedObjStm,
    index_in_objstm: u32,
    expected_obj_num: ObjNum,
    scratch_arena: std.mem.Allocator,
    names: *NameTable,
) anyerror!Value {
    const slice = try findObjectSlice(cached, index_in_objstm, expected_obj_num);
    var lex = Lexer.init(slice);
    var pctx = parser_mod.ParseContext{
        .allocator = scratch_arena,
        .names = names,
        // Structural invariant: `/ObjStm` stream was already decrypted as a whole.
        .decryptor = null,
        .current_obj_ref = null,
        // Copy string slices into `scratch_arena` so `ObjStmCache` eviction never leaves dangling slices.
        .copy_strings = true,
    };
    return parser_mod.parseValue(&lex, &pctx);
}

/// Looks up `objstm_num` in `scratch.objstm_cache` (24-slot / 8 MiB mini-LRU), loading and indexing it on miss.
pub fn getOrLoad(
    scratch: *PageScratch,
    objstm_num: ObjNum,
    loader_ctx: *anyopaque,
    load_fn: *const fn (ctx: *anyopaque, backing_alloc: std.mem.Allocator, objstm_num: ObjNum) anyerror!LoadedObjStm,
) anyerror!*const CachedObjStm {
    if (scratch.objstm_cache.lookup(objstm_num)) |cached| {
        return cached;
    }

    const loaded = try load_fn(loader_ctx, scratch.backing_allocator, objstm_num);
    errdefer scratch.backing_allocator.free(loaded.data);

    const entries = try parseObjStmHeader(
        scratch.backing_allocator,
        loaded.data,
        loaded.n,
        loaded.first,
    );
    errdefer scratch.backing_allocator.free(entries);

    return scratch.objstm_cache.insert(
        scratch.backing_allocator,
        objstm_num,
        loaded.first,
        loaded.data,
        entries,
    );
}

// =============================================================================
// Unit tests
// =============================================================================

test "ObjStm parses header, resolves by index and fallback by obj_num, and uses 24-slot / 8 MiB LRU" {
    const Loader = struct {
        loads: usize = 0,

        fn load(ctx_ptr: *anyopaque, backing: std.mem.Allocator, objstm_num: ObjNum) anyerror!LoadedObjStm {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.loads += 1;

            // Construct a valid ObjStm payload containing 2 objects whose numbers depend on objstm_num.
            const base = objstm_num.toInt() * 10;
            const obj1_str = "<< /Type /Page /Count 7 >>";
            const obj2_str = "(hello from objstm)";
            const header = try std.fmt.allocPrint(backing, "{d} 0 {d} {d} ", .{ base + 1, base + 2, obj1_str.len });
            defer backing.free(header);

            const body = obj1_str ++ obj2_str;
            const full = try backing.alloc(u8, header.len + body.len);
            @memcpy(full[0..header.len], header);
            @memcpy(full[header.len..], body);

            return .{
                .data = full,
                .n = 2,
                .first = @intCast(header.len),
            };
        }
    };

    var scratch = PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    var loader = Loader{};
    const stm1 = try getOrLoad(&scratch, ObjNum.fromInt(1), &loader, Loader.load);
    try std.testing.expectEqual(@as(usize, 1), loader.loads);

    // Direct O(1) index match: obj 11 at index 0.
    const v1 = try parseCompressedObject(stm1, 0, ObjNum.fromInt(11), scratch.allocator(), &scratch.local_names);
    try std.testing.expectEqual(@as(i64, 7), v1.asDict().?.getInt(.Count).?);

    // Wrong index (pass 99 instead of 1): fallback by obj_num finds obj 12!
    const v2 = try parseCompressedObject(stm1, 99, ObjNum.fromInt(12), scratch.allocator(), &scratch.local_names);
    try std.testing.expectEqualStrings("hello from objstm", v2.asString().?.bytes);

    // Second lookup for ObjStm 1 hits cache (no extra load!).
    _ = try getOrLoad(&scratch, ObjNum.fromInt(1), &loader, Loader.load);
    try std.testing.expectEqual(@as(usize, 1), loader.loads);
    try std.testing.expectEqual(@as(u64, 1), scratch.objstm_cache.hits);

    // Load `num_slots` more ObjStms to trigger 1 LRU eviction (ObjStm 1 evicted).
    const cap = types.ObjStmCache.num_slots;
    for (2..cap + 2) |n| {
        _ = try getOrLoad(&scratch, ObjNum.fromInt(@intCast(n)), &loader, Loader.load);
    }
    try std.testing.expectEqual(@as(usize, cap + 1), loader.loads);
    try std.testing.expectEqual(@as(u64, 1), scratch.objstm_cache.evictions);

    // Loading ObjStm 1 again is a miss and reloads it.
    _ = try getOrLoad(&scratch, ObjNum.fromInt(1), &loader, Loader.load);
    try std.testing.expectEqual(@as(usize, cap + 2), loader.loads);
}

test "parseCompressedObject copies literal strings into scratch arena so ObjStmCache eviction does not UAF" {
    const Loader = struct {
        fn load(_: *anyopaque, backing: std.mem.Allocator, objstm_num: ObjNum) anyerror!LoadedObjStm {
            const n = objstm_num.toInt();
            const body = if (n == 1)
                "<< /V (REAL_WIDGET_VALUE_12345) /Empty () >>"
            else
                "<< /Pad (XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX) >>";
            const header = try std.fmt.allocPrint(backing, "{d} 0 ", .{n * 100});
            defer backing.free(header);
            const full = try backing.alloc(u8, header.len + body.len);
            @memcpy(full[0..header.len], header);
            @memcpy(full[header.len..], body);
            return .{
                .data = full,
                .n = 1,
                .first = @intCast(header.len),
            };
        }
    };

    var dummy: u8 = 0;
    var scratch = PageScratch.init(std.testing.allocator, null);
    defer scratch.deinit();

    const stm1 = try getOrLoad(&scratch, ObjNum.fromInt(1), &dummy, Loader.load);
    const parsed = try parseCompressedObject(stm1, 0, ObjNum.fromInt(100), scratch.allocator(), &scratch.local_names);

    // Evict ObjStm 1 from the 24-slot LRU cache, freeing its backing buffer.
    for (2..types.ObjStmCache.num_slots + 3) |i| {
        _ = try getOrLoad(&scratch, ObjNum.fromInt(@intCast(i)), &dummy, Loader.load);
    }
    try std.testing.expect(scratch.objstm_cache.lookup(ObjNum.fromInt(1)) == null);

    const dict = parsed.asDict().?;
    const v_id = scratch.local_names.lookup("V").?;
    try std.testing.expectEqualStrings("REAL_WIDGET_VALUE_12345", dict.getString(v_id).?.bytes);
}
