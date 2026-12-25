//! The glyphs on screen, drawn when first shown into equal slots of one
//! square picture. When every slot is taken, it starts again. SDL-free.
const std = @import("std");
const fonts = @import("fonts.zig");
const Face = @import("truetype.zig").Face;
const Emoji = @import("emoji.zig").Emoji;
const shapes = @import("shapes.zig");
const utf8 = @import("../core/utf8.zig");

/// Where a glyph is in the picture, and where it goes from the pen and the
/// top of the row. `color`: it keeps its colors, else the text's tints it.
pub const Glyph = struct { x: u16 = 0, y: u16 = 0, w: u16 = 0, h: u16 = 0, left: i16 = 0, top: i16 = 0, color: bool = false };

pub const Cache = struct {
    /// Width and height of the picture.
    pub const size = 2048;
    /// Pixels between slots.
    const pad = 1;
    const max_zoom = 4;
    const max_pixels = 2 * fonts.cell_width * max_zoom * fonts.row_height * max_zoom;

    glyphs: std.AutoHashMapUnmanaged(struct { u64, fonts.Kind }, Glyph) = .empty,
    used: usize = 0,
    zoom: u8 = 1,
    /// RGBA of the slot filled last, `Glyph.w` to a row.
    pixels: [max_pixels * 4]u8 = undefined,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        self.glyphs.deinit(allocator);
    }

    pub fn reset(self: *Cache, zoom: u8) void {
        self.glyphs.clearRetainingCapacity();
        self.used = 0;
        self.zoom = @min(zoom, max_zoom);
    }

    /// A slot has room for a wide character.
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

    pub fn get(self: *const Cache, placed: fonts.Pen.Placed, kind: fonts.Kind) ?Glyph {
        return self.glyphs.get(.{ placed.key, kind });
    }

    /// Draws a character into the next slot. Its pixels are now in `pixels`.
    /// Not when `full`.
    pub fn add(self: *Cache, allocator: std.mem.Allocator, placed: fonts.Pen.Placed, kind: fonts.Kind) !Glyph {
        var glyph = switch (placed.source) {
            .font => |face| self.drawOutline(face, placed.cp, kind),
            .emoji => |emoji| try self.drawEmoji(allocator, emoji, placed.sequence),
            .shape => self.drawShape(placed.cp),
        };
        const columns = size / (self.slotWidth() + pad);
        glyph.x = @intCast(self.used % columns * (self.slotWidth() + pad));
        glyph.y = @intCast(self.used / columns * (self.slotHeight() + pad));
        try self.glyphs.put(allocator, .{ placed.key, kind }, glyph);
        self.used += 1;
        return glyph;
    }

    fn drawOutline(self: *Cache, face: *const Face, cp: u21, kind: fonts.Kind) Glyph {
        const s = fonts.scale(face, kind, self.zoom, cp);
        const outline = face.glyphOf(cp);
        const box = face.box(outline, s);
        const w = @min(@as(usize, @intCast(box.x1 - box.x0)), self.slotWidth());
        const h = @min(@as(usize, @intCast(box.y1 - box.y0)), self.slotHeight());
        // Code is centered in its cells; UI text starts at the pen.
        const margin: f32 = switch (kind) {
            .code => (fonts.cellsWidth(utf8.columns(cp), self.zoom) - face.advance(outline) * s) / 2,
            .ui => 0,
        };
        const line = fonts.baseline(kind, self.zoom) - fonts.lift(face, kind, self.zoom, cp);
        const top = @as(i32, @intFromFloat(line)) + box.y0;

        var coverage: [max_pixels]u8 = undefined;
        @memset(coverage[0 .. w * h], 0);
        if (w > 0 and h > 0) face.render(outline, s, &coverage, w, h, w);
        for (coverage[0 .. w * h], 0..) |alpha, i| self.setAlpha(i, alpha);
        return .{
            .w = @intCast(w),
            .h = @intCast(h),
            .left = @intFromFloat(@round(margin + @as(f32, @floatFromInt(box.x0)))),
            .top = @intCast(std.math.clamp(top, 0, @as(i32, @intCast(self.slotHeight() - h)))),
        };
    }

    /// Fills one cell.
    fn drawShape(self: *Cache, cp: u21) Glyph {
        const w = self.slotWidth() / 2;
        const h = self.slotHeight();
        for (0..w * h) |i| self.setAlpha(i, shapes.coverage(cp, i % w, i / w, w, h));
        return .{ .w = @intCast(w), .h = @intCast(h) };
    }

    /// White, so the draw color tints it.
    fn setAlpha(self: *Cache, pixel: usize, alpha: u8) void {
        self.pixels[pixel * 4 ..][0..4].* = .{ 0xFF, 0xFF, 0xFF, alpha };
    }

    /// As high as the row and centered in two cells. A picture that cannot
    /// be read is left empty.
    fn drawEmoji(self: *Cache, allocator: std.mem.Allocator, emoji: *const Emoji, sequence: []const u8) !Glyph {
        const image = (emoji.render(allocator, sequence, @intCast(self.slotHeight())) catch null) orelse return .{};
        defer image.deinit(allocator);
        @memcpy(self.pixels[0..image.pixels.len], image.pixels);
        return .{
            .w = @intCast(image.width),
            .h = @intCast(image.height),
            .left = @intCast((self.slotWidth() - image.width) / 2),
            .top = @intCast((self.slotHeight() - image.height) / 2),
            .color = true,
        };
    }
};

const testing = std.testing;

/// Draws the first character of `text` into `cache`.
fn draw(cache: *Cache, kind: fonts.Kind, text: []const u8) !Glyph {
    var pen: fonts.Pen = .init(kind, cache.zoom, text);
    return cache.add(testing.allocator, pen.next().?, kind);
}

fn alphaSum(cache: *const Cache, glyph: Glyph) usize {
    var sum: usize = 0;
    for (0..@as(usize, glyph.w) * glyph.h) |i| sum += cache.pixels[i * 4 + 3];
    return sum;
}

test "a glyph is drawn once into its own slot, until none is left" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    cache.reset(4);
    var pen: fonts.Pen = .init(.code, 4, "AB");
    const a = pen.next().?;
    const first = try cache.add(testing.allocator, a, .code);
    try testing.expect(alphaSum(&cache, first) > 0);
    try testing.expectEqual(first, cache.get(a, .code).?);
    const second = try cache.add(testing.allocator, pen.next().?, .code);
    try testing.expect(second.x >= first.x + first.w);
    while (!cache.full()) _ = try cache.add(testing.allocator, a, .ui);
    cache.reset(1);
    try testing.expect(cache.get(a, .code) == null);
}

test "a space has no pixels, a missing character has the box" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 0), (try draw(&cache, .code, " ")).w);
    // Never assigned, so in no font.
    try testing.expect(alphaSum(&cache, try draw(&cache, .code, "\u{378}")) > 0);
}

test "glyphs sit in the row and grow with the zoom" {
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator);
    const h = try draw(&cache, .code, "H");
    try testing.expect(h.top > 0 and @as(i32, h.top) + h.h <= fonts.row_height);
    // 'g' goes below the baseline, so lower than 'H' ends.
    const g = try draw(&cache, .ui, "g");
    const cap = try draw(&cache, .ui, "H");
    try testing.expect(@as(i32, g.top) + g.h > @as(i32, cap.top) + cap.h);
    cache.reset(2);
    try testing.expect((try draw(&cache, .code, "H")).h >= 2 * h.h - 1);
}
