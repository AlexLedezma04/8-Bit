//! 2D drawing on top of SDL_Renderer. Takes UI colours, exposes no SDL types.
const std = @import("std");
const c = @import("sdl.zig").c;
const Window = @import("window.zig").Window;
const Color = @import("../ui/theme.zig").Color;
const Rect = @import("../ui/layout.zig").Rect;
const fonts = @import("../font/fonts.zig");
const Atlas = @import("../font/atlas.zig").Atlas;
const Glyph = @import("../font/atlas.zig").Glyph;
const Cache = @import("../font/cache.zig").Cache;
const Image = @import("png.zig").Image;
const png = @import("png.zig");
const canvas_zig = @import("../ui/canvas.zig");
const Canvas = canvas_zig.Canvas;
const Font = canvas_zig.Font;
const Logo = canvas_zig.Logo;

/// Glyphs sent to SDL in one call.
const batch_size = 128;

const quad_corners = [4]c.SDL_FPoint{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 } };

/// Two triangles per quad, for a full batch.
const quad_indices = blk: {
    var indices: [batch_size * 6]c_int = undefined;
    for (0..batch_size) |quad| {
        for ([_]c_int{ 0, 1, 2, 0, 2, 3 }, 0..) |corner, i| indices[quad * 6 + i] = quad * 4 + corner;
    }
    break :blk indices;
};

pub const Renderer = struct {
    handle: *c.SDL_Renderer,
    /// The glyphs at `zoom`, and their texture.
    atlas: Atlas,
    font: *c.SDL_Texture,
    /// Glyphs of system fonts, and their texture, made when first needed.
    cache: Cache = .{},
    system: ?*c.SDL_Texture = null,
    /// The PNG files of the logos, in the order of `Logo`, and each one at
    /// the size it was last drawn, made when needed.
    logo_files: [2][]const u8,
    logos: [2]?Sized = .{ null, null },
    zoom: u8 = 1,

    const allocator = std.heap.c_allocator;

    const Sized = struct { texture: *c.SDL_Texture, w: u32, h: u32 };

    pub fn init(window: *const Window, logo_files: [2][]const u8) !Renderer {
        const handle = c.SDL_CreateRenderer(window.handle, null) orelse return sdlError("SDL_CreateRenderer");
        errdefer c.SDL_DestroyRenderer(handle);
        _ = c.SDL_SetRenderVSync(handle, 1);
        var atlas: Atlas = try .init(allocator, 1);
        errdefer atlas.deinit(allocator);
        const font = try createFontTexture(handle, &atlas);
        return .{ .handle = handle, .atlas = atlas, .font = font, .logo_files = logo_files };
    }

    /// Draws the glyphs again for a new zoom, so text stays sharp.
    pub fn setZoom(self: *Renderer, zoom: u8) void {
        if (zoom == self.zoom) return;
        var atlas: Atlas = Atlas.init(allocator, zoom) catch return;
        const texture = createFontTexture(self.handle, &atlas) catch return atlas.deinit(allocator);
        c.SDL_DestroyTexture(self.font);
        self.atlas.deinit(allocator);
        self.atlas = atlas;
        self.font = texture;
        self.zoom = zoom;
        self.cache.reset(zoom);
    }

    pub fn canvas(self: *Renderer) Canvas {
        return .of(Renderer, self);
    }

    pub fn deinit(self: *Renderer) void {
        for (self.logos) |logo| if (logo) |made| c.SDL_DestroyTexture(made.texture);
        c.SDL_DestroyTexture(self.font);
        if (self.system) |texture| c.SDL_DestroyTexture(texture);
        self.cache.deinit(allocator);
        self.atlas.deinit(allocator);
        c.SDL_DestroyRenderer(self.handle);
    }

    /// Size of the drawing area in pixels.
    pub fn outputSize(self: *const Renderer) struct { w: f32, h: f32 } {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetRenderOutputSize(self.handle, &w, &h);
        return .{ .w = @floatFromInt(w), .h = @floatFromInt(h) };
    }

    /// Draws one line of text with its top-left corner at `x`, `y`.
    /// All text on screen goes through here.
    pub fn drawText(self: *Renderer, x: f32, y: f32, text: []const u8, col: Color, font: Font) void {
        const tint: c.SDL_FColor = .{
            .r = @as(f32, @floatFromInt(col.r)) / 255,
            .g = @as(f32, @floatFromInt(col.g)) / 255,
            .b = @as(f32, @floatFromInt(col.b)) / 255,
            .a = @as(f32, @floatFromInt(col.a)) / 255,
        };
        var quads: [batch_size][4]c.SDL_Vertex = undefined;
        var count: usize = 0;
        // The texture of the quads not yet drawn, and its size.
        var source = self.font;
        var source_w: f32 = @floatFromInt(self.atlas.width);
        var source_h: f32 = @floatFromInt(self.atlas.height);
        var pen: fonts.Pen = .init(font, self.zoom, text);
        while (pen.next()) |placed| {
            var texture = self.font;
            var glyph = self.atlas.glyph(font, placed.cp);
            var color = tint;
            if (placed.source != .builtin) {
                // Drawn into a full cache, so what waits for it goes first.
                if (self.cache.get(placed.key, font) == null and self.cache.full()) {
                    self.drawQuads(source, quads[0..count]);
                    count = 0;
                    self.cache.reset(self.zoom);
                }
                if (self.cached(placed, font)) |found| {
                    glyph = found.glyph;
                    texture = self.system.?;
                    // A color picture is only faded, not tinted.
                    if (found.color) color = .{ .r = 1, .g = 1, .b = 1, .a = tint.a };
                } else |_| {}
            }
            if (glyph.w == 0) continue;
            if (count == batch_size or texture != source) {
                self.drawQuads(source, quads[0..count]);
                count = 0;
                source = texture;
                source_w = if (texture == self.font) @floatFromInt(self.atlas.width) else Cache.size;
                source_h = if (texture == self.font) @floatFromInt(self.atlas.height) else Cache.size;
            }
            const left = @round(x) + placed.x + @as(f32, @floatFromInt(glyph.left));
            const top = @round(y) + @as(f32, @floatFromInt(glyph.top));
            const w: f32 = @floatFromInt(glyph.w);
            const h: f32 = @floatFromInt(glyph.h);
            const gx: f32 = @floatFromInt(glyph.x);
            const gy: f32 = @floatFromInt(glyph.y);
            for (&quads[count], quad_corners) |*vertex, corner| vertex.* = .{
                .position = .{ .x = left + corner.x * w, .y = top + corner.y * h },
                .color = color,
                .tex_coord = .{ .x = (gx + corner.x * w) / source_w, .y = (gy + corner.y * h) / source_h },
            };
            count += 1;
        }
        self.drawQuads(source, quads[0..count]);
    }

    /// The glyph of a system font or emoji in the cache, drawn and uploaded
    /// if new.
    fn cached(self: *Renderer, placed: fonts.Pen.Placed, font: Font) !Cache.Entry {
        if (self.system == null) {
            const blank = try allocator.alloc(u8, Cache.size * Cache.size * 4);
            defer allocator.free(blank);
            @memset(blank, 0);
            self.system = try createTexture(self.handle, Cache.size, Cache.size, blank, c.SDL_SCALEMODE_NEAREST);
        }
        if (self.cache.get(placed.key, font)) |entry| return entry;
        const glyph = switch (placed.source) {
            .builtin => unreachable,
            .system => |face| try self.cache.add(allocator, face, placed.cp, font),
            .emoji => |emoji| blk: {
                // A picture that cannot be read leaves an empty slot.
                const image = (emoji.render(allocator, placed.sequence, self.cache.emojiSize()) catch null) orelse
                    Image{ .width = 0, .height = 0, .pixels = &.{} };
                defer image.deinit(allocator);
                break :blk try self.cache.addColor(allocator, image, placed.key, font);
            },
        };
        const entry = self.cache.get(placed.key, font).?;
        if (glyph.w == 0 or glyph.h == 0) return entry;
        const area: c.SDL_Rect = .{ .x = glyph.x, .y = glyph.y, .w = glyph.w, .h = glyph.h };
        if (!c.SDL_UpdateTexture(self.system.?, &area, &self.cache.pixels, @as(c_int, glyph.w) * 4)) return sdlError("SDL_UpdateTexture");
        return entry;
    }

    fn drawQuads(self: *Renderer, texture: *c.SDL_Texture, quads: []const [4]c.SDL_Vertex) void {
        if (quads.len == 0) return;
        _ = c.SDL_RenderGeometry(self.handle, texture, @ptrCast(quads.ptr), @intCast(quads.len * 4), &quad_indices, @intCast(quads.len * 6));
    }

    fn setColor(self: *Renderer, col: Color) void {
        _ = c.SDL_SetRenderDrawColor(self.handle, col.r, col.g, col.b, col.a);
    }

    /// Fills the whole target with `col`.
    pub fn clear(self: *Renderer, col: Color) void {
        self.setColor(col);
        _ = c.SDL_RenderClear(self.handle);
    }

    pub fn fillRect(self: *Renderer, r: Rect, col: Color) void {
        self.setColor(col);
        const fr: c.SDL_FRect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        _ = c.SDL_RenderFillRect(self.handle, &fr);
    }

    /// The logo is shrunk to the size drawn, so it stays smooth at any size.
    pub fn drawLogo(self: *Renderer, r: Rect, logo: Logo) void {
        const w: u32 = @intFromFloat(@max(1, @round(r.w)));
        const h: u32 = @intFromFloat(@max(1, @round(r.h)));
        const slot = &self.logos[@backingInt(logo)];
        if (slot.* == null or slot.*.?.w != w or slot.*.?.h != h) {
            const texture = self.logoTexture(self.logo_files[@backingInt(logo)], w, h) catch return;
            if (slot.*) |old| c.SDL_DestroyTexture(old.texture);
            slot.* = .{ .texture = texture, .w = w, .h = h };
        }
        const fr: c.SDL_FRect = .{ .x = @round(r.x), .y = @round(r.y), .w = @floatFromInt(w), .h = @floatFromInt(h) };
        _ = c.SDL_RenderTexture(self.handle, slot.*.?.texture, null, &fr);
    }

    fn logoTexture(self: *Renderer, file: []const u8, w: u32, h: u32) !*c.SDL_Texture {
        const full = try png.decode(allocator, file);
        defer full.deinit(allocator);
        const shrunk = try full.shrink(allocator, w, h);
        defer shrunk.deinit(allocator);
        return createTexture(self.handle, w, h, shrunk.pixels, c.SDL_SCALEMODE_LINEAR);
    }

    /// Restricts drawing to `r`; null removes the clip.
    pub fn setClip(self: *Renderer, r: ?Rect) void {
        if (r) |rr| {
            const ir: c.SDL_Rect = .{
                .x = @intFromFloat(rr.x),
                .y = @intFromFloat(rr.y),
                .w = @intFromFloat(rr.w),
                .h = @intFromFloat(rr.h),
            };
            _ = c.SDL_SetRenderClipRect(self.handle, &ir);
        } else {
            _ = c.SDL_SetRenderClipRect(self.handle, null);
        }
    }

    pub fn present(self: *Renderer) void {
        _ = c.SDL_RenderPresent(self.handle);
    }
};

fn sdlError(comptime call: []const u8) error{Renderer} {
    std.debug.print(call ++ " failed: {s}\n", .{c.SDL_GetError()});
    return error.Renderer;
}

/// The glyph atlas as a texture. Glyphs are drawn at their own size, so
/// nearest-pixel sampling keeps them sharp.
fn createFontTexture(handle: *c.SDL_Renderer, atlas: *const Atlas) !*c.SDL_Texture {
    return createTexture(handle, atlas.width, atlas.height, atlas.pixels, c.SDL_SCALEMODE_NEAREST);
}

/// A texture of RGBA pixels, blended over what is drawn.
fn createTexture(handle: *c.SDL_Renderer, w: usize, h: usize, pixels: []const u8, scale_mode: c.SDL_ScaleMode) !*c.SDL_Texture {
    const texture = c.SDL_CreateTexture(handle, c.SDL_PIXELFORMAT_RGBA32, c.SDL_TEXTUREACCESS_STATIC, @intCast(w), @intCast(h)) orelse return sdlError("SDL_CreateTexture");
    errdefer c.SDL_DestroyTexture(texture);
    const ok = c.SDL_UpdateTexture(texture, null, pixels.ptr, @intCast(w * 4)) and
        c.SDL_SetTextureScaleMode(texture, scale_mode) and
        c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND);
    if (!ok) return sdlError("texture setup");
    return texture;
}
