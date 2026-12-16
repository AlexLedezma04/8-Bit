//! Glyphs of system fonts and color emoji, drawn when first shown into equal
//! slots of one square picture. When every slot is taken, it starts again. SDL-free.
const std = @import("std");
const fonts = @import("fonts.zig");
const Face = @import("truetype.zig").Face;
const Image = @import("../platform/png.zig").Image;
const Glyph = @import("atlas.zig").Glyph;
const utf8 = @import("../core/utf8.zig");

pub const Cache = struct {
    /// `color`: the picture keeps its colors, else the text's color tints it.
    pub const Entry = struct { glyph: Glyph, color: bool };

    /// Width and height of the picture.
    pub const size = 2048;
    /// Pixels between slots.
    const pad = 1;
    const max_zoom = 4;

    glyphs: std.AutoHashMapUnmanaged(struct { u64, fonts.Kind }, Entry) = .empty,
    used: usize = 0,
    zoom: u8 = 1,
    /// RGBA of the slot filled last.
    pixels: [2 * fonts.cell_width * max_zoom * fonts.row_height * max_zoom * 4]u8 = undefined,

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

    pub fn get(self: *const Cache, key: u64, kind: fonts.Kind) ?Entry {
        return self.glyphs.get(.{ key, kind });
    }

    /// Draws `cp` of `face` into the next slot, whose pixels are now in
    /// `pixels`, `glyph.w` to a row. Not when `full`.
    pub fn add(self: *Cache, allocator: std.mem.Allocator, face: *const Face, cp: u21, kind: fonts.Kind) !Glyph {
        const s = fonts.fallbackScale(face, kind, self.zoom, cp);
        const glyph = face.glyphOf(cp);
        const box = face.box(glyph, s);
        const w = @min(@as(usize, @intCast(box.x1 - box.x0)), self.slotWidth());
        const h = @min(@as(usize, @intCast(box.y1 - box.y0)), self.slotHeight());
        // Code is centered in its cells; UI text starts at the pen.
        const left: i32 = switch (kind) {
            .code => @intFromFloat(@round((@as(f32, @floatFromInt(@as(usize, utf8.columns(cp)) * fonts.cell_width * @as(usize, self.zoom))) - face.advance(glyph) * s) / 2 + @as(f32, @floatFromInt(box.x0)))),
            .ui => box.x0,
        };
        const top = @as(i32, @intFromFloat(fonts.baseline(kind, self.zoom))) + box.y0;
        const entry = try self.take(allocator, cp, kind, w, h, left, std.math.clamp(top, 0, @as(i32, @intCast(self.slotHeight() - h))), false);

        var coverage: [2 * fonts.cell_width * max_zoom * fonts.row_height * max_zoom]u8 = undefined;
        @memset(coverage[0 .. w * h], 0);
        if (w > 0 and h > 0) face.render(glyph, s, &coverage, w, h, w);
        for (coverage[0 .. w * h], 0..) |alpha, i| self.pixels[i * 4 ..][0..4].* = .{ 0xFF, 0xFF, 0xFF, alpha };
        return entry.glyph;
    }

    /// The pixels an emoji is drawn at: as high as a row.
    pub fn emojiSize(self: *const Cache) u32 {
        return @intCast(self.slotHeight());
    }

    /// Puts a color picture, at most `emojiSize` wide and high, into the next
    /// slot, centered in two cells. Not when `full`.
    pub fn addColor(self: *Cache, allocator: std.mem.Allocator, image: Image, key: u64, kind: fonts.Kind) !Glyph {
        const w = @min(image.width, self.slotWidth());
        const h = @min(image.height, self.slotHeight());
        const left: i32 = @intCast((self.slotWidth() - w) / 2);
        const entry = try self.take(allocator, key, kind, w, h, left, @intCast((self.slotHeight() - h) / 2), true);
        for (0..h) |y| @memcpy(self.pixels[y * w * 4 ..][0 .. w * 4], image.pixels[y * image.width * 4 ..][0 .. w * 4]);
        return entry.glyph;
    }

    fn take(self: *Cache, allocator: std.mem.Allocator, key: u64, kind: fonts.Kind, w: usize, h: usize, left: i32, top: i32, color: bool) !Entry {
        const columns = size / (self.slotWidth() + pad);
        const entry: Entry = .{ .color = color, .glyph = .{
            .x = @intCast(self.used % columns * (self.slotWidth() + pad)),
            .y = @intCast(self.used / columns * (self.slotHeight() + pad)),
            .w = @intCast(w),
            .h = @intCast(h),
            .left = @intCast(left),
            .top = @intCast(top),
        } };
        try self.glyphs.put(allocator, .{ key, kind }, entry);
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
    for (0..@as(usize, first.w) * first.h) |i| sum += cache.pixels[i * 4 + 3];
    try testing.expect(sum > 0);
    try testing.expectEqual(first, cache.get('A', .code).?.glyph);
    const second = try cache.add(testing.allocator, face, 'B', .code);
    try testing.expect(second.x >= first.x + first.w);
    while (!cache.full()) _ = try cache.add(testing.allocator, face, @intCast(0x100 + cache.used), .ui);
    cache.reset(1);
    try testing.expect(cache.get('A', .code) == null);
}
