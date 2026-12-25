//! The built-in fonts, their metrics and the glyph cache. SDL-free.
//! Import every file of this folder here, so `zig build test` runs its tests.

pub const cache = @import("cache.zig");
pub const emoji = @import("emoji.zig");
pub const fallback = @import("fallback.zig");
pub const fonts = @import("fonts.zig");
pub const shapes = @import("shapes.zig");
pub const truetype = @import("truetype.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
