//! Glyphs of system fonts, drawn when first shown into equal slots of one
//! square picture. When every slot is taken, it starts again. SDL-free.
const std = @import("std");
const fonts = @import("fonts.zig");
const Face = @import("truetype.zig").Face;
const Glyph = @import("atlas.zig").Glyph;
const utf8 = @import("../core/utf8.zig");

pub const Cache = struct {
    /// Width and height of the picture.
    pub const size = 2048;
    /// Pixels between slots.
    const pad = 1;
    const max_zoom = 4;

    glyphs: std.AutoHashMapUnmanaged(struct { u21, fonts.Kind }, Glyph) = .empty,
    used: usize = 0,
    zoom: u8 = 1,
    /// Coverage of the slot filled last.
    coverage: [2 * fonts.cell_width * max_zoom * fonts.row_height * max_zoom]u8 = undefined,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        self.glyphs.deinit(allocator);
    }

    pub fn reset(self: *Cache, zoom: u8) void {
        self.glyphs.clearRetainingCapacity();
        self.used = 0;
        self.zoom = @min(zoom, max_zoom);
    }

    fn slotWidth(self: *const Cache) usize {
        return 2 * fonts.cell_width * @as(usize, self.zoom);
    }

    fn slotHeight(self: *const Cache) usize {
        return fonts.row_height * @as(usize, self.zoom);
    }

    /// No slot is left: draw what uses them, then `reset`.
    pub fn full(self: *const Cache) bool {
        return self.used == (size / (self.slotWidth() + pad)) * (size / (self.slotHeight() + pad));
    }

    pub fn get(self: *const Cache, cp: u21, kind: fonts.Kind) ?Glyph {
        return self.glyphs.get(.{ cp, kind });
    }

    /// Draws `cp` of `face` into the next slot, whose pixels are now in
    /// `coverage`, `glyph.w` to a row. Not when `full`.
    pub fn add(self: *Cache, allocator: std.mem.Allocator, face: *const Face, cp: u21, kind: fonts.Kind) !Glyph {
        const s = fonts.fallbackScale(face, kind, self.zoom, cp);
        const glyph = face.glyphOf(cp);
        const box = face.box(glyph, s);
        const w = @min(@as(usize, @intCast(box.x1 - box.x0)), self.slotWidth());
        const h = @min(@as(usize, @intCast(box.y1 - box.y0)), self.slotHeight());
        const columns = size / (self.slotWidth() + pad);
        // Code is centered in its cells; UI text starts at the pen.
        const left: i32 = switch (kind) {
            .code => @intFromFloat(@round((@as(f32, @floatFromInt(@as(usize, utf8.columns(cp)) * fonts.cell_width * @as(usize, self.zoom))) - face.advance(glyph) * s) / 2 + @as(f32, @floatFromInt(box.x0)))),
            .ui => box.x0,
        };
        const top = @as(i32, @intFromFloat(fonts.baseline(kind, self.zoom))) + box.y0;
        const entry: Glyph = .{
            .x = @intCast(self.used % columns * (self.slotWidth() + pad)),
            .y = @intCast(self.used / columns * (self.slotHeight() + pad)),
            .w = @intCast(w),
            .h = @intCast(h),
            .left = @intCast(left),
            .top = @intCast(std.math.clamp(top, 0, @as(i32, @intCast(self.slotHeight() - h)))),
        };
        try self.glyphs.put(allocator, .{ cp, kind }, entry);
        @memset(self.coverage[0 .. w * h], 0);
        if (w > 0 and h > 0) face.render(glyph, s, &self.coverage, w, h, w);
        self.used += 1;
        return entry;
    }
};

const testing = std.testing;

test "a glyph is drawn once into its own slot, until none is left" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    cache.reset(4);
    const face = fonts.face(.code);
    const first = try cache.add(testing.allocator, face, 'A', .code);
    var sum: usize = 0;
    for (cache.coverage[0 .. @as(usize, first.w) * first.h]) |alpha| sum += alpha;
    try testing.expect(sum > 0);
    try testing.expectEqual(first, cache.get('A', .code).?);
    const second = try cache.add(testing.allocator, face, 'B', .code);
    try testing.expect(second.x >= first.x + first.w);
    while (!cache.full()) _ = try cache.add(testing.allocator, face, @intCast(0x100 + cache.used), .ui);
    cache.reset(1);
    try testing.expectEqual(@as(?Glyph, null), cache.get('A', .code));
}
