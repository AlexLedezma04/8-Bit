//! The git panel of the sidebar, with three pages picked from its tab bar
//! or with Tab. Changes: the new, the edited and the deleted files, under
//! titles that a click or Enter collapses. Enter opens a file beside its
//! text at HEAD, or shows the text of a deleted one; `s` stages, `u`
//! unstages (on a title: all of its files, with Shift every file), Delete
//! discards, `c` writes a commit. A check marks what is staged, a dot what
//! is in part. History: the commits, a page at a time while you scroll;
//! Enter opens one. Branches: Enter switches, `n` creates.
const std = @import("std");
const editor_zig = @import("../../editor/editor.zig");
const Editor = editor_zig.Editor;
const Page = @import("../../editor/git.zig").Git.Page;
const status = @import("../../git/status.zig");
const Entry = status.Entry;
const layout = @import("../layout.zig");
const Rect = layout.Rect;
const Metrics = layout.Metrics;
const Canvas = @import("../canvas.zig").Canvas;
const panel = @import("../panel.zig");
const Look = panel.Look;
const Handled = panel.Handled;
const list_zig = @import("../widgets/list.zig");
const List = list_zig.List;
const tabs = @import("../widgets/tabs.zig");
const Prompt = @import("../widgets/prompt.zig").Prompt;
const Theme = @import("../theme.zig").Theme;
const event = @import("../../platform/event.zig");
const Event = event.Event;

/// Load the next page of history this many rows before the end.
const history_ahead = 20;

const Section = enum {
    new,
    edited,
    deleted,

    /// Null for an ignored file, which is not listed.
    fn of(entry: Entry) ?Section {
        return switch (entry.kind()) {
            .added, .untracked => .new,
            .modified, .conflict => .edited,
            .deleted => .deleted,
            .ignored => null,
        };
    }

    fn title(self: Section) []const u8 {
        return switch (self) {
            .new => "New",
            .edited => "Edited",
            .deleted => "Deleted",
        };
    }
};

/// A row of the changes page: a section title, or a file in it.
const Item = struct { section: Section, entry: ?Entry };

pub const GitPanel = struct {
    editor: *Editor,
    prompt: *Prompt,
    lists: [std.enums.values(Page).len]List = @splat(.{}),
    /// The files of each section.
    files: std.EnumArray(Section, std.ArrayList(Entry)) = .initFill(.empty),
    /// Sections whose files are hidden.
    collapsed: std.EnumSet(Section) = .empty,
    /// The file that Discard asks about.
    discarding: ?Entry = null,
    discard_path: std.ArrayList(u8) = .empty,
    title_buffer: [64]u8 = undefined,

    pub fn deinit(self: *GitPanel) void {
        const allocator = self.editor.allocator;
        for (&self.files.values) |*files| files.deinit(allocator);
        self.discard_path.deinit(allocator);
    }

    pub fn title(_: *GitPanel) []const u8 {
        return "Git";
    }

    fn page(self: *const GitPanel) Page {
        return self.editor.git.page;
    }

    fn list(self: *GitPanel) *List {
        return &self.lists[@backingInt(self.page())];
    }

    /// Shows a page and loads what it lists.
    fn open(self: *GitPanel, which: Page) void {
        const git = &self.editor.git;
        git.page = which;
        switch (which) {
            .changes => git.refresh(),
            .history => if (git.history.commits.items.len == 0 and !git.history.loading) git.loadHistory(null),
            .branches => git.loadBranches(),
        }
    }

    /// Splits the status into its sections.
    fn sync(self: *GitPanel) void {
        for (&self.files.values) |*files| files.clearRetainingCapacity();
        for (self.editor.git.status.entries) |entry| {
            const section = Section.of(entry) orelse continue;
            self.files.getPtr(section).append(self.editor.allocator, entry) catch {};
        }
    }

    /// The files of a section that are listed: none while it is collapsed.
    fn shown(self: *const GitPanel, section: Section) []const Entry {
        return if (self.collapsed.contains(section)) &.{} else self.files.get(section).items;
    }

    fn count(self: *const GitPanel) usize {
        const git = &self.editor.git;
        return switch (self.page()) {
            .changes => {
                var rows: usize = 0;
                for (std.enums.values(Section)) |section| rows += 1 + self.shown(section).len;
                return rows;
            },
            .history => git.history.commits.items.len,
            .branches => git.branches.items.len,
        };
    }

    /// The row `index` of the changes page, which must be less than `count`.
    fn itemAt(self: *const GitPanel, index: usize) Item {
        var rest = index;
        for (std.enums.values(Section)) |section| {
            const files = self.shown(section);
            if (rest == 0) return .{ .section = section, .entry = null };
            if (rest <= files.len) return .{ .section = section, .entry = files[rest - 1] };
            rest -= 1 + files.len;
        }
        unreachable;
    }

    /// The tab bar of the pages, and the list below it.
    fn split(rect: Rect, metrics: Metrics) [2]Rect {
        return rect.splitTop(metrics.bar());
    }

    fn pageItems(self: *GitPanel, items: *[3]tabs.Item) []const tabs.Item {
        const history = &self.editor.git.history;
        const history_title = if (history.path) |path|
            std.fmt.bufPrint(&self.title_buffer, "History of {s}", .{std.fs.path.basename(path)}) catch "History"
        else
            "History";
        items.* = .{
            .{ .title = "Changes", .closable = false },
            .{ .title = history_title, .closable = false },
            .{ .title = "Branches", .closable = false },
        };
        return items;
    }

    pub fn handle(self: *GitPanel, ev: Event, metrics: Metrics, rect: Rect) Handled {
        if (!self.editor.git.ready()) return .no;
        self.sync();
        const bar, const area = split(rect, metrics);
        const rows = List.rowsIn(area, metrics);
        const items = self.count();
        const list_ = self.list();
        if (list_.scrollbarEvent(ev, area, metrics, items)) return .yes;
        switch (ev) {
            .key => |press| {
                if (press.key == .tab and !press.mods.ctrl and !press.mods.alt) {
                    const pages: isize = std.enums.values(Page).len;
                    const step: isize = if (press.mods.shift) -1 else 1;
                    self.open(@fromBackingInt(@intCast(@mod(@as(isize, @backingInt(self.page())) + step, pages))));
                    return .yes;
                }
                if (press.mods.ctrl or press.mods.alt) return .no;
                if (self.pageKey(press)) |handled| return handled;
                const action = list_.key(press, items, rows) orelse return .no;
                if (action == .activate) return self.activate(list_.selected);
            },
            .mouse_down => |mouse| {
                var buffer: [3]tabs.Item = undefined;
                if (tabs.hit(bar, metrics, .dock, self.pageItems(&buffer), @backingInt(self.page()), mouse.x, mouse.y)) |hit| {
                    self.open(@fromBackingInt(@intCast(hit.index)));
                    return .yes;
                }
                const action = list_.click(mouse.y, area, metrics, items, mouse.clicks) orelse return .yes;
                // A section title opens or closes with one click.
                const on_title = self.page() == .changes and self.itemAt(list_.selected).entry == null;
                if (action == .activate or on_title) return self.activate(list_.selected);
            },
            .wheel => |wheel| list_.scroll(@intFromFloat(-wheel.dy), items, rows),
            else => return .no,
        }
        if (self.page() == .history and list_.top + rows + history_ahead >= items) self.editor.git.moreHistory();
        return .yes;
    }

    /// The letter keys of each page.
    fn pageKey(self: *GitPanel, press: event.KeyPress) ?Handled {
        const git = &self.editor.git;
        const shift = press.mods.shift;
        switch (self.page()) {
            .changes => {
                const item = self.itemAt(@min(self.list().selected, self.count() - 1));
                switch (press.key) {
                    .char('s') => if (shift) git.stageAll() else self.actOn(item, &status.stage, Entry.isUnstaged),
                    .char('u') => if (shift) git.unstageAll() else self.actOn(item, &status.unstage, Entry.isStaged),
                    .char('c') => self.editor.openCommitMessage("", false),
                    .delete => {
                        const entry = item.entry orelse return .yes;
                        self.discard_path.clearRetainingCapacity();
                        self.discard_path.appendSlice(self.editor.allocator, entry.path) catch return .yes;
                        self.discarding = .{ .path = self.discard_path.items, .index = entry.index, .work = entry.work };
                        return .{ .request = .{ .ask = .{ .question = .discard, .name = std.fs.path.basename(std.mem.trimEnd(u8, entry.path, "/")) } } };
                    },
                    else => return null,
                }
            },
            .branches => switch (press.key) {
                .char('n') => self.prompt.open(.branch, "New branch:", "", &.{}) catch {},
                else => return null,
            },
            .history => return null,
        }
        return .yes;
    }

    /// Stages or unstages the file of a row, or the files of a title, that
    /// `needs` it: git refuses the others.
    fn actOn(self: *GitPanel, item: Item, command: []const []const u8, needs: *const fn (Entry) bool) void {
        const allocator = self.editor.allocator;
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(allocator);
        const entries: []const Entry = if (item.entry) |*entry| entry[0..1] else self.files.get(item.section).items;
        for (entries) |entry| if (needs(entry)) paths.append(allocator, entry.path) catch return;
        if (paths.items.len > 0) self.editor.git.actOn(command, paths.items);
    }

    /// Enter or a double click on a row.
    fn activate(self: *GitPanel, index: usize) Handled {
        const git = &self.editor.git;
        if (index >= self.count()) return .yes;
        switch (self.page()) {
            .changes => {
                const item = self.itemAt(index);
                const entry = item.entry orelse {
                    self.collapsed.toggle(item.section);
                    return .yes;
                };
                if (item.section == .deleted) git.showDiff(.{ .deleted = entry.path }) else git.compare(entry.path);
            },
            .history => git.showDiff(.{ .commit = git.history.commits.items[index].hash }),
            .branches => {
                const branch = git.branches.items[index];
                if (!branch.current) git.switchBranch(branch.name);
            },
        }
        return .yes;
    }

    /// The answer to "Discard changes?".
    pub fn confirmDiscard(self: *GitPanel, yes: bool) void {
        const entry = self.discarding orelse return;
        self.discarding = null;
        if (yes) self.editor.git.discard(entry);
    }

    const Rows = struct {
        panel: *const GitPanel,
        theme: *const Theme,
        buffer: [256]u8 = undefined,

        pub fn row(self: *Rows, index: usize) list_zig.Row {
            const git = &self.panel.editor.git;
            const theme = self.theme;
            switch (self.panel.page()) {
                .changes => {
                    const item = self.panel.itemAt(index);
                    const entry = item.entry orelse {
                        const name = item.section.title();
                        const icon: u21 = if (self.panel.collapsed.contains(item.section)) 0x25B6 else 0x25BC;
                        const files = self.panel.files.get(item.section).items;
                        return .{ .text = std.fmt.bufPrint(&self.buffer, "{s} ({d})", .{ name, files.len }) catch name, .color = theme.line_number_current, .icon = icon };
                    };
                    const color = theme.gitColor(if (item.section == .new) .added else entry.kind());
                    const mark: ?list_zig.Row.Mark = if (entry.isStaged()) .{ .char = if (entry.isUnstaged()) '•' else '✓', .color = color } else null;
                    return .{ .text = entry.path, .color = color, .indent = 1, .mark = mark };
                },
                .history => {
                    const commit = git.history.commits.items[index];
                    const text = std.fmt.bufPrint(&self.buffer, "{s} {s} {s}", .{ commit.hash, commit.date, commit.subject }) catch commit.subject;
                    return .{ .text = text, .color = theme.text };
                },
                .branches => {
                    const branch = git.branches.items[index];
                    return .{ .text = branch.name, .color = if (branch.current) theme.accent else theme.text, .icon = if (branch.current) '*' else ' ' };
                },
            }
        }
    };

    pub fn draw(self: *GitPanel, canvas: Canvas, look: Look, rect: Rect, focused: bool) void {
        const git = &self.editor.git;
        // Outside a repository the sidebar does not show this panel.
        if (!git.ready()) return;
        self.sync();
        const bar, const area = split(rect, look.metrics);
        var buffer: [3]tabs.Item = undefined;
        tabs.draw(canvas, look, bar, .dock, self.pageItems(&buffer), @backingInt(self.page()), focused);
        var rows: Rows = .{ .panel = self, .theme = look.theme };
        self.list().draw(canvas, look, area, self.count(), &rows, focused);
        if (self.page() == .history and git.history.loading and self.count() == 0) {
            canvas.drawLabel(area.x + look.metrics.cell, area.y, "Loading...", look.theme.line_number);
        }
    }
};
