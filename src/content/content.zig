const std = @import("std");
const core = @import("../core/core.zig");
const font = @import("../font/font.zig");

pub const state = @import("state.zig");
pub const tokenizer = @import("tokenizer.zig");

pub const Matrix = state.Matrix;
pub const Rect = state.Rect;
pub const ClipBBox = state.ClipBBox;
pub const GraphicsState = state.GraphicsState;
pub const StateStack = state.StateStack;
pub const TextMatrices = state.TextMatrices;
pub const RuleSeg = state.RuleSeg;
pub const ImageBox = state.ImageBox;
pub const PathTracker = state.PathTracker;
pub const MarkedContentStack = state.MarkedContentStack;
pub const Operand = tokenizer.Operand;
pub const DictPair = tokenizer.DictPair;
pub const Tokenizer = tokenizer.Tokenizer;
pub const ScratchPools = tokenizer.ScratchPools;
pub const packOp = tokenizer.packOp;

pub const max_operand_stack: usize = 64;
pub const max_xobject_depth: u8 = 16;

/// Maps byte offset ranges inside a logically concatenated multi-stream `/Contents`
/// buffer back to the originating PDF stream `ObjRef` (ISO 32000-1 §7.7.3.3).
pub const StreamBoundary = struct {
    end_offset: usize,
    ref: core.ObjRef,
};

/// Emitted for every decoded glyph (or `/ActualText` replacement) during content execution.
pub const GlyphEvent = struct {
    /// Decoded UTF-8 slice (valid for the duration of the callback).
    utf8: []const u8,
    code: u32,
    cid: u32,
    /// Normalized page/device-space bounding box `[x0, y0, x1, y1]`.
    bbox: [4]f32,
    origin_x: f32,
    origin_y: f32,
    end_x: f32,
    end_y: f32,
    /// Effective font size in page-space points.
    font_size: f32,
    /// Effective space width in page-space points.
    space_width: f32,
    writing_mode: font.WritingMode,
    unmapped: bool,
    render_mode: i32,
    clipped: bool,
    is_actual_text: bool = false,
};

/// Resolved XObject metadata returned by `Sink.resolveXObject`.
pub const FormXObject = struct {
    /// Unique object key for `VisitedSet` cycle detection (`0` if direct/inline).
    obj_key: u64 = 0,
    stream_bytes: []const u8,
    matrix: Matrix = Matrix.identity,
    bbox: ?Rect = null,
    /// Opaque scope token passed back to `Sink.pushResourceScope` / `popResourceScope`.
    resource_token: usize = 0,
};

pub const XObjectKind = union(enum) {
    none,
    image,
    form: FormXObject,
};

fn appendSanitizedUtf8(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), bytes: []const u8) std.mem.Allocator.Error!void {
    const fffd = "\xEF\xBF\xBD";
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x00) {
            try out.appendSlice(allocator, fffd);
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(allocator, b);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try out.appendSlice(allocator, fffd);
            i += 1;
            continue;
        };
        if (i + seq_len > bytes.len) {
            try out.appendSlice(allocator, fffd);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch {
            try out.appendSlice(allocator, fffd);
            i += 1;
            continue;
        };
        if (cp == 0) {
            try out.appendSlice(allocator, fffd);
        } else {
            try out.appendSlice(allocator, bytes[i .. i + seq_len]);
        }
        i += seq_len;
    }
}

fn containsIso2022JpEscape(raw: []const u8) bool {
    var i: usize = 0;
    while (i + 2 < raw.len) : (i += 1) {
        if (raw[i] == 0x1B and raw[i + 1] == 0x24 and (raw[i + 2] == 0x42 or raw[i + 2] == 0x40)) {
            return true;
        }
        if (i + 3 < raw.len and raw[i] == 0x1B and raw[i + 1] == 0x24 and raw[i + 2] == 0x28 and raw[i + 3] == 0x44) {
            return true;
        }
    }
    return false;
}

/// Decodes a PDF text string (PDF 2.0 UTF-8 with BOM, UTF-16BE/LE with BOM,
/// ISO-2022-JP, BOM-less valid multi-byte UTF-8, or PDFDocEncoding) into valid UTF-8.
pub fn decodePdfTextString(allocator: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    const fffd = "\xEF\xBF\xBD";
    // PDF 2.0 UTF-8 with BOM (validated and sanitized to valid UTF-8).
    if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, raw.len - 3);
        try appendSanitizedUtf8(allocator, &out, raw[3..]);
        return out.toOwnedSlice(allocator);
    }
    // UTF-16BE or UTF-16LE with BOM.
    if (raw.len >= 2 and ((raw[0] == 0xFE and raw[1] == 0xFF) or (raw[0] == 0xFF and raw[1] == 0xFE))) {
        const is_le = (raw[0] == 0xFF and raw[1] == 0xFE);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var enc: [4]u8 = undefined;
        var i: usize = 2;
        while (i + 1 < raw.len) : (i += 2) {
            const u16_val: u16 = if (is_le)
                (@as(u16, raw[i + 1]) << 8) | raw[i]
            else
                (@as(u16, raw[i]) << 8) | raw[i + 1];
            var cp: u21 = u16_val;
            if (u16_val == 0) {
                cp = 0xFFFD;
            } else if (u16_val >= 0xD800 and u16_val <= 0xDBFF and i + 3 < raw.len) {
                const lo: u16 = if (is_le)
                    (@as(u16, raw[i + 3]) << 8) | raw[i + 2]
                else
                    (@as(u16, raw[i + 2]) << 8) | raw[i + 3];
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    cp = 0x10000 + ((@as(u21, u16_val - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                    i += 2;
                } else {
                    cp = 0xFFFD;
                }
            } else if (u16_val >= 0xD800 and u16_val <= 0xDFFF) {
                cp = 0xFFFD;
            }
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            try out.appendSlice(allocator, enc[0..n]);
        }
        if (i < raw.len) {
            try out.appendSlice(allocator, fffd);
        }
        return out.toOwnedSlice(allocator);
    }
    // ISO-2022-JP (ESC $ B / ESC $ @ / ESC $ ( D).
    if (containsIso2022JpEscape(raw)) {
        const cjk_data = @import("../font/cjk_data.zig");
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var enc: [4]u8 = undefined;
        var in_jis = false;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == 0x1B and i + 2 < raw.len) {
                if (raw[i + 1] == 0x24 and (raw[i + 2] == 0x42 or raw[i + 2] == 0x40)) {
                    in_jis = true;
                    i += 3;
                    continue;
                }
                if (raw[i + 1] == 0x24 and raw[i + 2] == 0x28 and i + 3 < raw.len and raw[i + 3] == 0x44) {
                    in_jis = true;
                    i += 4;
                    continue;
                }
                if (raw[i + 1] == 0x28 and (raw[i + 2] == 0x42 or raw[i + 2] == 0x4A or raw[i + 2] == 0x49)) {
                    in_jis = false;
                    i += 3;
                    continue;
                }
            }
            if (in_jis and i + 1 < raw.len and raw[i] >= 0x21 and raw[i] <= 0x7E and raw[i + 1] >= 0x21 and raw[i + 1] <= 0x7E) {
                const euc_code: u16 = (@as(u16, raw[i] | 0x80) << 8) | @as(u16, raw[i + 1] | 0x80);
                i += 2;
                if (cjk_data.cmap_euc_jp.lookup(euc_code)) |cid| {
                    if (font.cjk.cidToUnicode(.adobe_japan1, cid)) |cp| {
                        const n = std.unicode.utf8Encode(cp, &enc) catch continue;
                        try out.appendSlice(allocator, enc[0..n]);
                        continue;
                    }
                }
                try out.appendSlice(allocator, fffd);
            } else {
                const b = raw[i];
                i += 1;
                if (b == 0x00) {
                    try out.appendSlice(allocator, fffd);
                } else if (b < 0x80) {
                    try out.append(allocator, b);
                } else {
                    try out.appendSlice(allocator, fffd);
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }
    // BOM-less valid multi-byte UTF-8 (only when non-ASCII bytes are present and form valid UTF-8).
    var has_non_ascii = false;
    for (raw) |b| {
        if (b >= 0x80) {
            has_non_ascii = true;
            break;
        }
    }
    if (has_non_ascii and std.unicode.utf8ValidateSlice(raw)) {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, raw.len);
        try appendSanitizedUtf8(allocator, &out, raw);
        return out.toOwnedSlice(allocator);
    }

    // PDFDocEncoding fallback (ISO 32000-1 Annex D.2).
    const table = comptime blk: {
        @setEvalBranchQuota(10_000);
        break :blk font.encoding.EncodingTable.fromBase(.pdf_doc);
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    for (raw) |b| {
        if (b == 0x00) {
            try out.appendSlice(allocator, fffd);
            continue;
        }
        const m = table.lookup(b);
        if (!m.isEmpty()) {
            try out.appendSlice(allocator, m.utf8Slice());
        } else if (b < 0x80) {
            try out.append(allocator, b);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Default fallback font metrics when a content stream emits text without a valid `/Font` resource.
const fallback_font: font.FontMetrics = blk: {
    @setEvalBranchQuota(10_000);
    break :blk .{
        .is_cid = false,
        .default_width = 500.0,
        .space_width = 250.0,
        .encoding_table = font.encoding.EncodingTable.fromBase(.win_ansi),
        .std14_fallback = .helvetica,
    };
};

/// Single-pass content stream stack machine executing against a `comptime Sink`.
///
/// Required `Sink` methods:
///   - `lookupFont(self: *Sink, name: []const u8) ?*const font.FontMetrics`
///   - `lookupPropertyActualText(self: *Sink, prop_name: []const u8) ?[]const u8`
///   - `resolveXObject(self: *Sink, name: []const u8) anyerror!XObjectKind`
///   - `pushResourceScope(self: *Sink, token: usize) void`
///   - `popResourceScope(self: *Sink) void`
///   - `onGlyph(self: *Sink, ev: GlyphEvent) anyerror!void`
///   - `onRule(self: *Sink, seg: RuleSeg) anyerror!void`
///   - `onImage(self: *Sink, box: ImageBox) anyerror!void`
///   - `onClosedSubpaths(self: *Sink, small_count: u32) void`
pub fn Executor(comptime Sink: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        sink: *Sink,
        states: StateStack = .{},
        tm: TextMatrices = .{},
        path: PathTracker = .{},
        mc: MarkedContentStack = .{},
        visited_forms: core.VisitedSet = .{},
        xobject_depth: u8 = 0,
        active_font: ?*const font.FontMetrics = null,

        pub fn init(allocator: std.mem.Allocator, sink: *Sink) Self {
            return .{
                .allocator = allocator,
                .sink = sink,
            };
        }

        pub fn deinit(self: *Self) void {
            self.visited_forms.deinit(self.allocator);
        }

        pub fn execute(self: *Self, stream_bytes: []const u8) anyerror!void {
            return self.executeWithBoundaries(stream_bytes, &.{});
        }

        pub fn executeWithBoundaries(
            self: *Self,
            stream_bytes: []const u8,
            boundaries: []const StreamBoundary,
        ) anyerror!void {
            var pools = ScratchPools.init(self.allocator);
            defer pools.deinit();

            var tok = Tokenizer.init(stream_bytes, &pools);
            var stack: [max_operand_stack]Operand = undefined;
            var sp: usize = 0;
            var b_idx: usize = 0;
            if (boundaries.len > 0 and @hasDecl(Sink, "setSourceStream")) {
                self.sink.setSourceStream(boundaries[0].ref);
            }

            while (true) {
                const t = try tok.next();
                switch (t) {
                    .eof => break,
                    .operand => |op| {
                        if (sp < max_operand_stack) {
                            stack[sp] = op;
                            sp += 1;
                        } else {
                            // Shift left on pathological operand overflow to keep newest operands.
                            std.mem.copyForwards(Operand, stack[0 .. max_operand_stack - 1], stack[1..max_operand_stack]);
                            stack[max_operand_stack - 1] = op;
                        }
                    },
                    .operator => |op_str| {
                        if (boundaries.len > 0 and @hasDecl(Sink, "setSourceStream")) {
                            while (b_idx + 1 < boundaries.len and tok.pos > boundaries[b_idx].end_offset) {
                                b_idx += 1;
                            }
                            self.sink.setSourceStream(boundaries[b_idx].ref);
                        }
                        const ops = stack[0..sp];
                        sp = 0;
                        try self.dispatchOp(op_str, ops, &tok);
                        pools.clear();
                    },
                }
            }

            if (self.xobject_depth == 0) {
                while (self.mc.pop()) |frame| {
                    try self.emitActualTextFrame(frame);
                }
            }
        }

        fn dispatchOp(self: *Self, op_str: []const u8, ops: []const Operand, tok: *Tokenizer) anyerror!void {
            switch (packOp(op_str)) {
                // Graphics state
                packOp("q") => {
                    self.states.push();
                },
                packOp("Q") => {
                    self.states.pop();
                    const fname = self.states.current.fontName();
                    self.active_font = if (fname.len > 0) self.sink.lookupFont(fname) else null;
                },
                packOp("cm") => {
                    if (ops.len >= 6) {
                        const m = parseMatrix(ops[ops.len - 6 ..]);
                        if (m) |mat| {
                            self.states.current.ctm = Matrix.multiply(mat, self.states.current.ctm);
                        }
                    }
                },

                // Text object
                packOp("BT") => {
                    self.tm.begin();
                },
                packOp("ET") => {
                    self.tm.end();
                },

                // Text state parameters
                packOp("Tf") => {
                    if (ops.len >= 2) {
                        if (ops[ops.len - 2].asName()) |name| {
                            if (ops[ops.len - 1].asNumber()) |size| {
                                // Copy long font name into page arena if it exceeds inline buffer.
                                if (name.len > self.states.current.font_name_buf.len) {
                                    const owned = try self.allocator.dupe(u8, name);
                                    self.states.current.setFontName(owned);
                                } else {
                                    self.states.current.setFontName(name);
                                }
                                self.states.current.font_size = size;
                                self.active_font = self.sink.lookupFont(name);
                            }
                        }
                    }
                },
                packOp("Tc") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asNumber()) |v| self.states.current.char_spacing = v;
                    }
                },
                packOp("Tw") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asNumber()) |v| self.states.current.word_spacing = v;
                    }
                },
                packOp("Tz") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asNumber()) |v| self.states.current.horiz_scaling = v / 100.0;
                    }
                },
                packOp("TL") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asNumber()) |v| self.states.current.leading = v;
                    }
                },
                packOp("Tr") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asInt()) |v| {
                            self.states.current.render_mode = std.math.cast(i32, v) orelse 0;
                        }
                    }
                },
                packOp("Ts") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asNumber()) |v| self.states.current.text_rise = v;
                    }
                },

                // Text positioning
                packOp("Td") => {
                    if (ops.len >= 2) {
                        const tx = ops[ops.len - 2].asNumber() orelse return;
                        const ty = ops[ops.len - 1].asNumber() orelse return;
                        self.tm.moveLine(tx, ty);
                    }
                },
                packOp("TD") => {
                    if (ops.len >= 2) {
                        const tx = ops[ops.len - 2].asNumber() orelse return;
                        const ty = ops[ops.len - 1].asNumber() orelse return;
                        self.states.current.leading = -ty;
                        self.tm.moveLine(tx, ty);
                    }
                },
                packOp("Tm") => {
                    if (ops.len >= 6) {
                        if (parseMatrix(ops[ops.len - 6 ..])) |mat| {
                            self.tm.setMatrix(mat);
                        }
                    }
                },
                packOp("T*") => {
                    self.tm.moveLine(0.0, -self.states.current.leading);
                },

                // Text showing
                packOp("Tj") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asString()) |s| {
                            try self.showString(s);
                        }
                    }
                },
                packOp("TJ") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asArray()) |arr| {
                            try self.showArray(arr);
                        }
                    }
                },
                packOp("'") => {
                    self.tm.moveLine(0.0, -self.states.current.leading);
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asString()) |s| {
                            try self.showString(s);
                        }
                    }
                },
                packOp("\"") => {
                    if (ops.len >= 3) {
                        if (ops[ops.len - 3].asNumber()) |aw| self.states.current.word_spacing = aw;
                        if (ops[ops.len - 2].asNumber()) |ac| self.states.current.char_spacing = ac;
                        self.tm.moveLine(0.0, -self.states.current.leading);
                        if (ops[ops.len - 1].asString()) |s| {
                            try self.showString(s);
                        }
                    }
                },

                // Marked content (/ActualText)
                packOp("BMC") => {
                    self.mc.push(.{});
                },
                packOp("BDC") => {
                    var frame = MarkedContentStack.Frame{};
                    if (ops.len >= 2 and self.mc.activeActualText() == null) {
                        const prop_op = ops[ops.len - 1];
                        if (prop_op.asDict()) |pairs| {
                            var found_mcid: ?i64 = null;
                            for (pairs) |pair| {
                                if (std.mem.eql(u8, pair.key, "ActualText")) {
                                    if (pair.val.asString()) |raw_at| {
                                        frame.has_actual_text = true;
                                        frame.actual_text_utf8 = try decodePdfTextString(self.allocator, raw_at);
                                    }
                                    break;
                                } else if (std.mem.eql(u8, pair.key, "MCID")) {
                                    found_mcid = pair.val.asInt();
                                }
                            }
                            if (!frame.has_actual_text and @hasDecl(Sink, "lookupMcidActualText")) {
                                if (found_mcid) |mcid| {
                                    if (mcid >= 0) {
                                        if (self.sink.lookupMcidActualText(mcid)) |raw_at| {
                                            frame.has_actual_text = true;
                                            frame.actual_text_utf8 = try decodePdfTextString(self.allocator, raw_at);
                                        }
                                    }
                                }
                            }
                        } else if (prop_op.asName()) |prop_name| {
                            if (self.sink.lookupPropertyActualText(prop_name)) |raw_at| {
                                frame.has_actual_text = true;
                                frame.actual_text_utf8 = try decodePdfTextString(self.allocator, raw_at);
                            }
                        }
                    }
                    self.mc.push(frame);
                },
                packOp("EMC") => {
                    if (self.mc.pop()) |frame| {
                        try self.emitActualTextFrame(frame);
                    }
                },

                // XObject execution (Form recursion & Image bbox)
                packOp("Do") => {
                    if (ops.len >= 1) {
                        if (ops[ops.len - 1].asName()) |name| {
                            try self.execDo(name);
                        }
                    }
                },

                // Inline image skipping + ImageBox recording
                packOp("BI") => {
                    const dims = try tok.skipInlineImageWithDims();
                    const img_rect = self.states.current.ctm.transformRect(.{
                        .x0 = 0.0,
                        .y0 = 0.0,
                        .x1 = 1.0,
                        .y1 = 1.0,
                    });
                    if (!img_rect.isEmpty()) {
                        self.recordActualTextGraphicRect(img_rect);
                        try self.sink.onImage(.{
                            .bbox = img_rect.toF32Array(),
                            .pixel_width = dims[0],
                            .pixel_height = dims[1],
                        });
                    }
                },

                // Path construction
                packOp("m") => {
                    if (ops.len >= 2) {
                        const x = ops[ops.len - 2].asNumber() orelse return;
                        const y = ops[ops.len - 1].asNumber() orelse return;
                        self.path.moveTo(self.states.current.ctm, x, y);
                    }
                },
                packOp("l") => {
                    if (ops.len >= 2) {
                        const x = ops[ops.len - 2].asNumber() orelse return;
                        const y = ops[ops.len - 1].asNumber() orelse return;
                        self.path.lineTo(self.states.current.ctm, x, y);
                    }
                },
                packOp("c") => {
                    if (ops.len >= 6) {
                        const x1 = ops[ops.len - 6].asNumber() orelse return;
                        const y1 = ops[ops.len - 5].asNumber() orelse return;
                        const x2 = ops[ops.len - 4].asNumber() orelse return;
                        const y2 = ops[ops.len - 3].asNumber() orelse return;
                        const x3 = ops[ops.len - 2].asNumber() orelse return;
                        const y3 = ops[ops.len - 1].asNumber() orelse return;
                        self.path.curveTo(self.states.current.ctm, x1, y1, x2, y2, x3, y3);
                    }
                },
                packOp("v") => {
                    if (ops.len >= 4) {
                        const x2 = ops[ops.len - 4].asNumber() orelse return;
                        const y2 = ops[ops.len - 3].asNumber() orelse return;
                        const x3 = ops[ops.len - 2].asNumber() orelse return;
                        const y3 = ops[ops.len - 1].asNumber() orelse return;
                        self.path.curveTo(self.states.current.ctm, x2, y2, x2, y2, x3, y3);
                    }
                },
                packOp("y") => {
                    if (ops.len >= 4) {
                        const x1 = ops[ops.len - 4].asNumber() orelse return;
                        const y1 = ops[ops.len - 3].asNumber() orelse return;
                        const x3 = ops[ops.len - 2].asNumber() orelse return;
                        const y3 = ops[ops.len - 1].asNumber() orelse return;
                        self.path.curveTo(self.states.current.ctm, x1, y1, x3, y3, x3, y3);
                    }
                },
                packOp("h") => {
                    self.path.closeSubpath();
                },
                packOp("re") => {
                    if (ops.len >= 4) {
                        const x = ops[ops.len - 4].asNumber() orelse return;
                        const y = ops[ops.len - 3].asNumber() orelse return;
                        const w = ops[ops.len - 2].asNumber() orelse return;
                        const h = ops[ops.len - 1].asNumber() orelse return;
                        self.path.appendRect(self.states.current.ctm, x, y, w, h);
                    }
                },

                // Clipping path operators
                packOp("W"), packOp("W*") => {
                    self.path.pending_clip = true;
                },

                // Path-painting operators
                packOp("S"), packOp("B"), packOp("B*") => {
                    try self.finishPath(true, true, false);
                },
                packOp("f"), packOp("F"), packOp("f*") => {
                    try self.finishPath(true, false, false);
                },
                packOp("s"), packOp("b"), packOp("b*") => {
                    try self.finishPath(true, true, true);
                },
                packOp("n") => {
                    try self.finishPath(false, false, false);
                },

                else => {},
            }
        }

        fn recordActualTextGraphicRect(self: *Self, r: Rect) void {
            if (r.isEmpty()) return;
            if (self.mc.activeActualText()) |af| {
                if (!af.has_graphic_bbox) {
                    af.graphic_bbox = r;
                    af.has_graphic_bbox = true;
                } else {
                    af.graphic_bbox.extendRect(r);
                }
                if (!self.states.current.clip.isClipped(r)) {
                    af.any_unclipped_graphic = true;
                }
            }
        }

        fn emitActualTextFrame(self: *Self, frame: MarkedContentStack.Frame) anyerror!void {
            if (!frame.has_actual_text or frame.actual_text_utf8.len == 0) return;
            // ISO 32000-1 §14.9.4: an enclosing /ActualText replaces its entire marked-content
            // subtree as a single unit; suppress nested inner /ActualText frames.
            if (self.mc.activeActualText() != null) return;

            if (frame.has_glyph_geom) {
                try self.sink.onGlyph(.{
                    .utf8 = frame.actual_text_utf8,
                    .code = frame.code,
                    .cid = frame.cid,
                    .bbox = frame.glyph_bbox.toF32Array(),
                    .origin_x = frame.origin_x,
                    .origin_y = frame.origin_y,
                    .end_x = frame.end_x,
                    .end_y = frame.end_y,
                    .font_size = frame.font_size,
                    .space_width = frame.space_width,
                    .writing_mode = if (frame.writing_mode == 1) .vertical else .horizontal,
                    .unmapped = false,
                    .render_mode = frame.render_mode,
                    .clipped = !frame.any_unclipped_glyph,
                    .is_actual_text = true,
                });
                return;
            }

            if (frame.has_graphic_bbox) {
                const r = frame.graphic_bbox;
                const h = @max(r.height(), 1.0);
                const fs: f32 = @floatCast(std.math.clamp(h * 0.75, 8.0, 12.0));
                try self.sink.onGlyph(.{
                    .utf8 = frame.actual_text_utf8,
                    .code = 0,
                    .cid = 0,
                    .bbox = r.toF32Array(),
                    .origin_x = @floatCast(r.x0),
                    .origin_y = @floatCast(r.y0),
                    .end_x = @floatCast(r.x1),
                    .end_y = @floatCast(r.y0),
                    .font_size = fs,
                    .space_width = fs * 0.25,
                    .writing_mode = .horizontal,
                    .unmapped = false,
                    .render_mode = self.states.current.render_mode,
                    .clipped = !frame.any_unclipped_graphic,
                    .is_actual_text = true,
                });
                return;
            }

            const gs = &self.states.current;
            const trm = if (self.tm.in_text) self.tm.renderingMatrix(gs) else gs.ctm;
            const origin = trm.transformPoint(0.0, 0.0);
            const fs: f64 = if (gs.font_size != 0.0) @abs(trm.scaleY()) else 12.0;
            const glyph_rect = Rect{
                .x0 = origin[0],
                .y0 = origin[1],
                .x1 = origin[0] + fs * 0.5,
                .y1 = origin[1] + fs,
            };
            try self.sink.onGlyph(.{
                .utf8 = frame.actual_text_utf8,
                .code = 0,
                .cid = 0,
                .bbox = glyph_rect.toF32Array(),
                .origin_x = @floatCast(origin[0]),
                .origin_y = @floatCast(origin[1]),
                .end_x = @floatCast(origin[0] + fs * 0.5),
                .end_y = @floatCast(origin[1]),
                .font_size = @floatCast(fs),
                .space_width = @floatCast(fs * 0.25),
                .writing_mode = .horizontal,
                .unmapped = false,
                .render_mode = gs.render_mode,
                .clipped = gs.clip.isClipped(glyph_rect),
                .is_actual_text = true,
            });
        }

        fn finishPath(self: *Self, painted: bool, is_stroked: bool, close_first: bool) anyerror!void {
            if (close_first) {
                self.path.closeSubpath();
            } else if (painted and !is_stroked and self.path.has_subpath) {
                self.path.markWideSubpathStrokeOnly();
            }
            if (painted) {
                if (self.path.has_points) {
                    self.recordActualTextGraphicRect(self.path.path_bbox);
                }
                for (self.path.rules()) |seg| {
                    if (!is_stroked and seg.stroke_only) continue;
                    try self.sink.onRule(seg);
                }
                if (self.path.small_closed_subpaths > 0) {
                    self.sink.onClosedSubpaths(self.path.small_closed_subpaths);
                }
            }
            if (self.path.pending_clip and self.path.has_points) {
                self.states.current.clip.intersectRect(self.path.path_bbox);
            }
            self.path.reset();
        }

        fn execDo(self: *Self, name: []const u8) anyerror!void {
            const xobj = try self.sink.resolveXObject(name);
            switch (xobj) {
                .none => return,
                .image => {
                    const img_rect = self.states.current.ctm.transformRect(.{
                        .x0 = 0.0,
                        .y0 = 0.0,
                        .x1 = 1.0,
                        .y1 = 1.0,
                    });
                    if (!img_rect.isEmpty()) {
                        self.recordActualTextGraphicRect(img_rect);
                        try self.sink.onImage(.{ .bbox = img_rect.toF32Array() });
                    }
                },
                .form => |form| {
                    if (self.xobject_depth >= max_xobject_depth) return;
                    if (form.obj_key != 0) {
                        if (self.visited_forms.contains(form.obj_key)) return;
                        _ = try self.visited_forms.insert(self.allocator, form.obj_key);
                    }

                    // Form XObjects save graphics state, apply /Matrix and /BBox clip,
                    // execute in their own /Resources scope, then restore.
                    self.states.push();
                    const saved_tm = self.tm;
                    const saved_path = self.path;
                    const saved_font = self.active_font;
                    self.path.reset();

                    self.states.current.ctm = Matrix.multiply(form.matrix, self.states.current.ctm);
                    if (form.bbox) |bbox| {
                        const dev_bbox = self.states.current.ctm.transformRect(bbox);
                        self.states.current.clip.intersectRect(dev_bbox);
                    }

                    self.xobject_depth += 1;
                    self.sink.pushResourceScope(form.resource_token);
                    // Refresh active font pointer against the new scope if one is set.
                    const cur_fname = self.states.current.fontName();
                    if (cur_fname.len > 0) {
                        if (self.sink.lookupFont(cur_fname)) |f| {
                            self.active_font = f;
                        }
                    }

                    const res = self.execute(form.stream_bytes);

                    self.sink.popResourceScope();
                    self.xobject_depth -= 1;
                    self.path = saved_path;
                    self.tm = saved_tm;
                    self.states.pop();
                    self.active_font = saved_font;

                    // Allow the same Form XObject to be invoked multiple times as siblings
                    // while preventing recursive self-reference cycles.
                    if (form.obj_key != 0) {
                        removeVisitedKey(&self.visited_forms, form.obj_key);
                    }
                    try res;
                },
            }
        }

        fn showArray(self: *Self, arr: []const Operand) anyerror!void {
            const fm = self.active_font orelse &fallback_font;
            const gs = &self.states.current;
            for (arr) |item| {
                switch (item) {
                    .string => |s| try self.showString(s),
                    .int, .real => {
                        const adj = item.asNumber() orelse continue;
                        if (fm.writing_mode == .horizontal) {
                            const tx = (-adj / 1000.0) * gs.font_size * gs.horiz_scaling;
                            self.tm.advance(tx, 0.0);
                        } else {
                            const ty = (-adj / 1000.0) * gs.font_size;
                            self.tm.advance(0.0, ty);
                        }
                    },
                    else => {},
                }
            }
        }

        fn showString(self: *Self, raw_bytes: []const u8) anyerror!void {
            if (raw_bytes.len == 0) return;

            const fm = self.active_font orelse &fallback_font;
            const gs = &self.states.current;
            const actual_frame = self.mc.activeActualText();

            var it = fm.iterateGlyphs(raw_bytes);
            while (it.next()) |g| {
                const trm = self.tm.renderingMatrix(gs);
                const origin = trm.transformPoint(0.0, 0.0);
                const scale_y = trm.scaleY();
                const scale_x = trm.scaleX();
                const effective_fs = if (scale_y > 1e-6) scale_y else if (scale_x > 1e-6) scale_x else @abs(gs.font_size);

                const is_single_byte_space = (g.byte_len == 1 and g.code == 0x20);
                const tw: f64 = if (is_single_byte_space) gs.word_spacing else 0.0;

                var end_pt: [2]f64 = undefined;
                var glyph_rect: Rect = undefined;
                if (fm.writing_mode == .horizontal) {
                    const w_em: f64 = g.width_em;
                    end_pt = trm.transformPoint(w_em, 0.0);
                    glyph_rect = trm.transformRect(.{
                        .x0 = 0.0,
                        .y0 = -0.2,
                        .x1 = w_em,
                        .y1 = 0.85,
                    });
                    const tx = (w_em * gs.font_size + gs.char_spacing + tw) * gs.horiz_scaling;
                    self.tm.advance(tx, 0.0);
                } else {
                    const v_em: f64 = g.v_advance_em;
                    end_pt = trm.transformPoint(0.0, v_em);
                    glyph_rect = trm.transformRect(.{
                        .x0 = -0.5,
                        .y0 = v_em,
                        .x1 = 0.5,
                        .y1 = 0.0,
                    });
                    const ty = v_em * gs.font_size + gs.char_spacing + tw;
                    self.tm.advance(0.0, ty);
                }

                const horiz_scale_ref = if (scale_x > 1e-6) scale_x else effective_fs;
                const space_w_page = (@as(f64, fm.space_width) / 1000.0) * horiz_scale_ref;
                const clipped = gs.clip.isClipped(glyph_rect);

                if (actual_frame) |af| {
                    if (!af.has_glyph_geom) {
                        af.has_glyph_geom = true;
                        af.glyph_bbox = glyph_rect;
                        af.origin_x = @floatCast(origin[0]);
                        af.origin_y = @floatCast(origin[1]);
                        af.end_x = @floatCast(end_pt[0]);
                        af.end_y = @floatCast(end_pt[1]);
                        af.font_size = @floatCast(effective_fs);
                        af.space_width = @floatCast(space_w_page);
                        af.writing_mode = @intFromEnum(fm.writing_mode);
                        af.code = g.code;
                        af.cid = g.cid;
                        af.render_mode = gs.render_mode;
                    } else {
                        af.glyph_bbox.extendRect(glyph_rect);
                        af.end_x = @floatCast(end_pt[0]);
                        af.end_y = @floatCast(end_pt[1]);
                        if (@as(f32, @floatCast(effective_fs)) > af.font_size) {
                            af.font_size = @floatCast(effective_fs);
                        }
                        if (@as(f32, @floatCast(space_w_page)) > af.space_width) {
                            af.space_width = @floatCast(space_w_page);
                        }
                    }
                    if (!clipped) af.any_unclipped_glyph = true;
                    continue;
                }

                try self.sink.onGlyph(.{
                    .utf8 = g.utf8Slice(),
                    .code = g.code,
                    .cid = g.cid,
                    .bbox = glyph_rect.toF32Array(),
                    .origin_x = @floatCast(origin[0]),
                    .origin_y = @floatCast(origin[1]),
                    .end_x = @floatCast(end_pt[0]),
                    .end_y = @floatCast(end_pt[1]),
                    .font_size = @floatCast(effective_fs),
                    .space_width = @floatCast(space_w_page),
                    .writing_mode = fm.writing_mode,
                    .unmapped = g.unmapped,
                    .render_mode = gs.render_mode,
                    .clipped = clipped,
                    .is_actual_text = false,
                });
            }
        }
    };
}

fn parseMatrix(ops: []const Operand) ?Matrix {
    if (ops.len < 6) return null;
    return Matrix.init(
        ops[0].asNumber() orelse return null,
        ops[1].asNumber() orelse return null,
        ops[2].asNumber() orelse return null,
        ops[3].asNumber() orelse return null,
        ops[4].asNumber() orelse return null,
        ops[5].asNumber() orelse return null,
    );
}

fn removeVisitedKey(set: *core.VisitedSet, key: u64) void {
    if (!set.spilled) {
        for (set.inline_buf[0..set.inline_len], 0..) |v, idx| {
            if (v == key) {
                set.inline_len -= 1;
                set.inline_buf[idx] = set.inline_buf[set.inline_len];
                return;
            }
        }
    } else {
        _ = set.overflow.remove(key);
    }
}

comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(state);
    std.testing.refAllDecls(tokenizer);
}

// =============================================================================
// Unit tests
// =============================================================================

const TestSink = struct {
    allocator: std.mem.Allocator,
    glyphs: std.ArrayListUnmanaged(u8) = .empty,
    glyph_positions: std.ArrayListUnmanaged([2]f32) = .empty,
    clipped_count: usize = 0,
    rules: std.ArrayListUnmanaged(RuleSeg) = .empty,
    images: std.ArrayListUnmanaged(ImageBox) = .empty,
    small_closed: u32 = 0,
    form_stream: []const u8 = &.{},
    form_matrix: Matrix = Matrix.identity,
    form_bbox: ?Rect = null,
    form_key: u64 = 100,

    fn deinit(self: *TestSink) void {
        self.glyphs.deinit(self.allocator);
        self.glyph_positions.deinit(self.allocator);
        self.rules.deinit(self.allocator);
        self.images.deinit(self.allocator);
    }

    pub fn lookupFont(_: *TestSink, _: []const u8) ?*const font.FontMetrics {
        return &fallback_font;
    }

    pub fn lookupPropertyActualText(_: *TestSink, prop_name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, prop_name, "MC0")) return "\xFE\xFF\x30\x42"; // "あ" in UTF-16BE
        return null;
    }

    pub fn resolveXObject(self: *TestSink, name: []const u8) anyerror!XObjectKind {
        if (std.mem.eql(u8, name, "Fm1")) {
            return .{ .form = .{
                .obj_key = self.form_key,
                .stream_bytes = self.form_stream,
                .matrix = self.form_matrix,
                .bbox = self.form_bbox,
                .resource_token = 1,
            } };
        }
        if (std.mem.eql(u8, name, "Im1")) return .image;
        return .none;
    }

    pub fn pushResourceScope(_: *TestSink, _: usize) void {}
    pub fn popResourceScope(_: *TestSink) void {}

    pub fn onGlyph(self: *TestSink, ev: GlyphEvent) anyerror!void {
        if (ev.clipped) {
            self.clipped_count += 1;
            return;
        }
        try self.glyphs.appendSlice(self.allocator, ev.utf8);
        try self.glyph_positions.append(self.allocator, .{ ev.origin_x, ev.origin_y });
    }

    pub fn onRule(self: *TestSink, seg: RuleSeg) anyerror!void {
        try self.rules.append(self.allocator, seg);
    }

    pub fn onImage(self: *TestSink, box: ImageBox) anyerror!void {
        try self.images.append(self.allocator, box);
    }

    pub fn onClosedSubpaths(self: *TestSink, small_count: u32) void {
        self.small_closed += small_count;
    }
};

test "Executor handles Tj, TJ, quote, double-quote, cm, Tm, Td, and ActualText" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var sink = TestSink{ .allocator = std.testing.allocator };
    defer sink.deinit();

    var exec = Executor(TestSink).init(arena.allocator(), &sink);
    defer exec.deinit();

    const stream =
        \\q
        \\1 0 0 1 10 20 cm
        \\BT
        \\/F1 10 Tf
        \\12 TL
        \\1 0 0 1 50 100 Tm
        \\(A) Tj
        \\[(B) -500 (C)] TJ
        \\(D) '
        \\2 1 (E) "
        \\/Span << /ActualText (fi) >> BDC (X) Tj (Y) Tj EMC
        \\/Span /MC0 BDC (Z) Tj EMC
        \\ET
        \\Q
    ;
    try exec.execute(stream);

    try std.testing.expectEqualStrings("ABCDEfiあ", sink.glyphs.items);
    // First glyph 'A' is at (50+10, 100+20) = (60, 120).
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), sink.glyph_positions.items[0][0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), sink.glyph_positions.items[0][1], 0.01);
    // 'D' via `'` moved down by leading=12 to y=108.
    try std.testing.expectApproxEqAbs(@as(f32, 108.0), sink.glyph_positions.items[3][1], 0.01);
    // 'E' via `"` moved down by another 12 to y=96.
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), sink.glyph_positions.items[4][1], 0.01);
}

test "Executor handles ClipBBox culling, Form XObject recursion with cycle guard, ImageBox, and RuleSeg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Form XObject invokes itself (`Fm1`) to verify cycle guard terminates cleanly!
    var sink = TestSink{
        .allocator = std.testing.allocator,
        .form_stream = "BT /F1 10 Tf 5 5 Td (OK) Tj ET /Fm1 Do",
        .form_matrix = Matrix.translation(100.0, 200.0),
        .form_bbox = .{ .x0 = 0, .y0 = 0, .x1 = 50, .y1 = 50 },
    };
    defer sink.deinit();

    var exec = Executor(TestSink).init(arena.allocator(), &sink);
    defer exec.deinit();

    const stream =
        \\0 0 100 1 re f
        \\q 200 0 0 300 10 20 cm /Im1 Do Q
        \\q 0 0 50 50 re W n BT /F1 10 Tf 10 10 Td (IN) Tj 400 400 Td (OUT) Tj ET Q
        \\/Fm1 Do
        \\/Fm1 Do
    ;
    try exec.execute(stream);

    // "IN" inside clip, "OUT" clipped (3 glyphs), Form XObject executed twice as siblings ("OKOK"), no infinite recursion!
    try std.testing.expectEqualStrings("INOKOK", sink.glyphs.items);
    try std.testing.expectEqual(@as(usize, 3), sink.clipped_count);
    try std.testing.expectEqual(@as(usize, 1), sink.images.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), sink.images.items[0].bbox[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 210.0), sink.images.items[0].bbox[2], 0.01);
    try std.testing.expect(sink.rules.items.len >= 1);
    try std.testing.expect(sink.rules.items[0].is_horizontal);
}

test "Regression: fill-only wide rects do not emit fake rules and vector BDC ActualText uses enclosed bbox" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var sink = TestSink{ .allocator = std.testing.allocator };
    defer sink.deinit();

    var exec = Executor(TestSink).init(arena.allocator(), &sink);
    defer exec.deinit();

    // 1. Wide fill-only rect (bar chart bar) -> 0 rules
    // 2. Thin fill-only rect (table rule) -> 1 horizontal rule
    // 3. Wide stroked rect -> 4 border rules
    // 4. Clipped vector-outlined BDC /ActualText outside BT..ET -> uses enclosed path bbox [100,700..220,720], NOT clipped out!
    const stream =
        \\10 500 80 40 re f
        \\10 600 80 1 re f
        \\10 300 80 40 re S
        \\q 50 650 500 120 re W n
        \\/Span << /ActualText (OutlinedLogoText) >> BDC
        \\100 700 120 20 re f
        \\EMC
        \\Q
    ;
    try exec.execute(stream);

    try std.testing.expectEqual(@as(usize, 5), sink.rules.items.len);
    try std.testing.expectEqualStrings("OutlinedLogoText", sink.glyphs.items);
    try std.testing.expectEqual(@as(usize, 0), sink.clipped_count);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), sink.glyph_positions.items[0][0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 700.0), sink.glyph_positions.items[0][1], 0.5);
}

test "decodePdfTextString sanitizes UTF-8 BOM, UTF-16BE/LE, ISO-2022-JP, and BOM-less UTF-8" {
    const gpa = std.testing.allocator;

    // UTF-8 BOM with invalid byte and NUL -> U+FFFD (valid UTF-8 guaranteed)
    const bad_utf8 = try decodePdfTextString(gpa, "\xEF\xBB\xBFHi\x00\xFF!");
    defer gpa.free(bad_utf8);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bad_utf8));
    try std.testing.expectEqualStrings("Hi\xEF\xBF\xBD\xEF\xBF\xBD!", bad_utf8);

    // UTF-16BE with odd trailing byte -> U+FFFD
    const odd_be = try decodePdfTextString(gpa, "\xFE\xFF\x00A\x00");
    defer gpa.free(odd_be);
    try std.testing.expect(std.unicode.utf8ValidateSlice(odd_be));
    try std.testing.expectEqualStrings("A\xEF\xBF\xBD", odd_be);

    // UTF-16LE with surrogate pair (U+1F600) and odd tail -> U+FFFD
    const le = try decodePdfTextString(gpa, "\xFF\xFE\x41\x00\x3D\xD8\x00\xDE\x42");
    defer gpa.free(le);
    try std.testing.expect(std.unicode.utf8ValidateSlice(le));
    try std.testing.expectEqualStrings("A😀\xEF\xBF\xBD", le);

    // ISO-2022-JP (日 = 0x46 0x7C, 本 = 0x4B 0x5C)
    const iso = try decodePdfTextString(gpa, "\x1B\x24\x42\x46\x7C\x4B\x5C\x1B\x28\x42!");
    defer gpa.free(iso);
    try std.testing.expectEqualStrings("日本!", iso);

    // BOM-less valid multi-byte UTF-8
    const bomless = try decodePdfTextString(gpa, "日本語");
    defer gpa.free(bomless);
    try std.testing.expectEqualStrings("日本語", bomless);

    // Single-byte PDFDocEncoding (NOT valid UTF-8) must stay PDFDocEncoding
    const pdfdoc = try decodePdfTextString(gpa, "\x80\xA0A");
    defer gpa.free(pdfdoc);
    try std.testing.expect(std.unicode.utf8ValidateSlice(pdfdoc));
    try std.testing.expectEqualStrings("•€A", pdfdoc);
}

test "Nested /ActualText emits only outer replacement per ISO 32000-1 §14.9.4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var sink = TestSink{ .allocator = std.testing.allocator };
    defer sink.deinit();
    var exec = Executor(TestSink).init(arena.allocator(), &sink);
    try exec.execute(
        "/Span << /ActualText (Outer) >> BDC /Span << /ActualText (Inner) >> BDC BT /F1 12 Tf 72 720 Td (XY) Tj ET EMC EMC",
    );
    try std.testing.expectEqualStrings("Outer", sink.glyphs.items);
}
