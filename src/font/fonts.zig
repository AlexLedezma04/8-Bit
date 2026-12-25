//! The built-in fonts: JetBrains Mono for code, Inter for the UI. At zoom 1
//! a code character is 8 pixels wide and a row is 16 high, like IntelliJ's
//! 13 pixel fonts with 1.2 line spacing. Code text keeps to that cell grid;
//! UI text moves by each character's own advance.
const std = @import("std");
const assets = @import("assets");
const Face = @import("truetype.zig").Face;
const fallback = @import("fallback.zig");
const Emoji = @import("emoji.zig").Emoji;
const shapes = @import("shapes.zig");
const utf8 = @import("../core/utf8.zig");

pub const Kind = enum { code, ui };

/// At zoom 1, in pixels.
pub const cell_width = 8;
pub const row_height = 16;
const ui_em = 13;

var faces: ?[2]Face = null;

pub fn face(kind: Kind) *const Face {
    if (faces == null) faces = .{ .init(assets.get("fonts/code").?), .init(assets.get("fonts/ui").?) };
    return &faces.?[@backingInt(kind)];
}

/// Width of `cells` cells in pixels.
pub fn cellsWidth(cells: u8, zoom: u8) f32 {
    return @floatFromInt(@as(u32, cells) * cell_width * zoom);
}

/// Font units to pixels at the size of text.
fn textScale(font: *const Face, kind: Kind, zoom: u8) f32 {
    if (kind == .code and font == face(.code)) return cellsWidth(1, zoom) / font.advance(font.glyphOf('0'));
    return font.scaleForEm(@floatFromInt(@as(u32, ui_em) * zoom));
}

/// The same for the glyph of `cp`: made smaller where a system font's would
/// not fit in its cells of code text.
pub fn scale(font: *const Face, kind: Kind, zoom: u8, cp: u21) f32 {
    const text = textScale(font, kind, zoom);
    const advance = font.advance(font.glyphOf(cp));
    if (kind == .ui or advance == 0) return text;
    return @min(text, cellsWidth(utf8.columns(cp), zoom) / advance);
}

/// Pixels a glyph made smaller goes up, to stay in the middle of the text.
pub fn lift(font: *const Face, kind: Kind, zoom: u8, cp: u21) f32 {
    const ascent, _ = font.vertical();
    const middle = ascent * 0.4;
    return @round(middle * (textScale(font, kind, zoom) - scale(font, kind, zoom, cp)));
}

/// Pixels from the top of a row to the baseline, which centers the text.
pub fn baseline(kind: Kind, zoom: u8) f32 {
    const ascent, const descent = face(kind).vertical();
    const row: f32 = @floatFromInt(row_height * @as(u32, zoom));
    return @round((row + (ascent + descent) * textScale(face(kind), kind, zoom)) / 2);
}

/// Where each character of a line goes.
pub const Pen = struct {
    kind: Kind,
    zoom: u8,
    text: []const u8,
    x: f32 = 0,

    /// Where the glyph comes from: the built-in font, a system one for a
    /// character it lacks, a color picture of an emoji, or `shapes.zig`.
    pub const Source = union(enum) { font: *const Face, emoji: *const Emoji, shape };

    /// `cp` is what to draw, `sequence` the bytes it stands for, and `key`
    /// tells them from any other.
    pub const Placed = struct { cp: u21, x: f32, source: Source, sequence: []const u8, key: u64 };

    pub fn init(kind: Kind, zoom: u8, text: []const u8) Pen {
        return .{ .kind = kind, .zoom = zoom, .text = text };
    }

    pub fn next(self: *Pen) ?Placed {
        if (self.text.len == 0) return null;
        const char = utf8.decode(self.text);
        const sequence = self.text[0..utf8.cluster(self.text)];
        self.text = self.text[sequence.len..];
        const joined = sequence.len > char.len;
        const key: u64 = if (joined) std.hash.Wyhash.hash(0, sequence) | 1 << 63 else char.cp;
        var placed: Placed = .{ .cp = char.cp, .x = @round(self.x), .source = undefined, .sequence = sequence, .key = key };
        placed.source = sourceOf(self.kind, char.cp, joined) orelse similar: {
            placed.cp = lookAlike(char.cp);
            break :similar sourceOf(self.kind, placed.cp, false) orelse .{ .font = face(self.kind) };
        };
        self.x += switch (self.kind) {
            .code => cellsWidth(utf8.clusterColumns(sequence), self.zoom),
            .ui => switch (placed.source) {
                .font => |font| font.advance(font.glyphOf(placed.cp)) * scale(font, .ui, self.zoom, placed.cp),
                .emoji => cellsWidth(2, self.zoom),
                .shape => cellsWidth(1, self.zoom),
            },
        };
        return placed;
    }
};

/// What has a glyph for `cp` in `kind` text; `joined`: it starts an emoji
/// of several characters.
fn sourceOf(kind: Kind, cp: u21, joined: bool) ?Pen.Source {
    if (joined or utf8.isEmoji(cp)) if (fallback.emoji(cp)) |font| return .{ .emoji = font };
    if (shapes.has(cp)) return .shape;
    if (face(kind).glyphOf(cp) != 0) return .{ .font = face(kind) };
    if (fallback.find(cp)) |font| return .{ .font = font };
    // The code font has symbols that the UI's lacks.
    if (face(.code).glyphOf(cp) != 0) return .{ .font = face(.code) };
    // A symbol that is text unless told otherwise.
    return if (fallback.emoji(cp)) |font| .{ .emoji = font } else null;
}

/// What is drawn for a symbol of terminal programs that no font has.
fn lookAlike(cp: u21) u21 {
    return switch (cp) {
        '⏺', '🟠'...'🟤' => '●',
        '⏹', '🟥'...'🟫' => '■',
        '⏵' => '▸',
        '⏴' => '◂',
        '⏸' => '‖',
        '✔' => '✓',
        '✘' => '✗',
        '✻', '✳', '✽', '✱' => '*',
        '✢' => '+',
        '★' => '✶',
        '✦' => '◆',
        '☐' => '□',
        '↵' => '⏎',
        '⇡' => '↑',
        '⇣' => '↓',
        else => cp,
    };
}

/// Width of a line in pixels.
pub fn width(kind: Kind, text: []const u8, zoom: u8) f32 {
    var pen: Pen = .init(kind, zoom, text);
    while (pen.next()) |_| {}
    return @round(pen.x);
}

const testing = std.testing;

test "code text keeps to the cell grid; UI text is proportional" {
    try testing.expectEqual(@as(f32, 3 * 8), width(.code, "iiW", 1));
    try testing.expectEqual(@as(f32, 3 * 16), width(.code, "iiW", 2));
    try testing.expect(width(.ui, "iii", 1) < width(.ui, "WWW", 1));
    try testing.expect(width(.ui, "Files", 2) > 1.9 * width(.ui, "Files", 1));
    try testing.expectEqual(@as(f32, 0), width(.ui, "", 1));
}

test "the code font is 8 pixels a character; text sits inside the row" {
    const font = face(.code);
    try testing.expectApproxEqAbs(@as(f32, 8), font.advance(font.glyphOf('M')) * scale(font, .code, 1, 'M'), 0.01);
    for ([_]Kind{ .code, .ui }) |kind| {
        const line = baseline(kind, 1);
        try testing.expect(line > 10 and line < 16);
        try testing.expect(baseline(kind, 2) > line);
    }
}

test "wide characters take two cells of code text" {
    try testing.expectEqual(@as(f32, 4 * 8), width(.code, "a\u{4E2D}b", 1));
}

test "a symbol without a glyph is drawn as one like it, else as the box" {
    var chars = (try std.unicode.Utf8View.init("⏺⏹⏵⏴⏸✔✘✻✳✽✱✢★✦☐↵⇡⇣🟠🟡🟢🟣🟤🟥🟦🟧🟨🟩🟪🟫")).iterator();
    while (chars.nextCodepoint()) |cp| try testing.expect(face(.code).glyphOf(lookAlike(cp)) != 0 or shapes.has(lookAlike(cp)));
    // Never assigned, so in no font.
    var pen: Pen = .init(.code, 1, "\u{378}");
    try testing.expectEqual(Pen.Source{ .font = face(.code) }, pen.next().?.source);
}

test "the code font has the symbols of prompts and programs" {
    var chars = (try std.unicode.Utf8View.init("–“”€≠≥⏎■◆○⚠✓✗✶❯➜⌘⌥⇧⌫⇥…∞√∑\u{E0A0}\u{E0A2}")).iterator();
    while (chars.nextCodepoint()) |cp| try testing.expect(sourceOf(.code, cp, false) != null);
}

test "a missing character is glyph 0, the box" {
    try testing.expectEqual(@as(u32, 0), face(.ui).glyphOf(0x1F600));
    try testing.expect(face(.code).glyphOf(0x2192) != 0);
}
