//! End to end: several projects in one window. Opening, switching and
//! closing them, what each keeps to itself, and what they share.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("8-bit");
const Session = @import("session.zig").Session;

const testing = std.testing;
const fs = app.platform.fs;
const layout = app.ui.layout;
const Rect = layout.Rect;
const Area = app.editor.editor.Area;
const Question = app.editor.editor.Question;
const Request = app.editor.editor.Request;
const windows = builtin.os.tag == .windows;

const nothing: ?Request = null;

/// A session with the projects "one" (one.txt), "two" (two.txt) and "three"
/// (three.txt) open, and "one" on screen.
fn withThree(session: *Session) !void {
    try session.init();
    errdefer session.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |name| {
        var buffer: [32]u8 = undefined;
        try session.write(try std.fmt.bufPrint(&buffer, "{s}/{s}.txt", .{ name, name }), name);
        try session.open(session.path(name));
    }
    // The folder the session starts with.
    try session.open(session.folderPath());
    _ = session.press("ctrl+shift+w");
    try expectShown(session, "one");
}

fn count(session: *const Session) usize {
    return session.projects.list.items.len;
}

fn shown(session: *const Session) []const u8 {
    return std.fs.path.basename(session.editor.folder orelse "");
}

fn expectShown(session: *const Session, folder: []const u8) !void {
    try testing.expectEqualStrings(folder, shown(session));
}

fn expectAsk(question: Question, file: []const u8, request: ?Request) !void {
    try testing.expect(request != null and request.? == .ask);
    try testing.expectEqual(question, request.?.ask.question);
    try testing.expectEqualStrings(file, request.?.ask.name);
}

fn expectFile(session: *Session, file: []const u8, expected: []const u8) !void {
    const text = try fs.read(testing.io, testing.allocator, session.path(file));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

/// The title of a project's tab. Null when it has none.
fn tab(session: *const Session, title: []const u8) ?app.ui.canvas.Recorder.Text {
    const row = session.workbench.area.y;
    for (session.recorder.texts.items) |item| {
        if (item.y < row and std.mem.eql(u8, item.text, title)) return item;
    }
    return null;
}

const Button = app.platform.event.MouseButton;

/// Clicks a tab's title, or its × when `close`.
fn clickTab(session: *Session, title: []const u8, button: Button, close: bool) ?Request {
    const at = tab(session, title) orelse std.debug.panic("no tab: {s}", .{title});
    const metrics: layout.Metrics = .init(1);
    const x = if (close) at.x + metrics.labelWidth(title) + metrics.cell else at.x + 2;
    const request = session.send(.{ .mouse_down = .{ .x = x, .y = at.y + 4, .button = button, .clicks = 1, .mods = .{} } });
    _ = session.send(.mouse_up);
    return request;
}

/// Opens a file of the folder and types in it.
fn edit(session: *Session, file: []const u8, text: []const u8) void {
    session.editor.open(session.path(file));
    session.draw();
    session.typeKeys(text);
}

fn run(session: *Session, command: []const u8) void {
    session.typeKeys(command);
    _ = session.press("enter");
}

test "Open Folder adds a project with a tab; an open one is shown instead; one alone has no tabs" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const alone = session.workbench.area;
    try testing.expectEqual(Rect{ .w = 800, .h = 600 }, alone);
    const first = shown(&session);

    try testing.expectEqual(Request{ .pick = .open_folder }, session.press("ctrl+shift+o").?);
    try session.open(session.path("a"));
    try testing.expectEqual(@as(usize, 2), count(&session));
    try expectShown(&session, "a");
    try testing.expect(session.shows("x.txt") and !session.shows("b.txt"));
    try testing.expect(tab(&session, "a") != null and tab(&session, first) != null);
    try testing.expectEqual(Rect{ .y = 24, .w = 800, .h = 576 }, session.workbench.area);

    // The same folder again, also by another name.
    try session.open(session.folderPath());
    try testing.expectEqual(@as(usize, 2), count(&session));
    try expectShown(&session, first);
    try session.open(session.path("a/../a"));
    var relative: [128]u8 = undefined;
    try session.open(try std.fmt.bufPrint(&relative, ".zig-cache/tmp/{s}/a", .{session.tmp.sub_path}));
    try testing.expectEqual(@as(usize, 2), count(&session));
    try expectShown(&session, "a");

    _ = session.press("ctrl+shift+w");
    try testing.expectEqual(@as(usize, 1), count(&session));
    try expectShown(&session, first);
    try testing.expectEqual(alone, session.workbench.area);
    try testing.expect(tab(&session, first) == null);
}

test "a folder reached through a link is the same project" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try session.tmp.dir.symLink(testing.io, "a", "link", .{ .is_directory = true });
    try session.open(session.path("a"));
    try session.open(session.path("link"));
    try testing.expectEqual(@as(usize, 2), count(&session));
    try expectShown(&session, "a");
}

test "a folder that cannot be opened leaves a message and the projects as they are" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const before = session.editor;
    try session.open(session.path("gone"));
    try testing.expect(session.inStatusBar("Could not open"));
    try testing.expectEqual(@as(usize, 1), count(&session));
    try testing.expectEqual(before, session.editor);
}

test "tabs: a click shows, x and the middle button close, the last one leaves the welcome screen" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();

    try testing.expectEqual(nothing, clickTab(&session, "three", .left, false));
    try expectShown(&session, "three");
    // One on the left of it closes; it stays on screen.
    try testing.expectEqual(nothing, clickTab(&session, "one", .left, true));
    try expectShown(&session, "three");
    try testing.expect(tab(&session, "one") == null and tab(&session, "two") != null);
    // The one on screen closes: its neighbour is next.
    try testing.expectEqual(nothing, clickTab(&session, "three", .middle, false));
    try expectShown(&session, "two");
    try testing.expectEqual(@as(usize, 1), count(&session));

    _ = session.press("ctrl+shift+w");
    try testing.expectEqual(@as(usize, 1), count(&session));
    try testing.expectEqual(@as(?[]u8, null), session.editor.folder);
    try testing.expect(session.shows("Open Folder...") and session.shows("Recent folders"));
    // Nothing is left to close, and nothing to switch to.
    try testing.expectEqual(nothing, session.press("ctrl+shift+w"));
    try testing.expectEqual(nothing, session.press("alt+page_down"));
    // A recent folder fills it.
    _ = session.clickText("two");
    try expectShown(&session, "two");
    try testing.expectEqual(@as(usize, 1), count(&session));
}

test "closing the project on screen shows the next one, or the one before the last" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    _ = session.press("alt+page_down");
    try expectShown(&session, "two");
    _ = session.press("ctrl+shift+w");
    try expectShown(&session, "three");
    _ = session.press("ctrl+shift+w");
    try expectShown(&session, "one");
}

test "Alt+PageDown and Alt+PageUp switch from every panel, around the ends" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    for ([_][]const u8{ "two", "three", "one" }) |next| {
        _ = session.press("alt+page_down");
        try expectShown(&session, next);
    }
    for ([_][]const u8{ "three", "two", "one" }) |next| {
        _ = session.press("alt+page_up");
        try expectShown(&session, next);
    }

    const Case = struct { key: []const u8, focus: Area };
    for ([_]Case{
        .{ .key = "escape", .focus = .editor },
        .{ .key = "ctrl+`", .focus = .bottom },
        .{ .key = "ctrl+shift+e", .focus = .sidebar },
        .{ .key = "ctrl+shift+g", .focus = .sidebar },
    }) |case| {
        _ = session.waitForGit();
        _ = session.press(case.key);
        try testing.expectEqual(case.focus, session.editor.focus);
        _ = session.press("alt+page_down");
        try expectShown(&session, "two");
        _ = session.press("alt+page_up");
        try expectShown(&session, "one");
        // Its focus is as it was left.
        try testing.expectEqual(case.focus, session.editor.focus);
    }
    // In a file too.
    edit(&session, "one/one.txt", "");
    _ = session.press("alt+page_down");
    try expectShown(&session, "two");
}

test "each project keeps its files, cursor, scroll, unsaved text and docks" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    const lines: [300]u8 = @splat('\n');
    try session.write("one/long.txt", &lines);
    edit(&session, "one/one.txt", "abc");
    session.editor.open(session.path("one/long.txt"));
    session.draw();
    _ = session.send(.{ .wheel = .{ .x = 500, .y = 300, .dx = 0, .dy = -10, .mods = .{} } });
    const top = session.editor.view().top.line;
    try testing.expect(top > 0);

    _ = session.press("alt+page_down");
    try testing.expect(session.editor.empty());
    edit(&session, "two/two.txt", "x");
    _ = session.press("ctrl+`");
    try testing.expect(session.editor.bottom.shown);

    _ = session.press("alt+page_up");
    try testing.expect(!session.editor.bottom.shown);
    try testing.expectEqualStrings("long.txt", session.editor.name());
    try testing.expectEqual(top, session.editor.view().top.line);
    _ = session.press("ctrl+tab");
    try testing.expectEqualStrings("one.txt", session.editor.name());
    try testing.expectEqual([2]usize{ 1, 4 }, session.cursor());
    // Undo is each file's own.
    _ = session.press("ctrl+z");
    try testing.expect(!session.editor.isModified());
    _ = session.press("alt+page_down");
    try testing.expect(session.editor.isModified() and session.editor.bottom.shown);
}

test "a file changed outside is read again when its project is shown" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    edit(&session, "one/one.txt", "");
    _ = session.press("alt+page_down");
    try session.write("one/one.txt", "from outside");
    session.projects.list.items[0].editor.file().disk_time = 1;
    try testing.expectEqual(nothing, session.press("alt+page_up"));
    try testing.expect(session.shows("from outside"));

    // With unsaved changes it asks, and the answer is for that file.
    session.typeKeys("mine ");
    _ = session.press("alt+page_down");
    try session.write("one/one.txt", "again");
    session.projects.list.items[0].editor.file().disk_time = 1;
    try expectAsk(.reload, "one.txt", session.press("alt+page_up"));
    try testing.expectEqual(nothing, session.answer(.reload, .yes));
    try testing.expect(session.shows("again") and !session.shows("mine"));
}

test "quit asks in every project; Cancel stops all of it; the answers are kept apart" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    edit(&session, "one/one.txt", "1");
    _ = session.press("alt+page_up");
    edit(&session, "three/three.txt", "3");
    _ = session.press("alt+page_up");
    try expectShown(&session, "two");

    // The window's close button asks as Ctrl+Q does.
    try expectAsk(.save, "one.txt", session.send(.quit));
    session.draw();
    try expectShown(&session, "one");
    try testing.expectEqual(nothing, session.answer(.save, .cancel));
    // A cancelled quit leaves nothing behind: a save is only a save.
    try testing.expectEqual(nothing, session.press("ctrl+s"));
    try testing.expectEqual(@as(usize, 3), count(&session));
    try expectFile(&session, "one/one.txt", "1one");

    session.typeKeys("2");
    try expectAsk(.save, "one.txt", session.press("ctrl+q"));
    try expectAsk(.save, "three.txt", session.answer(.save, .no));
    try expectShown(&session, "three");
    try testing.expectEqual(nothing, session.answer(.save, .cancel));

    try expectAsk(.save, "one.txt", session.press("ctrl+q"));
    try expectAsk(.save, "three.txt", session.answer(.save, .no));
    try testing.expectEqual(Request.quit, session.answer(.save, .yes).?);
    try expectFile(&session, "one/one.txt", "1one");
    try expectFile(&session, "three/three.txt", "3three");
}

test "quit with nothing to save quits at once" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    try testing.expectEqual(Request.quit, session.press("ctrl+q").?);
}

test "quit saves an untitled file through Save As and goes on with the next project" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    _ = session.press("ctrl+n");
    session.typeKeys("new");
    _ = session.press("alt+page_down");
    edit(&session, "two/two.txt", "2");

    try expectAsk(.save, "untitled", session.press("ctrl+q"));
    try testing.expectEqual(Request{ .pick = .save_file }, session.answer(.save, .yes).?);
    try expectAsk(.save, "two.txt", try session.pick(.save_file, session.path("one/new.txt")));
    try expectShown(&session, "two");
    try testing.expectEqual(Request.quit, session.answer(.save, .yes).?);
    try expectFile(&session, "one/new.txt", "new");
    try expectFile(&session, "two/two.txt", "2two");
}

test "switching projects while Save As is open drops the quit, not the file" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    // "one" is asked first and has nothing to save.
    _ = session.press("alt+page_down");
    _ = session.press("ctrl+n");
    session.typeKeys("new");
    try expectAsk(.save, "untitled", session.press("ctrl+q"));
    try testing.expectEqual(Request{ .pick = .save_file }, session.answer(.save, .yes).?);
    const asked = session.projects.current().id;

    // Now it does. Quitting would lose this without a question.
    _ = session.press("alt+page_up");
    edit(&session, "one/one.txt", "late");
    try testing.expectEqual(nothing, try session.dialog(asked, .{ .picked = .{ .pick = .save_file, .path = try testing.allocator.dupe(u8, session.path("two/new.txt")) } }));
    try expectShown(&session, "two");
    try expectFile(&session, "two/new.txt", "new");
    try expectAsk(.save, "one.txt", session.press("ctrl+q"));
}

test "closing a project asks about its files only, also from another project" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    edit(&session, "one/one.txt", "1");
    _ = session.press("alt+page_up");
    edit(&session, "three/three.txt", "3");

    // Its files are shown while it asks.
    try expectAsk(.save, "one.txt", clickTab(&session, "one", .left, true));
    session.draw();
    try expectShown(&session, "one");
    try testing.expectEqual(nothing, session.answer(.save, .cancel));
    try testing.expectEqual(@as(usize, 3), count(&session));

    try expectAsk(.save, "one.txt", session.press("ctrl+shift+w"));
    try testing.expectEqual(nothing, session.answer(.save, .yes));
    try testing.expectEqual(@as(usize, 2), count(&session));
    try expectShown(&session, "two");
    try expectFile(&session, "one/one.txt", "1one");

    try expectAsk(.save, "three.txt", clickTab(&session, "three", .middle, false));
    try testing.expectEqual(nothing, session.answer(.save, .no));
    try testing.expectEqual(@as(usize, 1), count(&session));
    try expectShown(&session, "two");
    try expectFile(&session, "three/three.txt", "three");
}

test "a dialog gives its result to the project that asked" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    const one = session.projects.current().id;
    _ = session.press("ctrl+n");
    session.typeKeys("new");
    try testing.expectEqual(Request{ .pick = .save_file }, session.press("ctrl+s").?);
    _ = session.press("alt+page_down");
    const two = session.projects.current().id;

    // Cancelled: the project on screen stays.
    try testing.expectEqual(nothing, try session.dialog(one, .cancelled));
    try expectShown(&session, "two");
    // Picked: the one that asked comes back.
    const picked = struct {
        fn of(kind: app.editor.editor.Pick, path: []const u8) !app.editor.editor.Posted {
            return .{ .picked = .{ .pick = kind, .path = try testing.allocator.dupe(u8, path) } };
        }
    }.of;
    try testing.expectEqual(nothing, try session.dialog(one, try picked(.save_file, session.path("one/new.txt"))));
    try expectShown(&session, "one");
    try expectFile(&session, "one/new.txt", "new");
    _ = try session.dialog(two, try picked(.open_file, session.path("two/two.txt")));
    try expectShown(&session, "two");
    try testing.expectEqualStrings("two.txt", session.editor.name());

    // Closed meanwhile: nothing happens, whatever it gives back.
    _ = session.press("ctrl+shift+w");
    try expectShown(&session, "three");
    try testing.expectEqual(nothing, try session.dialog(two, try picked(.open_file, session.path("two/two.txt"))));
    try testing.expectEqual(nothing, try session.dialog(two, .dialog_failed));
    try expectShown(&session, "three");
    try testing.expect(session.editor.empty());
    // A folder opens all the same.
    try testing.expectEqual(nothing, try session.dialog(two, try picked(.open_folder, session.path("a"))));
    try expectShown(&session, "a");
    // A dialog still open at the end is freed.
    try session.projects.dialogs.post(.{ .project = one, .posted = try picked(.open_file, session.path("b.txt")) });
}

test "terminals of a hidden project go on; what they print stays in it" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    const later = if (windows) "ping -n 2 127.0.0.1 >nul & echo in^-one & for %I in (.) do @echo at-%~nxI" else "sleep 0.3; echo in''-one; echo at-${PWD##*/}";
    _ = session.press("ctrl+`");
    run(&session, later);
    _ = session.press("alt+page_down");
    _ = session.press("ctrl+`");
    run(&session, if (windows) "echo in^-two" else "echo in''-two");
    try session.waitForTerminal("in-two");
    // Both are "Terminal 1", and both shells are in their own folder.
    try testing.expect(session.shows("Terminal 1") and !session.shows("in-one"));
    const one = &session.projects.list.items[0].editor;
    const terminals = &one.terminals;
    try testing.expectEqual(@as(usize, 1), terminals.list.items.len);

    _ = session.press("alt+page_up");
    try session.waitForTerminal("in-one");
    try session.waitForTerminal("at-one");
    try testing.expect(!session.shows("in-two"));
    // An answer of a hidden project draws nothing.
    _ = session.press("alt+page_down");
    while (session.projects.receive()) |_| {}
    run(&session, "exit");
    _ = session.press("alt+page_up");
    var hidden: usize = 0;
    const clock: std.Io.Clock = .awake;
    const deadline = clock.now(testing.io).addDuration(.fromMilliseconds(10_000));
    while (hidden == 0) {
        if (clock.now(testing.io).nanoseconds > deadline.nanoseconds) return error.Timeout;
        const handled = session.projects.receive() orelse {
            std.Thread.yield() catch {};
            continue;
        };
        if (!handled.used) hidden += 1;
    }
}

test "closing a project stops its shells and what runs in them; the others go on" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    _ = session.press("ctrl+`");
    run(&session, "echo in''-one");
    try session.waitForTerminal("in-one");
    _ = session.press("alt+page_down");
    _ = session.press("ctrl+`");
    run(&session, "echo pid''-$$-; exec sleep 1000");
    try session.waitForTerminal("pid-");
    const line = session.recorder.find("pid-").?.text;
    const from = std.mem.indexOf(u8, line, "pid-").? + 4;
    const pid = try std.fmt.parseInt(std.posix.pid_t, line[from..std.mem.indexOfScalarPos(u8, line, from, '-').?], 10);
    try std.posix.kill(pid, @fromBackingInt(0));

    // The key is the shell's here; the tab's button closes.
    try testing.expectEqual(nothing, session.press("ctrl+shift+w"));
    try expectShown(&session, "two");
    _ = clickTab(&session, "two", .left, true);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
    _ = session.press("alt+page_up");
    try expectShown(&session, "one");
    run(&session, "echo still''-here");
    try session.waitForTerminal("still-here");
}

test "a hidden terminal that never stops does not hold up the project on screen" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    // Before and after the one on screen. Without line breaks, because
    // scrolling is slow in debug builds.
    for (0..2) |_| {
        _ = session.press("ctrl+`");
        run(&session, "yes | tr -d '\\n'");
        try session.waitForTerminal("yyy");
        _ = session.press("alt+page_up");
    }
    try expectShown(&session, "two");
    _ = session.press("ctrl+`");
    run(&session, "echo not''-stuck");
    try session.waitForTerminal("not-stuck");
}

test "settings, theme and zoom reach the open files of every project at once" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    var config = testing.tmpDir(.{});
    defer config.cleanup();
    var buffer: [128]u8 = undefined;
    session.shared.loader.dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{config.sub_path});
    try session.write("two/main.zig", "const a = 1; // note\n");
    try session.write("one/main.zig", "const b = 2; // note\n");

    session.editor.open(session.path("one/main.zig"));
    _ = session.press("alt+page_down");
    session.editor.open(session.path("two/main.zig"));
    session.draw();
    const keyword = session.recorder.find("const").?.color;

    // Saved in one project: the settings, and with them the grammars that
    // the open files of all the others point into.
    _ = session.press("ctrl+,");
    try testing.expectEqualStrings("settings.zon", session.editor.name());
    _ = session.press("ctrl+a");
    session.projects.paste(".{ .wrap = true, .tab_width = 2, .theme = \"light\" }");
    for (0..3) |_| {
        session.typeKeys(" ");
        try testing.expectEqual(nothing, session.press("ctrl+s"));
        for (session.projects.list.items) |project| try testing.expect(project.editor.view().wrap);
    }
    const light = session.workbench.theme.background;
    _ = session.press("alt+page_up");
    try expectShown(&session, "one");
    try testing.expect(session.editor.view().wrap);
    try testing.expectEqual(light, session.workbench.theme.background);
    // Colored by the new grammar and theme, also after an edit.
    _ = session.press("enter");
    try testing.expect(!std.meta.eql(keyword, session.recorder.find("const").?.color));

    _ = session.press("ctrl+=");
    const zoomed = session.workbench.area.y;
    try testing.expectEqual(@as(f32, 48), zoomed);
    _ = session.press("alt+page_down");
    try testing.expectEqual(zoomed, session.workbench.area.y);
}

test "restart opens every project again, with the same one on screen" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    var config = testing.tmpDir(.{});
    defer config.cleanup();
    var buffer: [128]u8 = undefined;
    session.shared.loader.dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{config.sub_path});
    _ = session.press("alt+page_down");
    try expectShown(&session, "two");
    const recent = try std.mem.join(testing.allocator, "|", session.shared.recent.items);
    defer testing.allocator.free(recent);

    for (0..2) |_| {
        try session.restart();
        try testing.expectEqual(@as(usize, 3), count(&session));
        try expectShown(&session, "two");
        for ([_][]const u8{ "one", "two", "three" }, session.projects.list.items) |folder, project| {
            try testing.expectEqualStrings(folder, std.fs.path.basename(project.editor.folder.?));
        }
        const now = try std.mem.join(testing.allocator, "|", session.shared.recent.items);
        defer testing.allocator.free(now);
        try testing.expectEqualStrings(recent, now);
    }

    // The one on screen is gone from the disk: the others still open.
    try fs.delete(testing.io, session.path("two"));
    try session.restart();
    try testing.expectEqual(@as(usize, 2), count(&session));
    try testing.expect(session.editor.folder != null);

    // A closed one stays closed.
    _ = clickTab(&session, "one", .left, true);
    try session.restart();
    try testing.expectEqual(@as(usize, 1), count(&session));
    try expectShown(&session, "three");
    _ = session.press("ctrl+shift+w");
    try session.restart();
    try testing.expect(session.editor.folder == null and session.shows("Open Folder..."));
}

test "start with a folder or a file; the state.zon of older versions" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    var config = testing.tmpDir(.{});
    defer config.cleanup();
    var buffer: [128]u8 = undefined;
    session.shared.loader.dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{config.sub_path});
    _ = session.press("alt+page_down");

    // A file opens alone, and the projects are still there the next time.
    try session.restartWith(session.path("b.txt"));
    try testing.expectEqualStrings("b.txt", session.editor.name());
    try testing.expectEqual(@as(?[]u8, null), session.editor.folder);
    try session.restart();
    try testing.expectEqual(@as(usize, 3), count(&session));
    // A folder opens alone.
    try session.restartWith(session.path("a"));
    try testing.expectEqual(@as(usize, 1), count(&session));
    try expectShown(&session, "a");

    // Before there were projects: one folder, and no `folders`.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.print(testing.allocator, ".{{ .folder = \"{f}\", .recent = .{{ \"{f}\" }}, .side_panel = .files }}", .{
        std.zig.fmtString(session.path("one")), std.zig.fmtString(session.path("one")),
    });
    try config.dir.writeFile(testing.io, .{ .sub_path = "state.zon", .data = text.items });
    try session.restart();
    try testing.expectEqual(@as(usize, 1), count(&session));
    try expectShown(&session, "one");
    try testing.expectEqual(@as(?u64, null), session.editor.message_end_ms);
}

test "a drag, a menu and a prompt end when another project is shown" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    const move = struct {
        fn to(target: *Session, x: f32) void {
            _ = target.send(.{ .mouse_move = .{ .x = x, .y = 300, .left_down = true } });
        }
    }.to;

    // The sidebar's edge is held while the project changes.
    const edge = session.workbench.frame().sidebar.?.w;
    _ = session.send(.{ .mouse_down = .{ .x = edge, .y = 300, .button = .left, .clicks = 1, .mods = .{} } });
    move(&session, edge + 40);
    const size = session.editor.sidebar.size;
    _ = session.press("alt+page_down");
    const other = session.editor.sidebar.size;
    move(&session, edge + 160);
    _ = session.send(.mouse_up);
    try testing.expectEqual(other, session.editor.sidebar.size);
    _ = session.press("alt+page_up");
    move(&session, edge + 200);
    try testing.expectEqual(size, session.editor.sidebar.size);

    // A menu takes the first click, also on a tab, and closes.
    _ = session.rightClick(100, 400);
    try testing.expect(session.last("Close Folder") != null);
    _ = clickTab(&session, "two", .left, false);
    try expectShown(&session, "one");
    try testing.expect(!session.workbench.menu.isOpen());

    // A prompt closes as it does with any click.
    edit(&session, "one/one.txt", "");
    _ = session.press("ctrl+f");
    session.typeKeys("ne");
    try testing.expect(session.shows("Find:"));
    _ = clickTab(&session, "two", .left, false);
    try expectShown(&session, "two");
    try testing.expect(!session.shows("Find:"));
    _ = session.press("alt+page_up");
    try testing.expect(!session.shows("Find:") and !session.editor.find.shown);
}

test "text of the key that switched is not typed in the project it shows" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    _ = clickTab(&session, "two", .left, false);
    edit(&session, "two/two.txt", "");
    _ = clickTab(&session, "one", .left, false);
    _ = session.press("alt+page_down");
    _ = session.send(.{ .text = "x" });
    try testing.expect(!session.editor.isModified());
    // The key goes up in the other project; later text is typed.
    _ = session.press("alt+page_up");
    _ = session.send(.key_up);
    _ = clickTab(&session, "two", .left, false);
    _ = session.send(.{ .text = "y" });
    try testing.expect(session.shows("ytwo"));
}

test "clicks, docks and hover are right below the tabs, also on a dense screen" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    _ = session.clickText("one.txt");
    try testing.expectEqualStrings("one.txt", session.editor.name());
    _ = session.press("ctrl+`");
    const target = session.workbench.frame();
    try testing.expectEqual(@as(f32, 600), target.status.y + target.status.h);
    try testing.expectEqual(@as(f32, 24), target.sidebar.?.y);

    // The panel's edge follows the mouse.
    const bottom = target.bottom.?;
    session.drag(500, bottom.y, 500, bottom.y - 64);
    try testing.expectEqual(bottom.y - 64, session.workbench.frame().bottom.?.y);
    const sidebar = target.sidebar.?;
    session.drag(sidebar.w, 300, sidebar.w + 80, 300);
    try testing.expectEqual(sidebar.w + 80, session.workbench.frame().sidebar.?.w);
    // The row of tabs is no edge of the sidebar and no part of a panel.
    _ = session.send(.{ .mouse_move = .{ .x = sidebar.w + 80, .y = 10, .left_down = false } });
    try testing.expectEqual(@as(?layout.Frame.Edge, null), session.workbench.edgeCursor());
    try testing.expectEqual(nothing, session.click(790, 10));
    try expectShown(&session, "one");
    _ = session.send(.{ .wheel = .{ .x = 790, .y = 10, .dx = 0, .dy = -1, .mods = .{} } });

    // Two pixels for each step of the mouse.
    session.projects.density = 2;
    session.draw();
    const at = tab(&session, "three").?;
    _ = session.click((at.x + 2) / 2, (at.y + 4) / 2);
    try expectShown(&session, "three");
    const file = session.last("three.txt").?;
    _ = session.click((file.x + 2) / 2, (file.y + 4) / 2);
    try testing.expectEqualStrings("three.txt", session.editor.name());
}

test "a new project looks like the one it was opened from" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const width = session.workbench.frame().sidebar.?.w;
    session.drag(width, 300, width + 80, 300);
    try session.open(session.path("a"));
    try testing.expectEqual(width + 80, session.workbench.frame().sidebar.?.w);
}

test "git is each project's own" {
    var session: Session = undefined;
    try withThree(&session);
    defer session.deinit();
    const two = session.path("two");
    for ([_][]const []const u8{ &.{ "init", "-q", "-b", "second" }, &.{ "config", "core.autocrlf", "false" } }) |args| {
        const output = try app.git.repo.run(testing.allocator, testing.io, "git", two, args);
        output.deinit(testing.allocator);
    }
    _ = session.waitForGit();
    try testing.expect(session.inStatusBar("main"));
    // The answer of a hidden project's git comes when another is shown.
    _ = session.press("alt+page_down");
    _ = session.projects.tick();
    _ = session.press("alt+page_up");
    _ = session.waitForGit();
    try testing.expect(session.inStatusBar("main") and !session.inStatusBar("second"));
    _ = session.press("alt+page_down");
    _ = session.waitForGit();
    try testing.expect(session.inStatusBar("second") and !session.inStatusBar("main"));
}

test "many projects: the tab of the one on screen is always in view" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    var buffer: [32]u8 = undefined;
    for (0..30) |n| {
        const folder = try std.fmt.bufPrint(&buffer, "folder-{d}", .{n});
        try session.tmp.dir.createDir(testing.io, folder, .default_dir);
        try session.open(session.path(folder));
        try testing.expect(tab(&session, folder) != null);
    }
    try testing.expectEqual(@as(usize, 31), count(&session));
    for (0..31) |_| {
        _ = session.press("alt+page_down");
        try testing.expect(tab(&session, shown(&session)) != null);
    }
    for (0..31) |_| _ = session.press("ctrl+shift+w");
    try testing.expect(session.editor.folder == null and count(&session) == 1);
}

test "anything in any order keeps the projects right" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    var config = testing.tmpDir(.{});
    defer config.cleanup();
    var buffer: [128]u8 = undefined;
    session.shared.loader.dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}", .{config.sub_path});
    var folders: [6][16]u8 = undefined;
    for (&folders, 0..) |*folder, n| {
        folder.* = @splat(0);
        const text = try std.fmt.bufPrint(folder, "p{d}/f.zig", .{n});
        try session.write(text, "const a = 1;\n");
    }

    var random_state: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = random_state.random();
    errdefer std.debug.print("seed {d}\n", .{testing.random_seed});
    var ids: [8]u32 = @splat(0);
    for (0..600) |step| {
        const folder = folders[random.uintLessThan(usize, folders.len)][0..2];
        var file: [16]u8 = undefined;
        ids[step % ids.len] = session.projects.current().id;
        var request: ?Request = switch (random.uintLessThan(u8, 18)) {
            0...3 => try session.pick(.open_folder, session.path(folder)),
            4 => session.press("ctrl+shift+w"),
            5 => session.press("alt+page_down"),
            6 => session.press("alt+page_up"),
            7 => session.click(@floatFromInt(random.uintLessThan(u16, 800)), 10),
            8 => session.click(@floatFromInt(random.uintLessThan(u16, 800)), @floatFromInt(random.uintLessThan(u16, 600))),
            9 => blk: {
                edit(&session, try std.fmt.bufPrint(&file, "{s}/f.zig", .{folder}), "x");
                break :blk null;
            },
            10 => session.press("ctrl+n"),
            11 => session.press("ctrl+q"),
            12 => session.press("ctrl+w"),
            13 => session.press("ctrl+s"),
            // A dialog of a project that may be gone.
            14 => try session.dialog(ids[random.uintLessThan(usize, ids.len)], .{ .picked = .{ .pick = .open_file, .path = try testing.allocator.dupe(u8, session.path("b.txt")) } }),
            15 => session.press("alt+shift+t"),
            16 => session.rightClick(@floatFromInt(random.uintLessThan(u16, 800)), @floatFromInt(random.uintLessThan(u16, 600))),
            else => blk: {
                if (random.uintLessThan(u8, 10) == 0) try session.restart();
                break :blk null;
            },
        };
        // What the user may answer.
        while (request) |asked| request = switch (asked) {
            .ask => |question| session.answer(question.question, random.enumValue(app.editor.editor.Answer)),
            .pick => |pick| if (random.boolean())
                try session.dialog(session.projects.current().id, .cancelled)
            else switch (pick) {
                .save_file => try session.pick(.save_file, session.path(try std.fmt.bufPrint(&file, "{s}/n{d}", .{ folder, step }))),
                .open_file => try session.pick(.open_file, session.path("b.txt")),
                .open_folder => try session.pick(.open_folder, session.path(folder)),
            },
            .project, .prompt => return error.NotDoneInside,
            .quit, .copy, .paste => null,
        };

        const list = session.projects.list.items;
        try testing.expect(session.projects.active < list.len);
        for (list, 0..) |project, index| {
            const own = project.editor.folder orelse {
                try testing.expectEqual(@as(usize, 1), list.len);
                continue;
            };
            for (list[index + 1 ..]) |other| {
                try testing.expect(!std.mem.eql(u8, own, other.editor.folder.?));
                try testing.expect(project.id != other.id);
            }
        }
        try testing.expect(!session.shared.config_changed and !session.shared.state_changed);
    }
}
