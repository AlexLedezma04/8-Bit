//! A whole window for end to end tests: the open projects and a recording
//! canvas, with a real folder on disk that is a git repository, and a real
//! shell for terminals. Driven by the calls `main.zig` makes.
const std = @import("std");
const app = @import("8-bit");

const testing = std.testing;
const editor_zig = app.editor.editor;
const Editor = editor_zig.Editor;
const Request = editor_zig.Request;
const Shared = app.editor.shared.Shared;
const Projects = app.ui.projects.Projects;
const Workbench = app.ui.workbench.Workbench;
const Recorder = app.ui.canvas.Recorder;
const keymap = app.editor.keymap;
const fs = app.platform.fs;

/// The shell of terminals in tests: the same on every machine.
pub const shell = if (@import("builtin").os.tag == .windows) "cmd.exe" else "/bin/sh";

pub const Session = struct {
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    projects: Projects,
    shared: *Shared,
    /// Of the project on screen when it was last drawn.
    editor: *Editor,
    workbench: *Workbench,
    recorder: Recorder,
    folder: [std.fs.max_path_bytes]u8 = undefined,
    folder_len: usize = 0,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,

    /// A window of 800x600 with a folder open.
    pub fn init(self: *Session) !void {
        self.* = .{
            .tmp = testing.tmpDir(.{}),
            .env = try testing.environ.createMap(testing.allocator),
            .projects = undefined,
            .shared = &self.projects.shared,
            .editor = undefined,
            .workbench = undefined,
            .recorder = .{ .allocator = testing.allocator },
        };
        // The folder is inside this project's repository; git must not see it.
        const tmp_root = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, ".zig-cache/tmp", testing.allocator);
        defer testing.allocator.free(tmp_root);
        try self.env.put("GIT_CEILING_DIRECTORIES", tmp_root);
        const folder = try std.fmt.bufPrint(&self.folder, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ tmp_root, self.tmp.sub_path });
        self.folder_len = folder.len;
        try self.write("b.txt", "bee\n");
        try self.write("a/x.txt", "ex\n");
        try self.git(&.{ "init", "-q", "-b", "main" });
        for ([_][2][]const u8{
            .{ "user.name", "Tester" },    .{ "user.email", "tester@example.com" }, .{ "commit.gpgsign", "false" },
            // Windows runners turn on autocrlf; tests expect files as written.
            .{ "core.autocrlf", "false" },
        }) |pair| {
            try self.git(&.{ "config", pair[0], pair[1] });
        }
        try self.start(null, folder);
    }

    /// Starts the app as `main.zig` does, with an argument or without.
    fn start(self: *Session, config_dir: ?[]const u8, argument: ?[]const u8) !void {
        try self.projects.init(testing.allocator, testing.io, noWake);
        self.shared.environ = &self.env;
        self.shared.loader.dir = config_dir;
        self.projects.start(argument);
        self.shared.settings.shell = shell;
        self.draw();
    }

    /// Quits and starts again without arguments: what the config folder
    /// remembers comes back.
    pub fn restart(self: *Session) !void {
        return self.restartWith(null);
    }

    pub fn restartWith(self: *Session, argument: ?[]const u8) !void {
        const dir = self.shared.loader.dir;
        self.projects.deinit();
        try self.start(dir, argument);
    }

    /// Opens a folder, as picked in the dialog of Ctrl+Shift+O.
    pub fn open(self: *Session, folder: []const u8) !void {
        try testing.expectEqual(@as(?Request, null), try self.pick(.open_folder, folder));
    }

    /// A dialog the project on screen asked for was confirmed.
    pub fn pick(self: *Session, kind: editor_zig.Pick, picked: []const u8) !?Request {
        return self.dialog(self.projects.current().id, .{ .picked = .{ .pick = kind, .path = try testing.allocator.dupe(u8, picked) } });
    }

    /// The dialog that the project with this id asked for gives `result`.
    pub fn dialog(self: *Session, project: u32, result: editor_zig.Posted) !?Request {
        try self.projects.dialogs.post(.{ .project = project, .posted = result });
        defer self.draw();
        return self.projects.receive().?.request;
    }

    /// Presses a button of a message box.
    pub fn answer(self: *Session, question: editor_zig.Question, choice: editor_zig.Answer) ?Request {
        defer self.draw();
        return self.projects.answer(question, choice);
    }

    pub fn folderPath(self: *const Session) []const u8 {
        return self.folder[0..self.folder_len];
    }

    /// Runs git in the folder, as the user would in a terminal.
    pub fn git(self: *Session, args: []const []const u8) !void {
        testing.allocator.free(try self.gitOutput(args));
    }

    /// What git prints, trimmed. Free it.
    pub fn gitOutput(self: *Session, args: []const []const u8) ![]u8 {
        const output = try app.git.repo.run(testing.allocator, testing.io, "git", self.folderPath(), args);
        defer output.deinit(testing.allocator);
        if (!output.ok) {
            std.debug.print("git {s}: {s}\n", .{ args[0], output.stderr });
            return error.GitFailed;
        }
        return testing.allocator.dupe(u8, std.mem.trim(u8, output.stdout, " \r\n"));
    }

    /// Lets git work as the main loop would: ticks the editor and takes what
    /// the git jobs post until none is left, then draws. Returns the last
    /// request an answer made.
    pub fn waitForGit(self: *Session) ?Request {
        var request: ?Request = null;
        while (true) {
            _ = self.projects.tick();
            if (self.projects.current().editor.git.jobs.items.len == 0) break;
            const handled = self.projects.receive() orelse {
                std.Thread.yield() catch {};
                continue;
            };
            if (handled.request) |made| request = made;
        }
        self.draw();
        return request;
    }

    pub fn deinit(self: *Session) void {
        self.recorder.deinit();
        self.projects.deinit();
        self.env.deinit();
        self.tmp.cleanup();
    }

    /// A file of the folder, named as the file tree names it: with the OS
    /// separator after the folder, so paths compare equal on Windows too.
    pub fn path(self: *Session, name: []const u8) []const u8 {
        const joined = std.fmt.bufPrint(&self.path_buffer, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ self.folderPath(), name }) catch unreachable;
        std.mem.replaceScalar(u8, joined[self.folder_len..], '/', std.fs.path.sep);
        return joined;
    }

    pub fn write(self: *Session, name: []const u8, text: []const u8) !void {
        try fs.write(testing.io, self.path(name), &.{text});
    }

    pub fn draw(self: *Session) void {
        self.recorder.clear();
        self.projects.draw(self.recorder.canvas());
        self.editor = &self.projects.current().editor;
        self.workbench = &self.projects.current().workbench;
    }

    pub fn send(self: *Session, ev: app.platform.event.Event) ?Request {
        const handled = self.projects.handle(ev);
        self.draw();
        return handled.request;
    }

    pub fn press(self: *Session, combo: []const u8) ?Request {
        const parsed = keymap.parseKey(combo).?;
        return self.send(.{ .key = parsed });
    }

    /// A key that also types text, as SDL sends it.
    pub fn typeKeys(self: *Session, text: []const u8) void {
        for (text) |char| {
            _ = self.send(.{ .key = .{ .key = .char(std.ascii.toLower(char)) } });
            _ = self.send(.{ .text = &.{char} });
        }
    }

    pub fn click(self: *Session, x: f32, y: f32) ?Request {
        return self.clickWith(.left, x, y);
    }

    pub fn rightClick(self: *Session, x: f32, y: f32) ?Request {
        return self.clickWith(.right, x, y);
    }

    fn clickWith(self: *Session, button: app.platform.event.MouseButton, x: f32, y: f32) ?Request {
        const request = self.send(.{ .mouse_down = .{ .x = x, .y = y, .button = button, .clicks = 1, .mods = .{} } });
        _ = self.send(.mouse_up);
        return request;
    }

    /// Right-clicks the middle of a text on screen.
    pub fn rightClickText(self: *Session, part: []const u8) ?Request {
        const found = self.recorder.find(part) orelse std.debug.panic("not on screen: {s}", .{part});
        return self.rightClick(found.x + 4, found.y + 8);
    }

    /// The last text drawn that is exactly `text`: the menu is drawn last.
    pub fn last(self: *const Session, text: []const u8) ?Recorder.Text {
        var i = self.recorder.texts.items.len;
        while (i > 0) : (i -= 1) {
            const item = self.recorder.texts.items[i - 1];
            if (std.mem.eql(u8, item.text, text)) return item;
        }
        return null;
    }

    /// Clicks an item of the open menu.
    pub fn clickMenu(self: *Session, label: []const u8) ?Request {
        const found = self.last(label) orelse std.debug.panic("no menu item: {s}", .{label});
        return self.click(found.x + 4, found.y + 8);
    }

    /// Clicks the middle of a text on screen.
    pub fn clickText(self: *Session, part: []const u8) ?Request {
        const found = self.recorder.find(part) orelse std.debug.panic("not on screen: {s}", .{part});
        return self.click(found.x + 4, found.y + 8);
    }

    pub fn drag(self: *Session, from_x: f32, from_y: f32, to_x: f32, to_y: f32) void {
        _ = self.send(.{ .mouse_down = .{ .x = from_x, .y = from_y, .button = .left, .clicks = 1, .mods = .{} } });
        _ = self.send(.{ .mouse_move = .{ .x = to_x, .y = to_y, .left_down = true } });
        _ = self.send(.mouse_up);
    }

    pub fn shows(self: *const Session, part: []const u8) bool {
        return self.recorder.find(part) != null;
    }

    /// Text drawn in the status bar, the last row of the window.
    pub fn inStatusBar(self: *const Session, part: []const u8) bool {
        const bottom = self.projects.height - app.ui.layout.Metrics.init(1).item();
        for (self.recorder.texts.items) |item| {
            if (item.y >= bottom and std.mem.indexOf(u8, item.text, part) != null) return true;
        }
        return false;
    }

    /// The line and column of the cursor, one-based.
    pub fn cursor(self: *const Session) [2]usize {
        const doc = self.editor.doc();
        return .{ doc.buffer.lineOf(doc.cursor.pos) + 1, doc.columnOf(doc.cursor.pos) + 1 };
    }

    /// Takes what the shells of terminals write until `part` is on screen.
    /// As in the main loop, all that comes in 10 ms is drawn at once: a draw
    /// for each piece is too slow for a program that never stops printing.
    /// Fails after 10 seconds, showing what is on screen.
    pub fn waitForTerminal(self: *Session, part: []const u8) !void {
        const clock: std.Io.Clock = .awake;
        const deadline = clock.now(testing.io).addDuration(.fromMilliseconds(10_000));
        while (!self.shows(part)) {
            const start_ns = clock.now(testing.io).nanoseconds;
            if (start_ns > deadline.nanoseconds) {
                for (self.recorder.texts.items) |item| std.debug.print("{d}: {s}\n", .{ item.y, item.text });
                std.debug.print("not on screen: {s}\n", .{part});
                return error.Timeout;
            }
            var used = false;
            while (self.projects.receive()) |handled| {
                if (handled.used) used = true;
                if (clock.now(testing.io).nanoseconds - start_ns > 10 * std.time.ns_per_ms) break;
            }
            if (used) self.draw() else std.Thread.yield() catch {};
        }
    }
};

fn noWake() void {}
