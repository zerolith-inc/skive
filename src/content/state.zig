const std = @import("std");

/// 2D affine transformation matrix `[a, b, c, d, e, f]` per ISO 32000-1 §8.3.3.
/// Row vector `[x, y, 1]` transforms as:
///   `x' = a*x + c*y + e`
///   `y' = b*x + d*y + f`
pub const Matrix = struct {
    m: [6]f64 = .{ 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 },

    pub const identity: Matrix = .{ .m = .{ 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 } };

    pub inline fn init(a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) Matrix {
        return .{ .m = .{ a, b, c, d, e, f } };
    }

    pub inline fn translation(tx: f64, ty: f64) Matrix {
        return .{ .m = .{ 1.0, 0.0, 0.0, 1.0, tx, ty } };
    }

    /// Computes `m1 * m2` (applying `m1` first, then `m2`, matching PDF premultiplication).
    pub inline fn multiply(m1: Matrix, m2: Matrix) Matrix {
        const a = m1.m;
        const b = m2.m;
        return .{ .m = .{
            a[0] * b[0] + a[1] * b[2],
            a[0] * b[1] + a[1] * b[3],
            a[2] * b[0] + a[3] * b[2],
            a[2] * b[1] + a[3] * b[3],
            a[4] * b[0] + a[5] * b[2] + b[4],
            a[4] * b[1] + a[5] * b[3] + b[5],
        } };
    }

    pub inline fn transformPoint(self: Matrix, x: f64, y: f64) [2]f64 {
        return .{
            self.m[0] * x + self.m[2] * y + self.m[4],
            self.m[1] * x + self.m[3] * y + self.m[5],
        };
    }

    pub fn transformRect(self: Matrix, r: Rect) Rect {
        const p0 = self.transformPoint(r.x0, r.y0);
        const p1 = self.transformPoint(r.x1, r.y0);
        const p2 = self.transformPoint(r.x1, r.y1);
        const p3 = self.transformPoint(r.x0, r.y1);

        return .{
            .x0 = @min(@min(p0[0], p1[0]), @min(p2[0], p3[0])),
            .y0 = @min(@min(p0[1], p1[1]), @min(p2[1], p3[1])),
            .x1 = @max(@max(p0[0], p1[0]), @max(p2[0], p3[0])),
            .y1 = @max(@max(p0[1], p1[1]), @max(p2[1], p3[1])),
        };
    }

    pub inline fn scaleX(self: Matrix) f64 {
        return @sqrt(self.m[0] * self.m[0] + self.m[1] * self.m[1]);
    }

    pub inline fn scaleY(self: Matrix) f64 {
        return @sqrt(self.m[2] * self.m[2] + self.m[3] * self.m[3]);
    }
};

/// Axis-aligned bounding rectangle `[x0, y0, x1, y1]`.
pub const Rect = struct {
    x0: f64 = 0.0,
    y0: f64 = 0.0,
    x1: f64 = 0.0,
    y1: f64 = 0.0,

    pub inline fn fromArray(arr: [4]f64) Rect {
        return .{
            .x0 = @min(arr[0], arr[2]),
            .y0 = @min(arr[1], arr[3]),
            .x1 = @max(arr[0], arr[2]),
            .y1 = @max(arr[1], arr[3]),
        };
    }

    pub inline fn toF32Array(self: Rect) [4]f32 {
        return .{
            @floatCast(self.x0),
            @floatCast(self.y0),
            @floatCast(self.x1),
            @floatCast(self.y1),
        };
    }

    pub inline fn width(self: Rect) f64 {
        return @max(0.0, self.x1 - self.x0);
    }

    pub inline fn height(self: Rect) f64 {
        return @max(0.0, self.y1 - self.y0);
    }

    pub inline fn area(self: Rect) f64 {
        return self.width() * self.height();
    }

    pub inline fn isEmpty(self: Rect) bool {
        return self.x1 <= self.x0 or self.y1 <= self.y0;
    }

    pub inline fn intersect(a: Rect, b: Rect) Rect {
        return .{
            .x0 = @max(a.x0, b.x0),
            .y0 = @max(a.y0, b.y0),
            .x1 = @min(a.x1, b.x1),
            .y1 = @min(a.y1, b.y1),
        };
    }

    pub inline fn intersects(a: Rect, b: Rect) bool {
        if (a.isEmpty()) return false;
        return !(b.x1 < a.x0 or b.x0 > a.x1 or b.y1 < a.y0 or b.y0 > a.y1);
    }

    pub inline fn extendPoint(self: *Rect, x: f64, y: f64) void {
        if (x < self.x0) self.x0 = x;
        if (y < self.y0) self.y0 = y;
        if (x > self.x1) self.x1 = x;
        if (y > self.y1) self.y1 = y;
    }

    pub inline fn extendRect(self: *Rect, other: Rect) void {
        if (other.x0 < self.x0) self.x0 = other.x0;
        if (other.y0 < self.y0) self.y0 = other.y0;
        if (other.x1 > self.x1) self.x1 = other.x1;
        if (other.y1 > self.y1) self.y1 = other.y1;
    }
};

/// Active clipping bounding box in device/page space.
pub const ClipBBox = struct {
    active: bool = false,
    rect: Rect = .{},

    pub fn intersectRect(self: *ClipBBox, r: Rect) void {
        if (!self.active) {
            self.active = true;
            self.rect = r;
        } else {
            self.rect = self.rect.intersect(r);
        }
    }

    /// Returns true when `glyph_bbox` is completely outside the active clip box.
    pub fn isClipped(self: ClipBBox, glyph_bbox: Rect) bool {
        if (!self.active) return false;
        if (self.rect.isEmpty()) return true;
        return !self.rect.intersects(glyph_bbox);
    }
};

/// Graphics state saved/restored by `q` / `Q` (ISO 32000-1 §8.4).
pub const GraphicsState = struct {
    ctm: Matrix = Matrix.identity,
    clip: ClipBBox = .{},
    char_spacing: f64 = 0.0,
    word_spacing: f64 = 0.0,
    horiz_scaling: f64 = 1.0,
    leading: f64 = 0.0,
    font_name_buf: [64]u8 = .{0} ** 64,
    font_name_len: u8 = 0,
    font_name_ext: []const u8 = &.{},
    font_size: f64 = 0.0,
    render_mode: i32 = 0,
    text_rise: f64 = 0.0,

    pub fn setFontName(self: *GraphicsState, name: []const u8) void {
        if (name.len <= self.font_name_buf.len) {
            @memcpy(self.font_name_buf[0..name.len], name);
            self.font_name_len = @intCast(name.len);
            self.font_name_ext = &.{};
        } else {
            self.font_name_len = 0;
            self.font_name_ext = name;
        }
    }

    pub fn fontName(self: *const GraphicsState) []const u8 {
        if (self.font_name_ext.len > 0) return self.font_name_ext;
        return self.font_name_buf[0..self.font_name_len];
    }
};

/// Bounded `q`/`Q` graphics state stack (depth limit 64).
pub const StateStack = struct {
    pub const max_depth: usize = 64;

    current: GraphicsState = .{},
    saved: [max_depth]GraphicsState = undefined,
    depth: usize = 0,

    pub fn push(self: *StateStack) void {
        if (self.depth < max_depth) {
            self.saved[self.depth] = self.current;
            self.depth += 1;
        }
    }

    pub fn pop(self: *StateStack) void {
        if (self.depth > 0) {
            self.depth -= 1;
            self.current = self.saved[self.depth];
        }
    }
};

/// Text object matrices (`BT`..`ET`), independent of `q`/`Q`.
pub const TextMatrices = struct {
    in_text: bool = false,
    tm: Matrix = Matrix.identity,
    tlm: Matrix = Matrix.identity,

    pub fn begin(self: *TextMatrices) void {
        self.in_text = true;
        self.tm = Matrix.identity;
        self.tlm = Matrix.identity;
    }

    pub fn end(self: *TextMatrices) void {
        self.in_text = false;
    }

    pub fn setMatrix(self: *TextMatrices, m: Matrix) void {
        self.tm = m;
        self.tlm = m;
    }

    pub fn moveLine(self: *TextMatrices, tx: f64, ty: f64) void {
        self.tlm = Matrix.multiply(Matrix.translation(tx, ty), self.tlm);
        self.tm = self.tlm;
    }

    pub fn advance(self: *TextMatrices, tx: f64, ty: f64) void {
        self.tm = Matrix.multiply(Matrix.translation(tx, ty), self.tm);
    }

    pub fn renderingMatrix(self: TextMatrices, gs: *const GraphicsState) Matrix {
        const text_params = Matrix.init(
            gs.font_size * gs.horiz_scaling,
            0.0,
            0.0,
            gs.font_size,
            0.0,
            gs.text_rise,
        );
        return Matrix.multiply(Matrix.multiply(text_params, self.tm), gs.ctm);
    }
};

/// Horizontal or vertical vector ruling segment recorded during text extraction
/// for downstream table detection (Slice 2).
pub const RuleSeg = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    is_horizontal: bool,
    stroke_only: bool = false,
};

/// Image bounding box in page space recorded on `Do` (Image XObject) and `BI`..`EI`.
pub const ImageBox = struct {
    bbox: [4]f32,
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
};

/// Lightweight current-path tracker for `ClipBBox`, `RuleSeg`, and `vector_outlined_text` triage.
pub const PathTracker = struct {
    pub const max_rules_per_path: usize = 64;

    has_points: bool = false,
    path_bbox: Rect = .{},
    has_subpath: bool = false,
    subpath_start: [2]f64 = .{ 0.0, 0.0 },
    cur_pt: [2]f64 = .{ 0.0, 0.0 },
    subpath_bbox: Rect = .{},
    subpath_rules_start: usize = 0,
    pending_clip: bool = false,
    small_closed_subpaths: u32 = 0,
    rules_buf: [max_rules_per_path]RuleSeg = undefined,
    rules_len: usize = 0,

    pub fn reset(self: *PathTracker) void {
        self.has_points = false;
        self.has_subpath = false;
        self.subpath_rules_start = 0;
        self.pending_clip = false;
        self.small_closed_subpaths = 0;
        self.rules_len = 0;
    }

    pub fn markWideSubpathStrokeOnly(self: *PathTracker) void {
        if (self.subpath_bbox.width() > 3.0 and self.subpath_bbox.height() > 3.0) {
            for (self.rules_buf[self.subpath_rules_start..self.rules_len]) |*seg| {
                seg.stroke_only = true;
            }
        }
        self.subpath_rules_start = self.rules_len;
    }

    fn recordDevPoint(self: *PathTracker, pt: [2]f64) void {
        if (!self.has_points) {
            self.path_bbox = .{ .x0 = pt[0], .y0 = pt[1], .x1 = pt[0], .y1 = pt[1] };
            self.has_points = true;
        } else {
            self.path_bbox.extendPoint(pt[0], pt[1]);
        }
        if (self.has_subpath) {
            self.subpath_bbox.extendPoint(pt[0], pt[1]);
        }
    }

    fn maybeRecordRule(self: *PathTracker, p0: [2]f64, p1: [2]f64) void {
        if (self.rules_len >= max_rules_per_path) return;
        const dx = @abs(p1[0] - p0[0]);
        const dy = @abs(p1[1] - p0[1]);
        if (dy <= 0.5 and dx >= 4.0) {
            self.rules_buf[self.rules_len] = .{
                .x0 = @floatCast(@min(p0[0], p1[0])),
                .y0 = @floatCast(p0[1]),
                .x1 = @floatCast(@max(p0[0], p1[0])),
                .y1 = @floatCast(p1[1]),
                .is_horizontal = true,
            };
            self.rules_len += 1;
        } else if (dx <= 0.5 and dy >= 4.0) {
            self.rules_buf[self.rules_len] = .{
                .x0 = @floatCast(p0[0]),
                .y0 = @floatCast(@min(p0[1], p1[1])),
                .x1 = @floatCast(p1[0]),
                .y1 = @floatCast(@max(p0[1], p1[1])),
                .is_horizontal = false,
            };
            self.rules_len += 1;
        }
    }

    pub fn moveTo(self: *PathTracker, ctm: Matrix, x: f64, y: f64) void {
        const pt = ctm.transformPoint(x, y);
        self.has_subpath = true;
        self.subpath_start = pt;
        self.cur_pt = pt;
        self.subpath_bbox = .{ .x0 = pt[0], .y0 = pt[1], .x1 = pt[0], .y1 = pt[1] };
        self.subpath_rules_start = self.rules_len;
        self.recordDevPoint(pt);
    }

    pub fn lineTo(self: *PathTracker, ctm: Matrix, x: f64, y: f64) void {
        const pt = ctm.transformPoint(x, y);
        if (self.has_subpath) {
            self.maybeRecordRule(self.cur_pt, pt);
        } else {
            self.has_subpath = true;
            self.subpath_start = pt;
            self.subpath_bbox = .{ .x0 = pt[0], .y0 = pt[1], .x1 = pt[0], .y1 = pt[1] };
            self.subpath_rules_start = self.rules_len;
        }
        self.cur_pt = pt;
        self.recordDevPoint(pt);
    }

    pub fn curveTo(self: *PathTracker, ctm: Matrix, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) void {
        const p1 = ctm.transformPoint(x1, y1);
        const p2 = ctm.transformPoint(x2, y2);
        const p3 = ctm.transformPoint(x3, y3);
        if (!self.has_subpath) {
            self.has_subpath = true;
            self.subpath_start = p1;
            self.subpath_bbox = .{ .x0 = p1[0], .y0 = p1[1], .x1 = p1[0], .y1 = p1[1] };
            self.subpath_rules_start = self.rules_len;
        }
        self.recordDevPoint(p1);
        self.recordDevPoint(p2);
        self.recordDevPoint(p3);
        self.cur_pt = p3;
    }

    pub fn closeSubpath(self: *PathTracker) void {
        if (!self.has_subpath) return;
        self.maybeRecordRule(self.cur_pt, self.subpath_start);
        self.markWideSubpathStrokeOnly();
        self.cur_pt = self.subpath_start;
        const w = self.subpath_bbox.width();
        const h = self.subpath_bbox.height();
        if (w <= 36.0 and h <= 36.0 and (w >= 0.25 or h >= 0.25)) {
            self.small_closed_subpaths +|= 1;
        }
        self.has_subpath = false;
    }

    pub fn appendRect(self: *PathTracker, ctm: Matrix, x: f64, y: f64, w: f64, h: f64) void {
        const p0 = ctm.transformPoint(x, y);
        const p1 = ctm.transformPoint(x + w, y);
        const p2 = ctm.transformPoint(x + w, y + h);
        const p3 = ctm.transformPoint(x, y + h);

        const r = Rect{
            .x0 = @min(@min(p0[0], p1[0]), @min(p2[0], p3[0])),
            .y0 = @min(@min(p0[1], p1[1]), @min(p2[1], p3[1])),
            .x1 = @max(@max(p0[0], p1[0]), @max(p2[0], p3[0])),
            .y1 = @max(@max(p0[1], p1[1]), @max(p2[1], p3[1])),
        };
        if (!self.has_points) {
            self.path_bbox = r;
            self.has_points = true;
        } else {
            self.path_bbox.extendRect(r);
        }

        const rw = r.width();
        const rh = r.height();
        // Thin filled rectangles are commonly used as table borders/rules in PDFs;
        // wide rectangles are area fills unless stroked.
        if (rh <= 3.0 and rw >= 4.0) {
            const mid_y = (r.y0 + r.y1) * 0.5;
            self.maybeRecordRule(.{ r.x0, mid_y }, .{ r.x1, mid_y });
        } else if (rw <= 3.0 and rh >= 4.0) {
            const mid_x = (r.x0 + r.x1) * 0.5;
            self.maybeRecordRule(.{ mid_x, r.y0 }, .{ mid_x, r.y1 });
        } else {
            const start_idx = self.rules_len;
            self.maybeRecordRule(p0, p1);
            self.maybeRecordRule(p1, p2);
            self.maybeRecordRule(p2, p3);
            self.maybeRecordRule(p3, p0);
            for (self.rules_buf[start_idx..self.rules_len]) |*seg| {
                seg.stroke_only = true;
            }
        }
        self.subpath_rules_start = self.rules_len;

        if (rw <= 36.0 and rh <= 36.0 and (rw >= 0.25 or rh >= 0.25)) {
            self.small_closed_subpaths +|= 1;
        }
        self.has_subpath = false;
        self.cur_pt = p0;
    }

    pub fn rules(self: *const PathTracker) []const RuleSeg {
        return self.rules_buf[0..self.rules_len];
    }
};

/// Bounded marked-content (`BMC`/`BDC`/`EMC`) stack for `/ActualText` replacement.
pub const MarkedContentStack = struct {
    pub const max_depth: usize = 64;

    pub const Frame = struct {
        has_actual_text: bool = false,
        pending_mcid: i64 = -1,
        had_inner_glyphs: bool = false,
        actual_text_utf8: []const u8 = &.{},
        emitted: bool = false,
        has_glyph_geom: bool = false,
        glyph_bbox: Rect = .{},
        origin_x: f32 = 0.0,
        origin_y: f32 = 0.0,
        end_x: f32 = 0.0,
        end_y: f32 = 0.0,
        font_size: f32 = 12.0,
        space_width: f32 = 3.0,
        writing_mode: u8 = 0,
        code: u32 = 0,
        cid: u32 = 0,
        render_mode: i32 = 0,
        any_unclipped_glyph: bool = false,
        has_graphic_bbox: bool = false,
        graphic_bbox: Rect = .{},
        any_unclipped_graphic: bool = false,
    };

    frames: [max_depth]Frame = undefined,
    depth: usize = 0,
    overflow: usize = 0,

    pub fn push(self: *MarkedContentStack, frame: Frame) void {
        if (self.depth < max_depth) {
            self.frames[self.depth] = frame;
            self.depth += 1;
        } else {
            self.overflow += 1;
        }
    }

    pub fn pop(self: *MarkedContentStack) ?Frame {
        if (self.overflow > 0) {
            self.overflow -= 1;
            return null;
        }
        if (self.depth > 0) {
            self.depth -= 1;
            return self.frames[self.depth];
        }
        return null;
    }

    /// Returns the outermost active `/ActualText` frame (ISO 32000-1 §14.9.4).
    pub fn activeActualText(self: *MarkedContentStack) ?*Frame {
        for (self.frames[0..self.depth]) |*f| {
            if (f.has_actual_text) return f;
        }
        return null;
    }

    pub fn markInnerGlyphEmitted(self: *MarkedContentStack) void {
        for (self.frames[0..self.depth]) |*f| {
            f.had_inner_glyphs = true;
        }
    }

    pub fn recordGraphicOnTrackedFrames(self: *MarkedContentStack, r: Rect, is_clipped: bool) void {
        for (self.frames[0..self.depth]) |*f| {
            if (f.has_actual_text or f.pending_mcid >= 0) {
                if (!f.has_graphic_bbox) {
                    f.graphic_bbox = r;
                    f.has_graphic_bbox = true;
                } else {
                    f.graphic_bbox.extendRect(r);
                }
                if (!is_clipped) {
                    f.any_unclipped_graphic = true;
                }
            }
        }
    }
};

test "Matrix multiplication and TextMatrices follow PDF row-vector order" {
    const scale = Matrix.init(2.0, 0.0, 0.0, 2.0, 0.0, 0.0);
    const trans = Matrix.translation(10.0, 20.0);
    // Applying trans then scale: (0,0) -> (10,20) -> (20,40)
    const composed = Matrix.multiply(trans, scale);
    const p = composed.transformPoint(0.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f64, 20.0), p[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), p[1], 1e-6);

    var tm = TextMatrices{};
    tm.begin();
    tm.moveLine(72.0, 720.0);
    tm.advance(12.0, 0.0);
    var gs = GraphicsState{ .font_size = 12.0 };
    gs.ctm = Matrix.translation(10.0, -20.0);
    const trm = tm.renderingMatrix(&gs);
    const origin = trm.transformPoint(0.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f64, 94.0), origin[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 700.0), origin[1], 1e-6);
}

test "ClipBBox intersection and culling" {
    var clip = ClipBBox{};
    try std.testing.expect(!clip.isClipped(.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 }));

    clip.intersectRect(.{ .x0 = 50, .y0 = 50, .x1 = 200, .y1 = 200 });
    try std.testing.expect(!clip.isClipped(.{ .x0 = 60, .y0 = 60, .x1 = 70, .y1 = 72 }));
    try std.testing.expect(clip.isClipped(.{ .x0 = 0, .y0 = 0, .x1 = 40, .y1 = 40 }));

    // Disjoint intersection produces empty clip that hides everything.
    clip.intersectRect(.{ .x0 = 300, .y0 = 300, .x1 = 400, .y1 = 400 });
    try std.testing.expect(clip.isClipped(.{ .x0 = 60, .y0 = 60, .x1 = 70, .y1 = 72 }));
}

test "StateStack caps depth cleanly at 64 without panicking" {
    var stack = StateStack{};
    for (0..100) |i| {
        stack.current.font_size = @floatFromInt(i);
        stack.push();
    }
    try std.testing.expectEqual(StateStack.max_depth, stack.depth);
    for (0..100) |_| {
        stack.pop();
    }
    try std.testing.expectEqual(@as(usize, 0), stack.depth);
}
