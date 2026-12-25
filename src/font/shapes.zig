//! Characters that fill their cell, computed here so that they meet the ones
//! in the cells beside them: box lines, blocks, braille, mosaics and the
//! separators of prompts. A font draws them for a row height of its own.
const std = @import("std");

pub fn has(cp: u21) bool {
    return switch (cp) {
        0x23BA...0x23BD, 0x23BF, 0x2500...0x259F, 0x2800...0x28FF, 0xE0B0...0xE0BF, 0x1FB00...0x1FB3B, 0x1FB82...0x1FB8B => true,
        else => false,
    };
}

/// Coverage, 0 to 255, of one pixel of `cp` in a cell of `w` by `h` pixels.
pub fn coverage(cp: u21, x: usize, y: usize, w: usize, h: usize) u8 {
    // In eighths of the cell, for the blocks.
    const col = x * 8 / w;
    const row = y * 8 / h;
    return switch (cp) {
        // Scan lines: at the top, between, and at the bottom.
        0x23BA...0x23BD => full(y -% (h - w / 8) * ([_]usize{ 0, 1, 3, 4 })[cp - 0x23BA] / 4 < w / 8),
        0x23BF => coverage('└', x, y, w, h),
        0x2571 => slash(x, y, w, h),
        0x2572 => slash(w - 1 - x, y, w, h),
        0x2573 => @max(slash(x, y, w, h), slash(w - 1 - x, y, w, h)),
        0x256D => arc(1, 1, x, y, w, h),
        0x256E => arc(-1, 1, x, y, w, h),
        0x256F => arc(-1, -1, x, y, w, h),
        0x2570 => arc(1, -1, x, y, w, h),
        0x2500...0x256C, 0x2574...0x257F => full(lines(arms[cp - 0x2500], x, y, w, h) and !gap(cp, x, y, w, h)),
        0x2580 => full(row < 4),
        0x2581...0x2588 => full(row >= 0x2588 - cp),
        0x2589...0x258F => full(col < 0x2590 - cp),
        0x2590 => full(col >= 4),
        0x2591...0x2593 => @intCast(0x40 * (cp - 0x2590)),
        0x2594 => full(row < 1),
        0x2595 => full(col >= 7),
        0x2596...0x259F => mosaic(([_]u8{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 })[cp - 0x2596], 2, x, y, w, h),
        0x2800...0x28FF => braille(@intCast(cp - 0x2800), x, y, w, h),
        0xE0B0...0xE0B7 => arrow(@intCast(cp - 0xE0B0), x, y, w, h),
        0xE0B8...0xE0BF => corner(@intCast(cp - 0xE0B8), x, y, w, h),
        // Every mosaic but the empty one, the halves and the full block.
        0x1FB00...0x1FB3B => mosaic(@intCast(cp - 0x1FB00 + 1 + @as(u21, @intFromBool(cp >= 0x1FB14)) + @intFromBool(cp >= 0x1FB28)), 3, x, y, w, h),
        0x1FB82...0x1FB86 => full(row < eighths[cp - 0x1FB82]),
        0x1FB87...0x1FB8B => full(col >= 8 - eighths[cp - 0x1FB87]),
        else => 0,
    };
}

const eighths = [_]usize{ 2, 3, 5, 6, 7 };

fn full(inside: bool) u8 {
    return if (inside) 0xFF else 0;
}

/// Coverage of a pixel whose center is `distance` pixels inside an edge.
fn edge(distance: f32) u8 {
    return @intFromFloat(std.math.clamp(distance + 0.5, 0, 1) * 0xFF);
}

/// Coverage of a pixel `distance` from the middle of a light line.
fn stroke(distance: f32, w: usize) u8 {
    return edge(float(w) / 16 - @abs(distance));
}

fn float(n: usize) f32 {
    return @floatFromInt(n);
}

const Line = enum(u2) { none, light, heavy, double };

/// The lines from the center of U+2500 to U+257F: a `Line` each for up,
/// right, down and left, from the high bits. Made from the Unicode names.
const arms = [128]u8{
    0x11, 0x22, 0x44, 0x88, 0x11, 0x22, 0x44, 0x88, 0x11, 0x22, 0x44, 0x88, 0x14, 0x24, 0x18, 0x28,
    0x05, 0x06, 0x09, 0x0a, 0x50, 0x60, 0x90, 0xa0, 0x41, 0x42, 0x81, 0x82, 0x54, 0x64, 0x94, 0x58,
    0x98, 0xa4, 0x68, 0xa8, 0x45, 0x46, 0x85, 0x49, 0x89, 0x86, 0x4a, 0x8a, 0x15, 0x16, 0x25, 0x26,
    0x19, 0x1a, 0x29, 0x2a, 0x51, 0x52, 0x61, 0x62, 0x91, 0x92, 0xa1, 0xa2, 0x55, 0x56, 0x65, 0x66,
    0x95, 0x59, 0x99, 0x96, 0xa5, 0x5a, 0x69, 0xa6, 0x6a, 0x9a, 0xa9, 0xaa, 0x11, 0x22, 0x44, 0x88,
    0x33, 0xcc, 0x34, 0x1c, 0x3c, 0x07, 0x0d, 0x0f, 0x70, 0xd0, 0xf0, 0x43, 0xc1, 0xc3, 0x74, 0xdc,
    0xfc, 0x47, 0xcd, 0xcf, 0x37, 0x1d, 0x3f, 0x73, 0xd1, 0xf3, 0x77, 0xdd, 0xff, 0x14, 0x05, 0x41,
    0x50, 0x00, 0x00, 0x00, 0x01, 0x40, 0x10, 0x04, 0x02, 0x80, 0x20, 0x08, 0x21, 0x48, 0x12, 0x84,
};

/// A light line is an eighth of the cell wide. A heavy one has as much on
/// both sides, and a double one is a heavy one with a hollow middle.
fn lines(shape: u8, x: usize, y: usize, w: usize, h: usize) bool {
    const t: isize = @intCast(w / 8);
    const dx = @as(isize, @intCast(x)) - @as(isize, @intCast((w - w / 8) / 2));
    const dy = @as(isize, @intCast(y)) - @as(isize, @intCast((h - w / 8) / 2));
    // How far the pixel is along each line, and across it.
    const along = [4]isize{ t - 1 - dy, dx, dy, t - 1 - dx };
    const across = [4]isize{ dx, dy, dx, dy };
    var styles: [4]Line = undefined;
    var light: usize = 0;
    var double: usize = 0;
    for (&styles, 0..) |*style, i| {
        style.* = @fromBackingInt(@as(u2, @truncate(shape >> @intCast(6 - 2 * i))));
        light += @intFromBool(style.* == .light);
        double += @intFromBool(style.* == .double);
    }
    // Hollow middles join, unless light lines cross or end them.
    const start: isize = if (double >= 2 and light < 2) 0 else t;
    var ink = false;
    for (styles, along, across) |style, a, b| switch (style) {
        .none => {},
        .light => ink = ink or (a >= 0 and b >= 0 and b < t),
        .heavy => ink = ink or (a >= -t and b >= -t and b < 2 * t),
        .double => {
            if (a >= start and b >= 0 and b < t) return false;
            ink = ink or (a >= start - t and b >= -t and b < 2 * t);
        },
    };
    return ink;
}

/// The pixel is between two dashes of a dashed line.
fn gap(cp: u21, x: usize, y: usize, w: usize, h: usize) bool {
    const dashes: usize = switch (cp) {
        0x2504...0x2507 => 3,
        0x2508...0x250B => 4,
        0x254C...0x254F => 2,
        else => return false,
    };
    const at, const len = if (cp & 2 == 0) .{ x, w } else .{ y, h };
    return (at + w / 8) * dashes / len != at * dashes / len;
}

/// Two columns of `rows` blocks; the bits of `mask` go right, then down.
fn mosaic(mask: u8, rows: usize, x: usize, y: usize, w: usize, h: usize) u8 {
    return full(mask >> @intCast(y * rows / h * 2 + x * 2 / w) & 1 != 0);
}

/// Two columns of four dots. The last row came later, so its bits are last.
fn braille(dots: u8, x: usize, y: usize, w: usize, h: usize) u8 {
    const col = x * 2 / w;
    const row = y * 4 / h;
    const bit = if (row == 3) 6 + col else col * 3 + row;
    const left = x % (w / 2);
    const top = y % (h / 4);
    const inside = left >= w / 8 and left < w * 3 / 8 and top >= h / 16 and top < h * 3 / 16;
    return full(inside and dots >> @intCast(bit) & 1 != 0);
}

/// A line from the bottom left to the top right corner.
fn slash(x: usize, y: usize, w: usize, h: usize) u8 {
    return stroke(underSlash(x, y, w, h), w);
}

/// How far the pixel is below that line.
fn underSlash(x: usize, y: usize, w: usize, h: usize) f32 {
    const across = (float(x) + 0.5) / float(w) + (float(y) + 0.5) / float(h) - 1;
    return across / std.math.hypot(1 / float(w), 1 / float(h));
}

/// The round corner of two light lines: one goes right (1) or left (-1),
/// the other down (1) or up (-1).
fn arc(right: f32, down: f32, x: usize, y: usize, w: usize, h: usize) u8 {
    const radius = float(w) / 2;
    const dx = right * (float(x) + 0.5 - float(w / 8) / 2 - float((w - w / 8) / 2));
    const dy = down * (float(y) + 0.5 - float(w / 8) / 2 - float((h - w / 8) / 2));
    if (dx >= radius) return stroke(dy, w);
    if (dy >= radius) return stroke(dx, w);
    return stroke(radius - std.math.hypot(dx - radius, dy - radius), w);
}

/// A separator that points right. Bit 0: only its line; 1: it points left;
/// 2: it is round.
fn arrow(shape: u3, x: usize, y: usize, w: usize, h: usize) u8 {
    const dx = float(if (shape & 2 == 0) x else w - 1 - x) + 0.5;
    const dy = @abs(float(y) + 0.5 - float(h) / 2);
    const inside = if (shape & 4 != 0)
        float(w) - std.math.hypot(dx, dy)
    else
        (1 - dx / float(w) - dy / (float(h) / 2)) / std.math.hypot(1 / float(w), 2 / float(h));
    return if (shape & 1 == 0) edge(inside) else stroke(inside - float(w) / 16, w);
}

/// A triangle in the bottom left corner. Bit 0: only its line; 1: it is in
/// the right corner; 2: it is at the top.
fn corner(shape: u3, x: usize, y: usize, w: usize, h: usize) u8 {
    const inside = underSlash(if (shape & 2 == 0) w - 1 - x else x, if (shape & 4 == 0) y else h - 1 - y, w, h);
    return if (shape & 1 == 0) edge(inside) else stroke(inside, w);
}

const testing = std.testing;

/// Compares rows of a character, from `first`, in a cell of 8 by 16.
fn expectShape(cp: u21, first: usize, rows: []const []const u8) !void {
    for (rows, first..) |expected, y| {
        var row: [8]u8 = undefined;
        for (&row, 0..) |*pixel, x| pixel.* = if (coverage(cp, x, y, 8, 16) >= 0x80) '#' else '.';
        try testing.expectEqualStrings(expected, &row);
    }
}

test "box lines meet at the center" {
    try expectShape('└', 6, &.{ "...#....", "...#####", "........" });
    try expectShape('┏', 5, &.{ "........", "..######", "..######", "..######", "..###..." });
    try expectShape('╔', 5, &.{ "........", "..######", "..#.....", "..#.####", "..#.#..." });
    try expectShape('╬', 5, &.{ "..#.#...", "###.####", "........", "###.####", "..#.#..." });
    try expectShape('╪', 5, &.{ "...#....", "########", "...#....", "########", "...#...." });
    try expectShape('╟', 6, &.{ "..#.#...", "..#.####", "..#.#..." });
    try expectShape('╒', 5, &.{ "........", "...#####", "...#....", "...#####", "...#...." });
}

test "round corners end where the square ones do" {
    for ([_][2]u21{ .{ '╭', '┌' }, .{ '╮', '┐' }, .{ '╯', '┘' }, .{ '╰', '└' } }) |pair| {
        for (0..16) |y| for (0..8) |x| {
            if (y > 0 and y < 15 and x > 0 and x < 7) continue;
            try testing.expectEqual(coverage(pair[1], x, y, 8, 16) >= 0x80, coverage(pair[0], x, y, 8, 16) >= 0x80);
        };
    }
}

test "dashes have gaps" {
    try expectShape('┄', 6, &.{ "........", "##.##.#.", "........" });
    try expectShape('╌', 6, &.{ "........", "###.###.", "........" });
}

test "blocks, mosaics and braille fill their part of the cell" {
    try expectShape('▂', 11, &.{ "........", "########" });
    try expectShape('▎', 0, &.{"##......"});
    try expectShape('▛', 7, &.{ "########", "####...." });
    try expectShape('\u{1FB8B}', 0, &.{".#######"});
    // The first mosaic, the two around the left half, and the last.
    try expectShape('\u{1FB00}', 5, &.{ "####....", "........" });
    try expectShape('\u{1FB13}', 5, &.{ "........", "####....", "####....", "####....", "####....", "####...." });
    try expectShape('\u{1FB14}', 5, &.{ "....####", "####...." });
    try expectShape('\u{1FB3B}', 5, &.{ "....####", "########" });
    try expectShape('⠙', 0, &.{ "........", ".##..##.", ".##..##.", "........", "........", ".....##.", ".....##.", "........", "........" });
}

test "separators touch both edges of the row" {
    try testing.expect(coverage(0xE0B0, 0, 0, 8, 16) > 0 and coverage(0xE0B0, 0, 15, 8, 16) > 0);
    try testing.expect(coverage(0xE0B0, 7, 0, 8, 16) == 0 and coverage(0xE0B0, 7, 8, 8, 16) > 0);
    for (0..16) |y| for (0..8) |x| {
        try testing.expectEqual(coverage(0xE0B0, x, y, 8, 16), coverage(0xE0B2, 7 - x, y, 8, 16));
        try testing.expectEqual(coverage(0xE0B8, x, y, 8, 16), coverage(0xE0BE, 7 - x, 15 - y, 8, 16));
    };
}

test "every shape has ink, at every zoom" {
    for (0..0x20000) |n| {
        const cp: u21 = @intCast(n);
        // The braille blank has none.
        if (!has(cp) or cp == 0x2800) continue;
        for (1..5) |zoom| {
            var sum: usize = 0;
            for (0..16 * zoom) |y| for (0..8 * zoom) |x| {
                sum += coverage(cp, x, y, 8 * zoom, 16 * zoom);
            };
            try testing.expect(sum > 0);
        }
    }
}
