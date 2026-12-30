//! End to end without SDL: settings, themes and key bindings from a real
//! config folder, through the same calls `main.zig` makes.
const std = @import("std");
const app = @import("8-bit");

const testing = std.testing;
const Projects = app.ui.projects.Projects;
const run = app.editor.commands.run;
const keymap = app.editor.keymap;
const theme = app.ui.theme;
const fs = app.platform.fs;
const expectText = app.core.buffer.expectText;

fn noWake() void {}

/// The app with a temporary folder as its config folder.
const Session = struct {
    tmp: testing.TmpDir,
    projects: Projects,
    editor: *app.editor.editor.Editor,
    dir: [128]u8 = undefined,
    path_buffer: [192]u8 = undefined,

    fn init(self: *Session) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .projects = undefined, .editor = undefined };
        try self.projects.init(testing.allocator, testing.io, noWake);
        self.editor = &self.projects.current().editor;
        self.projects.shared.loader.dir = std.fmt.bufPrint(&self.dir, ".zig-cache/tmp/{s}", .{self.tmp.sub_path}) catch unreachable;
        self.reload();
    }

    /// As when a file of the config folder is saved.
    fn reload(self: *Session) void {
        self.projects.shared.config_changed = true;
        _ = self.projects.handle(.redraw);
    }

    fn deinit(self: *Session) void {
        self.projects.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Session, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.path_buffer, "{s}/{s}", .{ self.projects.shared.loader.dir.?, name }) catch unreachable;
    }

    fn write(self: *Session, name: []const u8, text: []const u8) !void {
        try fs.write(testing.io, self.path(name), &.{text});
    }

    fn read(self: *Session, name: []const u8) ![:0]u8 {
        return fs.read(testing.io, testing.allocator, self.path(name));
    }

    /// Replaces the open document's text, as if typed after Ctrl+A.
    fn retype(self: *Session, text: []const u8) void {
        _ = run(self.editor, .select_all);
        self.editor.paste(text);
    }

    fn press(self: *Session, key: []const u8) ?app.editor.editor.Request {
        return self.projects.handle(.{ .key = keymap.parseKey(key).? }).request;
    }

    fn loadTheme(self: *Session) theme.Theme {
        const shared = &self.projects.shared;
        return theme.load(shared.loader, shared.arena.allocator(), shared.settings.theme, self.editor);
    }
};

test "open settings with Ctrl+, , change them, save, and they apply at once" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;

    // The first time, the file is made from the built-in settings.
    _ = session.press("ctrl+,");
    try testing.expectEqualStrings("settings.zon", editor.name());
    const text = try session.read("settings.zon");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, ".tab_width = 4,") != null);
    try testing.expectEqual(true, editor.shared.settings.line_numbers);

    session.retype(".{ .tab_width = 2, .use_spaces = false, .wrap = true, .zoom = 3, .line_numbers = false, .undo_limit_mb = 1 }");
    _ = session.press("ctrl+s");
    try testing.expectEqual(@as(?[]const u8, null), editor.lastMessage());
    try testing.expectEqual(@as(usize, 2), editor.doc().tab_width);
    try testing.expect(!editor.doc().soft_tabs);
    try testing.expect(editor.view().wrap);
    try testing.expectEqual(@as(u8, 3), editor.shared.zoom);
    try testing.expect(!editor.shared.settings.line_numbers);
    try testing.expectEqual(@as(usize, 1 << 20), editor.doc().history.max_size);
    // Left out of the file: the built-in value.
    try testing.expectEqualStrings("dark", editor.shared.settings.theme);

    // Tab now inserts a tab character.
    _ = session.press("ctrl+end");
    _ = session.press("tab");
    try testing.expectEqual(@as(u8, '\t'), editor.doc().buffer.charAt(editor.doc().buffer.len() - 1).cp);
}

test "a bad settings file reports its line and keeps the defaults" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;

    try session.write("settings.zon", ".{\n    .tab_width = 2,\n    .wrap = \"yes\",\n}");
    session.reload();
    try testing.expectStringStartsWith(editor.lastMessage().?, "settings.zon:3: ");
    try testing.expectEqual(@as(usize, 4), editor.doc().tab_width);
    try testing.expect(!editor.view().wrap);
}

test "Alt+Shift+T switches themes, the settings file remembers it, and user themes join in" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;

    try testing.expectEqual(app.ui.theme.Color.rgb(0x1e1f22), session.loadTheme().background);
    _ = session.press("alt+shift+t");
    try testing.expectEqualStrings("light", editor.shared.settings.theme);
    try testing.expectEqual(app.ui.theme.Color.rgb(0xffffff), session.loadTheme().background);
    const text = try session.read("settings.zon");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, ".theme = \"light\",") != null);
    // The comments of the file are kept.
    try testing.expect(std.mem.indexOf(u8, text, "// Columns between tab stops") != null);

    // A user theme with one color; the rest comes from the dark theme.
    try session.write("themes/mine.zon", ".{ .text = 0xff0000 }");
    _ = session.press("alt+shift+t");
    try testing.expectEqualStrings("mine", editor.shared.settings.theme);
    const mine = session.loadTheme();
    try testing.expectEqual(app.ui.theme.Color.rgb(0xff0000), mine.text);
    try testing.expectEqual(app.ui.theme.Color.rgb(0x1e1f22), mine.background);

    _ = session.press("alt+shift+t");
    try testing.expectEqualStrings("dark", editor.shared.settings.theme);

    // A theme that does not exist: a message and the dark theme.
    try session.write("settings.zon", ".{ .theme = \"gone\" }");
    session.reload();
    try testing.expectEqual(app.ui.theme.Color.rgb(0x1e1f22), session.loadTheme().background);
    try testing.expectEqualStrings("No themes/gone.zon", editor.lastMessage().?);
}

test "keymap.zon bindings win over the defaults; bad names show a message" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;
    try editor.doc().load("one\ntwo");

    try session.write("keymap.zon",
        \\.{
        \\    .{ .key = "ctrl+shift+k", .command = "select_all" },
        \\    .{ .key = "ctrl+a", .command = "move_file_end" },
        \\}
    );
    session.reload();
    _ = session.press("ctrl+shift+k");
    try testing.expectEqual(@as(usize, 7), editor.doc().cursor.selection().len());
    _ = session.press("ctrl+a");
    try testing.expectEqual(@as(usize, 0), editor.doc().cursor.selection().len());
    try testing.expectEqual(@as(usize, 7), editor.doc().cursor.pos);
    // Defaults still work.
    _ = session.press("ctrl+home");
    try testing.expectEqual(@as(usize, 0), editor.doc().cursor.pos);

    try session.write("keymap.zon", ".{ .{ .key = \"hyper+x\", .command = \"save\" } }");
    session.reload();
    try testing.expectEqualStrings("keymap.zon: unknown key \"hyper+x\"", editor.lastMessage().?);
    try session.write("keymap.zon", ".{ .{ .key = \"f5\", .command = \"fly\" } }");
    session.reload();
    try testing.expectEqualStrings("keymap.zon: unknown command \"fly\"", editor.lastMessage().?);
    try testing.expectEqual(keymap.default.len, editor.shared.bindings.len);
    try expectText(&editor.doc().buffer, "one\ntwo");
}
