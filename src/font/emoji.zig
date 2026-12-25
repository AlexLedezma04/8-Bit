//! A color emoji font: PNG pictures (CBDT, as Noto Color Emoji, or sbix, as
//! Apple Color Emoji) or colored layers of outlines (COLR version 0, as
//! Segoe UI Emoji). stb reads none, so the tables are read here. SDL-free.
const std = @import("std");
const png = @import("../platform/png.zig");
const Face = @import("truetype.zig").Face;
const utf8 = @import("../core/utf8.zig");

pub const Emoji = struct {
    bytes: []const u8,
    /// The groups of the cmap table that says which glyph a character is.
    groups: []const u8,
    kind: union(enum) {
        pictures: struct { index: usize, data: usize },
        /// Where the sbix table starts.
        sized: usize,
        layers: struct { colr: usize, cpal: usize, face: Face },
    },

    /// Null when `bytes` is not a color font read here. They must outlive it.
    pub fn init(bytes: []const u8) ?Emoji {
        const cmap = table(bytes, "cmap") orelse return null;
        const groups = for (0..int(u16, bytes, cmap + 2) orelse return null) |i| {
            const sub = cmap + (int(u32, bytes, cmap + 8 + 8 * i) orelse return null);
            // Format 12 maps every character, beyond 0xFFFF too.
            if (int(u16, bytes, sub) != 12) continue;
            const count = int(u32, bytes, sub + 12) orelse return null;
            if (sub + 16 + 12 * @as(usize, count) > bytes.len) return null;
            break bytes[sub + 16 ..][0 .. 12 * count];
        } else return null;
        if (table(bytes, "CBLC")) |index| {
            const data = table(bytes, "CBDT") orelse return null;
            return .{ .bytes = bytes, .groups = groups, .kind = .{ .pictures = .{ .index = index, .data = data } } };
        }
        if (table(bytes, "sbix")) |sbix| return .{ .bytes = bytes, .groups = groups, .kind = .{ .sized = sbix } };
        const colr = table(bytes, "COLR") orelse return null;
        const cpal = table(bytes, "CPAL") orelse return null;
        const face = Face.load(bytes, 0) orelse return null;
        return .{ .bytes = bytes, .groups = groups, .kind = .{ .layers = .{ .colr = colr, .cpal = cpal, .face = face } } };
    }

    /// Glyph index of `cp`, or 0.
    pub fn glyphOf(self: *const Emoji, cp: u21) u32 {
        var low: usize = 0;
        var high = self.groups.len / 12;
        while (low < high) {
            const mid = (low + high) / 2;
            const group = self.groups[12 * mid ..][0..12];
            const first = std.mem.readInt(u32, group[0..4], .big);
            if (cp < first) {
                high = mid;
            } else if (cp > std.mem.readInt(u32, group[4..8], .big)) {
                low = mid + 1;
            } else return std.mem.readInt(u32, group[8..12], .big) +% (cp - first);
        }
        return 0;
    }

    /// The glyph of an emoji of one or several characters, or 0. Without a
    /// picture of them together, it is the first one's.
    fn glyphFor(self: *const Emoji, sequence: []const u8) u16 {
        // Fonts differ: some list the variation selector, most leave it out.
        for ([_]bool{ false, true }) |selector| {
            var glyphs: [16]u16 = undefined;
            var count: usize = 0;
            var at: usize = 0;
            while (at < sequence.len and count < glyphs.len) {
                const char = utf8.decode(sequence[at..]);
                at += char.len;
                if (char.cp == 0xFE0F and !selector) continue;
                glyphs[count] = std.math.cast(u16, self.glyphOf(char.cp)) orelse 0;
                count += 1;
            }
            if (count == 1) return glyphs[0];
            if (self.ligature(glyphs[0..count])) |found| return found;
        }
        return std.math.cast(u16, self.glyphOf(utf8.decode(sequence).cp)) orelse 0;
    }

    /// The one glyph the GSUB table puts for `glyphs`.
    fn ligature(self: *const Emoji, glyphs: []const u16) ?u16 {
        const b = self.bytes;
        const gsub = table(b, "GSUB") orelse return null;
        const lookups = gsub + (int(u16, b, gsub + 8) orelse return null);
        for (0..int(u16, b, lookups) orelse return null) |i| {
            const lookup = lookups + (int(u16, b, lookups + 2 + 2 * i) orelse return null);
            const kind = int(u16, b, lookup) orelse return null;
            for (0..int(u16, b, lookup + 4) orelse return null) |j| {
                var sub = lookup + (int(u16, b, lookup + 6 + 2 * j) orelse return null);
                // 7 points to a table too far for a 16 bit offset.
                if (kind == 7) {
                    if (int(u16, b, sub + 2) != 4) continue;
                    sub += int(u32, b, sub + 4) orelse return null;
                } else if (kind != 4) continue;
                const set_index = covered(b, sub + (int(u16, b, sub + 2) orelse return null), glyphs[0]) orelse continue;
                const set = sub + (int(u16, b, sub + 6 + 2 * set_index) orelse return null);
                next: for (0..int(u16, b, set) orelse return null) |k| {
                    const rule = set + (int(u16, b, set + 2 + 2 * k) orelse return null);
                    if (int(u16, b, rule + 2) != @as(u16, @intCast(glyphs.len))) continue;
                    for (glyphs[1..], 0..) |glyph, n| if (int(u16, b, rule + 4 + 2 * n) != glyph) continue :next;
                    return int(u16, b, rule);
                }
            }
        }
        return null;
    }

    /// Where `glyph` is in a coverage table.
    fn covered(b: []const u8, at: usize, glyph: u16) ?usize {
        const format = int(u16, b, at) orelse return null;
        for (0..int(u16, b, at + 2) orelse return null) |i| {
            if (format == 1) {
                if (int(u16, b, at + 4 + 2 * i) == glyph) return i;
            } else {
                const first = int(u16, b, at + 4 + 6 * i) orelse return null;
                const last = int(u16, b, at + 6 + 6 * i) orelse return null;
                if (glyph >= first and glyph <= last) return @as(usize, int(u16, b, at + 8 + 6 * i) orelse return null) + glyph - first;
            }
        }
        return null;
    }

    /// The emoji as RGBA, at most `size` pixels wide and high. Null when the
    /// font has no color picture of it.
    pub fn render(self: *const Emoji, allocator: std.mem.Allocator, sequence: []const u8, size: u32) !?png.Image {
        const glyph = self.glyphFor(sequence);
        if (glyph == 0) return null;
        switch (self.kind) {
            .pictures => |at| return shrunk(allocator, self.picture(at.index, at.data, glyph) orelse return null, size),
            .sized => |sbix| return shrunk(allocator, self.largest(sbix, glyph) orelse return null, size),
            .layers => |at| return self.compose(allocator, at.colr, at.cpal, &at.face, glyph, size),
        }
    }

    /// A PNG file at most `size` pixels wide and high.
    fn shrunk(allocator: std.mem.Allocator, file: []const u8, size: u32) !?png.Image {
        const full = try png.decode(allocator, file);
        defer full.deinit(allocator);
        const longest = @max(full.width, full.height);
        if (longest == 0) return null;
        return try full.shrink(allocator, @max(1, full.width * size / longest), @max(1, full.height * size / longest));
    }

    /// The PNG file of `glyph` in the last set of an sbix table, the largest.
    fn largest(self: *const Emoji, sbix: usize, glyph: u16) ?[]const u8 {
        const b = self.bytes;
        const sets = int(u32, b, sbix + 4) orelse return null;
        const set = sbix + (int(u32, b, sbix + 4 + 4 * @as(usize, sets)) orelse return null);
        const start = set + (int(u32, b, set + 4 + 4 * @as(usize, glyph)) orelse return null);
        const end = set + (int(u32, b, set + 8 + 4 * @as(usize, glyph)) orelse return null);
        // Four bytes of position, then the kind of picture.
        if (start + 8 > end or end > b.len or !std.mem.eql(u8, b[start + 4 ..][0..4], "png ")) return null;
        return b[start + 8 .. end];
    }

    /// The PNG file of `glyph`, from the first set of sizes. Reads index
    /// format 1 and image format 17, which Noto Color Emoji uses.
    fn picture(self: *const Emoji, index: usize, data: usize, glyph: u16) ?[]const u8 {
        const b = self.bytes;
        const array = index + (int(u32, b, index + 8) orelse return null);
        for (0..int(u32, b, index + 16) orelse return null) |i| {
            const first = int(u16, b, array + 8 * i) orelse return null;
            const last = int(u16, b, array + 8 * i + 2) orelse return null;
            if (glyph < first or glyph > last) continue;
            const sub = array + (int(u32, b, array + 8 * i + 4) orelse return null);
            if (int(u16, b, sub) != 1 or int(u16, b, sub + 2) != 17) return null;
            const base = data + (int(u32, b, sub + 4) orelse return null);
            const offset = int(u32, b, sub + 8 + 4 * @as(usize, glyph - first)) orelse return null;
            const next = int(u32, b, sub + 12 + 4 * @as(usize, glyph - first)) orelse return null;
            if (next <= offset) return null;
            // Five bytes of metrics, then the length of the PNG.
            const len = int(u32, b, base + offset + 5) orelse return null;
            const start = base + offset + 9;
            return if (start + len <= b.len) b[start..][0..len] else null;
        }
        return null;
    }

    /// Draws the layers of `glyph`, each in its color, over each other.
    fn compose(self: *const Emoji, allocator: std.mem.Allocator, colr: usize, cpal: usize, face: *const Face, glyph: u16, size: u32) !?png.Image {
        const b = self.bytes;
        const bases = colr + (int(u32, b, colr + 4) orelse return null);
        const layers = colr + (int(u32, b, colr + 8) orelse return null);
        const first, const count = for (0..int(u16, b, colr + 2) orelse return null) |i| {
            if (int(u16, b, bases + 6 * i) != glyph) continue;
            break .{ int(u16, b, bases + 6 * i + 2) orelse return null, int(u16, b, bases + 6 * i + 4) orelse return null };
        } else return null;
        const colors = cpal + (int(u32, b, cpal + 8) orelse return null);

        // An em square, from the descent up, fills the picture.
        const s = face.scaleForEm(@floatFromInt(size));
        const baseline: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(size)) * 0.82));
        const pixels = try allocator.alloc(u8, @as(usize, size) * size * 4);
        errdefer allocator.free(pixels);
        @memset(pixels, 0);
        const coverage = try allocator.alloc(u8, @as(usize, size) * size);
        defer allocator.free(coverage);
        for (first..@as(usize, first) + count) |i| {
            const layer = int(u16, b, layers + 4 * i) orelse break;
            const entry = int(u16, b, layers + 4 * i + 2) orelse break;
            // Blue, green, red, alpha. Entry 0xFFFF is the text's color.
            var color = [4]u8{ 0xD0, 0xD0, 0xD0, 0xFF };
            if (entry != 0xFFFF) {
                const at = colors + 4 * @as(usize, entry);
                if (at + 4 <= b.len) color = b[at..][0..4].*;
            }
            const box = face.box(layer, s);
            const w: usize = @intCast(@max(0, @min(box.x1 - box.x0, @as(i32, @intCast(size)))));
            const h: usize = @intCast(@max(0, @min(box.y1 - box.y0, @as(i32, @intCast(size)))));
            if (w == 0 or h == 0) continue;
            @memset(coverage[0 .. w * h], 0);
            face.render(layer, s, coverage, w, h, w);
            for (0..h) |dy| for (0..w) |dx| {
                const x = box.x0 + @as(i32, @intCast(dx));
                const y = baseline + box.y0 + @as(i32, @intCast(dy));
                if (x < 0 or y < 0 or x >= size or y >= size) continue;
                const alpha = @as(u32, coverage[dy * w + dx]) * color[3] / 255;
                if (alpha == 0) continue;
                const out = pixels[(@as(usize, @intCast(y)) * size + @as(usize, @intCast(x))) * 4 ..][0..4];
                const below = @as(u32, out[3]) * (255 - alpha) / 255;
                const total = alpha + below;
                for (0..3) |c| out[c] = @intCast((color[2 - c] * alpha + out[c] * below) / total);
                out[3] = @intCast(total);
            };
        }
        return .{ .width = size, .height = size, .pixels = pixels };
    }

    /// Where a table of the font starts; of a file with several, the first.
    fn table(bytes: []const u8, tag: *const [4]u8) ?usize {
        const font: usize = if (std.mem.startsWith(u8, bytes, "ttcf")) int(u32, bytes, 12) orelse return null else 0;
        for (0..int(u16, bytes, font + 4) orelse return null) |i| {
            const at = font + 12 + 16 * i;
            if (at + 16 > bytes.len) return null;
            if (std.mem.eql(u8, bytes[at..][0..4], tag)) return @as(usize, int(u32, bytes, at + 8) orelse return null);
        }
        return null;
    }

    /// A big-endian number, or null past the end.
    fn int(comptime T: type, bytes: []const u8, at: usize) ?T {
        if (at + @sizeOf(T) > bytes.len) return null;
        return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .big);
    }
};

const testing = std.testing;

test "a font without color tables is no emoji font" {
    try testing.expectEqual(@as(?Emoji, null), Emoji.init(@import("assets").get("fonts/code").?));
    try testing.expectEqual(@as(?Emoji, null), Emoji.init("not a font"));
}

test "layers are drawn in their colors" {
    // COLR and CPAL made here, over the outlines of the code font: the
    // glyph of 'o' is a red 'H', then a blue '-'.
    const code = @import("assets").get("fonts/code").?;
    const face = Face.load(code, 0).?;
    const glyph = struct {
        fn of(f: *const Face, cp: u21) [2]u8 {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, @intCast(f.glyphOf(cp)), .big);
            return bytes;
        }
    }.of;
    const colr = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 14, 0, 0, 0, 20, 0, 2 } ++ glyph(&face, 'o') ++ [_]u8{ 0, 0, 0, 2 } ++
        glyph(&face, 'H') ++ [_]u8{ 0, 0 } ++ glyph(&face, '-') ++ [_]u8{ 0, 1 };
    const cpal = [_]u8{ 0, 0, 0, 2, 0, 1, 0, 2, 0, 0, 0, 14, 0, 0 } ++ [_]u8{ 0, 0, 255, 255, 255, 0, 0, 255 };
    const bytes = try std.mem.concat(testing.allocator, u8, &.{ code, &colr, &cpal });
    defer testing.allocator.free(bytes);
    var group: [12]u8 = undefined;
    std.mem.writeInt(u32, group[0..4], 0x1F600, .big);
    std.mem.writeInt(u32, group[4..8], 0x1F600, .big);
    std.mem.writeInt(u32, group[8..12], face.glyphOf('o'), .big);
    const font: Emoji = .{ .bytes = bytes, .groups = &group, .kind = .{ .layers = .{ .colr = code.len, .cpal = code.len + colr.len, .face = face } } };
    const image = (try font.render(testing.allocator, "\u{1F600}", 32)).?;
    defer image.deinit(testing.allocator);
    var red: usize = 0;
    var blue: usize = 0;
    var i: usize = 0;
    while (i < image.pixels.len) : (i += 4) {
        const pixel = image.pixels[i..][0..4];
        if (pixel[3] == 255 and pixel[0] == 255 and pixel[2] == 0) red += 1;
        if (pixel[3] == 255 and pixel[2] == 255 and pixel[0] == 0) blue += 1;
    }
    try testing.expect(red > 0 and blue > 0);
    try testing.expect(try font.render(testing.allocator, "a", 32) == null);
}
