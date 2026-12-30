//! The open projects. Each one is a folder with an editor, a workbench and
//! terminals of its own; one is on screen and the others go on behind it.
//! With two or more, a row of tabs on top switches between them. Requests
//! about projects end here; the rest go to `main.zig`.
//!
//! Every project has a folder, unless it is the only one: then it is the
//! welcome screen.
const std = @import("std");
const editor_zig = @import("../editor/editor.zig");
const Editor = editor_zig.Editor;
const Request = editor_zig.Request;
const DialogResult = editor_zig.DialogResult;
const Shared = @import("../editor/shared.zig").Shared;
const config = @import("../editor/config.zig");
const fs = @import("../platform/fs.zig");
const event = @import("../platform/event.zig");
const Event = event.Event;
const layout = @import("layout.zig");
const Rect = layout.Rect;
const Metrics = layout.Metrics;
const Canvas = @import("canvas.zig").Canvas;
const Handled = @import("panel.zig").Handled;
const Workbench = @import("workbench.zig").Workbench;
const tabs = @import("widgets/tabs.zig");

/// What the app remembers between runs, in `state.zon`.
const State = struct {
    /// The project on screen. Empty when no folder was open.
    folder: []const u8,
    /// Every open project.
    folders: []const []const u8,
    /// Newest first.
    recent: []const []const u8,
    side_panel: editor_zig.SidePanel,
};

pub const Project = struct {
    /// Never used again, so what a dialog gives back after its project was
    /// closed reaches no other one.
    id: u32,
    /// Its own, so the results of one project never reach another.
    mailbox: editor_zig.Mailbox,
    editor: Editor,
    workbench: Workbench,

    /// On the heap, because its parts point to each other.
    fn create(shared: *Shared, id: u32, wake: *const fn () void) !*Project {
        const self = try shared.allocator.create(Project);
        errdefer shared.allocator.destroy(self);
        self.id = id;
        self.mailbox = .{ .allocator = shared.allocator, .io = shared.io, .wake = wake };
        self.editor = try .init(shared);
        self.editor.mailbox = &self.mailbox;
        self.workbench.init(&self.editor);
        return self;
    }

    fn destroy(self: *Project) void {
        const allocator = self.editor.allocator;
        self.workbench.deinit();
        self.editor.deinit();
        self.mailbox.deinit();
        allocator.destroy(self);
    }
};

pub const Projects = struct {
    shared: Shared,
    /// Never empty.
    list: std.ArrayList(*Project) = .empty,
    /// The one on screen.
    active: usize = 0,
    next_id: u32 = 1,
    /// Whose background results were taken last. Each project gets its turn,
    /// so a terminal that never stops does not hold up the others.
    turn: usize = 0,
    dialogs: editor_zig.Dialogs,
    wake: *const fn () void,
    /// The tabs, made again on every draw and click.
    items: std.ArrayList(tabs.Item) = .empty,
    /// Window size in pixels, and pixels per unit of mouse position.
    width: f32 = 800,
    height: f32 = 600,
    density: f32 = 1,

    /// The welcome screen. In place, because the editors point into it.
    /// `wake` is called from other threads when `receive` has something.
    pub fn init(self: *Projects, allocator: std.mem.Allocator, io: std.Io, wake: *const fn () void) !void {
        self.* = .{
            .shared = .init(allocator, io),
            .dialogs = .{ .allocator = allocator, .io = io, .wake = wake },
            .wake = wake,
        };
        errdefer self.deinit();
        try self.add();
    }

    pub fn deinit(self: *Projects) void {
        const allocator = self.shared.allocator;
        for (self.list.items) |project| project.destroy();
        self.list.deinit(allocator);
        self.items.deinit(allocator);
        while (self.dialogs.take()) |result| result.posted.deinit(allocator);
        self.dialogs.deinit();
        self.shared.deinit();
    }

    /// The project on screen.
    pub fn current(self: *const Projects) *Project {
        return self.list.items[self.active];
    }

    /// Loads the user's settings and what the last run remembered. Opens
    /// `path`, a folder or a file; without one, the projects of the last run.
    pub fn start(self: *Projects, path: ?[]const u8) void {
        const shared = &self.shared;
        shared.config_changed = true;
        self.settle();
        var arena: std.heap.ArenaAllocator = .init(shared.allocator);
        defer arena.deinit();
        const editor = &self.current().editor;
        const base = config.builtin(State, shared.allocator, arena.allocator(), "state");
        const state = shared.loader.load(State, arena.allocator(), "state", base, editor);
        editor.side_panel = state.side_panel;
        if (path == null) {
            for (state.folders) |folder| self.reopen(folder);
            self.reopen(state.folder);
        }
        // After the projects, so the order stays as it was.
        var i = state.recent.len;
        while (i > 0) : (i -= 1) shared.addRecent(state.recent[i - 1]) catch {};
        if (path) |given| {
            if (fs.isDir(shared.io, given)) _ = self.openFolder(given) else editor.open(given);
        }
        self.settle();
    }

    /// Opens a folder of the last run, if it is still there.
    fn reopen(self: *Projects, folder: []const u8) void {
        if (folder.len > 0 and fs.isDir(self.shared.io, folder)) _ = self.openFolder(folder);
    }

    // What `main.zig` passes on. Requests that come back are its to do.

    pub fn handle(self: *Projects, input: Event) Handled {
        const ev = self.inPixels(input);
        const project = self.current();
        // An open menu gets every click, also one on the tabs: it closes.
        if (ev == .mouse_down and !project.workbench.menu.isOpen()) {
            if (self.tabAt(ev.mouse_down)) |hit| {
                const request = if (hit.close) self.list.items[hit.index].editor.closeFolder() else self.show(hit.index);
                return .{ .request = self.finish(self.list.items[hit.index], request) };
            }
        }
        const handled = self.shown().handle(ev);
        return .{ .used = handled.used, .request = self.finish(project, handled.request) };
    }

    /// Takes one result of background work, of any project. Null when there
    /// is none.
    pub fn receive(self: *Projects) ?Handled {
        if (self.dialogs.take()) |result| return self.answered(result);
        const count = self.list.items.len;
        for (0..count) |_| {
            self.turn = (self.turn + 1) % count;
            const project = self.list.items[self.turn];
            const posted = project.mailbox.take() orelse continue;
            const request = project.editor.receive(posted);
            // Nothing of the other projects is on screen.
            const used = project == self.current() or request != null;
            return .{ .used = used, .request = self.finish(project, request) };
        }
        return null;
    }

    /// The answer to an `ask` request.
    pub fn answer(self: *Projects, question: editor_zig.Question, choice: editor_zig.Answer) ?Request {
        const project = self.current();
        return self.finish(project, project.workbench.answer(question, choice));
    }

    /// Clipboard text after a `paste` request.
    pub fn paste(self: *Projects, text: []const u8) void {
        self.current().workbench.paste(text);
    }

    /// Only the project on screen has work of its own to do; the others look
    /// at the disk and git again when they are shown.
    pub fn tick(self: *Projects) bool {
        return self.current().editor.tick();
    }

    pub fn timeLeft(self: *const Projects) ?u64 {
        return self.current().editor.timeLeft();
    }

    pub fn draw(self: *Projects, canvas: Canvas) void {
        const workbench = self.shown();
        workbench.draw(canvas);
        const row = self.places()[0];
        if (row.h > 0) tabs.draw(canvas, workbench.look(), row, .compact, self.tabItems(), self.active, false);
    }

    // The projects

    /// Adds a project without a folder, with docks like those on screen.
    fn add(self: *Projects) !void {
        const project = try Project.create(&self.shared, self.next_id, self.wake);
        errdefer project.destroy();
        if (self.list.items.len > 0) {
            const like = &self.current().editor;
            project.editor.sidebar.size = like.sidebar.size;
            project.editor.bottom.size = like.bottom.size;
            project.editor.side_panel = like.side_panel;
        }
        try self.list.append(self.shared.allocator, project);
        self.next_id +%= 1;
    }

    /// Shows the project of a folder. A new one opens on the welcome screen,
    /// else in a project of its own.
    fn openFolder(self: *Projects, path: []const u8) ?Request {
        const shared = &self.shared;
        const editor = &self.current().editor;
        // One name for each folder, however it was reached.
        const real = std.Io.Dir.cwd().realPathFileAlloc(shared.io, path, shared.allocator) catch |err| {
            editor.notify("Could not open {s}: {t}", .{ path, err });
            return null;
        };
        defer shared.allocator.free(real);
        shared.addRecent(real) catch {};
        shared.state_changed = true;
        for (self.list.items, 0..) |project, index| if (project.editor.folder) |folder| {
            if (std.mem.eql(u8, folder, real)) return self.show(index);
        };
        if (editor.folder != null) {
            self.add() catch |err| {
                editor.notify("Could not open {s}: {t}", .{ real, err });
                return null;
            };
            self.activate(self.list.items.len - 1);
        }
        self.current().editor.openFolder(real);
        return null;
    }

    /// Closes a project and its terminals. The last one leaves the welcome screen.
    fn close(self: *Projects, gone: *Project) ?Request {
        if (self.list.items.len == 1) self.add() catch |err| {
            gone.editor.notify("Could not close the folder: {t}", .{err});
            return null;
        };
        const index = self.indexOf(gone);
        const last = index + 1 == self.list.items.len;
        const request = if (index == self.active) self.show(if (last) index - 1 else index + 1) else null;
        _ = self.list.orderedRemove(index);
        if (self.active > index) self.active -= 1;
        gone.destroy();
        self.shared.state_changed = true;
        return request;
    }

    /// Asks every project from `first` on about its unsaved files, then quits.
    fn quitFrom(self: *Projects, first: usize) ?Request {
        for (self.list.items[first..]) |project| {
            const request = project.editor.askUnsaved(.quit);
            if (request == .ask) return self.fulfil(project, request);
        }
        return .quit;
    }

    fn indexOf(self: *const Projects, project: *Project) usize {
        return std.mem.indexOfScalar(*Project, self.list.items, project).?;
    }

    /// Puts a project on screen. If the one before waits for a Save As dialog
    /// to go on quitting, it no longer does: files of a project that was
    /// asked already could change meanwhile.
    fn activate(self: *Projects, index: usize) void {
        if (index == self.active) return;
        const before = self.current();
        before.editor.pending = null;
        self.active = index;
        before.workbench.handOver(&self.current().workbench);
        self.shared.state_changed = true;
    }

    /// Puts a project on screen, and does what the window's focus does: its
    /// files may have changed meanwhile.
    fn show(self: *Projects, index: usize) ?Request {
        self.activate(index);
        return self.shown().handle(.{ .focus = true }).request;
    }

    /// A dialog was closed. Its project is shown, if it is still open and
    /// something was picked.
    fn answered(self: *Projects, result: DialogResult) Handled {
        const posted = result.posted;
        if (posted == .picked and posted.picked.pick == .open_folder) {
            defer posted.deinit(self.shared.allocator);
            return .{ .request = self.finish(self.current(), .{ .project = .{ .open = posted.picked.path } }) };
        }
        for (self.list.items, 0..) |project, index| if (project.id == result.project) {
            if (posted != .cancelled) self.activate(index);
            return .{ .request = self.finish(project, project.editor.receive(posted)) };
        };
        posted.deinit(self.shared.allocator);
        return .no;
    }

    /// How everything passed on ends: does what `project` asks of the
    /// projects, then what is left to do for all of them.
    fn finish(self: *Projects, project: *Project, request: ?Request) ?Request {
        const rest = if (request) |asked| self.fulfil(project, asked) else null;
        self.settle();
        return rest;
    }

    fn fulfil(self: *Projects, project: *Project, request: Request) ?Request {
        switch (request) {
            .quit => return self.quitFrom(0),
            // The answer goes to the project on screen.
            .ask => self.activate(self.indexOf(project)),
            .project => |asked| switch (asked) {
                .open => |path| return self.openFolder(path),
                .step => |step| return self.show(editor_zig.cycled(self.active, step, self.list.items.len)),
                .left => |why| return switch (why) {
                    .quit => self.quitFrom(self.indexOf(project) + 1),
                    .close_folder => self.close(project),
                },
            },
            else => {},
        }
        return request;
    }

    /// Loads changed settings for every project at once, because open files
    /// point into the old ones, and writes what the next run needs.
    fn settle(self: *Projects) void {
        const shared = &self.shared;
        if (shared.config_changed) {
            shared.config_changed = false;
            shared.reload(&self.current().editor);
            for (self.list.items) |project| project.editor.applyConfig();
            self.current().editor.afterEdit();
        }
        if (shared.state_changed) {
            shared.state_changed = false;
            self.remember() catch |err| self.current().editor.notify("Could not save state.zon: {t}", .{err});
        }
    }

    /// Writes `state.zon`. Without a config folder nothing is kept.
    fn remember(self: *Projects) !void {
        const allocator = self.shared.allocator;
        var folders: std.ArrayList([]const u8) = .empty;
        defer folders.deinit(allocator);
        for (self.list.items) |project| if (project.editor.folder) |folder| try folders.append(allocator, folder);
        const editor = &self.current().editor;
        try self.shared.loader.save("state", State{
            .folder = editor.folder orelse "",
            .folders = folders.items,
            .recent = self.shared.recent.items,
            .side_panel = editor.side_panel,
        });
    }

    // The window

    /// The row of tabs, empty with one project, and the workbench below it.
    fn places(self: *const Projects) [2]Rect {
        const window: Rect = .{ .w = self.width, .h = self.height };
        return window.splitTop(if (self.list.items.len > 1) tabs.height(self.metrics(), .compact) else 0);
    }

    fn metrics(self: *const Projects) Metrics {
        return .init(self.shared.zoom);
    }

    /// The workbench on screen, in its place.
    fn shown(self: *Projects) *Workbench {
        const workbench = &self.current().workbench;
        workbench.area = self.places()[1];
        return workbench;
    }

    /// A tab for each project, named as its folder.
    fn tabItems(self: *Projects) []const tabs.Item {
        self.items.clearRetainingCapacity();
        for (self.list.items) |project| {
            const title = std.fs.path.basename(project.editor.folder orelse "");
            self.items.append(self.shared.allocator, .{ .title = title }) catch break;
        }
        return self.items.items;
    }

    /// The tab under a click. The middle button closes, as on file tabs.
    fn tabAt(self: *Projects, mouse: event.MouseDown) ?tabs.Hit {
        const row = self.places()[0];
        var hit = tabs.hit(row, self.metrics(), .compact, self.tabItems(), self.active, mouse.x, mouse.y) orelse return null;
        if (mouse.button == .middle) hit.close = true;
        return hit;
    }

    /// The event with the mouse in drawing pixels.
    fn inPixels(self: *const Projects, ev: Event) Event {
        var scaled = ev;
        switch (scaled) {
            inline .mouse_down, .mouse_move, .wheel => |*mouse| {
                mouse.x *= self.density;
                mouse.y *= self.density;
            },
            else => {},
        }
        return scaled;
    }
};
