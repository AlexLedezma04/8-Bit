//! Fonts installed on the system, for characters the built-in ones lack.
//! Linux asks fontconfig, loaded when first needed; Windows and macOS have
//! fixed files.
//! Used by the drawing thread only. SDL-free.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../platform/fs.zig");
const Face = @import("truetype.zig").Face;
const Emoji = @import("emoji.zig").Emoji;

const allocator = std.heap.c_allocator;

/// The answer for each character asked before.
var known: std.AutoHashMapUnmanaged(u21, ?*const Face) = .empty;
/// The fonts read so far. They stay until the program ends.
var loaded: std.ArrayList(struct { path: []const u8, index: c_int, face: *const Face }) = .empty;

/// A system font with a glyph for `cp`, or null.
pub fn find(cp: u21) ?*const Face {
    // ASCII, Latin-1 and control characters are the built-in fonts' business.
    if (cp < 0x100) return null;
    if (known.get(cp)) |face| return face;
    const face = for (loaded.items) |font| {
        if (font.face.glyphOf(cp) != 0) break font.face;
    } else if (fixed) |files| inFixed(files, cp) else fontconfig(cp);
    known.put(allocator, cp, face) catch {};
    return face;
}

/// The system's color emoji font, if it has `cp`.
pub fn emoji(cp: u21) ?*const Emoji {
    if (!emoji_tried) {
        emoji_tried = true;
        emoji_font = if (fixed) |files| readEmoji(files.folder ++ files.emoji) else fontconfigEmoji();
    }
    const font = if (emoji_font) |*found| found else return null;
    return if (font.glyphOf(cp) != 0) font else null;
}

var emoji_font: ?Emoji = null;
var emoji_tried = false;

fn readEmoji(path: []const u8) ?Emoji {
    return Emoji.init(fs.map(std.Io.Threaded.global_single_threaded.io(), path) catch return null);
}

/// Reads font `index` of the file, if it has `cp`.
fn load(path: []const u8, index: c_int, cp: u21) ?*const Face {
    for (loaded.items) |font| {
        if (font.index == index and std.mem.eql(u8, font.path, path)) return null;
    }
    const bytes = fs.map(std.Io.Threaded.global_single_threaded.io(), path) catch return null;
    const face = allocator.create(Face) catch return null;
    face.* = Face.load(bytes, index) orelse {
        allocator.destroy(face);
        return null;
    };
    const name = allocator.dupe(u8, path) catch return null;
    loaded.append(allocator, .{ .path = name, .index = index, .face = face }) catch return null;
    return if (face.glyphOf(cp) != 0) face else null;
}

/// The fonts of a system that has the same ones everywhere, best first.
const Fixed = struct { folder: []const u8, emoji: []const u8, text: []const []const u8 };

const fixed: ?Fixed = switch (builtin.os.tag) {
    .windows => .{
        .folder = "C:\\Windows\\Fonts\\",
        .emoji = "seguiemj.ttf",
        .text = &.{ "consola.ttf", "segoeui.ttf", "msyh.ttc", "YuGothM.ttc", "msgothic.ttc", "malgun.ttf", "seguisym.ttf" },
    },
    .macos => .{
        .folder = "/System/Library/Fonts/",
        .emoji = "Apple Color Emoji.ttc",
        .text = &.{ "Menlo.ttc", "Hiragino Sans GB.ttc", "AppleSDGothicNeo.ttc", "Apple Symbols.ttf", "Supplemental/Arial Unicode.ttf" },
    },
    else => null,
};

fn inFixed(comptime files: Fixed, cp: u21) ?*const Face {
    inline for (files.text) |file| if (load(files.folder ++ file, 0, cp)) |face| return face;
    return null;
}

/// The part of the fontconfig API used here, named as in C.
const Fontconfig = struct {
    FcPatternCreate: *const fn () callconv(.c) ?*anyopaque,
    FcPatternDestroy: *const fn (*anyopaque) callconv(.c) void,
    FcPatternAddString: *const fn (*anyopaque, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    FcPatternAddBool: *const fn (*anyopaque, [*:0]const u8, c_int) callconv(.c) c_int,
    FcPatternAddCharSet: *const fn (*anyopaque, [*:0]const u8, *anyopaque) callconv(.c) c_int,
    FcPatternGetString: *const fn (*anyopaque, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int,
    FcPatternGetInteger: *const fn (*anyopaque, [*:0]const u8, c_int, *c_int) callconv(.c) c_int,
    FcCharSetCreate: *const fn () callconv(.c) ?*anyopaque,
    FcCharSetAddChar: *const fn (*anyopaque, u32) callconv(.c) c_int,
    FcCharSetDestroy: *const fn (*anyopaque) callconv(.c) void,
    FcConfigSubstitute: *const fn (?*anyopaque, *anyopaque, c_int) callconv(.c) c_int,
    FcDefaultSubstitute: *const fn (*anyopaque) callconv(.c) void,
    FcFontMatch: *const fn (?*anyopaque, *anyopaque, *c_int) callconv(.c) ?*anyopaque,

    var state: ?Fontconfig = null;
    var tried = false;

    fn get() ?*const Fontconfig {
        if (!tried) {
            tried = true;
            var lib = std.DynLib.open("libfontconfig.so.1") catch return null;
            var found: Fontconfig = undefined;
            inline for (@typeInfo(Fontconfig).@"struct".field_names) |name| {
                @field(found, name) = lib.lookup(@FieldType(Fontconfig, name), name ++ "") orelse return null;
            }
            state = found;
        }
        return if (state) |*found| found else null;
    }
};

/// Asks for the best monospace outline font that has `cp`.
fn fontconfig(cp: u21) ?*const Face {
    var index: c_int = 0;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = match("monospace", cp, "outline", &buffer, &index) orelse return null;
    // The high half picks a style of a variable font.
    return load(path, index & 0xffff, cp);
}

fn fontconfigEmoji() ?Emoji {
    var index: c_int = 0;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    return readEmoji(match("emoji", 0x1F600, "color", &buffer, &index) orelse return null);
}

/// The file fontconfig picks for a family with `cp` and the property `want`.
fn match(family: [*:0]const u8, cp: u21, want: [*:0]const u8, buffer: []u8, index: *c_int) ?[]const u8 {
    const fc = Fontconfig.get() orelse return null;
    const pattern = fc.FcPatternCreate() orelse return null;
    defer fc.FcPatternDestroy(pattern);
    const chars = fc.FcCharSetCreate() orelse return null;
    defer fc.FcCharSetDestroy(chars);
    _ = fc.FcCharSetAddChar(chars, cp);
    _ = fc.FcPatternAddCharSet(pattern, "charset", chars);
    _ = fc.FcPatternAddString(pattern, "family", family);
    _ = fc.FcPatternAddBool(pattern, want, 1);
    _ = fc.FcConfigSubstitute(null, pattern, 0);
    fc.FcDefaultSubstitute(pattern);
    var result: c_int = 0;
    const found = fc.FcFontMatch(null, pattern, &result) orelse return null;
    defer fc.FcPatternDestroy(found);
    var file: [*:0]const u8 = undefined;
    if (fc.FcPatternGetString(found, "file", 0, &file) != 0) return null;
    _ = fc.FcPatternGetInteger(found, "index", 0, index);
    // The string lives only as long as the match.
    const path = std.mem.span(file);
    if (path.len > buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    return buffer[0..path.len];
}

const testing = std.testing;

test "the built-in fonts' own range is never looked up" {
    try testing.expectEqual(@as(?*const Face, null), find('a'));
    try testing.expectEqual(@as(?*const Face, null), find(0xE9));
}

test "a system font has Cyrillic, if one is installed" {
    const face = find(0x0436) orelse return error.SkipZigTest;
    try testing.expect(face.glyphOf(0x0436) != 0);
    try testing.expectEqual(face, find(0x0436).?);
}

test "the system's emoji are drawn, if installed" {
    for ([_][]const u8{ "\u{1F600}", "\u{2795}" }) |sequence| {
        const font = emoji(try std.unicode.utf8Decode(sequence)) orelse return error.SkipZigTest;
        const image = (try font.render(testing.allocator, sequence, 32)).?;
        defer image.deinit(testing.allocator);
        try testing.expect(std.mem.findNone(u8, image.pixels, &.{0}) != null);
    }
}
