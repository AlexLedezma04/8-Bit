//! What every open project has in common: settings, key bindings, grammars,
//! zoom, recent folders and the clock. There is one, and each editor points
//! to it, so projects never disagree about it.
const std = @import("std");
const config = @import("config.zig");
const keymap = @import("keymap.zig");
const grammar_zig = @import("../syntax/grammar.zig");
const Rules = grammar_zig.Rules;
const language = @import("../syntax/language.zig");
const fs = @import("../platform/fs.zig");

/// The language of a file without a grammar.
pub const plain_text = "Plain Text";

pub const Shared = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loader: config.Loader,
    settings: config.Settings = undefined,
    bindings: []const keymap.Binding = &keymap.default,
    /// Every grammar, built-in and the user's.
    languages: []const Rules = &.{},
    /// "Plain Text" and the name of each grammar, for picking one.
    language_names: []const []const u8 = &.{},
    /// Holds the settings, bindings and grammars until the next `reload`.
    arena: std.heap.ArenaAllocator,
    /// Goes up when the settings change, so the UI knows to load the theme again.
    version: u32 = 0,
    /// Screen pixels per font pixel.
    zoom: u8 = 1,
    default_zoom: u8 = 1,
    /// The zoom that matches the screen, used when the setting is 0.
    screen_zoom: u8 = 1,
    /// Folders opened before, newest first.
    recent: std.ArrayList([]u8) = .empty,
    /// Current time. The main loop sets it before it passes on input.
    now_ms: u64 = 0,
    /// A file of the config folder was saved. `Projects` calls `reload`.
    config_changed: bool = false,
    /// What `state.zon` keeps has changed. `Projects` writes it.
    state_changed: bool = false,
    /// The environment the shells of terminals get.
    environ: ?*const std.process.Environ.Map = null,

    pub const min_zoom = 1;
    pub const max_zoom = 4;
    const max_recent = 10;

    /// With the built-in settings. Set `loader.dir` and call `reload` to use
    /// the user's.
    pub fn init(allocator: std.mem.Allocator, io: std.Io) Shared {
        var self: Shared = .{
            .allocator = allocator,
            .io = io,
            .loader = .{ .io = io, .gpa = allocator },
            .arena = .init(allocator),
        };
        self.reload(config.builtin_notifier);
        return self;
    }

    pub fn deinit(self: *Shared) void {
        for (self.recent.items) |path| self.allocator.free(path);
        self.recent.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Loads the settings, key bindings and grammars again. Open files point
    /// to the old grammars: call `Editor.applyConfig` on every editor next.
    pub fn reload(self: *Shared, notifier: anytype) void {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const base = config.builtin(config.Settings, self.allocator, arena, "settings");
        self.settings = self.loader.load(config.Settings, arena, "settings", base, notifier);
        self.loadLanguages(arena, notifier);
        self.setZoom(if (self.settings.zoom == 0) self.screen_zoom else self.settings.zoom);
        self.default_zoom = self.zoom;
        const entries = self.loader.load([]const keymap.Entry, arena, "keymap", &.{}, notifier);
        self.bindings = keymap.withUser(arena, entries, notifier) catch &keymap.default;
        self.version +%= 1;
    }

    fn loadLanguages(self: *Shared, arena: std.mem.Allocator, notifier: anytype) void {
        var rules: std.ArrayList(Rules) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        names.append(arena, plain_text) catch {};
        const files = self.loader.names(arena, config.grammar_folder) catch &.{};
        for (files) |file| {
            const path = std.fmt.allocPrint(arena, config.grammar_folder ++ "/{s}", .{file}) catch continue;
            const grammar = self.loader.load(grammar_zig.Grammar, arena, path, .{ .name = "" }, notifier);
            if (grammar.name.len == 0) {
                notifier.notify("{s}.zon: no .name", .{path});
                continue;
            }
            rules.append(arena, Rules.init(arena, grammar) catch continue) catch continue;
            names.append(arena, grammar.name) catch {};
        }
        language.link(arena, rules.items) catch {};
        self.languages = rules.items;
        self.language_names = names.items;
    }

    pub fn setZoom(self: *Shared, zoom: i32) void {
        self.zoom = @intCast(std.math.clamp(zoom, min_zoom, max_zoom));
    }

    /// Puts a folder at the top of the recent ones.
    pub fn addRecent(self: *Shared, path: []const u8) !void {
        for (self.recent.items, 0..) |old, i| if (std.mem.eql(u8, old, path)) {
            self.allocator.free(self.recent.orderedRemove(i));
            break;
        };
        if (self.recent.items.len == max_recent) self.allocator.free(self.recent.pop().?);
        const copy = try self.allocator.dupe(u8, path);
        self.recent.insert(self.allocator, 0, copy) catch |err| {
            self.allocator.free(copy);
            return err;
        };
    }

    pub fn forgetRecent(self: *Shared, index: usize) void {
        self.allocator.free(self.recent.orderedRemove(index));
        self.state_changed = true;
    }

    /// Switches to the next theme and remembers it in the settings file.
    pub fn nextTheme(self: *Shared, notifier: anytype) !void {
        const arena = self.arena.allocator();
        const names = try self.loader.names(arena, config.theme_folder);
        var next: usize = 0;
        for (names, 1..) |theme, after| {
            if (std.mem.eql(u8, theme, self.settings.theme)) next = after % names.len;
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.loader.path(&buffer, "settings") orelse {
            self.settings.theme = names[next];
            self.version +%= 1;
            return;
        };
        const value = try std.fmt.allocPrint(arena, "\"{s}\"", .{names[next]});
        const text = try config.setField(arena, self.loader.source(arena, "settings", notifier).?, "theme", value);
        try fs.write(self.io, path, &.{text});
        self.config_changed = true;
    }
};

const testing = std.testing;

test "zoom stays between 1x and 4x" {
    var shared: Shared = .init(testing.allocator, testing.io);
    defer shared.deinit();
    shared.setZoom(0);
    try testing.expectEqual(@as(u8, 1), shared.zoom);
    shared.setZoom(99);
    try testing.expectEqual(@as(u8, 4), shared.zoom);
}

test "recent folders: newest first, no repeats, at most ten" {
    var shared: Shared = .init(testing.allocator, testing.io);
    defer shared.deinit();
    var name: [8]u8 = undefined;
    for (0..25) |i| try shared.addRecent(try std.fmt.bufPrint(&name, "/f{d}", .{i}));
    try shared.addRecent("/f20");
    try testing.expectEqual(@as(usize, Shared.max_recent), shared.recent.items.len);
    try testing.expectEqualStrings("/f20", shared.recent.items[0]);
    try testing.expectEqualStrings("/f24", shared.recent.items[1]);
    try testing.expectEqualStrings("/f15", shared.recent.items[9]);
}
